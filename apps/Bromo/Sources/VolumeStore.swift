import AppKit
import Observation

/// What the interface knows, and the only place it is kept.
///
/// Nothing here polls. The list is read when the panel opens and when the system says a volume
/// arrived or left, which is the difference between an app that costs nothing while idle and one that
/// spawns four processes every few seconds forever.
@Observable
final class VolumeStore {
    /// The volumes worth showing.
    private(set) var volumes: [Volume] = []

    /// The same volumes, under the drives they sit on.
    ///
    /// The sidebar shows this rather than the flat list, because every command that destroys
    /// anything writes a whole drive and a person choosing one has to be looking at the thing that
    /// will be written.
    private(set) var drives: [Drive] = []

    /// True while the list is being read.
    private(set) var isReading = false

    /// The device currently being mounted or unmounted, if any.
    private(set) var working: String?

    /// The soonest an answer may be shown, so a fast operation is still seen happening.
    ///
    /// Checking a small volume finishes in well under a second, which reads as a button that did
    /// nothing followed by a sheet from nowhere. Nothing is made slower: the work is already done
    /// and only the report waits, so the drive is free again either way.
    static let leastVisible: TimeInterval = 3

    /// When the operation on screen began, or nothing when none is.
    private var startedWork: Date?

    /// The last thing that went wrong, for the panel to show.
    private(set) var problem: String?

    /// What making Windows installation media is doing now, or nothing when none is being made.
    private(set) var mediaProgress: Media.Progress?

    /// Set when somebody asks to stop a build, and read between files by the build itself.
    private let mediaStopped = MediaStopped()

    /// Whether the last failure was the system refusing the app a disk it has not been trusted with.
    private(set) var needsFullDiskAccess = false

    /// Whether the last mount landed somewhere only the extension switch can settle.
    ///
    /// macOS ties the switch to the exact copy of the app it was pressed for, so every update takes
    /// the approval away and hands the extension a disk it cannot write. Nothing says so: the drive
    /// simply stops accepting writes, which is a poor way to find out.
    private(set) var needsExtensionApproval = false

    /// Whether the helper is installed but still waiting to be switched on.
    ///
    /// Shown rather than worked around. The system will not let an app enable its own daemon, so the
    /// only honest thing is to say where the switch is.
    private(set) var needsHelperApproval = false

    /// Whether this store shows volumes it was handed rather than volumes that are attached.
    ///
    /// A screen drawn for review has to look the same on a machine with nothing plugged in, so a
    /// preview store never reads the disks.
    private var isPreview = false

    /// Whether this store shows volumes it was handed rather than volumes that are attached.
    ///
    /// Read by the screens, so that none of them goes to the disks while being drawn for review.
    var isPreviewing: Bool { isPreview }

    /// The drives to mount for writing as soon as they appear, by the key below.
    ///
    /// Per drive rather than one switch for all of them: a person who wants their own stick mounted
    /// without being asked does not thereby want a drive somebody hands them mounted without being
    /// asked, and that is the drive where being asked matters.
    private(set) var mountedOnSight: Set<String> = []

    /// Starts at nothing: a real state here would put advice on screen about a question nobody has
    /// yet put to the system.
    private(set) var module: Module.State = .checking

    /// Volumes already offered, so a refusal is not repeated every time the list is read.
    private var offered: Set<String> = []

    /// Reading happens here, so the interface is never waiting on a subprocess.
    private let queue = DispatchQueue(label: "com.budhilaw.bromo.volumes", qos: .userInitiated)

    /// Its own queue: the two FSKit questions block for up to five seconds each, and behind the
    /// disks that is a menu bar panel empty for ten.
    private let extensionQueue = DispatchQueue(
        label: "com.budhilaw.bromo.extension", qos: .utility)

    /// What is watching for volumes arriving and leaving.
    private var watchers: [NSObjectProtocol] = []

    /// Looks at the mounted NTFS paths every few seconds. The system announces a drive arriving
    /// and leaving, and says nothing when the extension behind a mount dies.
    @ObservationIgnored private var watchdog: Timer?

    /// Something that happened by itself and is worth saying once, shown where reports are shown.
    private(set) var notice: Report?

    /// A store holding volumes that are not attached to anything, for drawing screens.
    ///
    /// Nothing is read and nothing is watched: a preview store is a list and no behaviour, so a
    /// screenshot never depends on what happens to be plugged in.
    init(
        previewing volumes: [Volume], module: Module.State = .ready,
        mountedOnSight: Set<String> = []
    ) {
        self.volumes = volumes
        self.isPreview = true
        self.module = module
        self.mountedOnSight = mountedOnSight
        // Grouped from what it was handed rather than read from the disks, so a screen drawn for
        // review looks the same on a machine with nothing plugged in.
        self.drives = Dictionary(grouping: volumes, by: \.wholeDisk)
            .map { device, volumes in
                let first = volumes[0]
                return Drive(
                    device: device, mediaName: first.mediaName,
                    sizeBytes: volumes.reduce(0) { $0 + $1.sizeBytes },
                    busProtocol: first.busProtocol, smartStatus: first.smartStatus,
                    removable: first.removable, internalBus: first.internalBus,
                    partitionMap: "GUID Partition Map", volumes: volumes)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    init() {
        mountedOnSight = Set(
            UserDefaults.standard.stringArray(forKey: "mountedOnSight") ?? [])

        // Driven by the system rather than by a clock. A timer that reads the disks every few seconds
        // costs several process launches a minute for the whole time the app is open, and still tells
        // you nothing between ticks.
        let centre = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ] {
            watchers.append(
                centre.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.refresh()
                })
        }

        watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.lookForDeadMounts()
        }

        // One read at launch, so the menu bar icon knows whether anything is mounted before the panel
        // is ever opened.
        refresh()
        readModule()
    }

    deinit {
        let centre = NSWorkspace.shared.notificationCenter
        for watcher in watchers {
            centre.removeObserver(watcher)
        }
        watchdog?.invalidate()
    }

    /// Read the list again if a mounted NTFS path has stopped answering or has gone unannounced.
    ///
    /// Opens a directory and nothing else, so it costs no subprocess while nothing is wrong.
    private func lookForDeadMounts() {
        let paths = volumes.filter { $0.isNTFS }.compactMap(\.mountPoint).filter { !$0.isEmpty }
        guard !paths.isEmpty, !isReading, working == nil else { return }
        queue.async { [weak self] in
            guard paths.contains(where: { Mounts.errorReading($0) != nil }) else { return }
            self?.refresh()
        }
    }

    /// Read the list again, off the main thread.
    ///
    /// Every change to observed state is made on a later turn of the main queue, never in the call
    /// itself. A view asking for a refresh as it appears would otherwise change state that the same
    /// update is still reading, which SwiftUI does not tolerate: it aborts the process rather than
    /// draw something inconsistent.
    func refresh(then finished: (() -> Void)? = nil) {
        if isPreview {
            finished?()
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isReading {
                finished?()
                return
            }
            self.isReading = true

            self.queue.async { [weak self] in
                let recovered = self?.clearDeadMounts() ?? []
                // Grouped here rather than where it is assigned: putting volumes under their drives
                // asks the system about every disk, and asking that on the main queue is a
                // subprocess launched inside a view update.
                let grouped = Self.group()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.volumes = Self.listed(in: grouped)
                    self.drives = grouped
                    self.isReading = false
                    if !recovered.isEmpty {
                        self.notice = Report(
                            .attention, "\(recovered.joined(separator: ", ")) was mounted again",
                            "The NTFS extension stopped while the drive was in use. Anything that "
                                + "was being copied at that moment is incomplete and should be "
                                + "copied again.")
                    }
                    self.mountAnythingNew()
                    finished?()
                }
            }
        }
    }

    /// What names a drive across being unplugged and plugged in again.
    ///
    /// Not the device path: a stick is `/dev/disk4` today and `/dev/disk6` tomorrow, so a setting
    /// kept against one would follow whatever is plugged in next. Not the volume name either, which
    /// somebody can change. What is left is what the system reports about the hardware, and two
    /// identical sticks of the same model and size do share a key. Anything better needs a serial
    /// number, and the system will not report one while this app is serving the disk.
    static func remembers(_ volume: Volume) -> String {
        "\(volume.mediaName)|\(volume.sizeBytes)"
    }

    /// Whether this drive is mounted for writing as soon as it appears.
    func mountsOnSight(_ volume: Volume) -> Bool {
        mountedOnSight.contains(Self.remembers(volume))
    }

    /// The file at a volume's root that asks the driver to hold writes back.
    ///
    /// The same name the extension looks for. It lives on the drive rather than in this app's
    /// settings because the two are separate sandboxed processes with nothing shared between them,
    /// and because a statement about how safe a drive is to unplug belongs to that drive.
    static let deferMarker = ".bromo-fast-copying"

    /// Where that file sits on a mounted volume.
    private static func markerPath(on volume: Volume) -> String? {
        guard let point = volume.mountPoint, !point.isEmpty else { return nil }
        return (point as NSString).appendingPathComponent(deferMarker)
    }

    /// Whether this drive has been told to hold writes back.
    func defersWrites(_ volume: Volume) -> Bool {
        guard let path = Self.markerPath(on: volume) else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    /// Ask this drive to hold writes back, or to stop.
    ///
    /// Written to the drive, so it takes effect the next time the drive is mounted rather than in
    /// the middle of whatever is being copied now.
    func setDefersWrites(_ on: Bool, for volume: Volume) {
        guard let path = Self.markerPath(on: volume) else { return }
        let note = Data(
            "Bromo copies to this drive without waiting for each file to reach it.\n".utf8)
        do {
            if on {
                try note.write(to: URL(fileURLWithPath: path))
            } else if FileManager.default.fileExists(atPath: path) {
                try FileManager.default.removeItem(atPath: path)
            }
        } catch {
            problem =
                "That setting could not be written to \(volume.name). The drive has to be mounted "
                + "for writing to change it."
            return
        }
        refresh()
    }

    /// Set whether this drive is mounted for writing as soon as it appears.
    ///
    /// Switching it on mounts the drive now if it is not mounted. The setting says what happens
    /// when the drive is there, and it is there.
    func setMountsOnSight(_ on: Bool, for volume: Volume) {
        if on {
            mountedOnSight.insert(Self.remembers(volume))
        } else {
            mountedOnSight.remove(Self.remembers(volume))
        }
        UserDefaults.standard.set(Array(mountedOnSight), forKey: "mountedOnSight")
        if on, volume.isNTFS, !volume.isMountedByUs {
            offered.insert(volume.device)
            mount(volume)
        }
    }

    /// Asked again rather than once: switching the extension on happens while the app is open.
    func readModule() {
        if isPreview { return }
        extensionQueue.async { [weak self] in
            let state = Module.look()
            DispatchQueue.main.async {
                self?.settle(state)
            }
        }
    }

    /// True once macOS has switched off an extension that was on, which installing a new copy does.
    private(set) var extensionWentOff = false

    private static let extensionWasOnKey = "extensionWasOn"

    /// Take in what the system said, remembering an extension that was on so its going off is news.
    private func settle(_ state: Module.State) {
        module = state
        if state == .ready {
            UserDefaults.standard.set(true, forKey: Self.extensionWasOnKey)
            extensionWentOff = false
            needsExtensionApproval = false
            offSince = nil
        } else if Self.wentOff(state, wasOn: UserDefaults.standard.bool(forKey: Self.extensionWasOnKey)) {
            // Just after an update the system is still registering the new copy and answers that
            // there is no extension. Only an answer that stays the same is believed, and it goes on
            // being asked so the sheet closes itself once the extension is back.
            // Counted in time, not in answers: several things ask at once when the window opens.
            let since = offSince ?? Date()
            offSince = since
            if Date().timeIntervalSince(since) >= Self.offBelievedAfter {
                extensionWentOff = true
                needsExtensionApproval = true
            }
            if !askingAgain {
                askingAgain = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    self?.askingAgain = false
                    self?.readModule()
                }
            }
        }
    }

    private var offSince: Date?
    private var askingAgain = false
    private static let offBelievedAfter: TimeInterval = 30

    /// Whether a state is an extension that used to be on and can be switched back.
    static func wentOff(_ state: Module.State, wasOn: Bool) -> Bool {
        wasOn && (state == .off || state == .unregistered)
    }

    /// The sheet about it has been seen, so it is not raised again for the same switch-off.
    func sawExtensionGoOff() {
        UserDefaults.standard.set(false, forKey: Self.extensionWasOnKey)
        extensionWentOff = false
    }

    /// Put the helper in place, and notice whether it has been allowed to run.
    ///
    /// Registering is asked for once and is cheap to repeat: a helper already registered reports
    /// itself so and nothing happens. What cannot be done from here is approving it, which is the
    /// system's to ask and the person's to answer.
    ///
    /// Just after an update the system refuses with "Operation not permitted" for some seconds while
    /// it takes in the new copy, and then registers the helper without complaint. So a refusal is
    /// asked about again before anybody is told, and what they are told says what it is about.
    func settleHelper(attempt: Int = 1) {
        if isPreview { return }
        if Helper.status == .notRegistered || Helper.status == .notFound {
            if let trouble = Helper.install() {
                if attempt < Self.helperAttempts {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                        self?.settleHelper(attempt: attempt + 1)
                    }
                } else {
                    problem =
                        "macOS would not register Bromo's helper, which checks, repairs and erases "
                        + "drives. Quit Bromo and open it again.\n\n" + trouble
                }
            }
        }
        needsHelperApproval = Helper.status == .requiresApproval
        Watch.install()
    }

    private static let helperAttempts = 5

    /// Open the list where the helper is switched on.
    func showHelperApproval() {
        Helper.showApproval()
    }

    /// Forget a drive that is no longer attached, named by its key.
    func forget(_ key: String) {
        mountedOnSight.remove(key)
        UserDefaults.standard.set(Array(mountedOnSight), forKey: "mountedOnSight")
    }

    /// Force off any mount whose extension died and mount the volume again, naming what came back.
    private func clearDeadMounts() -> [String] {
        Watch.clearDeadMounts().map { device in
            Disks.info(for: device.replacingOccurrences(of: "/dev/", with: ""))?.name ?? device
        }
    }

    /// Read the list without leaving the calling thread, for the command line modes.
    func refreshNow() {
        drives = Self.group()
        volumes = Self.listed(in: drives)
        module = Module.look()
    }

    /// The flat list, taken from the grouped one so a row in the sidebar always has a volume behind it.
    ///
    /// The two are read a moment apart, and a drive still arriving can be in one and not the other.
    private static func listed(in drives: [Drive]) -> [Volume] {
        drives.flatMap(\.volumes)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The drives, each with the volumes its partition table lists.
    private static func group() -> [Drive] {
        Disks.attachedDrives(serving: Mounts.serving())
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: acting on a volume

    /// Mount `volume` for reading and writing, then open it.
    func mount(_ volume: Volume, andOpen: Bool = true, markTried: Bool = true) {
        guard working == nil else { return }
        // Marked here rather than only on the automatic path: a mount by hand that lands read only
        // would otherwise be mounted again by the refresh that follows, clearing what it reported.
        if markTried { markOffered(volume.device) }
        // Said before anything is tried: with the extension off the system's own driver takes the
        // volume read only, which looks like a mount that worked.
        guard module == .ready || module == .checking else {
            problem =
                "Bromo mounts NTFS through its file system extension, and it is not available. "
                + module.reason
            needsExtensionApproval = module.canBeTurnedOn
            return
        }
        // A preview store is a list and no behaviour, the same as a refresh.
        if isPreview { return }
        DispatchQueue.main.async { [weak self] in
            self?.beginWork(volume.device)
            self?.problem = nil
        }

        queue.async { [weak self] in
            let outcome = Driver.mountReadWrite(volume)
            // The system mounts in its own time, so the mount is waited for rather than assumed.
            let landed = outcome.succeeded ? Self.waitForMount(of: volume) : nil
            let point = landed?.path
            DispatchQueue.main.async {
                guard let self else { return }
                self.endWork {
                    if point == nil, !outcome.output.contains("User canceled") {
                        let text = outcome.output.isEmpty ? "The volume did not mount." : outcome.output
                        let said = Self.firstLine(text, whenEmpty: "The volume did not mount.")
                        // The system's words for refusing to start the extension name no cause.
                        self.problem =
                            said.localizedCaseInsensitiveContains("Operation not permitted")
                            ? "macOS would not start Bromo's file system extension for this volume. "
                                + "Try again. If it keeps happening, quit Bromo and open it again.\n\n"
                                + said
                            : said
                        self.needsFullDiskAccess = text.localizedCaseInsensitiveContains("Full Disk Access")
                    }
                    // From the mount itself: a refresh already under way returns on the stale list.
                    if let landed {
                        let by = Mounts.settled(landed.by, at: landed.path)
                        // A drive mounted for reading because of its mark says so where it is shown.
                        if by != .moduleReadOnly,
                            let note = Self.readOnlyNote(for: volume, landed: by)
                        {
                            self.problem = note
                            self.needsExtensionApproval = Self.settledByTheSwitch(by)
                        }
                    }
                    self.refresh {
                        if let point, andOpen {
                            NSWorkspace.shared.open(URL(fileURLWithPath: point))
                        }
                    }
                }
            }
        }
    }

    /// Unmount a volume this app mounted.
    func unmount(_ volume: Volume) {
        guard working == nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.beginWork(volume.device)
            self?.problem = nil
        }

        queue.async { [weak self] in
            let outcome = Driver.unmount(volume)
            DispatchQueue.main.async {
                guard let self else { return }
                self.endWork {
                    // Kept in the offered set rather than removed. Ejecting a volume while mounting
                    // automatically is on would otherwise mount it straight back, and an eject that
                    // undoes itself is worse than no eject at all.
                    self.offered.insert(volume.device)
                    if !outcome.succeeded, !outcome.output.contains("User canceled") {
                        self.problem = Self.firstLine(
                            outcome.output,
                            whenEmpty: "The volume did not eject. Something may still have it open.")
                    }
                    self.refresh()
                }
            }
        }
    }

    /// Open a volume in the Finder.
    func reveal(_ volume: Volume) {
        let point = volume.mountPoint ?? Mounts.mountPoint(forLabel: volume.name)
        NSWorkspace.shared.open(URL(fileURLWithPath: point))
    }

    /// Show that something is happening, and remember when it started.
    private func beginWork(_ what: String) {
        working = what
        startedWork = Date()
    }

    /// Report the result, once what was happening has been on screen long enough to read.
    private func endWork(_ finish: @escaping () -> Void) {
        let shown = startedWork.map { Date().timeIntervalSince($0) } ?? Self.leastVisible
        let left = max(0, Self.leastVisible - shown)
        guard left > 0 else {
            startedWork = nil
            working = nil
            finish()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self] in
            self?.startedWork = nil
            self?.working = nil
            finish()
        }
    }

    /// Check the structure of a volume.
    ///
    /// Says it is working, as the other long operations do. Reading every record on a large volume
    /// takes as long as it takes, and a button that does nothing visible until an answer appears
    /// looks like a button that did nothing.
    func check(_ volume: Volume, then report: @escaping (Report) -> Void) {
        beginWork("Checking \(volume.name)")
        queue.async {
            // A check that comes back with problems has not failed; it has done its job and found
            // something. The tool exits clean or not clean, so the verdict is read from that rather
            // than from the words it printed.
            let found = Report(
                Driver.validate(volume), good: "All good", bad: "Worth a look",
                silence: "No problems were found on \(volume.name).", badly: .attention)
            DispatchQueue.main.async {
                self.endWork { report(found) }
            }
        }
    }

    /// Put right what can be put right on a volume.
    func repair(_ volume: Volume, then report: @escaping (Report) -> Void) {
        beginWork("Repairing \(volume.name)")
        // A volume marked for a check is mounted read only, and that mount is in the way of the
        // repair that would clear the mark. Only a mount nothing here writes through is let go.
        let locked = volume.isReadOnly
        queue.async {
            if locked {
                _ = Disks.unmountDisk(volume.wholeDisk)
                Self.waitForRelease(of: volume)
            }
            // Not a failure when it comes back short: a repair puts right what has one right answer
            // and names what it left, and what it left is for the person to look at.
            let outcome = Driver.repair(volume)
            let done = Report(
                outcome, good: "Repaired", bad: "Worth a look",
                silence: "\(volume.name) was repaired.", badly: .attention)
            DispatchQueue.main.async {
                self.endWork {
                    report(done)
                    // Put back where it was found, and for writing when the mark is gone.
                    if locked {
                        self.mount(volume, andOpen: false, markTried: false)
                    } else {
                        self.refresh()
                    }
                }
            }
        }
    }

    /// Give `volume` a different name.
    func rename(_ volume: Volume, to name: String, then report: @escaping (Report) -> Void) {
        beginWork("Renaming \(volume.name)")
        // The label is written to the raw device, so nothing may be serving the volume while it is
        // written. Bromo is usually the thing serving it, and telling somebody to eject their own
        // drive first is handing them mechanics the app is better placed to do: it put the mount
        // there, it can take it away and put it back. Only a mount this app owns is touched — a
        // volume macOS mounted is left alone, and the refusal below explains itself.
        let ours = volume.isMountedByUs
        queue.async {
            if ours {
                _ = Driver.unmount(volume)
                // Waited for rather than assumed. Renaming into a volume the system has not
                // finished releasing is the write this whole dance exists to avoid.
                Self.waitForUnmount(of: volume)
            }

            let outcome = Driver.rename(volume, to: name)
            let said = Report(
                outcome, good: "Renamed", bad: "The name was not changed",
                silence: "The drive is now called \(name).")

            // Put back the way it was found, whether or not the rename worked. Somebody who was
            // working on a drive should still be working on it afterwards.
            if ours {
                let renamed = outcome.succeeded ? volume.renamed(to: name) : volume
                if Driver.mountReadWrite(renamed).succeeded {
                    _ = Self.waitForMount(of: renamed)
                }
            }

            DispatchQueue.main.async {
                self.endWork {
                    self.refresh()
                    report(said)
                }
            }
        }
    }

    /// Wait for a volume to leave the mount table, for a moment and no longer.
    ///
    /// Unmounting is not synchronous either. A fixed sleep would be too short on a busy drive and
    /// wasted time on every other one, so this asks until the answer changes.
    private static func waitForRelease(of volume: Volume, within seconds: Double = 6) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !Mounts.table().contains(where: { $0.hasPrefix(volume.device + " on ") }) { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    /// Wait until this app is no longer serving `volume`, for a moment and no longer.
    private static func waitForUnmount(of volume: Volume, within seconds: Double = 6) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !Mounts.isServedByUs(volume.mountPoint ?? "") { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    /// Erase `volume` and put a new filesystem on it.
    ///
    /// The list is read again afterwards whatever happened, because a drive that has just been
    /// rewritten has a new name and a new format, and showing the old ones would be showing a drive
    /// that no longer exists.
    func format(
        _ drive: Drive, as filesystem: Erase.Filesystem, label: String,
        then report: @escaping (Report) -> Void
    ) {
        beginWork("Erasing \(drive.name)")
        queue.async {
            let done = Report(
                Driver.format(drive, as: filesystem, label: label), good: "Erased",
                bad: "The drive was not erased",
                silence: "“\(label)” is ready to use, formatted as \(filesystem.name).")
            DispatchQueue.main.async {
                self.endWork {
                    self.forgetOffers()
                    self.refresh()
                    report(done)
                }
            }
        }
    }

    /// Turn `volume` into a drive a PC will boot Windows from.
    ///
    /// The image is attached before this is called, so the sheet can say what it holds and refuse a
    /// drive too small for it before anything is erased. Detaching it is this method's job either
    /// way, because this is where the work ends.
    func createWindowsMedia(
        _ drive: Drive, from source: Media.Source,
        then report: @escaping (Report) -> Void
    ) {
        mediaStopped.reset()
        mediaProgress = Media.Progress(
            step: "Starting", detail: source.name, fraction: 0, stoppable: true)
        beginWork("Making Windows media on \(drive.name)")
        let tool = Driver.executable
        let loader = Media.loaderImage
        let stopped = mediaStopped
        queue.async { [weak self] in
            let outcome = Media.build(
                onto: drive, from: source, tool: tool, loader: loader,
                cancelled: { stopped.isSet },
                report: { progress in
                    DispatchQueue.main.async { self?.mediaProgress = progress }
                })
            Media.detach(source.mountPoint)
            DispatchQueue.main.async {
                guard let self else { return }
                self.mediaProgress = nil
                self.endWork {
                    self.forgetOffers()
                    self.refresh()
                    switch outcome {
                    case .success(let text):
                        report(Report(.good, "Windows media ready", text))
                    case .failure(let failure):
                        if !failure.reason.isEmpty { self.problem = failure.reason }
                    }
                }
            }
        }
    }

    /// Stop a build that is running, between one file and the next.
    func cancelWindowsMedia() {
        mediaStopped.set()
    }

    /// Put a whole drive away, so it can be unplugged safely.
    ///
    /// A volume of ours goes first, through the same unmount as its own Eject.
    func eject(_ drive: Drive) {
        if let served = drive.volumes.first(where: { $0.isMountedByUs }) {
            unmount(served)
            return
        }
        queue.async { [weak self] in
            let gone = Disks.ejectDisk(drive.device)
            DispatchQueue.main.async {
                guard let self else { return }
                if !gone {
                    self.problem = "\(drive.name) did not eject. Something may still have it open."
                }
                self.refresh()
            }
        }
    }

    /// Let go of one volume, leaving the rest of its drive alone.
    func eject(_ volume: Volume) {
        if volume.isMountedByUs {
            unmount(volume)
            return
        }
        queue.async { [weak self] in
            let gone = Disks.unmountVolume(volume.device)
            DispatchQueue.main.async {
                guard let self else { return }
                if !gone {
                    self.problem = "\(volume.name) did not eject. Something may still have it open."
                }
                self.refresh()
            }
        }
    }

    /// Forget which volumes have been offered, so the next read offers them again.
    func forgetOffers() {
        offered.removeAll()
    }

    /// The first volume the automatic path should take, or nothing.
    func nextToMountOnSight() -> Volume? {
        volumes.first { volume in
            volume.isNTFS && !volume.isMountedByUs && mountsOnSight(volume)
                && !offered.contains(volume.device)
        }
    }

    /// Note that a device has been tried, so the automatic path does not try it again.
    func markOffered(_ device: String) {
        offered.insert(device)
    }

    /// Whether a device has been tried already.
    func wasOffered(_ device: String) -> Bool {
        offered.contains(device)
    }

    /// Mount the first volume that is not already writable.
    private func mountAnythingNew() {
        guard let volume = nextToMountOnSight() else { return }
        mount(volume)
    }

    /// Wait for a mount to appear, and say where.
    private static func waitForMount(of volume: Volume, seconds: Double = 10)
        -> (path: String, by: Served)?
    {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let found = Self.landed(
                device: volume.device,
                table: Mounts.table(), moduleIsRunning: Mounts.moduleIsRunning())
            {
                return found
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    /// What to say about a mount that asked for writing and did not get it.
    ///
    /// Only the system's driver is ever named, because only that one is ever known. Where it cannot
    /// be named, the two things that actually cause it are, because a person holding a drive that
    /// will not accept writes needs something to do rather than to be told the app is unsure.
    static func readOnlyNote(for volume: Volume, landed by: Served) -> String? {
        switch by {
        case .module, .nothing:
            nil
        case .moduleReadOnly:
            "\(volume.name) was unplugged without being ejected, so it is mounted read only. "
                + "The files on it can be copied off as it is. Repair checks the drive and mounts "
                + "it for writing again."
        case .system:
            "macOS mounted \(volume.name) read only with its own driver. The extension did not take "
                + "this volume."
        case .unattributableNTFS:
            "\(volume.name) mounted read only, and Bromo cannot tell which driver took it. Two "
                + "things cause this. The drive may have been unplugged without being ejected, here "
                + "or on Windows, which marks it for a check: Repair runs that check and mounts the "
                + "drive for writing again. Or macOS may "
                + "need the extension approved again, which it does every time Bromo is updated: "
                + "switch the NTFS extension off and back on, then plug the drive in again."
        }
    }

    /// Whether a note is one the extension switch can settle, so the offer to open it is made only
    /// where pressing it could help.
    static func settledByTheSwitch(_ by: Served) -> Bool {
        by == .unattributableNTFS
    }

    /// Where a mount of `device` has landed and what serves it, given the mount table as it stands.
    ///
    /// Satisfied by any mount of the device, never only by one of ours: the extension can lose a
    /// probe it was meant to win, and a volume that mounted read only has still mounted.
    static func landed(device: String, table: [String], moduleIsRunning: Bool)
        -> (path: String, by: Served)?
    {
        Mounts.mount(ofDevice: device, in: table, moduleIsRunning: moduleIsRunning)
    }

    /// What to show when something failed.
    ///
    /// Not the first line: the first line of a sequence of commands is whatever the first one said,
    /// which is usually a success message, and the failure is further down.
    private static func firstLine(_ text: String, whenEmpty: String) -> String {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return whenEmpty }
        let lines = text.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        if lines.isEmpty { return text }
        // A message about unmounting succeeded is the step before the one that failed, never the
        // reason, so it is not what gets shown. Anything else is kept exactly as it came: a message
        // trimmed down to something tidy is a message that cannot be acted on.
        let interesting = lines.filter { !$0.localizedCaseInsensitiveContains("was successful") }
        return (interesting.isEmpty ? lines : interesting).suffix(4).joined(separator: "\n")
    }

    /// Dismiss whatever went wrong.
    func clearProblem() {
        problem = nil
        needsFullDiskAccess = false
        needsExtensionApproval = false
    }

    /// Open the part of System Settings that grants an app access to the whole disk.
    func openFullDiskAccessSettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        if let url {
            NSWorkspace.shared.open(url)
        }
    }
}

/// A flag one queue sets and another reads, which is the whole of stopping a build.
///
/// Observed state cannot be read from the background queue the build runs on, and a build that
/// asked the main queue whether to stop would wait on the queue drawing its own progress.
final class MediaStopped: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    /// Whether somebody has asked for the build to stop.
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// Ask for the build to stop.
    func set() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    /// Clear the flag before a new build.
    func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }
}
