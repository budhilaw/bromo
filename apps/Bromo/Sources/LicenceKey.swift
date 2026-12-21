import Foundation

/// The code a person buys, types in, and reads back to support over the phone.
///
/// The key carries no entitlement of its own. It is an opaque name for a record the server holds,
/// which is what keeps the two honest: a key cannot be decoded into a licence, altered into a
/// better one, or minted offline, because there is nothing in it to alter. Everything a copy of
/// Bromo is allowed to do arrives later, signed, in an ``Entitlement``.
///
/// Typed by hand, so the shape is chosen for hands rather than for machines: Crockford's base 32,
/// which leaves out the four symbols people confuse (I, L, O, U), in groups of five with a check
/// symbol on the end. A mistyped key is refused here, before the network, with a message about the
/// key rather than about a server.
struct LicenceKey: Equatable {
    /// The key as it should be shown: four groups of five after the prefix.
    let formatted: String

    /// The symbols alone, without the prefix or the dashes, which is what the server is sent.
    let compact: String

    /// What every key starts with, so one pasted into a support ticket is recognisable on sight.
    static let prefix = "BROMO"

    /// Crockford's base 32. I, L, O and U are absent: the first three because they are read as 1
    /// and 0, and U because removing it keeps accidental obscenities out of generated keys.
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// Symbols in a key, the last of which is the check symbol.
    static let symbols = 20

    /// Read a key a person typed, however they typed it.
    ///
    /// Case, spacing and dashes are all discarded, and the three pairs people genuinely cannot tell
    /// apart in most fonts are folded: O to zero, I and L to one. Anything left that is not a symbol
    /// of the alphabet means the key is not a key, rather than that it failed its checksum.
    init?(_ typed: String) {
        // Separators go first, then the prefix, and only then are the confusable pairs folded. In
        // that order because the prefix contains an O of its own: folding first turns BROMO into
        // BR0M0, which no longer matches the prefix, and every key in the world is refused.
        var cleaned = typed.uppercased().filter { !"- \t\n".contains($0) }
        if cleaned.hasPrefix(Self.prefix) {
            cleaned.removeFirst(Self.prefix.count)
        }
        cleaned = String(
            cleaned.map { character in
                switch character {
                case "O": "0"
                case "I", "L": "1"
                default: character
                }
            })
        guard cleaned.count == Self.symbols else { return nil }
        guard cleaned.allSatisfy({ Self.alphabet.contains($0) }) else { return nil }
        guard Self.checkSymbol(over: String(cleaned.dropLast())) == cleaned.last else { return nil }

        compact = cleaned
        formatted =
            Self.prefix + "-"
            + stride(from: 0, to: cleaned.count, by: 5)
            .map { start in
                let from = cleaned.index(cleaned.startIndex, offsetBy: start)
                let to = cleaned.index(from, offsetBy: 5)
                return String(cleaned[from..<to])
            }
            .joined(separator: "-")
    }

    /// The modulus the check symbol is taken over.
    ///
    /// Thirty seven rather than thirty two, and prime for the reason that matters: the sum is
    /// weighted by position, so a symbol wrong by `d` at weight `w` shifts it by `w × d`. With a
    /// modulus of thirty two that product is a multiple of the modulus whenever `w` and `d` share
    /// enough factors — at position four, an error of exactly 8, 16 or 24 vanishes — and five and a
    /// half per cent of single-symbol typos pass unnoticed. With a prime, `w × d` is never zero
    /// unless `d` is, so every single-symbol error and every transposition is caught.
    static let modulus = 37

    /// The check symbol for the first nineteen symbols of a key, when the body can carry one.
    ///
    /// Nothing when the sum lands on one of the five values a base 32 alphabet cannot spell.
    /// Crockford's own scheme spends five extra symbols there; a licence key that sometimes ends in
    /// `*` or `$` would be worse to read down a telephone than the one body in eight that is thrown
    /// away at minting time, so those bodies simply never become keys.
    static func checkSymbol(over body: String) -> Character? {
        var total = 0
        for (position, character) in body.enumerated() {
            guard let value = alphabet.firstIndex(of: character) else { return nil }
            total += value * (position + 1)
        }
        let remainder = total % modulus
        return remainder < alphabet.count ? alphabet[remainder] : nil
    }

    /// A key from nineteen symbols of randomness, which is what the server does when somebody buys.
    ///
    /// Here so that the shape has one definition rather than two, and so the tests can make keys
    /// without a server. Ninety five bits: a key cannot be found by guessing.
    static func minted(from random: () -> UInt8 = { UInt8.random(in: 0...255) }) -> LicenceKey? {
        // Bodies whose check symbol cannot be spelled are thrown away rather than spelled with an
        // extra alphabet, so every key that exists is clean base 32. Roughly one in eight is
        // discarded, which costs nothing at the only moment this runs.
        for _ in 0..<64 {
            var body = ""
            while body.count < symbols - 1 {
                // Rejection sampling here too. Taking a byte modulo 32 would make the first eight
                // symbols very slightly likelier than the rest: a bias nobody would notice, and no
                // reason to introduce.
                let byte = random()
                if byte < 0xE0 { body.append(alphabet[Int(byte % 32)]) }
            }
            if let check = checkSymbol(over: body) {
                return LicenceKey(prefix + body + String(check))
            }
        }
        return nil
    }
}
