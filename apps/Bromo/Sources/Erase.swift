import Foundation

/// Erasing a drive: what it can be turned into, and what has to be true before it happens.
///
/// Kept apart from the sheet that presents it so the rules can be checked without drawing anything.
/// The rules are the interesting part: everything else is a text field and two buttons.
enum Erase {
    /// A filesystem a drive can be turned into.
    ///
    /// One case today. The type exists so that adding a second is a case rather than a redesign,
    /// and so the picker has something to be a picker of.
    enum Filesystem: String, CaseIterable, Identifiable, Sendable {
        case ntfs

        var id: String { rawValue }

        /// What to call it on screen.
        var name: String {
            switch self {
            case .ntfs: "NTFS"
            }
        }

        /// What the tool calls it, for the day there is more than one.
        var flag: String {
            switch self {
            case .ntfs: "ntfs"
            }
        }
    }

    /// Why an erase cannot go ahead, or nothing when it can.
    enum Refusal: Equatable {
        /// The volume is mounted, and the device cannot be written while anything holds it.
        case mounted
        /// The device path is not one this app should ever write to.
        case notADevice
        /// Something this app started is already writing the drive.
        case beingWritten

        /// What to tell somebody, in terms of what they can do about it.
        var reason: String {
            switch self {
            case .mounted:
                "Eject this drive first. Bromo is holding a volume on it open for writing, and the "
                    + "device cannot be rewritten while that is true."
            case .notADevice:
                "This drive does not have a device path this app can write to."
            case .beingWritten:
                "Bromo is already writing this drive. Let it finish, or eject the drive to stop "
                    + "it. Two writes at once leave a drive that looks whole and is not."
            }
        }
    }

    /// Whether `drive` can be erased right now.
    ///
    /// Only this app holding the drive is a refusal. A volume macOS has mounted read only is not:
    /// the system gives a drive up when asked, and the command asks before it opens the device. It
    /// is this app's own server that has to be stopped by hand, which is why that one is refused.
    static func refusal(for drive: Drive) -> Refusal? {
        guard Shell.isDevicePath(drive.device) else { return .notADevice }
        if drive.isServed { return .mounted }
        if !Mounts.toolPids(holding: drive.device).isEmpty { return .beingWritten }
        return nil
    }

    /// Whether what was typed releases the erase button for `drive`.
    ///
    /// Exact, deliberately. Accepting a different case or surrounding spaces would make the gate
    /// something a hand can pass on its way past, and the whole purpose of it is to make the hand
    /// stop. A drive with no name is never confirmable, because there would be nothing to type.
    ///
    /// What is typed is the drive's name and not a volume's, because the drive is what the erase
    /// destroys. A person who typed the name of one volume would have confirmed the loss of every
    /// other volume beside it without ever reading its name.
    static func confirms(_ typed: String, drive: Drive) -> Bool {
        !drive.name.isEmpty && typed == drive.name
    }
}
