import CryptoKit
import Foundation

/// What a copy of Bromo is allowed to do, as the server said it, signed so nothing else can say it.
///
/// The server is the only authority on what somebody has bought, and this is the only thing that
/// carries its answer. It is signed with a key that exists solely on the server, so the app can be
/// certain the answer came from there: a forged server, a patched host file, a proxy in the middle
/// and a hand-written file on disk all produce the same result, which is a signature that does not
/// verify.
///
/// The layout is fixed and positional rather than JSON. Canonical JSON is a well trodden way to get
/// signature checking wrong — key order, whitespace, duplicate keys and unicode escaping all give
/// two encodings of one document, and a verifier that signs one and reads the other is a verifier
/// that can be walked past. Fixed offsets have exactly one encoding, so the bytes that were signed
/// and the bytes that were read cannot disagree.
///
/// ```
///   offset  size  field
///        0     8  magic, "BROMOENT"
///        8     1  format version, 1
///        9    20  licence key symbols, ASCII, without prefix or dashes
///       29    32  machine fingerprint, the raw SHA-256
///       61     1  tier: 0 free, 1 pro
///       62     8  issued at, seconds since 1970, big endian
///       70     8  expires at, seconds since 1970, big endian
///       78     4  feature bits, big endian
///   ----------- 82 bytes signed to here
///       82    64  Ed25519 signature over bytes 0 ..< 82
///   ----------- 146 bytes in total
/// ```
struct Entitlement: Equatable {
    /// Which tier the licence grants.
    enum Tier: UInt8 {
        case free = 0
        case pro = 1
    }

    let key: String
    let fingerprint: Data
    let tier: Tier
    let issued: Date
    let expires: Date
    let features: UInt32

    /// The whole thing as it arrived, kept so it can be stored and verified again unchanged.
    let raw: Data

    /// Bytes the signature covers.
    static let signedBytes = 82
    /// Bytes of the whole record.
    static let totalBytes = 146
    private static let magic = Data("BROMOENT".utf8)
    private static let version: UInt8 = 1

    /// The public half of the key the server signs with, as thirty two raw bytes.
    ///
    /// Its private half exists only on the server and has never been on a Mac that runs Bromo.
    /// Replacing this constant is what an attacker has to do to mint their own entitlements, which
    /// means patching the application binary: at that point they are not forging a licence, they
    /// are shipping a different program, and no check inside this one can prevent that. What this
    /// does prevent is every attack that does not involve editing the binary, which is all of the
    /// ones that scale.
    static let publicKey = Data([
        0x4c, 0x8d, 0x15, 0x62, 0xba, 0x06, 0x87, 0x22,
        0x77, 0x02, 0x37, 0xd7, 0x6c, 0xb3, 0x3f, 0xa6,
        0x15, 0x50, 0x3b, 0xe3, 0x72, 0x0e, 0xf3, 0x45,
        0xb9, 0xef, 0x5b, 0xeb, 0x1d, 0xbf, 0x2d, 0x6f,
    ])

    /// Why an entitlement was not accepted.
    ///
    /// Told apart so the person reading it learns something. "Your licence is not valid" covers a
    /// licence for somebody else's Mac, a licence that ran out last week and a file somebody edited,
    /// and the three of those want three different things done about them.
    enum Refusal: Error, Equatable {
        case malformed
        case wrongVersion(UInt8)
        case badSignature
        case forAnotherMachine
        case forAnotherKey
        case expired(on: Date)
    }

    /// Read and check an entitlement, against this machine and this moment.
    ///
    /// Every check is made, in an order chosen so that the cheapest refusals come first and the
    /// signature is verified before anything inside the record is believed. Nothing between the
    /// magic number and the signature is trusted until the signature has been checked, because
    /// until then those bytes are whatever an attacker put there.
    static func verify(
        _ raw: Data,
        expecting key: String,
        on fingerprint: Data,
        publicKey keyBytes: Data = Entitlement.publicKey,
        at moment: Date = Date(),
        grace: TimeInterval = 0
    ) -> Result<Entitlement, Refusal> {
        guard raw.count == totalBytes else { return .failure(.malformed) }
        let body = raw.prefix(signedBytes)
        let signature = raw.suffix(from: signedBytes)

        guard body.prefix(8) == magic else { return .failure(.malformed) }
        let found = body[8]
        guard found == version else { return .failure(.wrongVersion(found)) }

        guard let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes),
            verifier.isValidSignature(signature, for: body)
        else {
            return .failure(.badSignature)
        }

        // Only now are the contents worth reading.
        guard let carried = String(data: body[9..<29], encoding: .ascii) else {
            return .failure(.malformed)
        }
        guard carried == key else { return .failure(.forAnotherKey) }
        guard Data(body[29..<61]) == fingerprint else { return .failure(.forAnotherMachine) }
        guard let tier = Tier(rawValue: body[61]) else { return .failure(.malformed) }

        let issued = Date(timeIntervalSince1970: TimeInterval(be64(body, at: 62)))
        let expires = Date(timeIntervalSince1970: TimeInterval(be64(body, at: 70)))
        guard moment <= expires.addingTimeInterval(grace) else { return .failure(.expired(on: expires)) }

        return .success(
            Entitlement(
                key: carried,
                fingerprint: Data(body[29..<61]),
                tier: tier,
                issued: issued,
                expires: expires,
                features: be32(body, at: 78),
                raw: raw))
    }

    /// True when the licence is a paid one and has not run out.
    var isPro: Bool { tier == .pro }

    /// Whether one of the numbered features is granted.
    ///
    /// A bit each rather than one flag for the whole tier, so a licence can be sold that carries
    /// some of what Pro includes without a new format and a new version of the app to read it.
    func grants(_ feature: Feature) -> Bool {
        isPro && features & (1 << feature.rawValue) != 0
    }

    /// The things a licence can grant, each one bit of the feature word.
    ///
    /// None of these exist yet. They are named here so that the first one to be built has somewhere
    /// to be switched on from, rather than a reason to change this format.
    enum Feature: UInt32 {
        case bitlocker = 0
        case backup = 1
        case scheduledVerification = 2
    }

    private static func be64(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value = value << 8 | UInt64(data[data.startIndex + offset + index]) }
        return value
    }

    private static func be32(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 { value = value << 8 | UInt32(data[data.startIndex + offset + index]) }
        return value
    }
}
