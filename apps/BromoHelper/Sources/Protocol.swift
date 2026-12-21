import Foundation

/// The name the helper listens on and the app connects to.
///
/// One constant compiled into both sides, so the two cannot drift apart into a connection that is
/// never answered and an error that names nothing.
let helperMachService = "com.budhilaw.bromo.helper"

/// What this helper is, so the app can tell the one it shipped with from one left behind.
///
/// Bumped whenever the protocol changes. The app compares it against its own and installs again
/// when they differ, which is what stops a new app talking to an old root daemon.
let helperVersion = "4"

/// What a volume's first sector says it holds: "ntfs", "exfat", or nothing for anything else.
///
/// The partition type cannot say. A master boot record gives NTFS and ExFAT the same byte, and the
/// system guesses ExFAT for a volume it has not mounted.
func bootSectorKind(_ sector: [UInt8]) -> String {
    guard sector.count >= 11 else { return "" }
    switch String(decoding: sector[3..<11], as: UTF8.self) {
    case "NTFS    ": return "ntfs"
    case "EXFAT   ": return "exfat"
    default: return ""
    }
}

/// The first sector of a device, or nothing when it cannot be opened. Reads one 4096 byte block,
/// which a raw device with either sector size accepts.
func firstSector(of device: String) -> [UInt8]? {
    let raw = device.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
    let descriptor = open(raw, O_RDONLY)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var block = [UInt8](repeating: 0, count: 4096)
    let got = read(descriptor, &block, block.count)
    return got >= 512 ? Array(block.prefix(got)) : nil
}

/// What the app is allowed to ask the helper to do.
///
/// Verbs, not commands. The helper runs as root, so a method taking a shell string would be a way
/// to run anything at all as root for whoever could reach this connection, and the checks that
/// follow would be decoration. Every argument here is a device path or a name, and the helper builds
/// the command itself from its own copy of the tool.
///
/// Each answer is a pair: whether it worked, and what to show. A reply block rather than a return
/// value because the connection is asynchronous even when the caller waits.
@objc(BromoHelperProtocol)
protocol BromoHelperProtocol {
    /// What this helper is, so the app can tell an old one from the one it shipped with.
    func version(with reply: @escaping (String) -> Void)

    /// Put this app's filesystem bundle where Disk Utility looks for one.
    func shareWithDiskUtility(with reply: @escaping (Bool, String) -> Void)

    /// What the first sector of `device` says it holds. Reads one block and unmounts nothing.
    func filesystem(device: String, with reply: @escaping (Bool, String) -> Void)

    /// Read over the structure of `disk`, changing nothing.
    func validate(disk: String, with reply: @escaping (Bool, String) -> Void)

    /// Put right what can be put right on `disk`.
    func repair(disk: String, with reply: @escaping (Bool, String) -> Void)

    /// Give the volume on `disk` a different name.
    func rename(disk: String, to name: String, with reply: @escaping (Bool, String) -> Void)

    /// Lay a fresh filesystem over `disk`, destroying what is on it.
    func format(disk: String, label: String, with reply: @escaping (Bool, String) -> Void)

    /// What the tool reports about `disk`, for the details panel.
    func inspect(disk: String, with reply: @escaping (Bool, String) -> Void)

    /// Lay one FAT32 partition over the whole of `disk`, destroying what is on it.
    func partitionForWindows(disk: String, label: String, with reply: @escaping (Bool, String) -> Void)

    /// Lay `disk` out with NTFS and a boot loader, then copy the mounted image at `source` onto it.
    ///
    /// The loader is not named here. It is this project's own file and the helper finds its copy
    /// beside itself, the same as the tool: a loader path from the caller would be a file of the
    /// caller's choosing written to the front of a disk by a root process.
    func buildWindowsInstaller(
        disk: String, source: String, label: String,
        with reply: @escaping (Bool, String) -> Void)
}

/// Which client the helper will answer, written as a code signing requirement.
///
/// Checked by the helper on every connection. Without it any process on the machine could open the
/// mach service and ask a root daemon to erase a disk, which would make this helper a way to become
/// root rather than a way to avoid asking for a password.
///
/// The team is named rather than the certificate, so a build signed for development and one signed
/// for release are both this app, and nobody else's signature is.
let helperClientRequirement =
    "anchor apple generic and identifier \"com.budhilaw.bromo\" "
    + "and certificate leaf[subject.OU] = \"U9972488NN\""
