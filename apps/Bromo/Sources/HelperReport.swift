import Foundation
import ServiceManagement

/// What the privileged helper is doing, printed rather than drawn.
///
/// The state lives in `launchd` and in the system's background item store, neither of which can be
/// read without a password. This asks the same questions the app asks, from the app, which is the
/// only place the answers are available without one.
enum HelperReport {
    static func run() -> Bool {
        print("status: \(describe(Helper.status))")

        if Helper.status == .notRegistered || Helper.status == .notFound {
            print("registering…")
            if let trouble = Helper.install() {
                print("could not register: \(trouble)")
                return false
            }
            print("status after registering: \(describe(Helper.status))")
        }

        guard Helper.isReady else {
            print("the helper is not switched on, so nothing can be asked of it yet")
            return false
        }

        let said = Helper.ask(timeout: 20) { helper, answer in
            helper.version(with: { version in answer(true, version) })
        }
        print(said.succeeded ? "helper answered, version \(said.output)" : "helper: \(said.output)")
        guard said.succeeded else { return false }
        let shared = Helper.ask(timeout: 30) { helper, answer in helper.shareWithDiskUtility(with: answer) }
        print("Disk Utility bundle: \(shared.output)")
        return shared.succeeded
    }

    /// The status in words, since its raw value says nothing to anybody reading a terminal.
    private static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "waiting to be switched on in Login Items"
        case .notFound: "not found"
        @unknown default: "unknown"
        }
    }
}
