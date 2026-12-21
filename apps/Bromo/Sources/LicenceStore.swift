import Foundation
import Security

/// Where the licence and its entitlement are kept between launches.
///
/// The keychain rather than preferences, for one reason that matters: the item is written with
/// `ThisDeviceOnly`, so macOS will neither sync it to iCloud nor carry it in an encrypted backup to
/// another Mac. An entitlement copied to a second machine is refused anyway — it names the machine
/// it was issued for — but not copying it in the first place means the second machine asks the
/// server, the server counts a seat, and the person finds out they have run out rather than finding
/// a licence that silently does nothing.
enum LicenceStore {
    /// The service the keychain items are filed under.
    private static let service = "com.budhilaw.bromo.licence"

    /// Where the typed key is kept, so it can be sent again when the entitlement needs renewing.
    private static let keyAccount = "key"

    /// Where the signed entitlement is kept.
    private static let entitlementAccount = "entitlement"

    /// What this copy of Bromo may do, as far as it can currently tell.
    enum State: Equatable {
        /// No licence has ever been entered. The whole NTFS driver works; this is not a lock.
        case free
        /// A licence is in force and was checked with the server recently enough.
        case pro(Entitlement)
        /// A licence is in force but the server has not been reachable, and its word runs out soon.
        case proOffline(Entitlement, until: Date)
        /// There is a licence, and something is wrong with it.
        case refused(Entitlement.Refusal)

        /// Whether the paid features are on.
        ///
        /// True while offline as well. A licence people paid for should not stop working because
        /// they took a laptop somewhere without a network; the grace period is what ends it, not the
        /// first failed request.
        var isPro: Bool {
            switch self {
            case .pro, .proOffline: true
            case .free, .refused: false
            }
        }
    }

    /// How long an entitlement is honoured after the server said it expires.
    ///
    /// The server issues short-lived entitlements so that a refund, a chargeback or a licence
    /// shared too widely stops working within days rather than for ever. This is the slack on top,
    /// and it exists for aeroplanes and company firewalls rather than for piracy: a month of grace
    /// costs a pirate nothing they did not already have, and saves an honest customer a ruined trip.
    static let grace: TimeInterval = 30 * 24 * 60 * 60

    /// When to start trying to renew, measured from the moment it runs out.
    ///
    /// Well before the end, so that a week of no network is not a week of getting closer to losing
    /// something paid for.
    static let renewWithin: TimeInterval = 7 * 24 * 60 * 60

    /// Read what is stored and say what it means, without touching the network.
    static func current(at moment: Date = Date()) -> State {
        guard let key = read(keyAccount).flatMap({ String(data: $0, encoding: .utf8) }),
            let raw = read(entitlementAccount),
            let fingerprint = Machine.fingerprint().flatMap(hexData)
        else {
            return .free
        }

        switch Entitlement.verify(raw, expecting: key, on: fingerprint, at: moment) {
        case .success(let entitlement):
            return .pro(entitlement)
        case .failure(.expired(let on)):
            // Past its date but inside the grace period is still Pro, and is what makes the app say
            // "this needs to check in" rather than "your licence is gone".
            switch Entitlement.verify(
                raw, expecting: key, on: fingerprint, at: moment, grace: grace)
            {
            case .success(let entitlement):
                return .proOffline(entitlement, until: on.addingTimeInterval(grace))
            case .failure(let refusal):
                return .refused(refusal)
            }
        case .failure(let refusal):
            return .refused(refusal)
        }
    }

    /// Whether the entitlement should be renewed now, if there is a network.
    static func shouldRenew(_ state: State, at moment: Date = Date()) -> Bool {
        switch state {
        case .free: false
        case .pro(let entitlement): entitlement.expires.timeIntervalSince(moment) < renewWithin
        case .proOffline, .refused: true
        }
    }

    /// Keep a licence and the entitlement that came back for it.
    static func save(key: LicenceKey, entitlement raw: Data) -> Bool {
        write(keyAccount, Data(key.compact.utf8)) && write(entitlementAccount, raw)
    }

    /// The key currently held, for renewing and for showing in the licence window.
    static func heldKey() -> LicenceKey? {
        read(keyAccount)
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { LicenceKey(LicenceKey.prefix + $0) }
    }

    /// Forget everything, which is what deactivating on this Mac leaves behind.
    static func clear() {
        for account in [keyAccount, entitlementAccount] {
            SecItemDelete(
                [
                    kSecClass: kSecClassGenericPassword,
                    kSecAttrService: service,
                    kSecAttrAccount: account,
                ] as CFDictionary)
        }
    }

    /// Thirty two bytes from sixty four hexadecimal characters.
    static func hexData(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    private static func read(_ account: String) -> Data? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(
            [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account,
                kSecReturnData: true,
                kSecMatchLimit: kSecMatchLimitOne,
            ] as CFDictionary, &found)
        guard status == errSecSuccess else { return nil }
        return found as? Data
    }

    private static func write(_ account: String, _ value: Data) -> Bool {
        let identity =
            [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account,
            ] as [CFString: Any]
        SecItemDelete(identity as CFDictionary)
        var item = identity
        item[kSecValueData] = value
        // Readable once the Mac has been unlocked, and never leaving it.
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
