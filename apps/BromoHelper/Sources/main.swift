import Foundation

/// The root daemon behind Bromo's privileged work.
///
/// It exists so that mounting, checking, repairing, renaming and erasing stop asking for a password
/// every time. The password was never the protection: what protects the machine is that this process
/// answers only its own app, and only with the verbs in `BromoHelperProtocol`.
///
/// Launched by `launchd` on demand and left to idle out, so it is not a root process sitting there
/// for the life of the login session.
final class Delegate: NSObject, NSXPCListenerDelegate {
    /// The file this process was started from, as it was then.
    private let born = Delegate.identity()
    private let lock = NSLock()
    private var busy = 0

    private static func identity() -> (dev_t, ino_t)? {
        guard let path = Bundle.main.executablePath else { return nil }
        var info = stat()
        return stat(path, &info) == 0 ? (info.st_dev, info.st_ino) : nil
    }

    /// Whether the app was replaced underneath this process.
    ///
    /// An update swaps the bundle and leaves this daemon running from a file that is gone. macOS
    /// then refuses it every disk, because the grant of Full Disk Access is checked against code
    /// on disk and there is none. Only a new process gets that back.
    private var replaced: Bool {
        guard let born, let now = Delegate.identity() else { return true }
        return born != now
    }

    func listener(
        _ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        lock.lock()
        let idle = busy == 0
        lock.unlock()
        // Left only when nothing is in hand, so an erase under way is never cut short. The caller
        // sees a helper that did not answer, asks again, and launchd starts the new one.
        if idle && replaced { exit(0) }

        // Who is calling, checked before anything else. Without this the mach service is a way for
        // any process on the machine to have a root daemon erase a disk, which would make this
        // helper an escalation rather than a convenience.
        //
        // `setCodeSigningRequirement` is the system doing the checking. Reading the caller's
        // identifier and comparing it here would be checking a claim rather than a signature.
        if #available(macOS 13.0, *) {
            // Nothing is returned and nothing thrown: a caller that does not satisfy this has its
            // connection invalidated by the system, so every message it sends fails.
            connection.setCodeSigningRequirement(helperClientRequirement)
        } else {
            // The requirement API is what makes this safe, and there is no sound way to do it by
            // hand. An older system gets no helper rather than an unchecked one.
            return false
        }
        connection.exportedInterface = NSXPCInterface(with: BromoHelperProtocol.self)
        connection.exportedObject = Service()
        lock.lock()
        busy += 1
        lock.unlock()
        connection.invalidationHandler = { [weak self] in
            self?.lock.lock()
            self?.busy -= 1
            self?.lock.unlock()
        }
        connection.resume()
        return true
    }
}

// Asked of the helper itself rather than of a test that imports it: what it refuses is decided by
// this binary, so this binary is what should be asked.
if CommandLine.arguments.contains("--self-test") {
    exit(SelfTest.run() ? 0 : 1)
}

let delegate = Delegate()
let listener = NSXPCListener(machServiceName: helperMachService)
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
