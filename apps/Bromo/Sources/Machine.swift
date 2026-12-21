import CryptoKit
import Foundation
import IOKit

/// What tells one Mac from another, for the purpose of counting how many a licence is used on.
///
/// The hardware identifier is never sent anywhere. What leaves the machine is a salted hash of it,
/// which is enough to recognise the same Mac twice and not enough to say which Mac it is: the
/// server can count seats without holding anything that identifies the person's hardware. That
/// matters beyond politeness, because a leaked database of raw hardware identifiers would be a
/// leak about customers rather than about licences.
enum Machine {
    /// Mixed into the hash so it cannot be compared against a hardware identifier taken elsewhere.
    ///
    /// Not a secret and not doing the work of one: it separates this hash from the same hardware
    /// identifier hashed by some other program, nothing more.
    private static let salt = "bromo.licence.machine.v1"

    /// The identifier the logic board carries, which outlives reinstalling macOS.
    ///
    /// Deliberately not the serial number, the MAC address or the disk identifier. A MAC address
    /// changes with the network, and modern macOS randomises it; a disk identifier changes when the
    /// disk does; the platform identifier changes only when the machine does, which is the question
    /// being asked.
    static func hardwareIdentifier() -> String? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let property = IORegistryEntryCreateCFProperty(
            service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)
        return property?.takeRetainedValue() as? String
    }

    /// The fingerprint sent to the server: a salted hash, as lowercase hexadecimal.
    ///
    /// A Mac that will not say what it is gets nothing rather than a guess. Falling back to
    /// something weaker, such as the host name, would let two machines share a fingerprint and quietly
    /// consume one seat between them, and the person would have no way to tell why.
    static func fingerprint() -> String? {
        guard let identifier = hardwareIdentifier() else { return nil }
        return digest(of: identifier)
    }

    /// The hash itself, taken apart from the hardware so it can be tested.
    static func digest(of identifier: String) -> String {
        let hashed = SHA256.hash(data: Data((salt + ":" + identifier).utf8))
        return hashed.map { String(format: "%02x", $0) }.joined()
    }
}
