import Foundation

/// Running one program, with its arguments given as a list.
///
/// No shell anywhere in this file. A shell would parse what it is handed, which turns a volume name
/// into something that can carry a second command, and this process is root. Passing an argument
/// vector to `Process` means a name containing a semicolon is a name containing a semicolon.
enum Shell {
    /// What a finished program said.
    struct Output {
        let ok: Bool
        let text: String
    }

    /// Run `program` with `arguments` and wait for it, keeping what it printed.
    ///
    /// `appendingTo` also writes what it prints to a file as it goes, for the long operations whose
    /// progress the app reads from that file rather than waiting for an answer that is minutes away.
    @discardableResult
    static func capture(
        _ program: String, _ arguments: [String], timeout: TimeInterval = 900,
        appendingTo log: String? = nil
    ) -> Output {
        let recording: FileHandle? = log.flatMap { path in
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil)
            }
            let handle = FileHandle(forWritingAtPath: path)
            handle?.seekToEndOfFile()
            return handle
        }
        defer { try? recording?.close() }
        guard FileManager.default.isExecutableFile(atPath: program) else {
            return Output(ok: false, text: "\(program) is not there")
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: program)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        task.standardInput = FileHandle.nullDevice
        // Read while it runs. A program that fills the pipe buffer while nothing is reading stops
        // there and never exits, and the wait below would never return.
        var collected = Data()
        let reading = DispatchQueue(label: "bromo.helper.read")
        let finished = DispatchSemaphore(value: 0)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                finished.signal()
                return
            }
            reading.sync { collected.append(chunk) }
            try? recording?.write(contentsOf: chunk)
        }
        do {
            try task.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return Output(ok: false, text: error.localizedDescription)
        }
        // A program that will not finish is killed rather than left holding the connection open.
        let deadline = Date().addingTimeInterval(timeout)
        while task.isRunning, Date() < deadline { usleep(50000) }
        if task.isRunning {
            task.terminate()
            usleep(500_000)
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            pipe.fileHandleForReading.readabilityHandler = nil
            return Output(ok: false, text: "\(program) did not finish in time")
        }
        _ = finished.wait(timeout: .now() + 2)
        pipe.fileHandleForReading.readabilityHandler = nil
        collected.append(pipe.fileHandleForReading.availableData)
        let text = reading.sync { String(decoding: collected, as: UTF8.self) }
        return Output(ok: task.terminationStatus == 0, text: text)
    }

    /// The last few lines of some output, which is what a panel has room for.
    static func tail(_ text: String, _ lines: Int = 20) -> String {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        return all.suffix(lines).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
