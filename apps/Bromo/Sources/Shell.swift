import Foundation

/// Turning values into shell arguments, and refusing the ones that have no business being there.
///
/// Everything privileged here runs through the system's authentication prompt, which takes a shell
/// command rather than an argument list. A shell is therefore unavoidable, so nothing reaches it
/// unquoted, and a device path is checked against what a device path can look like before it is used
/// at all. The volume label on a disk is written by whoever wrote the disk, so it counts as hostile.
enum Shell {
    /// Quote one value so a shell treats it as a single argument, whatever it contains.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// True when `path` is shaped like a device this app should touch.
    ///
    /// A whole disk or one of its partitions, and nothing else. Checked rather than trusted because a
    /// path that reaches a privileged shell is the one place a surprise is unrecoverable.
    static func isDevicePath(_ path: String) -> Bool {
        guard path.hasPrefix("/dev/disk") else { return false }
        let rest = path.dropFirst("/dev/disk".count)
        guard !rest.isEmpty else { return false }

        let parts = rest.split(separator: "s", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy(\.isNumber)
        }
    }

    /// Run a command as the person using the app, and report what it said.
    ///
    /// Beside `Privileged.run`, not inside it: a prompt for something needing no root teaches people
    /// to ignore prompts.
    static func run(_ command: String) -> Privileged.Outcome {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", command]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return Privileged.Outcome(
                succeeded: task.terminationStatus == 0,
                output: String(decoding: data, as: UTF8.self))
        } catch {
            return Privileged.Outcome(succeeded: false, output: error.localizedDescription)
        }
    }

    /// True when `path` is somewhere this app should mount a volume.
    static func isMountPoint(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains(".."), path.count > 1 else { return false }
        return !path.contains(where: { $0.isNewline || $0 == "\0" })
    }
}
