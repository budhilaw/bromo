// First Aid and Erase, as Disk Utility asks for them.

import FSKit
import Foundation
import NTFSVolume

/// What this module needs of the storage FSKit hands it.
///
/// FSKit's own resource cannot be made outside FSKit, so every decision this module takes about one
/// would otherwise be a decision no test can reach.
protocol DiskResource: AnyObject {
    /// The BSD name, which is what identifies the disk.
    var bsdName: String { get }
    /// Bytes in one addressable block.
    var blockSize: UInt64 { get }
    /// Blocks the disk holds.
    var blockCount: UInt64 { get }
    /// Whether the resource has been disconnected from the disk behind it.
    var isRevoked: Bool { get }
    /// Whether the disk may be written at all.
    var isWritable: Bool { get }

    func read(
        into buffer: UnsafeMutableRawBufferPointer, startingAt offset: off_t, length: Int
    ) throws -> Int
    func write(
        from buffer: UnsafeRawBufferPointer, startingAt offset: off_t, length: Int
    ) throws -> Int
}

extension FSBlockDeviceResource: DiskResource {}

/// Why a maintenance operation may not run: the number the client acts on, and the sentence a
/// person reads.
struct MaintenanceRefusal: Error, Equatable {
    /// The errno, positive, as `fs_errorForPOSIXError` takes it.
    let code: Int32

    /// What to say on the task's log, which is where the person watching finds out why.
    let reason: String
}

/// Which disks this module has been shown, and whether one of them may be checked or erased.
///
/// FSKit names no resource in `startCheck` or `startFormat`, so the only answer available is the
/// resource the module was handed earlier. That is a weak answer: probing is the most speculative
/// thing the system does, every module being asked about every disk, so "the last one handed over"
/// is not on its own a disk to erase. An erase is irreversible and takes the whole of a disk, so
/// ambiguity is refused rather than guessed: a module that has been shown two disks says which two
/// and does nothing. The cost is a person who has to detach the other disk and try again; the
/// opposite mistake costs them a disk.
///
/// A disk the probe did not recognise is still a disk this module was shown, because erasing a
/// volume that is not NTFS yet is the whole point of Erase.
struct Custody: Equatable {
    /// One disk, in the terms FSKit gives for one.
    struct Identity: Hashable, CustomStringConvertible {
        /// The BSD name, which is what a person sees in Disk Utility.
        let name: String
        /// Bytes in one addressable block.
        let blockSize: UInt64
        /// Blocks the disk holds.
        let blockCount: UInt64

        init(name: String, blockSize: UInt64, blockCount: UInt64) {
            self.name = name
            self.blockSize = blockSize
            self.blockCount = blockCount
        }

        /// How many bytes the disk holds, which is the extent a format is given.
        var bytes: UInt64 { blockSize * blockCount }

        var description: String { "\(name), \(bytes) bytes" }

        /// Which disk this is, by the BSD name FSKit calls a resource's fundamental identifier: the
        /// geometry beside it is an ioctl's answer, and two resources for one disk can differ in it.
        static func == (left: Identity, right: Identity) -> Bool {
            left.name == right.name
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(name)
        }

        /// Whether the disk still reports the extent a format is about to write to.
        func reportsSameAs(_ other: Identity) -> Bool {
            name == other.name && blockSize == other.blockSize && blockCount == other.blockCount
        }
    }

    /// Every distinct disk shown to this module since it last forgot them.
    private(set) var shown: [Identity] = []

    /// The disks this module has a volume open on.
    ///
    /// A set rather than one disk, because a module with two NTFS drives attached has a volume open
    /// on each: a single slot cannot represent that, and one that tried would refuse to mount the
    /// second drive at all.
    private(set) var open: Set<Identity> = []

    /// The disks a maintenance operation is running on.
    ///
    /// Per disk for the same reason `open` is: work inside one drive is no reason to refuse a mount
    /// of another, and one flag for the instance would refuse it for as long as the work ran.
    private(set) var working: Set<Identity> = []

    /// Note a disk FSKit handed over, whatever it handed it over for.
    mutating func show(_ disk: Identity) {
        // The latest answer wins: a probe that reported a degraded extent would otherwise be the
        // extent every later erase of that disk was measured against, and refused against.
        if let at = shown.firstIndex(of: disk) {
            shown[at] = disk
        } else {
            shown.append(disk)
        }
    }

    /// Take this disk for a volume about to be opened on it, unless something else is inside it.
    ///
    /// The exclusion runs both ways. `begin` refuses a disk a volume of ours is open on, and this
    /// refuses to open one on a disk a check or an erase is inside. Neither side may assume the
    /// other came first: which order FSKit calls in is exactly what this module cannot prove.
    ///
    /// A second volume on a disk one is already open on is refused rather than counted, for the
    /// same reason: it is not something this module does, and a claim taken twice and given back
    /// once is a disk that reads as free while a volume is still live on it.
    mutating func opening(_ disk: Identity) throws {
        // Shown before either refusal, and whichever way this goes: a disk offered for a load that
        // was turned down is still a disk this module was offered, and it is what it was offered
        // that the ambiguity rule counts. Counting only the loads that succeeded would let an erase
        // proceed on one disk while another had been put in front of the module and forgotten.
        show(disk)
        guard !working.contains(disk) else {
            throw MaintenanceRefusal(
                code: EBUSY,
                reason: """
                    a check or an erase is inside \(disk); it has to finish before a volume can be \
                    opened on it
                    """)
        }
        guard !open.contains(disk) else {
            throw MaintenanceRefusal(
                code: EBUSY, reason: "a volume of ours is already open on \(disk)")
        }
        open.insert(disk)
    }

    /// Note that no volume is open on this disk after all, which a load that failed leaves behind.
    ///
    /// Keyed by disk, so giving one back says nothing about any other: the volume open on a second
    /// drive is not something a failed load on the first has any business releasing.
    mutating func closed(_ disk: Identity) {
        open.remove(disk)
    }

    /// Forget this disk, which is what unloading one means: nothing held of it is true any more.
    ///
    /// Keyed by disk, and this is the keying that matters most. Forgetting every disk at an unload
    /// was safe only while one volume could exist at a time: with two drives mounted it would take
    /// the claim off the drive that is still mounted, and the erase that followed would write over
    /// a volume FSKit still holds live.
    mutating func forget(named name: String) {
        open = open.filter { $0.name != name }
        // Nothing else ever takes a probed disk out of the list, so an unload takes the ones this
        // module holds nothing on with it, or the ambiguity they cause could never be cleared.
        shown.removeAll { $0.name == name || (!open.contains($0) && !working.contains($0)) }
    }

    /// Take the one disk a maintenance operation may act on, or say why there is not one.
    ///
    /// `writing` is what a format does and what a check does when it was asked to mend. A check
    /// that only reports opens the disk read-only and can damage nothing on it, so it is allowed
    /// while a volume is mounted: refusing it would defeat First Aid in the order Disk Utility is
    /// most likely to ask in, which is on a volume somebody is looking at.
    mutating func begin(writing: Bool) throws -> Identity {
        guard let only = shown.first else {
            throw MaintenanceRefusal(
                code: ENXIO, reason: "this module has not been handed a disk to work on")
        }
        guard shown.count == 1 else {
            let names = shown.map(\.description).joined(separator: "; ")
            throw MaintenanceRefusal(
                code: ENODEV,
                reason: """
                    this module has been shown more than one disk (\(names)) and was not told which \
                    of them this is for; detach the others and try again
                    """)
        }
        // Writing rests on nothing else being inside this disk, and a volume of ours open on it
        // holds caches above whatever this would write. On this disk: a volume open on another
        // drive is no reason to refuse work on this one.
        guard !working.contains(only) else {
            throw MaintenanceRefusal(
                code: EBUSY, reason: "a check or an erase is already inside \(only)")
        }
        guard !writing || !open.contains(only) else {
            throw MaintenanceRefusal(
                code: EBUSY,
                reason: "\(only) is loaded as a volume here; eject it and try again")
        }
        working.insert(only)
        return only
    }

    /// Give this disk back, whether the operation finished or failed.
    mutating func end(_ disk: Identity) {
        working.remove(disk)
    }

    /// The caveat a check of this disk has to carry, if it has one.
    ///
    /// Only a check that reports can run beside a volume of ours, and only it has anything to
    /// qualify: what it reads is the disk, which can be behind what that volume holds in memory.
    /// Decided here, where it is a question about what this module is holding, rather than in the
    /// glue that calls FSKit — which is the only place a test could not follow it to.
    func caveat(for disk: Identity, writing: Bool) -> MountedCaveat? {
        guard !writing, open.contains(disk) else {
            return nil
        }
        return MountedCaveat(disk)
    }
}

/// What to say about a check that ran beside a mounted volume, at the start and again at the end.
///
/// The consequence rather than the mechanism. "This reads the disk rather than what is in memory"
/// is true and leaves a person no better off in front of a red verdict; what they need is that the
/// complaint may be about nothing, and what to do before believing it. Said twice because the
/// result is what Disk Utility surfaces, and the log above it is something a person may never open.
struct MountedCaveat {
    /// Said before the check starts.
    let opening: String

    /// Said again beside the verdict, whichever way it went.
    let verdict: String

    init(_ disk: Custody.Identity) {
        opening = """
            \(disk) is mounted here: a volume being written to now can look inconsistent from the \
            disk, so eject it and check again before believing a complaint
            """
        verdict = """
            this ran while \(disk) was mounted, so eject it and check again before acting on what \
            it says
            """
    }
}

/// How a maintenance operation ended, as the one value both the log and the client are answered from.
///
/// A value rather than four arms that each decide for themselves what to say and what to return,
/// because what a person is told and what Disk Utility is told have to agree about the same ending.
enum Ending {
    /// It worked.
    case done
    /// This module refused it, with the sentence and the number already decided.
    case refused(MaintenanceRefusal)
    /// The library refused it, having already reported the reason as the last line it said.
    case failed(NTFSError)
    /// Something else went wrong, which only its own description says anything about.
    case unknown(any Error)
}

/// What the first sector says is on a disk, in the words a person would use for it.
///
/// Read again immediately before a format writes, so what is about to be destroyed is asserted
/// rather than described afterwards from what the module happens to remember.
func whatASectorHolds(_ sector: [UInt8]) -> String {
    guard sector.count >= 512 else {
        return "too little to say what is on it"
    }
    if Array(sector[3..<11]) == Array("NTFS    ".utf8) {
        return "an NTFS volume"
    }
    if sector.allSatisfy({ $0 == 0 }) {
        return "nothing"
    }
    if sector[510] == 0x55 && sector[511] == 0xAA {
        return "a volume or a partition table this module does not recognise"
    }
    return "data this module does not recognise"
}

/// The short options a task was given, as the letters and the values that follow them.
///
/// FSKit hands a task its options the way a command line tool is handed its arguments, so they are
/// read the way `getopt` reads them: letters may be bunched behind one dash, and a letter that takes
/// a value takes the rest of its own argument or the whole of the one after it. A long option is
/// left alone, since neither syntax this module declares has one.
struct ShortOptions: Equatable {
    /// The letters given with no value.
    private(set) var flags: Set<Character> = []

    /// The letters given with one, whether it was joined to the letter or followed it.
    private(set) var values: [Character: String] = [:]

    init(_ arguments: [String], taking: Set<Character> = []) {
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            guard argument.hasPrefix("-"), !argument.hasPrefix("--"), argument.count > 1 else {
                continue
            }
            var letters = argument.dropFirst()
            while let letter = letters.popFirst() {
                guard taking.contains(letter) else {
                    flags.insert(letter)
                    continue
                }
                let joined = String(letters)
                letters = ""
                values[letter] = joined.isEmpty ? (rest.popFirst() ?? "") : joined
            }
        }
    }
}

/// What a check was asked to do, read from the `ynqf` syntax the Info.plist declares.
struct CheckRequest: Equatable {
    /// What the library is asked for.
    let options: NTFSCheckOptions

    init(_ arguments: [String]) {
        let given = ShortOptions(arguments)
        var options: NTFSCheckOptions = []
        // A repair is what `-y` asks for and what `-n` forbids, and a check given neither only
        // reports: writing to somebody's volume because nobody said not to is not a default to take.
        if given.flags.contains("y") && !given.flags.contains("n") {
            options.insert(.repair)
        }
        if given.flags.contains("q") {
            options.insert(.quick)
        }
        // Force stands for mending a volume Windows marked, which is the one repair this module
        // cannot make safely: the log may hold changes it has no way to replay.
        if given.flags.contains("f") {
            options.insert(.force)
        }
        self.options = options
    }
}

/// What a format was asked to make, read from the `v:c:` syntax the Info.plist declares.
struct FormatRequest: Equatable {
    /// The name the volume is given, which Disk Utility passes as `-v`.
    let label: String

    /// Bytes in one cluster, or the default, which Disk Utility passes as `-c`.
    let clusterSize: UInt32

    /// What a volume is called when the erase named nothing.
    static let unnamed = "NTFS"

    init(_ arguments: [String]) throws {
        let given = ShortOptions(arguments, taking: ["v", "c"])
        let name = given.values["v"] ?? ""
        label = name.isEmpty ? Self.unnamed : name
        guard let asked = given.values["c"] else {
            clusterSize = NTFSMaintenance.defaultClusterSize
            return
        }
        guard let size = UInt32(asked), size > 0 else {
            throw MaintenanceRefusal(
                code: EINVAL, reason: "a cluster size is a number of bytes, and \(asked) is not")
        }
        clusterSize = size
    }
}

extension BromoFileSystem: FSManageableResourceMaintenanceOperations {
    /// How long cancelling waits for work that cannot be abandoned.
    ///
    /// A check or a format cannot be torn down partway: what would be left is a volume half written.
    /// So cancelling waits for the work rather than stopping it. Waiting for ever would hold
    /// whichever thread FSKit calls the handler on, so the wait gives up after this and says so.
    ///
    /// Giving up is not free. FSKit logs the error it is handed and then terminates all activity in
    /// the container, so a format still running when the wait expires is the half-written volume
    /// this design exists to avoid: the bound trades a certain hang for an unlikely tear-down.
    private static var cancelWait: DispatchTimeInterval { .seconds(120) }

    func startCheck(task: FSTask, options: FSTaskOptions) throws -> Progress {
        let asked = CheckRequest(options.taskOptions)
        let mending = asked.options.contains(.repair)
        // The claim answers what to say as well as what may be worked on, under one hold of the
        // lock: what this module has open on the disk is the same question in both cases.
        let (resource, disk, caveat) = try refusing(task) {
            try takeForMaintenance(writing: mending)
        }
        let progress = Progress()
        perform(
            on: resource, disk: disk, doing: "checking", caveat: caveat, task: task,
            progress: progress
        ) {
            device, stepped, said in
            try NTFSMaintenance.check(
                device, options: asked.options, progress: stepped, report: said)
        }
        return progress
    }

    func startFormat(task: FSTask, options: FSTaskOptions) throws -> Progress {
        let asked = try refusing(task) { try FormatRequest(options.taskOptions) }
        let (resource, disk, caveat) = try refusing(task) { try takeForMaintenance(writing: true) }
        let progress = Progress()
        perform(
            on: resource, disk: disk, doing: "erasing", caveat: caveat, task: task,
            progress: progress
        ) {
            device, stepped, said in
            // The extent is the disk's own, and every byte the format writes is held inside it.
            try NTFSMaintenance.format(
                device, bytes: disk.bytes, sectorSize: UInt32(clamping: disk.blockSize),
                label: asked.label, clusterSize: asked.clusterSize, progress: stepped, report: said)
        }
        return progress
    }

    /// Run `work`, saying on the task's log why it would not start and giving the client the number.
    private func refusing<T>(_ task: FSTask, _ work: () throws -> T) throws -> T {
        do {
            return try work()
        } catch let refusal as MaintenanceRefusal {
            task.logMessage(refusal.reason)
            throw fs_errorForPOSIXError(refusal.code)
        }
    }

    /// Run `work` off this thread against `resource`, telling the task how far it got and how it ended.
    ///
    /// The volume lock plays no part here. An operation that writes owns the whole disk, since
    /// `takeForMaintenance` refuses one while a volume of ours is open on it, and a check that only
    /// reports opens the disk read-only beside that volume; either way nothing here waits on the
    /// volume, which is why the work may be taken off the calling thread at all. One operation runs
    /// at a time, because two writers over one disk is the same defect as a mounted volume under one.
    private func perform(
        on resource: DiskResource,
        disk: Custody.Identity,
        doing: String,
        caveat: MountedCaveat?,
        task: FSTask,
        progress: Progress,
        _ work: @escaping (
            BlockDevice, @escaping (UInt64, UInt64) -> Void, @escaping (String) -> Void
        ) throws -> Void
    ) {
        let group = DispatchGroup()
        group.enter()
        // Cancelling arrived after this module's oldest system, which is simply not offered one.
        if #available(macOS 26.0, *) {
            task.cancellationHandler = {
                guard group.wait(timeout: .now() + Self.cancelWait) == .success else {
                    task.logMessage(
                        """
                        this could not be stopped and is still running on \(disk); it has to \
                        finish on its own
                        """)
                    return fs_errorForPOSIXError(EBUSY) as NSError
                }
                return nil
            }
        }
        DispatchQueue.global().async {
            defer {
                self.releaseMaintenance(disk)
                group.leave()
            }
            let said: (String) -> Void = { line in task.logMessage(line) }
            // The one place an ending reaches a person and the client, so that what they are told
            // cannot come apart. What to say about each ending is decided in `lastLines`.
            let finish: (Ending) -> Void = { ending in
                Self.lastLines(ending, caveat: caveat).forEach(said)
                task.didComplete(error: Self.outcome(ending))
            }
            do {
                try Self.confirm(resource, is: disk)
                // Named and read again here, because FSKit says which disk this is for by having
                // handed it over earlier rather than by naming it now: the log is where a person
                // sees which disk was taken, and what was on it, while it is still there.
                Self.firstLines(
                    doing, disk, holding: whatASectorHolds(try Self.firstSector(of: resource)),
                    caveat: caveat
                ).forEach(said)
                try work(
                    BlockDevice(resource: resource),
                    { done, total in
                        progress.totalUnitCount = Int64(clamping: total)
                        progress.completedUnitCount = Int64(clamping: done)
                    },
                    said)
                finish(.done)
            } catch {
                finish(Self.ending(of: error))
            }
        }
    }

    /// What an operation says before it starts: the disk it has taken and what is on it, and what a
    /// check running beside a mounted volume is worth.
    static func firstLines(
        _ doing: String, _ disk: Custody.Identity, holding: String, caveat: MountedCaveat?
    ) -> [String] {
        var lines = ["\(doing) \(disk): \(holding)"]
        if let caveat {
            lines.append(caveat.opening)
        }
        return lines
    }

    /// What it says at the end: why it ended that way when that needs saying, and then the caveat.
    ///
    /// Both of these are out here rather than inside the operation's own closure because what a
    /// person is told is the whole of what makes a complaint from a mounted disk readable, and
    /// nothing that only FSKit can call is something a test can hold to it. What is left inside is
    /// two lines that hand these to the log.
    static func lastLines(_ ending: Ending, caveat: MountedCaveat?) -> [String] {
        var lines: [String] = []
        switch ending {
        case .done, .failed:
            // A failure from the library has already said why, as the last line it reported.
            break
        case .refused(let refusal):
            lines.append(refusal.reason)
        case .unknown(let error):
            lines.append("\(error)")
        }
        if let caveat {
            lines.append(caveat.verdict)
        }
        return lines
    }

    /// Which ending a failure is, which is what decides both what is said and what the client gets.
    ///
    /// Out here because the mapping is the whole of the difference between a refusal this module
    /// made and one the library made, and a `catch` inside the operation's closure is not something
    /// a test can reach.
    static func ending(of error: any Error) -> Ending {
        switch error {
        case let refusal as MaintenanceRefusal:
            .refused(refusal)
        case let refusal as NTFSError:
            .failed(refusal)
        default:
            .unknown(error)
        }
    }

    /// What the client is given for an ending, which is a number it can act on or nothing at all.
    static func outcome(_ ending: Ending) -> (any Error)? {
        switch ending {
        case .done:
            nil
        case .refused(let refusal):
            fs_errorForPOSIXError(refusal.code)
        case .failed(let refusal):
            fs_errorForPOSIXError(refusal.errnoCode)
        case .unknown:
            fs_errorForPOSIXError(EIO)
        }
    }

    /// Refuse a disk that is no longer the one this module was handed, before anything is written.
    static func confirm(_ resource: DiskResource, is disk: Custody.Identity) throws {
        guard !resource.isRevoked else {
            throw MaintenanceRefusal(
                code: ENXIO, reason: "\(disk) has been taken away from this module")
        }
        guard Custody.Identity(resource).reportsSameAs(disk) else {
            throw MaintenanceRefusal(
                code: ENXIO,
                reason: "the disk this module holds is \(Custody.Identity(resource)), not \(disk)")
        }
    }

    /// Read the first sector, which is what says whether anything is there to be destroyed.
    static func firstSector(of resource: DiskResource) throws -> [UInt8] {
        var sector = [UInt8](repeating: 0, count: 512)
        _ = try sector.withUnsafeMutableBytes { buffer in
            try resource.read(into: buffer, startingAt: 0, length: 512)
        }
        return sector
    }
}
