import AppKit
import SwiftUI

/// Draws the interface without anyone clicking anything.
///
/// A menu bar panel cannot be opened from a terminal, and the first version of this interface aborted
/// the moment it was: a background read finished and changed observed state while the view graph was
/// mid update. Rendering it here runs the same body, the same appearance work and the same refresh
/// landing afterwards, so that class of failure is caught by a command rather than by a person.
///
/// Layout is left to the system. Forcing it in a loop re-enters `NSHostingView.layout` while SwiftUI
/// is inside an animation, which aborts for reasons that have nothing to do with this app.
enum RenderTest {
    /// Render every screen and report whether they survived.
    static func run(seconds: Double = 3.0) -> Bool {
        var ok = draw(AnyView(Panel(store: Entry.store)), named: "panel", seconds: seconds)
        // The window and the erase sheet are drawn too. A layout that aborts is caught by a command
        // rather than by somebody opening the screen for the first time.
        ok = draw(AnyView(MainWindow(store: Entry.store)), named: "window", seconds: 1.0) && ok
        ok = draw(AnyView(Welcome {}.frame(width: 720, height: 640)), named: "welcome", seconds: 1.0)
            && ok
        for (state, name): (Module.State, String) in [(.off, "off"), (.ready, "on")] {
            let gate = ExtensionGate(
                store: settingsStore(module: state), afterUpdate: true, onDone: {}, onSkip: {})
            ok = draw(AnyView(gate.frame(width: 1240, height: 720)),
                named: "extension gate, switch \(name)", seconds: 1.0) && ok
        }
        // Every state of the setting, because the ones that say why the extension cannot be used
        // are what a person meets on a Mac where it cannot, and the longest of them is what decides
        // whether the screen is tall enough.
        for module: Module.State in [
            .checking, .ready, .off, .unregistered, .missing, .notOurBuild,
        ] {
            ok = draw(AnyView(SettingsView(store: settingsStore(module: module))),
                named: "settings with the extension \(module)", seconds: 1.0) && ok
        }
        // The licence sheet in both of its states, and the about window. Neither was drawn here
        // until the focus ring in one of them had to be found by somebody looking at a screenshot.
        ok = draw(AnyView(LicenceSheet()), named: "licence sheet", seconds: 1.0) && ok
        ok = draw(AnyView(AboutSheet()), named: "about", seconds: 1.0) && ok

        if let drive = Entry.store.drives.first {
            let sheet = EraseSheet(store: Entry.store, drive: drive) { _ in }
            ok = draw(AnyView(sheet), named: "erase sheet", seconds: 1.0) && ok
            let media = MediaSheet(store: Entry.store, drive: drive) { _ in }
            ok = draw(AnyView(media), named: "media sheet", seconds: 1.0) && ok
            ok = draw(AnyView(InfoSheet(subject: .drive(drive))), named: "info sheet", seconds: 1.0)
                && ok
        }
        return ok
    }

    /// Which extension state a screen name asks for, or nothing when it is not a settings screen.
    static func settingsState(named screen: String) -> Module.State? {
        switch screen {
        case "settings": .ready
        case "settings-checking": .checking
        case "settings-off": .off
        case "settings-unregistered": .unregistered
        case "settings-missing": .missing
        case "settings-team": .notOurBuild
        default: nil
        }
    }

    static func settingsStore(module: Module.State) -> VolumeStore {
        VolumeStore(previewing: [sample(), sampleLoader()], module: module)
    }

    /// A volume that is not attached to anything, for drawing screens without hardware.
    ///
    /// The window has to be reviewable on a machine with no drive plugged in, and on one where the
    /// system is still asking whether the app may read removable volumes.
    static func sample() -> Volume {
        Volume(
            device: "/dev/disk5s1", wholeDisk: "/dev/disk5", name: "BROMO",
            mediaName: "SanDisk 3.2Gen1", sizeBytes: 61_530_439_680, filesystem: "NTFS",
            mountPoint: "/Volumes/BROMO", removable: true, internalBus: false, busProtocol: "USB",
            smartStatus: "Not Supported", freeBytes: 37_400_000_000, servedBy: .module)
    }

    /// The loader partition this app writes beside a Windows installer.
    ///
    /// Drawn alongside the sample volume because a stick with two partitions on it is the case the
    /// interface has to get right: a drive is one thing somebody plugged in, however many volumes
    /// the partition table puts on it.
    static func sampleLoader() -> Volume {
        Volume(
            device: "/dev/disk5s2", wholeDisk: "/dev/disk5", name: "BROMO_BOOT",
            mediaName: "SanDisk 3.2Gen1", sizeBytes: 1_048_576, filesystem: "MS-DOS FAT12",
            mountPoint: "/Volumes/BROMO_BOOT", removable: true, internalBus: false,
            busProtocol: "USB", smartStatus: "Not Supported", freeBytes: 27_648, servedBy: .system)
    }

    /// A drive that is not attached to anything, for drawing screens without hardware.
    static func sampleDrive() -> Drive {
        let volume = sample()
        return Drive(
            device: volume.wholeDisk, mediaName: volume.mediaName, sizeBytes: volume.sizeBytes,
            busProtocol: volume.busProtocol, smartStatus: volume.smartStatus,
            removable: volume.removable, internalBus: volume.internalBus,
            partitionMap: "GUID Partition Map", volumes: [volume])
    }

    /// Draw a screen to a file, so it can be looked at rather than described.
    ///
    /// Captured through the window server rather than by asking the view to draw itself into a
    /// bitmap. A hosting view caches nothing useful, and the material the system draws behind the
    /// controls exists only where there is a real window, so a bitmap taken any other way is a
    /// picture of an app nobody is running.
    static func shoot(
        to path: String, screen: String = "window", width: CGFloat = 980, height: CGFloat = 720,
        settle: TimeInterval = 2.5
    ) -> Bool {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)

        let store = VolumeStore(previewing: [sample(), sampleLoader()])
        let hosting: NSHostingView<AnyView>
        var width = width
        var height = height
        if screen == "welcome" {
            // Given the window's size rather than its own, which is unbounded: the screen fills
            // whatever it is put in, and a hosting view with no ceiling grows to fit that.
            hosting = NSHostingView(
                rootView: AnyView(
                    Welcome {}
                        .frame(width: width, height: height)
                        .windowBackground()
                        .background(SeeThroughWindow())))
        } else if screen == "panel" {
            hosting = NSHostingView(rootView: AnyView(Panel(store: store)))
            width = 340
            height = 260
        } else if screen == "info" {
            hosting = NSHostingView(
                rootView: AnyView(
                    InfoSheet(subject: .drive(store.drives.first ?? sampleDrive()))))
            width = 420
            height = 420
        } else if screen == "gate" || screen == "gate-on" || screen == "gate-first" {
            let state: Module.State = screen == "gate-on" ? .ready : .off
            hosting = NSHostingView(
                rootView: AnyView(
                    ExtensionGate(
                        store: settingsStore(module: state), afterUpdate: screen != "gate-first",
                        onDone: {}, onSkip: {}
                    )
                    .frame(width: MainWindow.windowWidth, height: MainWindow.windowHeight)
                    .windowBackground()))
            width = MainWindow.windowWidth
            height = MainWindow.windowHeight
        } else if screen == "extensions" {
            // The system draws this one out of process, so it is worth being able to look at: what
            // appears here is what a person gets, and this app cannot change it.
            hosting = NSHostingView(rootView: AnyView(ModuleSheet {}))
            width = 520
            height = 420
        } else if let module = settingsState(named: screen) {
            // The state is part of the screen here: a setting that cannot be chosen has to be
            // reviewable as the thing a person on such a Mac will actually see, and there are six
            // of those.
            hosting = NSHostingView(
                rootView: AnyView(
                    SettingsView(store: settingsStore(module: module))))
            width = 540
            height = 680
        } else if screen == "report" {
            let erased = Report(
                Privileged.Outcome(
                    succeeded: true,
                    output: "/dev/disk8: 976773168 sectors of 512 bytes\nformatted, validates clean"),
                good: "Erased", bad: "The drive was not erased",
                silence: "“ACASIS - SSD” is ready to use, formatted as NTFS.")
            hosting = NSHostingView(rootView: AnyView(LeavingReport(report: erased)))
            width = 640
            height = 130
        } else if screen == "erasing" {
            hosting = NSHostingView(
                rootView: AnyView(
                    EraseSheet(
                        store: store, drive: store.drives.first ?? sampleDrive(),
                        onFinished: { _ in }, previewsProgress: true)))
            width = 460
            height = 420
        } else if screen == "erase" || screen == "media" {
            // Both sheets act on a drive, so both are drawn against the one the preview store made
            // out of the sample volume.
            let drive = store.drives.first ?? sampleDrive()
            hosting = NSHostingView(
                rootView: screen == "erase"
                    ? AnyView(EraseSheet(store: store, drive: drive) { _ in })
                    : AnyView(MediaSheet(store: store, drive: drive) { _ in }))
            width = screen == "erase" ? 460 : 480
            height = screen == "erase" ? 340 : 420
        } else {
            hosting = NSHostingView(rootView: AnyView(MainWindow(store: store)))
        }
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let window = NSWindow(
            contentRect: hosting.frame,
            // Deliberately not .fullSizeContentView: the app asks for that itself, and a harness
            // that set it would show a window nobody will ever see.
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "Bromo"
        window.contentView = hosting
        window.center()
        window.orderFrontRegardless()
        // Made key and active, or every control draws in its inactive grey and the picture shows a
        // window nobody is using.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        // Given time to lay out, settle and draw its material before anything is captured.
        let deadline = Date().addingTimeInterval(settle)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        // This window and nothing else. Capturing the region it occupies would take whatever
        // happens to be on screen there, which is somebody else's work and none of this app's
        // business. The cost is that the material behind the glass does not appear, because there
        // is nothing behind a window captured on its own.
        capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), path]
        do {
            try capture.run()
            capture.waitUntilExit()
        } catch {
            print("FAILED: \(error.localizedDescription)")
            return false
        }
        window.orderOut(nil)

        guard capture.terminationStatus == 0,
            FileManager.default.fileExists(atPath: path)
        else {
            print("FAILED: nothing was captured")
            return false
        }
        print("wrote \(path)")
        return true
    }

    /// Render one view and report whether it drew something.
    private static func draw(_ view: AnyView, named what: String, seconds: Double) -> Bool {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)

        let view: AnyView =
            CommandLine.arguments.contains("--trivial")
            ? AnyView(Text("hello").padding())
            : view

        let hosting = NSHostingView(rootView: view)
        // Sized to what the view asks for, not to a guess. A menu bar panel does the same, which is
        // how a subview with no height of its own collapses to nothing there and looks fine in a
        // window that was given one.
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)

        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        window.contentView = hosting
        // Off screen, so running this never flashes a window at anyone, and ordered front so the
        // system lays it out and draws it the way it would for a real panel.
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()

        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        // A picture of what was drawn, when somewhere to put it is given. Rendering a screen proves
        // it did not abort; looking at it is the only way to judge whether it is any good, and a
        // screenshot asked of somebody else is a slow way to find out.
        if let directory = ProcessInfo.processInfo.environment["BROMO_RENDER_DIR"] {
            capture(hosting, to: directory, named: what)
        }

        window.orderOut(nil)

        let size = hosting.fittingSize
        let volumes = Entry.store.volumes.count
        print("\(what) rendered \(volumes) volume(s) at \(Int(size.width)) by \(Int(size.height))")

        // A screen that drew nothing is as broken as one that aborted, and looks fine to a test
        // that only checks for a crash.
        let tall = size.height > 140
        if !tall {
            print("FAILED: the \(what) collapsed; it needs more height than that")
        }
        return tall
    }

    /// Write what a hosting view currently shows to a PNG.
    private static func capture(_ hosting: NSHostingView<AnyView>, to directory: String, named what: String) {
        guard let representation = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return
        }
        hosting.cacheDisplay(in: hosting.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else { return }
        let safe = what.replacingOccurrences(of: " ", with: "-")
        let path = (directory as NSString).appendingPathComponent("\(safe).png")
        try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

/// A report shown the way a screen shows one, so its leaving can be watched as well as its arriving.
private struct LeavingReport: View {
    @State var report: Report?

    var body: some View {
        VStack {
            if let report {
                ReportBanner(report: report) { self.report = nil }
                    .padding(18)
                    .glassPanel()
            } else {
                Text("The report has cleared itself.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 640)
    }
}
