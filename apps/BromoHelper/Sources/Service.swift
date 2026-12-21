import Foundation

/// The work the helper does, once it has decided the caller may ask for it.
///
/// Every method here follows the same shape: name the device, refuse anything that is not one, then
/// run the project's own tool with an argument vector. Nothing builds a command out of text.
final class Service: NSObject, BromoHelperProtocol {
    /// The tool this helper runs, found beside itself rather than named by the caller.
    ///
    /// A path from the client would be the whole of the security boundary handed away: the helper
    /// would run whatever it was pointed at, as root. This is the copy inside the bundle the helper
    /// was installed from, and it is signed with the same signature as the helper.
    private static var tool: String {
        let helper = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        // <App>.app/Contents/MacOS/BromoHelper -> <App>.app/Contents/Resources/bromo
        let resources = helper
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("bromo")
        return resources.path
    }

    /// This project's boot loader image, found beside the helper rather than named by the caller.
    private static var loader: String? {
        let helper = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let path = helper
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("uefi-ntfs.img")
            .path
        return FileManager.default.isReadableFile(atPath: path) ? path : nil
    }

    /// Where the media build writes what it is doing. The app reads the same path to show progress,
    /// so the two derive it the same way rather than passing it between them.
    static func mediaLog(for device: String) -> String {
        "/tmp/bromo-media-\(device.replacingOccurrences(of: "/dev/", with: "")).log"
    }

    /// The answer when an argument is not something this helper will act on.
    private func refuse(_ what: String, _ reply: (Bool, String) -> Void) {
        reply(false, what)
    }

    func version(with reply: @escaping (String) -> Void) {
        reply(helperVersion)
    }

    /// Disk Utility never asks the extension to check a volume. It runs the check tool of a bundle
    /// in /Library/Filesystems, and with none there it hands an NTFS volume to the ExFAT check,
    /// which calls a healthy drive damaged. Both ends of the copy are fixed here, never given.
    func shareWithDiskUtility(with reply: @escaping (Bool, String) -> Void) {
        let helper = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let source = helper
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("bromo.fs")
        let home = URL(fileURLWithPath: "/Library/Filesystems")
        let installed = home.appendingPathComponent("bromo.fs")
        let files = FileManager.default

        var directory: ObjCBool = false
        guard files.fileExists(atPath: source.path, isDirectory: &directory), directory.boolValue else {
            return refuse("this copy of Bromo carries no filesystem bundle", reply)
        }
        if files.contentsEqual(atPath: source.path, andPath: installed.path), Self.rootOwns(installed) {
            return reply(true, "current")
        }
        // Copied beside its place and then swapped in, so Disk Utility never finds half a bundle.
        let staged = home.appendingPathComponent(".bromo.fs.\(getpid())")
        do {
            try? files.removeItem(at: staged)
            try files.copyItem(at: source, to: staged)
            try Self.giveToRoot(staged)
            if files.fileExists(atPath: installed.path) {
                _ = try files.replaceItemAt(installed, withItemAt: staged)
            } else {
                try files.moveItem(at: staged, to: installed)
            }
            reply(true, "installed")
        } catch {
            try? files.removeItem(at: staged)
            reply(false, error.localizedDescription)
        }
    }

    /// Everything under `bundle`, the bundle itself first.
    private static func everything(under bundle: URL) -> [String] {
        [bundle.path] + (FileManager.default.subpaths(atPath: bundle.path) ?? []).map {
            bundle.appendingPathComponent($0).path
        }
    }

    /// Make root the owner of a bundle and the only one who may change it.
    ///
    /// A copy keeps the owner of what it copied, which is whoever installed the app. Disk Utility
    /// runs these tools as root, so a bundle that user could write to would be a way for any
    /// program of theirs to become root by replacing one.
    private static func giveToRoot(_ bundle: URL) throws {
        for path in everything(under: bundle) {
            var directory: ObjCBool = false
            FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            let runs = directory.boolValue || FileManager.default.isExecutableFile(atPath: path)
            try FileManager.default.setAttributes(
                [.ownerAccountID: 0, .groupOwnerAccountID: 0, .posixPermissions: runs ? 0o755 : 0o644],
                ofItemAtPath: path)
        }
    }

    /// Whether root owns every part of an installed bundle and nobody else may write to it.
    private static func rootOwns(_ bundle: URL) -> Bool {
        everything(under: bundle).allSatisfy { path in
            guard let facts = try? FileManager.default.attributesOfItem(atPath: path),
                let owner = facts[.ownerAccountID] as? NSNumber,
                let mode = facts[.posixPermissions] as? NSNumber
            else { return false }
            return owner.intValue == 0 && mode.intValue & 0o022 == 0
        }
    }

    func filesystem(device: String, with reply: @escaping (Bool, String) -> Void) {
        guard let device = Guard.device(device) else {
            return refuse("\(device) is not a device", reply)
        }
        guard let sector = firstSector(of: device) else {
            return refuse("\(device) could not be read", reply)
        }
        reply(true, bootSectorKind(sector))
    }

    func validate(disk: String, with reply: @escaping (Bool, String) -> Void) {
        run(["validate"], on: disk, reply: reply)
    }

    func repair(disk: String, with reply: @escaping (Bool, String) -> Void) {
        guard let device = Guard.device(disk) else {
            return refuse("\(disk) is not a device", reply)
        }
        run(["repair", device, "--i-know-this-erases", device], on: disk, prepared: true, reply: reply)
    }

    func rename(disk: String, to name: String, with reply: @escaping (Bool, String) -> Void) {
        guard let device = Guard.device(disk) else {
            return refuse("\(disk) is not a device", reply)
        }
        guard let name = Guard.name(name) else {
            return refuse("That is not a name this can write to a drive.", reply)
        }
        // The interlock before the end of options marker and the name after it: a drive somebody
        // called "--dry-run" would otherwise be read as an option.
        run(
            ["label", device, "--i-know-this-erases", device, "--", name],
            on: disk, prepared: true, reply: reply)
    }

    func format(disk: String, label: String, with reply: @escaping (Bool, String) -> Void) {
        guard let device = Guard.device(disk) else {
            return refuse("\(disk) is not a device", reply)
        }
        guard let label = Guard.name(label) else {
            return refuse("That is not a name this can write to a drive.", reply)
        }
        if let no = Guard.refusalToErase(device) { return refuse(no, reply) }
        releaseDisk(device)
        run(
            ["format", device, "--label", label, "--i-know-this-erases", device],
            on: disk, prepared: true, reply: reply)
    }

    func inspect(disk: String, with reply: @escaping (Bool, String) -> Void) {
        run(["inspect"], on: disk, reply: reply)
    }

    func partitionForWindows(
        disk: String, label: String, with reply: @escaping (Bool, String) -> Void
    ) {
        guard let device = Guard.device(disk) else {
            return refuse("\(disk) is not a device", reply)
        }
        guard let label = Guard.name(label) else {
            return refuse("That is not a name this can write to a drive.", reply)
        }
        if let no = Guard.refusalToErase(device) { return refuse(no, reply) }
        // Forced, because the drive being replaced is very often one the Finder has open, and the
        // partitioning that follows is what would fail, without saying why.
        Shell.capture("/usr/sbin/diskutil", ["unmountDisk", "force", device], timeout: 60)
        let said = Shell.capture(
            "/usr/sbin/diskutil",
            ["partitionDisk", device, "GPT", "MS-DOS FAT32", label, "R"], timeout: 600)
        reply(said.ok, Shell.tail(said.text))
    }

    func buildWindowsInstaller(
        disk: String, source: String, label: String,
        with reply: @escaping (Bool, String) -> Void
    ) {
        guard let device = Guard.device(disk) else {
            return refuse("\(disk) is not a device", reply)
        }
        guard let source = Guard.mountPoint(source) else {
            return refuse("\(source) is not a mounted image", reply)
        }
        guard let label = Guard.name(label) else {
            return refuse("That is not a name this can write to a drive.", reply)
        }
        guard FileManager.default.isExecutableFile(atPath: Self.tool) else {
            return refuse("Bromo's command line tool is missing from the installed app.", reply)
        }
        guard let loader = Self.loader else {
            return refuse("Bromo's boot loader image is missing from the installed app.", reply)
        }
        if let no = Guard.refusalToErase(device) { return refuse(no, reply) }

        // Everything it says goes to the log, because this runs for minutes and the app watches
        // that log to say how far along it is. The release before each step is not the same one:
        // macOS mounts what was just written within milliseconds, and a mounted volume is one the
        // device cannot be opened for writing again.
        let log = Self.mediaLog(for: device)
        try? FileManager.default.removeItem(atPath: log)
        let steps: [[String]] = [
            ["installer", device, "--loader", loader, "--label", label,
             "--i-know-this-erases", device],
            ["copy-tree", device, source, "--fast", "--i-know-this-erases", device],
            ["validate", device],
        ]
        for step in steps {
            Shell.capture("/usr/sbin/diskutil", ["unmountDisk", "force", device], timeout: 60)
            let said = Shell.capture(Self.tool, step, timeout: 7200, appendingTo: log)
            guard said.ok else { return reply(false, Shell.tail(said.text)) }
        }
        reply(true, "")
    }

    /// Run the project's tool over a device, after checking it is one.
    ///
    /// `prepared` says the argument list already names the device, which the calls carrying an
    /// interlock have to do themselves because the device appears in them twice.
    private func run(
        _ arguments: [String], on disk: String, prepared: Bool = false,
        reply: @escaping (Bool, String) -> Void
    ) {
        guard let device = Guard.device(disk) else {
            return refuse("\(disk) is not a device", reply)
        }
        guard FileManager.default.isExecutableFile(atPath: Self.tool) else {
            return refuse("Bromo's command line tool is missing from the installed app.", reply)
        }
        if !prepared { releaseDisk(device) }
        let said = Shell.capture(Self.tool, prepared ? arguments : arguments + [device])
        reply(said.ok, Shell.tail(said.text))
    }

    /// Ask the system to let go of a whole drive, so the device can be opened.
    ///
    /// A failure is not fatal and is not reported: the open that follows says what went wrong in
    /// terms of the device, which is more use than a message about disk arbitration.
    private func releaseDisk(_ device: String) {
        let whole = Guard.whole(of: device)
        Shell.capture("/usr/sbin/diskutil", ["unmountDisk", whole], timeout: 30)
        stopModules(holding: whole)
    }

    /// Stop this project's own extension where it still has the drive open after the unmount.
    ///
    /// An extension left over from a copy of the app that has since been replaced is no longer the
    /// one the system talks to, so nothing tells it to let go and the drive cannot be opened.
    private func stopModules(holding whole: String) {
        let listed = Shell.capture("/usr/sbin/lsof", ["-c", Self.module, "-Fpn"], timeout: 20)
        let pids = Self.holders(of: whole, in: listed.text)
        guard !pids.isEmpty else { return }
        for pid in pids { kill(pid, SIGTERM) }
        usleep(1_000_000)
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    /// The extension's process name, which is all that is ever stopped this way.
    static let module = "BromoFS"

    /// The processes in a field listing from `lsof` that have `whole` or a slice of it open.
    static func holders(of whole: String, in listing: String) -> [pid_t] {
        let names = [whole, whole.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")]
        var found: [pid_t] = []
        var current: pid_t?
        for line in listing.split(separator: "\n") {
            if line.hasPrefix("p") {
                current = pid_t(line.dropFirst())
            } else if line.hasPrefix("n"), let pid = current, !found.contains(pid) {
                let path = line.dropFirst()
                let held = names.contains { name in
                    guard path.hasPrefix(name) else { return false }
                    let rest = path.dropFirst(name.count)
                    // `/dev/disk8` must not claim `/dev/disk80`.
                    return rest.isEmpty || (rest.first == "s" && rest.dropFirst().allSatisfy(\.isNumber))
                }
                if held { found.append(pid) }
            }
        }
        return found
    }

    /// Wait for a path to leave the mount table, for a few seconds at most.
    private func waitUntilGone(_ point: String) {
        for _ in 0..<10 {
            let table = Shell.capture("/sbin/mount", [], timeout: 15)
            if !table.text.contains(" on \(point) ") { return }
            usleep(300_000)
        }
    }
}
