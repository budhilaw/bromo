import AppKit
import ServiceManagement
import os

/// Clearing mounts whose extension died, by the app while it is open and by an agent while it is not.
///
/// On a real drive the kernel keeps a mount when the extension behind it goes, and the system's own
/// unmount of it is refused. Nothing announces it, and the drive cannot be mounted again until the
/// mount is forced off, so something has to be looking for the whole login session.
enum Watch {
    /// The agent as the system knows it, named by the plist carried in the bundle.
    static var service: SMAppService {
        SMAppService.agent(plistName: "com.budhilaw.bromo.watch.plist")
    }

    /// Ask the system to run the agent at login. Registering again is not a failure.
    static func install() {
        guard service.status == .notRegistered || service.status == .notFound else { return }
        try? service.register()
    }

    /// When each device last had a dead mount cleared, so one that keeps dying is not chased.
    private static var clearedAt: [String: Date] = [:]
    private static let lock = NSLock()

    /// Force off every dead mount and mount its volume again, naming the devices that came back.
    ///
    /// Once a minute per device at most: an extension that dies every time it is started would
    /// otherwise be restarted for as long as the drive is plugged in.
    static func clearDeadMounts() -> [String] {
        var recovered: [String] = []
        for dead in Mounts.dead(in: Mounts.kernelTable(), answer: Mounts.errorReading) {
            lock.lock()
            let recent = clearedAt[dead.device].map { Date().timeIntervalSince($0) < 60 } ?? false
            if !recent { clearedAt[dead.device] = Date() }
            lock.unlock()
            if recent { continue }
            // Asked again at the last moment: the app and the agent may both be looking, and a
            // mount the other one has just put back answers and must be left alone.
            guard Mounts.errorReading(dead.path).map(Mounts.isDead) == true else { continue }
            guard Disks.forceUnmountVolume(dead.device) else { continue }
            guard Disks.mountWithSystem(dead.device) else { continue }
            recovered.append(dead.device)
        }
        return recovered
    }

    /// Whether the app itself is open, in which case it does the clearing and says so on screen.
    static func appIsOpen() -> Bool {
        let mine = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: "com.budhilaw.bromo")
            .contains { $0.processIdentifier != mine }
    }

    /// The agent: look every five seconds, for ever. One system call while nothing is wrong.
    static func run() -> Never {
        let log = Logger(subsystem: "com.budhilaw.bromo", category: "watch")
        while true {
            Thread.sleep(forTimeInterval: 5)
            if appIsOpen() { continue }
            for device in clearDeadMounts() {
                log.notice("mounted \(device, privacy: .public) again after its extension stopped")
            }
        }
    }
}
