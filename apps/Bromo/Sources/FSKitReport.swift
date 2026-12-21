import ExtensionFoundation
import FSKit
import Foundation

/// What FSKit says about the file system modules installed for this team.
///
/// FSKit filters `installedExtensions` by the calling process's team identifier, so a module this
/// app ships is invisible to any tool signed by somebody else — including an unsigned one. Asking
/// from inside the signed app is the only way to get a truthful answer.
@available(macOS 15.4, *)
enum FSKitReport {
    /// Print every module FSKit will admit to, and whether it is enabled.
    static func run() -> Bool {
        let done = DispatchSemaphore(value: 0)
        var failed = false
        FSClient.shared.fetchInstalledExtensions { modules, error in
            if let error {
                print("fskit refused: \(error)")
                failed = true
            }
            let found = modules ?? []
            if found.isEmpty {
                print("fskit reports no modules at all")
            }
            for module in found {
                let state = module.isEnabled ? "enabled " : "disabled"
                print("\(state)  \(module.bundleIdentifier)  \(module.url.path)")
            }
            done.signal()
        }
        if done.wait(timeout: .now() + 10) == .timedOut {
            print("fskit did not answer within ten seconds")
            return false
        }
        browse()
        return !failed
    }

    /// What ExtensionFoundation finds at the file system extension point.
    ///
    /// Asked separately because `fskit_agent` discovers modules through this API and FSKit then
    /// filters what it found: if this lists a module FSKit does not, the loss is FSKit's.
    private static func browse() {
        print("--- what ExtensionFoundation finds at \(Module.point) ---")
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                let identities = try AppExtensionIdentity.matching(
                    appExtensionPointIDs: Module.point)
                for await batch in identities {
                    if batch.isEmpty { print("  nothing at that point") }
                    for identity in batch {
                        print("  \(identity.bundleIdentifier)  (\(identity.localizedName))")
                    }
                    break
                }
            } catch {
                print("  refused: \(error)")
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 10)
    }
}
