import Foundation

/// What is left of asking for permission, now that the asking is done once rather than every time.
///
/// This used to run commands as root through the system's password prompt, and said in this very
/// comment that a privileged helper was out of reach without a paid developer account. That was
/// wrong, and the cost of it was a password for every mount, check, repair, rename and erase. The
/// root work now goes to `Helper`; what remains here is the one permission nothing can grant itself.
enum Privileged {
    /// Result of one privileged operation, wherever it ran.
    struct Outcome {
        let succeeded: Bool
        let output: String
    }

    /// Whether this app has been given Full Disk Access.
    ///
    /// There is no way to ask for it: macOS grants it only through System Settings, and offers no
    /// prompt an app can raise. What an app can do is notice it is missing and say so, rather than
    /// letting the first real attempt fail with a permission error that names nothing.
    ///
    /// Read by trying a directory only a trusted app may list. Reading a raw device would be the
    /// exact question, but it needs a device to be attached and root to ask.
    static var hasFullDiskAccess: Bool {
        // One directory, and the strictest one. Asking whether any of several paths is readable
        // would report access whenever the loosest of them happened to be, which is how a check like
        // this quietly starts saying yes to everyone.
        let guarded = "/Library/Application Support/com.apple.TCC"
        return (try? FileManager.default.contentsOfDirectory(atPath: guarded)) != nil
    }
}
