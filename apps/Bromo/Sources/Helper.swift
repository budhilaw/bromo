import Foundation
import ServiceManagement

/// The root daemon this app asks to do its privileged work.
///
/// It exists for one reason: without it every mount, check, repair, rename and erase raises the
/// system's password prompt, because each one was a separate `osascript` and an authorisation is
/// only cached inside a single one of those. Approved once in Login Items, the helper answers for
/// the life of the installation.
///
/// The password was never what protected the machine. What protects it is that the helper answers
/// only this app, checked by code signature, and only the verbs in `BromoHelperProtocol`.
enum Helper {
    /// The daemon as the system knows it, named by the plist carried in the bundle.
    static var service: SMAppService {
        SMAppService.daemon(plistName: "com.budhilaw.bromo.helper.plist")
    }

    /// Where the helper stands: approved, waiting to be approved, or never asked for.
    static var status: SMAppService.Status { service.status }

    /// Whether the helper is approved and can be asked to do anything.
    static var isReady: Bool { status == .enabled }

    /// Ask the system to install the helper.
    ///
    /// The first call raises one approval, and the system decides how: either a prompt, or an entry
    /// in Login Items waiting to be switched on. It is not this app's place to insist.
    static func install() -> String? {
        do {
            try service.register()
            return nil
        } catch {
            // Already registered is not a failure, it is the state this was asking for.
            if (error as NSError).code == kSMErrorAlreadyRegistered { return nil }
            return error.localizedDescription
        }
    }

    /// Take the helper away again, for somebody who wants it gone.
    static func remove() -> String? {
        do {
            try service.unregister()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Open the list where the helper is approved.
    static func showApproval() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// What to say when the helper is not there to answer.
    private static var notReady: Privileged.Outcome {
        Privileged.Outcome(
            succeeded: false,
            output: "Bromo's helper is not running, so nothing was changed. Turn Bromo on under "
                + "Login Items in System Settings, then try again.")
    }

    /// Ask the helper to do one thing, and wait for the answer.
    ///
    /// Blocking on purpose. Every caller is already on a background queue, and the callers read as
    /// one operation each rather than as a chain of completion handlers.
    static func ask(
        timeout: TimeInterval = 900,
        _ body: @escaping (BromoHelperProtocol, @escaping (Bool, String) -> Void) -> Void
    ) -> Privileged.Outcome {
        guard isReady else { return notReady }
        // Approved is not the same as running, and a daemon the system will not start never replies.
        if !answers() {
            guard reregister(), isReady, answers() else { return notReady }
        }

        let connection = NSXPCConnection(
            machServiceName: helperMachService, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: BromoHelperProtocol.self)
        connection.resume()
        defer { connection.invalidate() }

        let done = DispatchSemaphore(value: 0)
        // Answered once. A connection that fails after it has replied would otherwise signal a
        // second time and release the next caller's wait along with its own.
        let answered = Answer()

        guard
            let helper = connection.remoteObjectProxyWithErrorHandler({ error in
                if answered.claim() {
                    answered.outcome = Privileged.Outcome(
                        succeeded: false, output: Self.explain(error))
                    done.signal()
                }
            }) as? BromoHelperProtocol
        else {
            return Privileged.Outcome(
                succeeded: false, output: "Bromo's helper did not answer.")
        }

        body(helper) { ok, text in
            if answered.claim() {
                answered.outcome = Privileged.Outcome(succeeded: ok, output: text)
                done.signal()
            }
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            return Privileged.Outcome(
                succeeded: false, output: "Bromo's helper did not finish in time.")
        }
        return answered.outcome
    }

    /// Whether the helper replies at all, asked with the one verb that does nothing.
    private static func answers(within seconds: TimeInterval = 5) -> Bool {
        let connection = NSXPCConnection(
            machServiceName: helperMachService, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: BromoHelperProtocol.self)
        connection.resume()
        defer { connection.invalidate() }

        let done = DispatchSemaphore(value: 0)
        let answered = Answer()
        guard
            let helper = connection.remoteObjectProxyWithErrorHandler({ _ in
                if answered.claim() { done.signal() }
            }) as? BromoHelperProtocol
        else { return false }
        helper.version { running in
            if answered.claim() {
                // A daemon left behind by an older copy answers, and does not know today's verbs.
                answered.outcome = Privileged.Outcome(
                    succeeded: running == helperVersion, output: "")
                done.signal()
            }
        }
        return done.wait(timeout: .now() + seconds) == .success && answered.outcome.succeeded
    }

    /// Keep the bundle Disk Utility checks NTFS volumes with in step with this copy of the app.
    ///
    /// Asked quietly and off the main thread: it costs a comparison when nothing changed, and a
    /// helper that is not switched on yet is asked again the next time the window opens.
    static func shareWithDiskUtility() {
        DispatchQueue.global(qos: .utility).async {
            guard isReady else { return }
            _ = ask(timeout: 30) { helper, answer in helper.shareWithDiskUtility(with: answer) }
        }
    }

    /// Register the helper afresh, for an app replaced since the system last recorded it.
    ///
    /// The system pins the helper it will start to the code it saw when the job was registered, so
    /// after an update the job is still approved and can no longer be spawned.
    private static func reregister() -> Bool {
        try? service.unregister()
        // The old job is dropped a moment after the call returns, and registering into it fails.
        Thread.sleep(forTimeInterval: 1.5)
        return install() == nil
    }

    /// What a connection failure means, said in terms of what to do about it.
    private static func explain(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.contains("invalid") || text.contains("Couldn't communicate") {
            return "Bromo's helper refused this copy of the app. Reinstall Bromo, or turn it off "
                + "and on again under Login Items in System Settings."
        }
        return text
    }

    /// One answer, taken by whichever of the reply and the failure arrives first.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        var outcome = Privileged.Outcome(
            succeeded: false, output: "Bromo's helper did not answer.")

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if taken { return false }
            taken = true
            return true
        }
    }
}
