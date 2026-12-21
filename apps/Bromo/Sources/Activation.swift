import Foundation

/// Talking to the licence server: claiming a seat, renewing it, and giving it back.
///
/// Three calls and no more. Everything the server says that matters arrives inside the signed
/// entitlement rather than in the JSON around it, so the transport is only a way of carrying bytes:
/// a server that lies, a proxy that rewrites, a `hosts` file pointed somewhere else and a captive
/// portal returning a login page all fail at the same place, which is the signature check. The JSON
/// carries only the things it is safe to be wrong about — a message to show, and how many seats are
/// left — and none of it decides whether Pro is on.
enum Activation {
    /// Where the licence server lives.
    ///
    /// Overridable by an environment variable so a development server can be pointed at without a
    /// separate build. It changes where the bytes come from and not whether they are believed: an
    /// entitlement from a server somebody stood up themselves is refused by the signature check like
    /// any other forgery, so this is not a way in.
    static var endpoint: URL {
        if let override = ProcessInfo.processInfo.environment["BROMO_LICENCE_URL"],
            let url = URL(string: override)
        {
            return url
        }
        return URL(string: "https://bromo.budhilaw.com/v1")!
    }

    /// What went wrong, in terms somebody holding a licence can act on.
    enum Failure: Error, Equatable {
        /// The machine would not say what it is, so a seat cannot be claimed for it.
        case unidentifiableMachine
        /// No network, or the server did not answer.
        case unreachable(String)
        /// The server answered, and the answer was no.
        case refused(String)
        /// Every seat on this licence is in use.
        case noSeatsLeft(used: Int, total: Int)
        /// The server answered with something this version cannot read.
        case unreadable
        /// The entitlement arrived and did not survive checking.
        case notTrusted(Entitlement.Refusal)
    }

    /// What the server sends back, of which only the entitlement is trusted.
    private struct Answer: Decodable {
        let entitlement: String?
        let message: String?
        let seatsUsed: Int?
        let seatsTotal: Int?
    }

    /// Claim a seat on this Mac for `key`.
    static func activate(_ key: LicenceKey) async -> Result<Data, Failure> {
        await call("activate", key: key)
    }

    /// Ask for a fresh entitlement for a licence already activated here.
    ///
    /// The same call as activating, at the server's discretion: a seat already held is renewed
    /// rather than counted again, and one that was taken away comes back refused. Keeping it as one
    /// route means there is one place where seats are decided, rather than two that can disagree.
    static func renew(_ key: LicenceKey) async -> Result<Data, Failure> {
        await call("renew", key: key)
    }

    /// Give this Mac's seat back, so it can be used on another.
    ///
    /// Best effort by design. Somebody wiping a Mac, selling it, or watching it die cannot run this,
    /// so the server must be able to release a seat without the app's help; this call only saves
    /// them writing in to ask.
    static func deactivate(_ key: LicenceKey) async -> Result<Void, Failure> {
        switch await call("deactivate", key: key, expectEntitlement: false) {
        case .success: .success(())
        case .failure(let failure): .failure(failure)
        }
    }

    private static func call(
        _ route: String, key: LicenceKey, expectEntitlement: Bool = true
    ) async -> Result<Data, Failure> {
        guard let fingerprint = Machine.fingerprint() else {
            return .failure(.unidentifiableMachine)
        }

        var request = URLRequest(url: endpoint.appendingPathComponent(route))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Enough to tell one build from another when reading logs, and nothing about the person.
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "key": key.compact,
            "machine": fingerprint,
            "version": Self.version,
        ])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            return .failure(.unreachable(error.localizedDescription))
        }

        let answer = try? JSONDecoder().decode(Answer.self, from: data)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if status == 409, let used = answer?.seatsUsed, let total = answer?.seatsTotal {
                return .failure(.noSeatsLeft(used: used, total: total))
            }
            return .failure(.refused(answer?.message ?? "The server refused this licence."))
        }

        guard expectEntitlement else { return .success(Data()) }
        guard let encoded = answer?.entitlement,
            let raw = Data(base64Encoded: encoded)
        else {
            return .failure(.unreadable)
        }
        return .success(raw)
    }

    /// The version this build reports, which the server uses to refuse builds it has withdrawn.
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static var userAgent: String { "Bromo/\(version) (macOS)" }

    /// Activate, check what came back, and keep it if it is good.
    ///
    /// The one place activation is finished, so there is no path that stores an entitlement without
    /// verifying it first. Storing first and checking later is how an unverified entitlement ends up
    /// being trusted on the next launch because it was already on disk.
    static func claim(_ key: LicenceKey) async -> Result<Entitlement, Failure> {
        switch await activate(key) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let raw):
            guard let fingerprint = Machine.fingerprint().flatMap(LicenceStore.hexData) else {
                return .failure(.unidentifiableMachine)
            }
            switch Entitlement.verify(raw, expecting: key.compact, on: fingerprint) {
            case .failure(let refusal):
                return .failure(.notTrusted(refusal))
            case .success(let entitlement):
                guard LicenceStore.save(key: key, entitlement: raw) else {
                    return .failure(.refused("The licence could not be saved to the keychain."))
                }
                return .success(entitlement)
            }
        }
    }
}
