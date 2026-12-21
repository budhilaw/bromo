import Foundation
import ServiceManagement

/// One text file holding what support would otherwise ask for one question at a time.
///
/// Drives and volumes are named, because they are what the report is about. Files and folders are
/// not: nothing gathered here lists a directory, and the extension's own log never names one.
enum Diagnostics {
    /// Where a report goes when nobody says: the desktop, under a name that sorts by time.
    static func defaultPath() -> String {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd-HHmm"
        stamp.locale = Locale(identifier: "en_US_POSIX")
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return desktop.appendingPathComponent("Bromo-report-\(stamp.string(from: Date())).txt").path
    }

    /// Gather the report and write it. Takes a few seconds, most of them the system log's.
    static func write(to path: String) -> Bool {
        (try? report().write(toFile: path, atomically: true, encoding: .utf8)) != nil
    }

    static func report() -> String {
        var parts: [String] = []
        func section(_ title: String, _ body: String) {
            let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append("== \(title) ==\n\(text.isEmpty ? "(nothing)" : text)")
        }
        let info = Bundle.main.infoDictionary ?? [:]
        section(
            "Bromo",
            [
                "version   \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))",
                "bundle    \(Bundle.main.bundlePath)",
                "macOS     \(ProcessInfo.processInfo.operatingSystemVersionString)",
                "machine   \(run("/usr/sbin/sysctl", ["-n", "hw.model"])) \(run("/usr/bin/uname", ["-m"]))",
                "written   \(ISO8601DateFormatter().string(from: Date()))",
            ].joined(separator: "\n"))
        section(
            "Background items",
            "helper  \(describe(Helper.status))\nwatch   \(describe(Watch.service.status))")
        if let mine = Bundle.main.executablePath {
            section("Extension", run(mine, ["--fskit"]))
            section("Drives", run(mine, ["--dump"]))
        }
        section(
            "Mount table",
            Mounts.kernelTable().filter { $0.hasPrefix("/dev/") }.joined(separator: "\n"))
        section("Processes", processes())
        section("Crash reports", crashes())
        section("Log, last \(hours) hours", log())
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// How far back the log is read. Long enough to hold the copy somebody is writing in about.
    static let hours = 12

    /// The most log lines kept, counted from the newest, so a report stays something to attach.
    static let lineLimit = 6000

    private static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "enabled"
        case .requiresApproval: "waiting to be approved in Login Items"
        case .notRegistered: "not registered"
        case .notFound: "not found in this copy of the app"
        @unknown default: "unknown"
        }
    }

    /// This project's own processes and the two system daemons a mount passes through.
    private static func processes() -> String {
        run("/bin/ps", ["-Ao", "pid,etime,rss,comm"])
            .split(separator: "\n")
            .filter { line in
                ["Bromo", "fskitd", "fskit_agent", "diskarbitrationd"].contains { line.contains($0) }
            }
            .joined(separator: "\n")
    }

    /// Crash reports of this project's processes, newest first, with the three newest in full.
    private static func crashes() -> String {
        let folders = [
            NSHomeDirectory() + "/Library/Logs/DiagnosticReports", "/Library/Logs/DiagnosticReports",
        ]
        var found: [(date: Date, path: String)] = []
        for folder in folders {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            where name.hasPrefix("Bromo") {
                let path = folder + "/" + name
                let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
                found.append((date as? Date ?? .distantPast, path))
            }
        }
        found.sort { $0.date > $1.date }
        var text = found.map { "\(ISO8601DateFormatter().string(from: $0.date))  \($0.path)" }
        for report in found.prefix(3) {
            let body = (try? String(contentsOfFile: report.path, encoding: .utf8)) ?? ""
            text.append("\n-- \(report.path) --\n" + String(body.prefix(20_000)))
        }
        return text.joined(separator: "\n")
    }

    /// What this project logged, and what the system's mounting daemons said meanwhile.
    private static func log() -> String {
        let predicate =
            "subsystem == \"com.budhilaw.bromo\" OR process == \"fskitd\" "
            + "OR process == \"diskarbitrationd\" OR process == \"BromoFS\" OR sender == \"lifs\""
        let said = run(
            "/usr/bin/log",
            ["show", "--last", "\(hours)h", "--style", "compact", "--predicate", predicate],
            seconds: 120)
        let lines = said.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(lineLimit).joined(separator: "\n")
    }

    /// Run a command and return what it printed, or what stopped it.
    private static func run(_ program: String, _ arguments: [String], seconds: TimeInterval = 30)
        -> String
    {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: program)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { return "could not run \(program): \(error.localizedDescription)" }
        let stop = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: stop)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        stop.cancel()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
