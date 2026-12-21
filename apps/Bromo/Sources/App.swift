import AppKit
import SwiftUI

/// The entry point.
@main
struct Entry {
    /// The one store, shared by the panel and the command line modes.
    static let store = VolumeStore()

    /// Lay a fresh NTFS volume over a whole drive, destroying everything on it.
    ///
    /// The device has to be named twice, once to say which and once to say it is understood, which
    /// is the same thing the command line tool asks for and for the same reason: this is the one
    /// operation here that cannot be undone. Everything else the helper refuses on its own — an
    /// internal disk, a mounted one, one whose size or name does not match what was asked for.
    static func erase() -> Bool? {
        let arguments = CommandLine.arguments
        guard let at = arguments.firstIndex(of: "--erase"), at + 1 < arguments.count else {
            return nil
        }
        let disk = arguments[at + 1]
        guard Shell.isDevicePath(disk) else {
            print("\(disk) is not a device path")
            return false
        }
        guard let ack = arguments.firstIndex(of: "--i-know-this-erases"),
            ack + 1 < arguments.count,
            arguments[ack + 1] == disk
        else {
            print("erasing \(disk) needs --i-know-this-erases \(disk)")
            return false
        }
        let label = arguments.firstIndex(of: "--label").map { arguments[$0 + 1] } ?? "Untitled"
        let outcome = Helper.ask { helper, answer in
            helper.format(disk: disk, label: label, with: answer)
        }
        let said = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
        print(said.isEmpty ? (outcome.succeeded ? "erased" : "no reason given") : said)
        return outcome.succeeded
    }

    /// Run `--validate`, `--inspect` or `--repair` against the device named after it.
    ///
    /// Answers nothing when neither was asked for, so the app carries on and opens its window.
    static func firstAid() -> Bool? {
        let arguments = CommandLine.arguments
        if let erased = erase() {
            return erased
        }
        for flag in ["--validate", "--inspect", "--repair"] {
            guard let at = arguments.firstIndex(of: flag) else { continue }
            guard at + 1 < arguments.count else {
                print("\(flag) needs a device, such as \(flag) /dev/disk4")
                return false
            }
            let disk = arguments[at + 1]
            guard Shell.isDevicePath(disk) else {
                print("\(disk) is not a device path")
                return false
            }
            let outcome = Helper.ask { helper, answer in
                switch flag {
                case "--validate": helper.validate(disk: disk, with: answer)
                case "--inspect": helper.inspect(disk: disk, with: answer)
                default: helper.repair(disk: disk, with: answer)
                }
            }
            let said = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
            print(said.isEmpty ? (outcome.succeeded ? "clean" : "no reason given") : said)
            return outcome.succeeded
        }
        return nil
    }

    static func main() {
        // A menu cannot be inspected from a terminal, so what the app can see is printable instead.
        if CommandLine.arguments.contains("--dump") {
            store.refreshNow()
            dump()
            return
        }
        if CommandLine.arguments.contains("--self-test") {
            exit(SelfTest.run() ? 0 : 1)
        }
        // First Aid without the window. The same two operations the drive panel offers, run through
        // the same root helper, so neither needs a password and neither can reach a device the
        // helper would refuse. Worth having on its own: a drive too damaged to mount is exactly the
        // one somebody wants to look at from a terminal, or from a script, or over a support call.
        if let asked = firstAid() {
            exit(asked ? 0 : 1)
        }
        if CommandLine.arguments.contains("--render-test") {
            exit(RenderTest.run() ? 0 : 1)
        }
        // What FSKit itself says about the module this app ships, which is not what PlugInKit says:
        // FSKit returns only the modules belonging to the calling process's team, so this answer is
        // only truthful from inside the signed app.
        if CommandLine.arguments.contains("--fskit") {
            if #available(macOS 15.4, *) {
                exit(FSKitReport.run() ? 0 : 1)
            }
            print("FSKit needs macOS 15.4 or later")
            exit(1)
        }
        // What the update feed says, without installing anything.
        if CommandLine.arguments.contains("--check-update") {
            switch Update.check() {
            case .success(let release?): print("version \(release.version) is available at \(release.url)")
            case .success(nil): print("\(Update.running) is the newest version")
            case .failure(let trouble):
                print(trouble.text)
                exit(1)
            }
            exit(0)
        }
        // Everything support would ask for, written to one file. The path is optional.
        if let at = CommandLine.arguments.firstIndex(of: "--diagnose") {
            let asked = at + 1 < CommandLine.arguments.count ? CommandLine.arguments[at + 1] : nil
            let path = asked ?? Diagnostics.defaultPath()
            guard Diagnostics.write(to: path) else {
                print("could not write \(path)")
                exit(1)
            }
            print("wrote \(path)")
            exit(0)
        }
        // The login agent: clears mounts whose extension died while the app is not open.
        if CommandLine.arguments.contains("--watch") {
            Watch.run()
        }
        // What the root helper is doing, which cannot be asked of launchctl without a password.
        if CommandLine.arguments.contains("--helper") {
            exit(HelperReport.run() ? 0 : 1)
        }
        // The build draws the icon with this, from the same view the interface uses.
        if let at = CommandLine.arguments.firstIndex(of: "--icon"),
            at + 1 < CommandLine.arguments.count
        {
            exit(IconExport.write(to: CommandLine.arguments[at + 1]) ? 0 : 1)
        }
        // Draw the window to a file, so a layout can be reviewed without a drive attached.
        if let at = CommandLine.arguments.firstIndex(of: "--screenshot"),
            at + 1 < CommandLine.arguments.count
        {
            let screen =
                CommandLine.arguments.firstIndex(of: "--screen").map {
                    $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : "window"
                } ?? "window"
            let size = CommandLine.arguments.firstIndex(of: "--size").flatMap { at -> CGSize? in
                guard at + 2 < CommandLine.arguments.count,
                    let width = Double(CommandLine.arguments[at + 1]),
                    let height = Double(CommandLine.arguments[at + 2])
                else { return nil }
                return CGSize(width: width, height: height)
            }
            let settle = CommandLine.arguments.firstIndex(of: "--settle").flatMap { at in
                at + 1 < CommandLine.arguments.count ? Double(CommandLine.arguments[at + 1]) : nil
            }
            exit(
                RenderTest.shoot(
                    to: CommandLine.arguments[at + 1], screen: screen,
                    width: size?.width ?? 980, height: size?.height ?? 720,
                    settle: settle ?? 2.5) ? 0 : 1)
        }
        NtfsApp.main()
    }

    /// Print what the app would show.
    static func dump() {
        print("tool:", Driver.executable)
        print(
            "extension:",
            store.module == .ready ? "ready" : "\(store.module) — \(store.module.reason)")
        let served = Mounts.servedPaths()
        print("mounted by us:", served.isEmpty ? "nothing" : served.joined(separator: ", "))
        if store.drives.isEmpty {
            print("no drives this app would list")
        }
        for drive in store.drives {
            print("")
            print("drive \(drive.name)")
            print("  device       \(drive.device)")
            print("  capacity     \(humanBytes(drive.sizeBytes))")
            print("  partitions   \(drive.partitionMap)")
            print("  connection   \(drive.busProtocol)")
            print("  smart        \(drive.smartStatus)")
        }
        for volume in store.volumes {
            print("")
            print("volume \(volume.name)")
            print("  device       \(volume.device)")
            print("  whole disk   \(volume.wholeDisk)")
            print("  filesystem   \(volume.filesystem)")
            print("  capacity     \(humanBytes(volume.sizeBytes))")
            if let free = volume.freeBytes {
                print("  free         \(humanBytes(free))")
            }
            print("  media        \(volume.mediaName)")
            print("  connection   \(volume.busProtocol)")
            print("  removable    \(volume.removable)")
            print("  smart        \(volume.smartStatus)")
            print("  mounted at   \(volume.isMounted ? volume.mountPoint ?? "" : "not mounted")")
            print("  mounted by   \(InfoSheet.mounter(of: volume))")
            print("  writable     \(volume.isMountedByUs)")
            if !volume.isMountedByUs {
                print("  would mount  through the filesystem extension, needing no helper")
            }
        }
    }
}

/// Keeps the app out of the Dock and the app switcher while it has no window open.
///
/// An app that lives in the menu bar and also has a window is both kinds of app at once, and the
/// system only asks once, at launch. So the answer is changed as the app changes: closing the last
/// window leaves a menu bar item, and a menu bar item with a Dock tile and an entry in the app
/// switcher is the app asking to be closed twice.
final class Presence: NSObject, NSApplicationDelegate {
    /// Watched from here rather than from the launch callback, which arrives after the first window
    /// has already been put on screen.
    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { closing in
            // Asked on the next pass: a window that is closing is still in the list during it.
            DispatchQueue.main.async {
                Presence.retreat(besides: closing.object as? NSWindow)
            }
        }
    }

    /// Nothing left on screen is a menu bar app, so become one.
    static func retreat(besides closing: NSWindow?) {
        let open = NSApp.windows.contains { window in
            window !== closing && window.isVisible && isOwn(window)
        }
        if !open { NSApp.setActivationPolicy(.accessory) }
    }

    /// Put the app back where a windowed app belongs, and bring it forward.
    static func returnToTheDock() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A window of this app's own, rather than the panel the menu bar item hangs from.
    private static func isOwn(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled) && window.canBecomeMain && !(window is NSPanel)
    }
}

/// The app itself: one window, and one menu bar item beside it.
///
/// Both, rather than either. The window is where a drive is looked at, formatted or repaired. The
/// menu bar item is for the thing people actually do most, which is mounting a drive they have just
/// plugged in, and having to open a window for that would make the app worse at its main job.
struct NtfsApp: App {
    @NSApplicationDelegateAdaptor(Presence.self) private var presence

    /// The icon changes when something is mounted, so the state is visible without opening anything.
    private var symbol: String {
        Entry.store.volumes.contains(where: \.isMountedByUs)
            ? "externaldrive.fill.badge.checkmark" : "externaldrive"
    }

    /// The identifier the About window is opened by.
    static let aboutWindow = "about"

    var body: some Scene {
        // A `Window` rather than a `WindowGroup`. A disk utility has one window, and a second copy
        // of it listing the same drives would only be a way to act on the same disk twice.
        Window("Bromo", id: "main") {
            MainWindow(store: Entry.store)
                // Renewing happens here rather than on a timer, because the moment the window opens
                // is a moment there is somebody present and, usually, a network. It reports nothing:
                // a renewal that does not happen is covered by the grace period, and a licence
                // window is where anybody who wants to know goes.
                .task { await Pro.shared.renewIfDue() }
                .task { Helper.shareWithDiskUtility() }
        }
        .defaultSize(width: MainWindow.windowWidth, height: MainWindow.windowHeight)
        // The window is one size and stays it. `contentSize` is what makes the frame follow what the
        // content will accept rather than the other way round, so a content view with one exact size
        // leaves the window nothing to be dragged to.
        .windowResizability(.contentSize)
        // No separate title bar. The toolbar floats over the window's own background, which is what
        // the system's material expects, and the onboarding screen has nothing above it at all.
        .windowStyle(.hiddenTitleBar)
        .commands {
            // The New Item group is where a document app puts New. This app has no documents, so
            // the group is replaced rather than left holding a command that does nothing.
            CommandGroup(replacing: .newItem) {}
            // The stock About panel shows a name, a version and a copyright line, which is what
            // every application that never thought about it shows. Bromo's says whether the licence
            // is in force and where to write, which is what somebody opens it for.
            AboutCommand()
        }

        // About is a window rather than a sheet, because that is what About has always been on a
        // Mac: it opens on its own, it can be left open, and it does not block the window it came
        // from.
        Window("About Bromo", id: Self.aboutWindow) {
            AboutSheet()
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.center)

        Settings {
            SettingsView(store: Entry.store)
        }

        MenuBarExtra {
            Panel(store: Entry.store)
        } label: {
            Image(systemName: symbol)
        }
        // A window rather than a menu, which is what lets it be a designed panel instead of a list
        // of menu items.
        .menuBarExtraStyle(.window)
    }
}
