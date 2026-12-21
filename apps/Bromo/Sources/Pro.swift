import Foundation

/// Whether the paid features are on, and the one place anything asks.
///
/// One place on purpose. A licence checked in several places is a licence with several answers, and
/// the interesting question when reading such code is which of them a given feature happened to
/// ask — which is also the question somebody removing the check asks. Here the answer is read from
/// the keychain, verified against this machine, and kept where the interface can watch it.
///
/// None of this decides whether Bromo mounts NTFS. The driver is free and has no gate anywhere in
/// it; what this gates is capability sold separately.
@Observable
final class Pro {
    /// The app's copy, so the interface and the features agree about what is in force.
    static let shared = Pro()

    /// What the stored licence currently amounts to.
    private(set) var state: LicenceStore.State = .free

    /// When the server was last asked, so a long running app does not ask on every glance.
    private var lastAsked: Date?

    /// How often a running copy re-reads the keychain and considers renewing.
    private static let interval: TimeInterval = 6 * 60 * 60

    private init() {
        state = LicenceStore.current()
    }

    /// True when the paid features should work.
    var isActive: Bool { state.isPro }

    /// Whether one named feature is granted.
    ///
    /// A feature asks for itself rather than for the tier, so a licence that carries some of Pro
    /// and not all of it is possible without touching this.
    func grants(_ feature: Entitlement.Feature) -> Bool {
        switch state {
        case .pro(let entitlement), .proOffline(let entitlement, _): entitlement.grants(feature)
        case .free, .refused: false
        }
    }

    /// Re-read what is stored, without touching the network.
    func refresh() {
        state = LicenceStore.current()
    }

    /// Renew with the server when the entitlement is getting old, and not otherwise.
    ///
    /// Quiet by design: it reports nothing and changes nothing when it fails, because a renewal
    /// that cannot reach the server is the ordinary case on a train, and the grace period already
    /// covers it. The licence window is where somebody who wants to know is told.
    func renewIfDue() async {
        refresh()
        guard LicenceStore.shouldRenew(state) else { return }
        if let lastAsked, Date().timeIntervalSince(lastAsked) < Self.interval { return }
        guard let key = LicenceStore.heldKey() else { return }
        lastAsked = Date()

        guard case .success(let raw) = await Activation.renew(key) else { return }
        guard let fingerprint = Machine.fingerprint().flatMap(LicenceStore.hexData) else { return }
        guard case .success = Entitlement.verify(raw, expecting: key.compact, on: fingerprint) else {
            // A renewal that does not verify is discarded rather than stored. Keeping it would
            // replace a licence that still works with one that does not.
            return
        }
        _ = LicenceStore.save(key: key, entitlement: raw)
        await MainActor.run { self.refresh() }
    }
}
