import AppKit

public enum CommandLineToolTests {
    /// The repository's template; the test binary is not an app bundle.
    static let template = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/bin/notepad")

    /// Runs the installed command with a fake `open` first on PATH, which records its arguments instead of opening anything.
    static func run(_ command: URL, _ arguments: [String], in directory: URL) throws -> (status: Int32, stderr: String, open: [String]?) {
        let bin = try TestSupport.temporaryDirectory()
        let record = bin.appendingPathComponent("open-args")
        let fakeOpen = bin.appendingPathComponent("open")
        try "#!/bin/bash\nprintf '%s\\n' \"$@\" > '\(record.path)'\n".write(to: fakeOpen, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpen.path)

        let process = Process()
        process.executableURL = command
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let recorded = (try? String(contentsOf: record, encoding: .utf8)).map { $0.split(separator: "\n").map(String.init) }
        return (process.terminationStatus, message, recorded)
    }

    public static func run(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("CommandLineTool installs a standalone, executable command for this app") {
            CommandLineTool.templateURL = template
            let dir = try TestSupport.temporaryDirectory()
            let destination = dir.appendingPathComponent("bin/notepad")
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try CommandLineTool.install(at: destination, bundleID: "com.example.notepad") { _ in throw TestFailure(description: "no administrator needed") }

            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            try expectEqual(attributes[.type] as? FileAttributeType, .typeRegular, "a copy, not a link into the app")
            try expectEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
            let script = try String(contentsOf: destination, encoding: .utf8)
            try expect(script.contains("bundle_id=\"com.example.notepad\"") && !script.contains("@BUNDLE_ID@"))
            try expect(!CommandLineTool.isForeign(destination), "recognised as Notepad's own command")
            try expect(getxattr(destination.path, "com.apple.quarantine", nil, 0, 0, 0) < 0, "no quarantine")
        }

        testRunner("CommandLineTool command opens files in order as absolute paths, creating missing ones") {
            CommandLineTool.templateURL = template
            let dir = try TestSupport.temporaryDirectory()
            let command = dir.appendingPathComponent("notepad")
            try CommandLineTool.install(at: command, bundleID: "com.example.notepad") { _ in }
            let work = dir.appendingPathComponent("work")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            _ = try TestSupport.writeFile("B", named: "b.txt", in: work)

            let result = try run(command, ["b.txt", "-new.txt", "\(work.path)/b.txt"], in: work)
            try expectEqual(result.status, 0, result.stderr)
            let cwd = String(cString: realpath(work.path, nil))   // the shell's $PWD: /private/var/..., not /var/...
            try expectEqual(result.open ?? [], ["-b", "com.example.notepad", "\(cwd)/b.txt", "\(cwd)/-new.txt", "\(work.path)/b.txt"])
            try expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("-new.txt").path), "a missing file is created")

            let none = try run(command, [], in: work)
            try expectEqual(none.status, 0)
            try expectEqual(none.open ?? [], ["-b", "com.example.notepad"], "no files: just bring the app forward")

            let folder = try run(command, ["."], in: work)
            try expectEqual(folder.status, 1)
            try expect(folder.open == nil && folder.stderr.contains("is a directory"), folder.stderr)

            let help = try run(command, ["--help"], in: work)
            try expect(help.status == 0 && help.open == nil, "help does not open the app")
        }

        testRunner("CommandLineTool template refuses to run before it is installed") {
            let work = try TestSupport.temporaryDirectory()
            let result = try run(template, ["x.txt"], in: work)
            try expectEqual(result.status, 1)
            try expect(result.open == nil && !FileManager.default.fileExists(atPath: work.appendingPathComponent("x.txt").path))
        }

        testRunner("CommandLineTool replaces its own command and links to it, and tells other programs apart") {
            CommandLineTool.templateURL = template
            let dir = try TestSupport.temporaryDirectory()
            let destination = dir.appendingPathComponent("notepad")
            try expect(!CommandLineTool.isForeign(destination), "nothing there")

            // A link from an older `make cli`, into the app's template, is replaced by a copy.
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: template)
            try expect(!CommandLineTool.isForeign(destination))
            try CommandLineTool.install(at: destination, bundleID: "com.example.notepad") { _ in }
            try expectEqual(try FileManager.default.attributesOfItem(atPath: destination.path)[.type] as? FileAttributeType, .typeRegular)
            try expectEqual(try String(contentsOf: template, encoding: .utf8).contains("@BUNDLE_ID@"), true, "the template is untouched")

            let other = try TestSupport.writeFile("#!/bin/sh\necho another notepad\n", named: "other", in: dir)
            try expect(CommandLineTool.isForeign(other), "an unrelated program")
            try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("dangling"), withDestinationURL: dir.appendingPathComponent("gone"))
            try expect(!CommandLineTool.isForeign(dir.appendingPathComponent("dangling")), "a dangling link is nothing to lose")
        }

        testRunner("CommandLineTool asks for administrator rights only when the folder is not writable") {
            CommandLineTool.templateURL = template
            let dir = try TestSupport.temporaryDirectory()
            let locked = dir.appendingPathComponent("it's locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

            var command: String?
            var stagedScript: String?
            try CommandLineTool.install(at: locked.appendingPathComponent("notepad"), bundleID: "com.example.notepad") { shell in
                command = shell
                // The staged copy exists while the privileged command runs.
                let source = shell.components(separatedBy: "install -m 755 '")[1].components(separatedBy: "'")[0]
                stagedScript = try String(contentsOf: URL(fileURLWithPath: source), encoding: .utf8)
            }
            let quotedFolder = CommandLineTool.shellQuoted(locked.path)
            try expect(command?.hasPrefix("mkdir -p \(quotedFolder) && rm -f \(CommandLineTool.shellQuoted(locked.path + "/notepad"))") == true, command ?? "nil")
            try expect(quotedFolder.contains("it'\\''s"), "quotes in paths are escaped for the shell")
            try expect(stagedScript?.contains("com.example.notepad") == true)

            let cancelled = try expectThrows("cancelling the password prompt is passed on") {
                try CommandLineTool.install(at: locked.appendingPathComponent("notepad"), bundleID: "x") { _ in throw CocoaError(.userCancelled) }
            }
            try expectEqual((cancelled as? CocoaError)?.code, .userCancelled)
        }

        testRunner("CommandLineTool reports a missing template") {
            CommandLineTool.templateURL = nil
            defer { CommandLineTool.templateURL = template }
            let dir = try TestSupport.temporaryDirectory()
            let error = try expectThrows { try CommandLineTool.install(at: dir.appendingPathComponent("notepad"), bundleID: "x") { _ in } }
            try expect(error is CommandLineTool.Failure)
            try expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("notepad").path), "nothing is written")
        }

        testRunner("CommandLineTool failures describe themselves") {
            try expect(CommandLineTool.Failure.missingTemplate.errorDescription?.contains("Reinstall Notepad") == true)
            try expectEqual(CommandLineTool.Failure.administrator("boom").errorDescription, "The command line tool could not be installed: boom")
        }

        testRunner("CommandLineTool escapes the administrator AppleScript and maps its errors") {
            try expectEqual(CommandLineTool.administratorScript("echo \"a\\b\""),
                            "do shell script \"echo \\\"a\\\\b\\\"\" with administrator privileges")
            try CommandLineTool.throwIfFailed(nil)
            let cancelled = try expectThrows { try CommandLineTool.throwIfFailed([NSAppleScript.errorNumber: -128]) }
            try expectEqual((cancelled as? CocoaError)?.code, .userCancelled)
            let failed = try expectThrows { try CommandLineTool.throwIfFailed([NSAppleScript.errorNumber: 1, NSAppleScript.errorMessage: "denied"]) }
            try expectEqual(failed.localizedDescription, CommandLineTool.Failure.administrator("denied").errorDescription)
            let unknown = try expectThrows { try CommandLineTool.throwIfFailed([:]) }
            try expect(unknown.localizedDescription.hasSuffix("unknown error"))
        }

        testRunner("Install Command Line Tool asks before replacing another program and confirms the install") {
            CommandLineTool.templateURL = template
            let delegate = AppDelegate()
            var alerts: [String] = []
            var answer = NSApplication.ModalResponse.alertSecondButtonReturn
            delegate.runAlert = { alerts.append($0.messageText); return answer }
            var errors: [Error] = []
            delegate.errorPresenter = { errors.append($0) }
            let dir = try TestSupport.temporaryDirectory()
            let destination = try TestSupport.writeFile("#!/bin/sh\necho other\n", named: "notepad", in: dir)

            delegate.installCommandLineTool(at: destination, bundleID: "com.example.notepad")
            try expectEqual(alerts, ["Replace the existing “notepad” command?"])
            try expect(CommandLineTool.isForeign(destination), "cancelled: the other program stays")

            alerts = []
            answer = .alertFirstButtonReturn
            delegate.installCommandLineTool(at: destination, bundleID: "com.example.notepad")
            try expectEqual(alerts, ["Replace the existing “notepad” command?", "The “notepad” command is installed"])
            try expect(!CommandLineTool.isForeign(destination), "replaced")

            alerts = []
            delegate.installCommandLineTool(at: destination, bundleID: "com.example.notepad")
            try expectEqual(alerts, ["The “notepad” command is installed"], "its own command is replaced without asking")
            try expect(errors.isEmpty)
        }

        testRunner("Install Command Line Tool reports failures, but not a cancelled password prompt") {
            CommandLineTool.templateURL = template
            let delegate = AppDelegate()
            var alerts: [String] = []
            delegate.runAlert = { alerts.append($0.messageText); return .alertFirstButtonReturn }
            var errors: [Error] = []
            delegate.errorPresenter = { errors.append($0) }
            let missingFolder = try TestSupport.temporaryDirectory().appendingPathComponent("missing/notepad")

            delegate.installCommandLineTool(at: missingFolder, bundleID: "x") { _ in throw CocoaError(.userCancelled) }
            try expect(alerts.isEmpty && errors.isEmpty, "cancelling is silent")

            delegate.installCommandLineTool(at: missingFolder, bundleID: "x") { _ in throw CommandLineTool.Failure.administrator("denied") }
            try expect(alerts.isEmpty)
            try expectEqual(errors.map { $0.localizedDescription }, [CommandLineTool.Failure.administrator("denied").errorDescription ?? ""])
        }
    }
}
