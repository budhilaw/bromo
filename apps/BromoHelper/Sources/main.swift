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
    func listener(
        _ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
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
