import Foundation
import os

/// What the extension did and what it refused, written where a diagnostic report can read it back.
///
/// Public on purpose: a private log line reads as `<private>` to everybody but a debugger, which is
/// nobody who will ever be asked what went wrong. Nothing here names a file or a folder.
enum Events {
    static let log = Logger(subsystem: "com.budhilaw.bromo", category: "extension")

    /// Refusals that are ordinary answers to ordinary questions and say nothing about the volume.
    private static let routine: Set<Int32> = [
        ENOENT, EEXIST, ENOTEMPTY, ENOTDIR, EISDIR, ENOATTR, ENAMETOOLONG, EROFS, EPERM, EACCES, EINVAL,
    ]

    static func opened(_ name: String, writable: Bool, why: String?) {
        if let why {
            log.notice("opened \(name, privacy: .public) for reading only: \(why, privacy: .public)")
        } else {
            log.notice(
                "opened \(name, privacy: .public) for \(writable ? "writing" : "reading only", privacy: .public)")
        }
    }

    static func refusedToOpen(_ why: String) {
        log.error("could not open a volume: \(why, privacy: .public)")
    }

    static func closed(_ what: String) {
        log.notice("\(what, privacy: .public)")
    }

    /// One line for a refusal worth knowing about, and none for the ordinary ones.
    static func refused(_ code: Int32, _ why: String) {
        if routine.contains(code) { return }
        log.error("refused with errno \(code, privacy: .public): \(why, privacy: .public)")
    }
}
