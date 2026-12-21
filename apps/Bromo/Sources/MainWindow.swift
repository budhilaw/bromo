import AppKit
import SwiftUI

/// Hold the drive list at one width, and stop the divider being dragged at all.
///
/// Every softer way of asking was tried and measured here first. `navigationSplitViewColumnWidth`
/// sets where the column starts and leaves the divider free: dragged against a declared maximum of
/// 528 the column went to 1202. `NSSplitViewItem.minimumThickness` and `maximumThickness` are
/// replaced by whatever SwiftUI's split view controller installs. Correcting the width as the drag
/// happened was a tug of war, every round a full relayout, and the window stopped answering.
///
/// A required width constraint is none of those. It is not an opinion the split view weighs against
/// its own, it is a size the layout engine has to satisfy, so the divider has nowhere to go and
/// nothing has to fight anything.
struct LockedSidebar: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> Pin {
        let pin = Pin()
        pin.width = width
        return pin
    }

    func updateNSView(_ view: Pin, context: Context) {
        view.width = width
        view.hold()
    }

    final class Pin: NSView {
        var width: CGFloat = 340
        /// Kept so a width that changes replaces the old constraint rather than contradicting it.
        private var holding: NSLayoutConstraint?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            hold()
        }

        /// Pin the list, waiting for the split view if the view tree is not built yet.
        ///
        /// This view is inside the sidebar, so it exists before the split view that arranges it and
        /// a single look on the first update finds nothing.
        func hold(attempt: Int = 0) {
            guard let split = Self.splitView(above: self), let list = split.arrangedSubviews.first
            else {
                guard attempt < 30 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.hold(attempt: attempt + 1)
                }
                return
            }
            guard holding?.constant != width else { return }
            holding?.isActive = false
            let pin = list.widthAnchor.constraint(equalToConstant: width)
            pin.priority = .required
            pin.isActive = true
            holding = pin
        }

        /// The split view this one sits inside.
        ///
        /// Found by walking the view tree rather than through a controller: SwiftUI's split view
        /// controller is not reachable by casting the delegate, and code that assumed it was failed
        /// silently rather than visibly.
        static func splitView(above view: NSView) -> NSSplitView? {
            var above = view.superview
            while let current = above {
                if let split = current as? NSSplitView { return split }
                above = current.superview
            }
            return nil
        }
    }
}

/// Let the window open where it was left, and take away every way of resizing it.
///
/// `windowResizability` settles the frame but leaves the green button, which zooms rather than
/// resizes and is a different code path, and leaves the corner cursor. Taking `.resizable` off the
/// style mask is what removes both. The position is still worth remembering; the size is not, since
/// there is now only one.
struct LockedFrame: NSViewRepresentable {
    /// The key the position is stored under. Fixed, because a key that changed would lose it.
    let name: String

    func makeNSView(context: Context) -> Restore {
        let restore = Restore()
        restore.name = name
        return restore
    }

    func updateNSView(_ view: Restore, context: Context) {
        view.name = name
        view.lock()
    }

    /// A view whose only job is to find the window it was put inside and fix it in place.
    final class Restore: NSView {
        var name = "main"
        /// Done once. Asking again after the window has been moved would restore over the move.
        private var done = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            lock()
        }

        func lock() {
            guard !done, let window = window else { return }
            done = true
            window.styleMask.remove(.resizable)
            // Restore before registering, not after. Registering saves the frame the window
            // currently has, so the other order writes today's position over the remembered one.
            window.setFrameUsingName(name)
            window.setFrameAutosaveName(name)
        }
    }
}

/// Said when the helper is installed but has not been allowed to run yet.
///
/// An app cannot switch on its own background item, so this points at the place where it is done
/// rather than pretending to do it. Everything privileged fails until it is switched on, and failing
/// with a reason that names the switch is the whole of the help that can be given.
struct HelperNotice: View {
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.badge.clock")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Bromo needs its helper switched on")
                    .fontWeight(.medium)
                Text("Turn Bromo on under Login Items, and it will stop asking for your password.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Open Login Items", action: onOpen)
                .secondaryAction()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }
}

/// One device path, so a sheet can be presented for whatever the menu was opened on.
struct Chosen: Identifiable {
    let device: String
    var id: String { device }
}

/// The window: drives on the left, the chosen one on the right.
///
/// The split view and the toolbar draw themselves in the system's material, which on macOS 26 is
/// Liquid Glass. Neither asks for it. That is the point: the standard components are already the
/// right answer, and a hand written imitation of them would be worse and would age badly.
struct MainWindow: View {
    /// Where the window's size and position are kept between launches.
    static let frameName = "BromoMainWindow"
    /// The window's one width, and the only one it has.
    ///
    /// Wide enough for the detail to run in two columns, which is what decides this number rather
    /// than taste: the properties panel asks for 380 and the manage panel for 420, so the detail
    /// needs 814 of content, 854 with its padding, and the list takes 340 in front of it. Below
    /// about 1,200 the two columns can never fit and every drive is read in one long scroll.
    static let windowWidth: CGFloat = 1240
    /// The window's one height.
    static let windowHeight: CGFloat = 720
    /// How wide the drive list is, and stays: a third of the window, under the two fifths allowed.
    static let sidebarWidth: CGFloat = 340
    /// The most of the window the list may ever take.
    static let sidebarWidestShare: CGFloat = 0.4

    /// The list's width, never more than its share of the window however the width above is set.
    static var lockedSidebarWidth: CGFloat { min(sidebarWidth, windowWidth * sidebarWidestShare) }

    let store: VolumeStore

    @State private var selection: String?
    @State private var erasing = false
    @State private var renaming = false
    @State private var makingMedia = false
    /// What the info sheet is describing, by device path, or nothing when it is closed.
    @State private var info: Chosen?
    @State private var report: Report?
    /// True while the screen about a switched off extension stands in front of the drives.
    @State private var gated = false
    /// Chosen for this run of the app only: the next time it opens, the screen is back.
    @State private var readOnlyByChoice = false
    /// The columns, which are always both of them.
    ///
    /// A binding that refuses rather than state that is corrected. Dragging the divider hard left
    /// shuts the column, and a shut column takes the view that bounds it out of the tree, so nothing
    /// is left to reopen it. Answering that by writing `.all` back from `onChange` is a state change
    /// made in response to a state change, which SwiftUI can run round again, and did: the window
    /// froze. A binding whose setter discards what it is given cannot start that.
    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding(get: { .all }, set: { _ in })
    }
    @State private var permitted = Privileged.hasFullDiskAccess

    var body: some View {
        Group {
            if permitted, gated {
                ExtensionGate(
                    store: store, afterUpdate: store.extensionWentOff,
                    onDone: {
                        gated = false
                        store.sawExtensionGoOff()
                        store.refresh()
                    },
                    onSkip: {
                        readOnlyByChoice = true
                        gated = false
                    })
            } else if permitted {
                drives
            } else {
                Welcome { permitted = true }
            }
        }
        // The window's own minimum, set once for whatever is on screen. A `Window` sizes itself to
        // what its content will accept, and text that takes its height from its width reports an
        // enormous height when it is measured at a hairline width, which the window then adopts as
        // its minimum. A floor stated here stops any screen being measured that narrow.
        .frame(width: Self.windowWidth, height: Self.windowHeight)
        .windowBackground()
        .background(SeeThroughWindow())
        .background(LockedFrame(name: Self.frameName))
    }

    private var drives: some View {
        NavigationSplitView(columnVisibility: columns) {
            DriveList(
                store: store, selection: $selection,
                onGetInfo: { info = Chosen(device: $0) },
                onErase: { drive in
                    selection = drive.device
                    erasing = true
                },
                onCreateMedia: { drive in
                    selection = drive.device
                    makingMedia = true
                })
                // Where the list starts. What keeps it there is `LockedSidebar`.
                .navigationSplitViewColumnWidth(Self.lockedSidebarWidth)
                .background(LockedSidebar(width: Self.lockedSidebarWidth))
                // The list is the app. Somewhere to put it away is somewhere to lose it.
                .toolbar(removing: .sidebarToggle)
        } detail: {
            if let drive = chosenDrive {
                DiskDetail(
                    store: store, drive: drive, erasing: $erasing, makingMedia: $makingMedia,
                    report: report, onDismissReport: { report = nil })
            } else if let volume = chosen {
                DriveDetail(
                    store: store, volume: volume, renaming: $renaming, report: report,
                    onDismissReport: { report = nil }, onReport: { report = $0 })
            } else {
                NoDriveSelected(hasDrives: !store.volumes.isEmpty)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar { toolbar }
        .toolbarTitleDisplayMode(.inline)
        .hideToolbarBackground()
        // The toolbar says what its buttons do. A glyph alone asks somebody to already know what a
        // wrench does to their photographs.
        .labelStyle(.titleAndIcon)
        .sheet(isPresented: $renaming) {
            if let volume = chosen {
                RenameSheet(store: store, volume: volume) { report = $0 }
            }
        }
        .sheet(isPresented: $erasing) {
            if let drive = chosenDrive {
                EraseSheet(store: store, drive: drive) { result in
                    report = result
                }
            }
        }
        .sheet(isPresented: $makingMedia) {
            if let drive = chosenDrive {
                MediaSheet(store: store, drive: drive) { result in
                    report = result
                }
                // Repartitioning and copying several gigabytes is not something to interrupt by
                // clicking beside the sheet.
                .interactiveDismissDisabled(store.mediaProgress != nil)
            }
        }
        .sheet(item: $info) { chosen in
            if let drive = store.drives.first(where: { $0.device == chosen.device }) {
                InfoSheet(subject: .drive(drive))
            } else if let volume = store.volumes.first(where: { $0.sidebarKey == chosen.device }) {
                InfoSheet(subject: .volume(volume))
            }
        }
        // Raised here and lowered by the screen itself, which stays a moment to show the switch on.
        .onChange(of: store.module, initial: true) { _, module in
            if module.canBeTurnedOn, !readOnlyByChoice { gated = true }
        }
        .safeAreaInset(edge: .top) {
            if store.needsHelperApproval {
                HelperNotice { store.showHelperApproval() }
            }
        }
        .alert(
            "Something went wrong", isPresented: .constant(store.problem != nil),
            actions: {
                Button("OK") { store.clearProblem() }
            },
            message: { Text(store.problem ?? "") }
        )
        .animation(.smooth(duration: 0.25), value: store.volumes.map(\.device))
        .task {
            // Put the root helper in place before anything asks it for something. It is what makes
            // mounting, checking, repairing, renaming and erasing stop asking for a password.
            store.settleHelper()
            store.refresh()
            settleSelection()
            Updater.shared.checkQuietly()
        }
        // Noticed on returning from System Settings, where the switch actually is.
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            store.settleHelper()
            store.readModule()
        }
        .onChange(of: store.drives.map(\.device)) { _, _ in settleSelection() }
        .onChange(of: store.notice) { _, said in
            if let said { report = said }
        }
    }

    /// The volume chosen in the sidebar, if what is chosen is a volume.
    private var chosen: Volume? {
        store.volumes.first { $0.sidebarKey == selection }
    }

    /// The drive chosen in the sidebar, if what is chosen is a drive.
    ///
    /// A drive and a volume are told apart by what the sidebar knows each by: a drive is
    /// `/dev/disk4`, and a volume on it is `/dev/disk4s1` or, where it is the whole drive, a key of
    /// its own.
    private var chosenDrive: Drive? {
        store.drives.first { $0.device == selection }
    }

    /// Keep the selection pointing at something that is still attached.
    ///
    /// A drive that has been unplugged should not stay chosen, and the first one to appear should
    /// not need a click before the window says anything.
    private func settleSelection() {
        let devices = store.drives.map(\.device) + store.volumes.map(\.sidebarKey)
        if let selection, !devices.contains(selection) { self.selection = nil }
        // The first drive rather than the first volume, because a drive is what somebody plugged in
        // and the volumes on it are what they find when they look inside.
        if selection == nil { selection = store.drives.first?.device }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // No sidebar button here: a split view puts its own in the toolbar and gives it the
        // standard shortcut, and a second one beside it is two controls for one thing.
        ToolbarItem(placement: .navigation) {
            Button {
                store.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .rotationEffect(.degrees(store.isReading ? 360 : 0))
                    .animation(
                        store.isReading
                            ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                            : .default,
                        value: store.isReading)
            }
            .labelStyle(.iconOnly)
            .disabled(store.isReading)
            .help("Look for drives again")
            .keyboardShortcut("r")
        }
        // Only the verbs somebody uses constantly, and each says its name. Everything else lives in
        // the detail pane where there is room to explain what it does. The shared background is
        // turned off: the system lays one pane of glass under a whole toolbar group, which runs
        // behind the gap and joins the buttons into a single control. Each keeps its own instead.
        if let volume = chosen {
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) { actions(for: volume) }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) { actions(for: volume) }
            }
        }
    }

    /// What can be done to this drive without leaving the toolbar.
    @ViewBuilder
    private func actions(for volume: Volume) -> some View {
        HStack(spacing: 14) {
            if volume.isMountedByUs {
                Button {
                    store.reveal(volume)
                } label: {
                    Label("Open in Finder", systemImage: "folder")
                }
                .secondaryAction()
                .help("Show this drive in the Finder")

                Button {
                    store.unmount(volume)
                } label: {
                    Label("Eject", systemImage: "eject")
                }
                .secondaryAction()
                .help("Finish writing and release the drive safely")
            } else {
                Button {
                    store.mount(volume)
                } label: {
                    Label("Mount", systemImage: "externaldrive.badge.plus")
                }
                .secondaryAction()
                .help("Mount this drive so it can be written to")
            }
        }
    }
}
