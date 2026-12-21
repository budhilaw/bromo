// The extension's volume against a real NTFS image, driven the way FSKit drives it.
//
// Nothing here goes near a drive: the image is one this workspace formatted and every write lands
// in that file. FSKit's own packer and data buffer cannot be made outside the framework, so the two
// calls that take one are driven through the seams the volume names for them; everything else is
// called exactly as FSKit calls it, reply handler and all.

import FSKit
import Foundation
import NTFSVolume

/// A formatted image as storage, which is the same file the extension would see as a device.
final class FileDevice: NTFSDevice {
    private let descriptor: Int32

    init(path: String) throws {
        descriptor = open(path, O_RDWR)
        guard descriptor >= 0 else {
            throw NTFSError.refused(NTFSErrno.io, "the image could not be opened")
        }
    }

    deinit {
        close(descriptor)
    }

    func readBytes(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws {
        let got = pread(descriptor, buffer.baseAddress, buffer.count, off_t(offset))
        guard got == buffer.count else {
            throw NTFSError.refused(NTFSErrno.io, "the image gave back fewer bytes than were asked of it")
        }
    }

    func writeBytes(at offset: UInt64, from buffer: UnsafeRawBufferPointer) throws {
        let put = pwrite(descriptor, buffer.baseAddress, buffer.count, off_t(offset))
        guard put == buffer.count else {
            throw NTFSError.refused(NTFSErrno.io, "the image took fewer bytes than were given to it")
        }
    }
}

/// A packer that writes down what it was given and can be told to refuse after so many entries.
final class RecordingPacker: EntryPacker {
    /// One entry as it was packed.
    struct Packed {
        let name: String
        let type: FSItem.ItemType
        let id: UInt64
        let nextCookie: UInt64
        let attributes: FSItem.Attributes?
    }

    private(set) var packed: [Packed] = []
    private let limit: Int

    init(limit: Int = .max) {
        self.limit = limit
    }

    var names: [String] { packed.map(\.name) }

    func pack(
        name: FSFileName,
        type: FSItem.ItemType,
        id: FSItem.Identifier,
        nextCookie: FSDirectoryCookie,
        attributes: FSItem.Attributes?
    ) -> Bool {
        guard packed.count < limit else {
            return false
        }
        packed.append(
            Packed(
                name: name.string ?? "", type: type, id: id.rawValue,
                nextCookie: nextCookie.rawValue, attributes: attributes))
        return packed.count < limit
    }
}

/// A disk FSKit never handed over, so that what this module decides about one can be driven.
final class FakeDisk: DiskResource {
    let bsdName: String
    let blockSize: UInt64
    let blockCount: UInt64
    var isRevoked = false
    var isWritable = true
    private var bytes: [UInt8]

    init(_ bsdName: String, blockSize: UInt64 = 512, blockCount: UInt64 = 8) {
        self.bsdName = bsdName
        self.blockSize = blockSize
        self.blockCount = blockCount
        bytes = [UInt8](repeating: 0, count: Int(blockSize * blockCount))
    }

    /// Put `content` at the start, which is how a disk is given something to be recognised as.
    func holding(_ content: [UInt8]) -> FakeDisk {
        bytes.replaceSubrange(0 ..< content.count, with: content)
        return self
    }

    func read(
        into buffer: UnsafeMutableRawBufferPointer, startingAt offset: off_t, length: Int
    ) throws -> Int {
        let at = Int(offset)
        guard at >= 0, at + length <= bytes.count else {
            throw NTFSError.refused(NTFSErrno.io, "the request runs past the end of the disk")
        }
        bytes.withUnsafeBytes { source in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: source[at ..< at + length]))
        }
        return length
    }

    func write(
        from buffer: UnsafeRawBufferPointer, startingAt offset: off_t, length: Int
    ) throws -> Int {
        let at = Int(offset)
        guard at >= 0, at + length <= bytes.count else {
            throw NTFSError.refused(NTFSErrno.io, "the request runs past the end of the disk")
        }
        bytes.withUnsafeMutableBytes { destination in
            UnsafeMutableRawBufferPointer(rebasing: destination[at ..< at + length])
                .copyMemory(from: UnsafeRawBufferPointer(rebasing: buffer[0 ..< length]))
        }
        return length
    }
}

/// What went wrong, collected so one run says everything rather than only the first thing.
enum Report {
    nonisolated(unsafe) static var failures: [String] = []

    /// Checks made, printed at the end so a run that quietly stopped early cannot read as a pass.
    nonisolated(unsafe) static var checks = 0

    static func expect(_ held: Bool, _ what: String) {
        checks += 1
        if !held {
            failures.append(what)
        }
    }

    static func same<T: Equatable>(_ got: T, _ wanted: T, _ what: String) {
        checks += 1
        if got != wanted {
            failures.append("\(what): got \(got), wanted \(wanted)")
        }
    }
}

/// Run a reply handler taking a value and an error as the call it stands for.
///
/// Every operation this volume implements answers before it returns, so what a test needs of a
/// reply handler is the value it was given or the error it was given instead.
func answer<T>(_ call: (@escaping (T?, (any Error)?) -> Void) -> Void) throws -> T {
    var value: T?
    var failure: (any Error)?
    call { got, error in
        value = got
        failure = error
    }
    if let failure {
        throw failure
    }
    guard let value else {
        throw NTFSError.refused(NTFSErrno.io, "the call answered with neither a value nor an error")
    }
    return value
}

/// The same, for the operations that answer with a value, a name and an error.
func answer<T, U>(_ call: (@escaping (T?, U?, (any Error)?) -> Void) -> Void) throws -> (T, U) {
    var value: T?
    var second: U?
    var failure: (any Error)?
    call { got, also, error in
        value = got
        second = also
        failure = error
    }
    if let failure {
        throw failure
    }
    guard let value, let second else {
        throw NTFSError.refused(NTFSErrno.io, "the call answered with neither a value nor an error")
    }
    return (value, second)
}

/// The same, for the operations that answer with nothing but whether they failed.
func done(_ call: (@escaping ((any Error)?) -> Void) -> Void) throws {
    var failure: (any Error)?
    call { error in failure = error }
    if let failure {
        throw failure
    }
}

/// The errno a call refused with, or zero when it did not refuse at all.
///
/// A code rather than a boolean, because every refusal below has one right answer and a test that
/// only asked whether something failed would pass on the wrong one.
func refused(_ call: (@escaping ((any Error)?) -> Void) -> Void) -> Int32 {
    var code: Int32 = 0
    call { error in code = Int32((error as? NSError)?.code ?? 0) }
    return code
}

/// The same, for a call that answers with a value beside whether it failed.
func refused<T>(_ call: (@escaping (T?, (any Error)?) -> Void) -> Void) -> Int32 {
    var code: Int32 = 0
    call { _, error in code = Int32((error as? NSError)?.code ?? 0) }
    return code
}

@main
enum VolumeTests {
    /// How many checks a whole run makes, raised deliberately whenever one is added.
    static let expectedChecks = 267

    static func main() {
        guard let image = ProcessInfo.processInfo.environment["BROMO_TEST_IMAGE"] else {
            print("BROMO_TEST_IMAGE names the formatted image to test against")
            exit(2)
        }
        do {
            // In a scope of its own: a volume open for writing is marked as such on the disk until
            // it is closed, and the check after this opens the same image again.
            do {
                let device = try FileDevice(path: image)
                let library = try NTFSVolume(device: device)
                let volume = BromoVolume(
                    volume: library, identifier: FSVolume.Identifier(uuid: UUID()), name: "TEST",
                    writable: true)
                try run(volume, library)
                volume.unmount {}
            }
            try aVolumeThatCannotBeWrittenSaysSoAtTheOpen(image)
        } catch {
            Report.failures.append("the volume refused a call the test expected to work: \(error)")
        }
        timesSurviveTheTrip()
        itemsAreOnePerRecord()
        maintenanceIsAskedForWhatTheOptionsSay()
        maintenanceActsOnlyOnADiskItCanName()
        aModuleHandedNothingMaintainsNothing()
        twoDisksAreTwoDisks()
        aCheckOnAMountedDiskSaysWhatItsAnswerIsWorth()
        theModuleDecidesAboutTheDiskItHolds()
        theExtensionHandsOutTheOneModule()
        aVolumeIsShownUnderItsOwnName(image)
        aSectorSaysWhatIsOnTheDiskBeforeItGoes(image)
        // The number below is quoted by the gate, so it has to be checked rather than printed: one
        // `do` wraps the whole of `run`, and a block that stops early prints a smaller number and
        // would otherwise still exit zero.
        if Report.checks != expectedChecks {
            Report.failures.append(
                "\(Report.checks) checks ran, not the \(expectedChecks) this suite holds")
        }
        for failure in Report.failures {
            print("  \(failure)")
        }
        print(
            Report.failures.isEmpty
                ? "\(Report.checks) checks passed"
                : "\(Report.failures.count) of \(Report.checks) checks failed")
        exit(Report.failures.isEmpty ? 0 : 1)
    }

    /// Everything that needs a volume, in the order FSKit would ask for it.
    static func run(_ volume: BromoVolume, _ library: NTFSVolume) throws {
        let root = try volume.activate()
        Report.same(root.id, 2, "the root is the item id FSKit reserves for it")
        Report.same(root.parent, 1, "the root's parent is the id FSKit reserves for one")
        Report.expect(try volume.activate() === root, "activating twice gives back the one root")

        let rootAttributes = try answer { reply in
            volume.getAttributes(wanting([.type, .fileID]), of: root, replyHandler: reply)
        }
        Report.same(rootAttributes.type, .directory, "the root is a directory")
        Report.same(rootAttributes.fileID.rawValue, 2, "the root reports the id it was given as")

        try statisticsDescribeTheVolume(volume)
        let file = try contentSurvivesAWrite(volume, root)
        try aFileCostsWhatItOccupiesRatherThanWhatItClaims(volume, root)
        try lookupFindsWhatWasMade(volume, root, file)
        try listingsCarryWhatFinderNeeds(volume, root)
        try listingsResumeWhereTheyStopped(volume, root)
        try attributesAreChangedOneFieldAtATime(volume, root)
        try ownershipIsThePersonAtTheKeyboard(volume, file)
        try aLinkIsMadeAndReadBack(volume, root)
        try aSecondNameReachesOneRecord(volume, root)
        try aCreateThatCannotBeFinishedLeavesNothingBehind(volume, root)
        try aListingRefusesACookieFromBefore(volume, root)
        try namesCanBeMovedAndTakenAway(volume, root)
        try anItemWhoseRecordIsGoneIsRefused(volume, root)
        try reclaimingLetsTheIdBeMetAgain(volume, root)
        try anAttributeIsAStreamBesideTheContent(volume, root)
        try eachSettingPolicyIsAnsweredOnItsOwnTerms(volume, root)
        try anAttributeNTFSCannotNameIsRefused(volume, root)
        try taggingAFileIsNotChangingIt(volume, root)
        try openingSaysWhatThisVolumeWillAllow(volume, root)
        try aStreamTooLargeToHandOverIsRefused(volume, library, root)
        try aNameTooLongIsOneRefusalWhicheverSurfaceIsAsked(volume, library, root)
        try theCompanionIsNotAnAttribute(volume, library, root)
        try givingTheVolumeItselfPermissionsLeavesItsListingAlone(volume, library, root)
        try done { reply in volume.synchronize(flags: .wait, replyHandler: reply) }
    }

    /// What the volume says it holds has to be a volume's worth of it.
    static func statisticsDescribeTheVolume(_ volume: BromoVolume) throws {
        let statistics = volume.volumeStatistics
        Report.same(statistics.fileSystemTypeName, "ntfs", "the type name is the one the plist declares")
        Report.expect(statistics.blockSize > 0, "a volume allocates in units of some size")
        Report.expect(statistics.totalBytes > 0, "a formatted volume spans some bytes")
        Report.expect(
            statistics.freeBytes <= statistics.totalBytes, "a volume cannot have more free than it has")
    }

    /// A file written through the volume reads back as what was written.
    static func contentSurvivesAWrite(_ volume: BromoVolume, _ root: BromoItem) throws -> BromoItem {
        let (made, name) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "hello.txt"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        Report.same(name.string, "hello.txt", "a file keeps the name it was made under")
        guard let file = made as? BromoItem else {
            throw NTFSError.refused(NTFSErrno.invalid, "the volume made something it does not know")
        }

        let content = Data("the quick brown fox".utf8)
        let written = try answer { (reply: @escaping (Int?, (any Error)?) -> Void) in
            volume.write(contents: content, to: file, at: 0) { put, error in reply(put, error) }
        }
        Report.same(written, content.count, "a write takes all of what it was given")

        var read = [UInt8](repeating: 0, count: content.count + 8)
        let got = try read.withUnsafeMutableBytes { buffer in
            try volume.read(file, at: 0, into: buffer)
        }
        Report.same(got, content.count, "a read past the end of a file stops at the end")
        Report.same(Data(read.prefix(got)), content, "what was written is what comes back")

        let attributes = try answer { reply in
            volume.getAttributes(wanting([.size, .type, .modifyTime]), of: file, replyHandler: reply)
        }
        Report.same(attributes.size, UInt64(content.count), "the length is what was written")
        Report.same(attributes.type, .file, "a file is a file")
        Report.expect(attributes.isValid(.modifyTime), "a file carries a time it was last changed")
        return file
    }

    /// What a file costs is what it occupies, not its length taken up to a cluster.
    ///
    /// FSKit reports this as a file's allocated size, and it is what `du`, the Finder and every
    /// space calculation read. Deriving it from the length made a sparse file of a gigabyte look as
    /// though it had saved nothing; content small enough to live inside its own record is the case
    /// that tells the two apart without needing a sparse file to make one, because such content
    /// occupies no cluster at all and Windows reports it as zero bytes on disk.
    static func aFileCostsWhatItOccupiesRatherThanWhatItClaims(
        _ volume: BromoVolume, _ root: BromoItem
    ) throws {
        let (small, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "resident.txt"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        guard let resident = small as? BromoItem else {
            throw NTFSError.refused(NTFSErrno.invalid, "the volume made something it does not know")
        }
        let short = Data("a short body".utf8)
        _ = try answer { (reply: @escaping (Int?, (any Error)?) -> Void) in
            volume.write(contents: short, to: resident, at: 0) { put, error in reply(put, error) }
        }
        let inside = try answer { reply in
            volume.getAttributes(wanting([.size, .allocSize]), of: resident, replyHandler: reply)
        }
        Report.same(inside.size, UInt64(short.count), "the length is what was written")
        Report.same(
            inside.allocSize, 0,
            "content held inside its own record occupies no cluster of its own")

        let (large, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "outboard.bin"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        guard let outboard = large as? BromoItem else {
            throw NTFSError.refused(NTFSErrno.invalid, "the volume made something it does not know")
        }
        let body = Data(repeating: 0x41, count: 5000)
        _ = try answer { (reply: @escaping (Int?, (any Error)?) -> Void) in
            volume.write(contents: body, to: outboard, at: 0) { put, error in reply(put, error) }
        }
        let outside = try answer { reply in
            volume.getAttributes(wanting([.size, .allocSize]), of: outboard, replyHandler: reply)
        }
        Report.same(outside.size, UInt64(body.count), "the length is what was written")
        Report.expect(
            outside.allocSize >= UInt64(body.count),
            "content on clusters occupies at least as much as it holds")
        Report.expect(
            outside.allocSize < UInt64(body.count) + 65536,
            "and not a great deal more than the cluster it rounds up to")
    }

    /// The same name found twice is the same item, which is what FSKit tells items apart by.
    static func lookupFindsWhatWasMade(
        _ volume: BromoVolume, _ root: BromoItem, _ file: BromoItem
    ) throws {
        let (found, name) = try answer { reply in
            volume.lookupItem(named: FSFileName(string: "hello.txt"), inDirectory: root, replyHandler: reply)
        }
        Report.same(name.string, "hello.txt", "a lookup answers with the name the volume spells")
        Report.expect(found === file, "the same name is the same item as the one that was made")

        var refused = false
        volume.lookupItem(named: FSFileName(string: "absent.txt"), inDirectory: root) { _, _, error in
            refused = (error as? NSError)?.code == Int(ENOENT)
        }
        Report.expect(refused, "a name that is not there is refused as no such file")
    }

    /// A listing has to carry the two entries a caller with no attributes expects, and no more.
    static func listingsCarryWhatFinderNeeds(_ volume: BromoVolume, _ root: BromoItem) throws {
        let plain = RecordingPacker()
        _ = try volume.enumerate(
            root, startingAt: .initial, verifier: .initial, attributes: nil, into: plain)
        Report.same(Array(plain.names.prefix(2)), [".", ".."], "a listing begins with the two made up entries")
        Report.same(plain.names.filter { $0 == "." }.count, 1, "the directory itself is listed once")
        Report.expect(plain.names.contains("hello.txt"), "a listing carries what the directory holds")
        Report.expect(
            !plain.names.contains { $0.hasPrefix("$") },
            "the records NTFS keeps for itself are never listed")
        Report.expect(
            plain.packed.allSatisfy { $0.attributes == nil },
            "a listing that was not asked for attributes carries none")

        let detailed = RecordingPacker()
        _ = try volume.enumerate(
            root, startingAt: .initial, verifier: .initial, attributes: wanting([.type, .size]),
            into: detailed)
        Report.expect(
            !detailed.names.contains(".") && !detailed.names.contains(".."),
            "a listing asked for attributes leaves the two made up entries to its caller")
        Report.expect(
            detailed.packed.allSatisfy { $0.attributes != nil },
            "a listing asked for attributes carries them")
        Report.same(
            detailed.packed.first(where: { $0.name == "hello.txt" })?.type, .file,
            "a listing says what kind each entry is")
    }

    /// A listing that stopped resumes from the cookie it handed out, losing and repeating nothing.
    static func listingsResumeWhereTheyStopped(_ volume: BromoVolume, _ root: BromoItem) throws {
        let whole = RecordingPacker()
        _ = try volume.enumerate(
            root, startingAt: .initial, verifier: .initial, attributes: nil, into: whole)

        var names: [String] = []
        var cookie = FSDirectoryCookie.initial
        var rounds = 0
        while rounds < whole.packed.count + 2 {
            rounds += 1
            let page = RecordingPacker(limit: 2)
            _ = try volume.enumerate(
                root, startingAt: cookie, verifier: .initial, attributes: nil, into: page)
            if page.packed.isEmpty {
                break
            }
            names.append(contentsOf: page.names)
            guard let last = page.packed.last else {
                break
            }
            cookie = FSDirectoryCookie(rawValue: last.nextCookie)
        }
        Report.same(names, whole.names, "a listing taken two at a time is the listing taken whole")
    }

    /// A cookie from before the directory changed names a place that has moved, so it is refused.
    static func aListingRefusesACookieFromBefore(_ volume: BromoVolume, _ root: BromoItem) throws {
        let started = RecordingPacker(limit: 3)
        let before = try volume.enumerate(
            root, startingAt: .initial, verifier: .initial, attributes: nil, into: started)
        Report.expect(before != .initial, "a listing answers with a version of its own")
        guard let stopped = started.packed.last else {
            throw NTFSError.refused(NTFSErrno.io, "the root listed nothing at all")
        }

        // The directory really changes, which is what moves every position after the change and
        // makes the cookie the listing handed out name somewhere else.
        _ = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "interloper.txt"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }

        let after = try volume.enumerate(
            root, startingAt: .initial, verifier: .initial, attributes: nil, into: RecordingPacker())
        Report.expect(after != before, "a change to a directory moves the version of its listing")

        var refused = false
        do {
            _ = try volume.enumerate(
                root, startingAt: FSDirectoryCookie(rawValue: stopped.nextCookie), verifier: before,
                attributes: nil, into: RecordingPacker())
        } catch let error as NSError {
            refused = error.code == FSError.Code.invalidDirectoryCookie.rawValue
        }
        Report.expect(refused, "a listing resumed against a version that has gone is refused")
    }

    /// Each field a caller can set is taken or left alone on its own, and said to be either.
    static func attributesAreChangedOneFieldAtATime(_ volume: BromoVolume, _ root: BromoItem) throws {
        let (made, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "settable.bin"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        _ = try answer { (reply: @escaping (Int?, (any Error)?) -> Void) in
            volume.write(contents: Data(repeating: 0xAB, count: 4096), to: made, at: 0) { put, error in
                reply(put, error)
            }
        }

        let shorten = FSItem.SetAttributesRequest()
        shorten.size = 1024
        let shortened = try answer { reply in
            volume.setAttributes(shorten, on: made, replyHandler: reply)
        }
        Report.same(shortened.size, 1024, "a length that was set is the length reported after")
        Report.expect(shorten.wasAttributeConsumed(.size), "a length that was taken is said to be")

        let times = FSItem.SetAttributesRequest()
        times.modifyTime = timespec(tv_sec: 946_684_800, tv_nsec: 0)
        times.accessTime = timespec(tv_sec: 978_307_200, tv_nsec: 0)
        times.mode = 0o640
        let timed = try answer { reply in volume.setAttributes(times, on: made, replyHandler: reply) }
        Report.same(timed.modifyTime.tv_sec, 946_684_800, "a modification time that was set stays set")
        Report.same(timed.accessTime.tv_sec, 978_307_200, "an access time that was set stays set")
        Report.same(timed.mode, 0o640, "permissions that were set are the ones reported after")
        Report.expect(times.wasAttributeConsumed(.modifyTime), "a modification time taken is said to be")
        Report.expect(times.wasAttributeConsumed(.accessTime), "an access time taken is said to be")
        Report.expect(times.wasAttributeConsumed(.mode), "permissions taken are said to be")
        Report.same(timed.size, 1024, "setting times leaves the length where it was")

        // NTFS stores no Unix owner, so a chown must not come back saying it took.
        let owner = FSItem.SetAttributesRequest()
        owner.uid = 1
        owner.gid = 1
        _ = try answer { reply in volume.setAttributes(owner, on: made, replyHandler: reply) }
        Report.expect(!owner.wasAttributeConsumed(.uid), "an owner NTFS cannot store is not claimed")
        Report.expect(!owner.wasAttributeConsumed(.gid), "a group NTFS cannot store is not claimed")

        // A directory has no length to set, and FSKit asks for that to be ignored rather than refused.
        let (folder, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "sized"), type: .directory, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        let onDirectory = FSItem.SetAttributesRequest()
        onDirectory.size = 4096
        _ = try answer { reply in volume.setAttributes(onDirectory, on: folder, replyHandler: reply) }
        Report.expect(
            !onDirectory.wasAttributeConsumed(.size),
            "a length set on a directory is left alone rather than refused")

        try done { reply in
            volume.removeItem(
                made, named: FSFileName(string: "settable.bin"), fromDirectory: root, replyHandler: reply)
        }
        try done { reply in
            volume.removeItem(
                folder, named: FSFileName(string: "sized"), fromDirectory: root, replyHandler: reply)
        }
    }

    /// Ownership is whoever is running this, because the Finder checks it before it writes.
    static func ownershipIsThePersonAtTheKeyboard(_ volume: BromoVolume, _ file: BromoItem) throws {
        let attributes = try answer { reply in
            volume.getAttributes(wanting([.uid, .gid]), of: file, replyHandler: reply)
        }
        Report.same(attributes.uid, getuid(), "a volume belongs to the person at the keyboard")
        Report.same(attributes.gid, getgid(), "and to the group that person is in")
        Report.expect(attributes.uid != 0, "a volume owned by root is one the Finder cannot write")
    }

    /// A link is made, reported as a link, and read back as the path it was given.
    static func aLinkIsMadeAndReadBack(_ volume: BromoVolume, _ root: BromoItem) throws {
        let (made, name) = try answer { reply in
            volume.createSymbolicLink(
                named: FSFileName(string: "pointer"), inDirectory: root,
                attributes: FSItem.SetAttributesRequest(),
                linkContents: FSFileName(string: "/hello.txt"), replyHandler: reply)
        }
        Report.same(name.string, "pointer", "a link keeps the name it was made under")

        let attributes = try answer { reply in
            volume.getAttributes(wanting([.type]), of: made, replyHandler: reply)
        }
        Report.same(attributes.type, .symlink, "a link is a link")

        let target = try answer { (reply: @escaping (FSFileName?, (any Error)?) -> Void) in
            volume.readSymbolicLink(made, replyHandler: reply)
        }
        Report.same(target.string, "/hello.txt", "a link reads back as the path it was given")

        // The index calls every reparse point a link, so a listing has to read the record to agree.
        let listing = RecordingPacker()
        _ = try volume.enumerate(
            root, startingAt: .initial, verifier: .initial, attributes: nil, into: listing)
        Report.same(
            listing.packed.first(where: { $0.name == "pointer" })?.type, .symlink,
            "a listing says a link is a link")
    }

    /// A second name reaches one record, and both names see the same content.
    static func aSecondNameReachesOneRecord(_ volume: BromoVolume, _ root: BromoItem) throws {
        let (original, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "original.txt"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }

        let name = try answer { (reply: @escaping (FSFileName?, (any Error)?) -> Void) in
            volume.createLink(
                to: original, named: FSFileName(string: "second.txt"), inDirectory: root,
                replyHandler: reply)
        }
        Report.same(name.string, "second.txt", "a second name is made under the name asked for")

        let found = try answer { reply in
            volume.lookupItem(named: FSFileName(string: "second.txt"), inDirectory: root, replyHandler: reply)
        }
        let attributes = try answer { reply in
            volume.getAttributes(wanting([.linkCount, .type]), of: found.0, replyHandler: reply)
        }
        Report.same(attributes.linkCount, 2, "one record with two names says it has two")
        Report.same(attributes.type, .file, "and is still a file rather than a link")

        // FSKit must not end up treating one object as two, so the second name has to resolve to
        // the record the first one already names.
        let first = try answer { reply in
            volume.getAttributes(wanting([.fileID]), of: original, replyHandler: reply)
        }
        let second = try answer { reply in
            volume.getAttributes(wanting([.fileID]), of: found.0, replyHandler: reply)
        }
        Report.same(second.fileID, first.fileID, "both names reach the same record")
    }

    /// A create that cannot be finished leaves no name behind for the next attempt to trip over.
    static func aCreateThatCannotBeFinishedLeavesNothingBehind(
        _ volume: BromoVolume, _ root: BromoItem
    ) throws {
        // A length no volume this size could hold, named the way any caller can name one. It has to
        // come back refused rather than taking the extension down with the buffer it would need.
        let impossible = FSItem.SetAttributesRequest()
        impossible.size = 1 << 40

        var refused = false
        volume.createItem(
            named: FSFileName(string: "halfmade.bin"), type: .file, inDirectory: root,
            attributes: impossible
        ) { _, _, error in
            refused = error != nil
        }
        Report.expect(refused, "a file that cannot be given its attributes is not reported as made")

        var absent = false
        volume.lookupItem(named: FSFileName(string: "halfmade.bin"), inDirectory: root) { _, _, error in
            absent = (error as? NSError)?.code == Int(ENOENT)
        }
        Report.expect(absent, "a create that failed leaves no name on the volume")

        // And the name is free, which is the whole point: the next attempt must not see EEXIST.
        let (again, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "halfmade.bin"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        try done { reply in
            volume.removeItem(
                again, named: FSFileName(string: "halfmade.bin"), fromDirectory: root,
                replyHandler: reply)
        }
    }

    /// An item whose record has gone is refused rather than addressing whatever replaced it.
    static func anItemWhoseRecordIsGoneIsRefused(_ volume: BromoVolume, _ root: BromoItem) throws {
        let (made, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "doomed.txt"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        try done { reply in
            volume.removeItem(
                made, named: FSFileName(string: "doomed.txt"), fromDirectory: root, replyHandler: reply)
        }

        // FSKit still holds the item: it is reclaimed some time after the name goes, and everything
        // it is passed to in between must refuse rather than read the record somebody else now has.
        var attributesRefused = false
        volume.getAttributes(wanting([.size]), of: made) { _, error in
            attributesRefused = (error as? NSError)?.code == Int(ESTALE)
        }
        Report.expect(attributesRefused, "asking about a record that has gone is refused as stale")

        var writeRefused = false
        volume.write(contents: Data("x".utf8), to: made, at: 0) { _, error in
            writeRefused = (error as? NSError)?.code == Int(ESTALE)
        }
        Report.expect(writeRefused, "writing through an item whose record has gone is refused as stale")

        var bytes = [UInt8](repeating: 0, count: 8)
        var readRefused = false
        do {
            _ = try bytes.withUnsafeMutableBytes { buffer in
                try volume.read(made, at: 0, into: buffer)
            }
        } catch let error as NSError {
            readRefused = error.code == Int(ESTALE)
        }
        Report.expect(readRefused, "reading through an item whose record has gone is refused as stale")

        // The streams beside the content go with it, and an attribute is one of those.
        Report.same(
            refused { (reply: @escaping (Data?, (any Error)?) -> Void) in
                volume.getXattr(named: FSFileName(string: "user.tag"), of: made, replyHandler: reply)
            }, ESTALE, "reading an attribute of a record that has gone is refused as stale")
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: "user.tag"), to: Data("x".utf8), on: made,
                    policy: .alwaysSet, replyHandler: reply)
            }, ESTALE, "setting an attribute on a record that has gone is refused as stale")
        Report.same(
            refused { (reply: @escaping ([FSFileName]?, (any Error)?) -> Void) in
                volume.listXattrs(of: made, replyHandler: reply)
            }, ESTALE, "listing the attributes of a record that has gone is refused as stale")
    }

    /// A name that moves is found where it went, and a name that goes is not found at all.
    static func namesCanBeMovedAndTakenAway(_ volume: BromoVolume, _ root: BromoItem) throws {
        let (made, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "folder"), type: .directory, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        guard let folder = made as? BromoItem else {
            throw NTFSError.refused(NTFSErrno.invalid, "the volume made something it does not know")
        }

        let listing = RecordingPacker()
        _ = try volume.enumerate(
            folder, startingAt: .initial, verifier: .initial, attributes: nil, into: listing)
        Report.same(
            Array(listing.names.prefix(2)), [".", ".."],
            "a directory that holds no entry of its own still lists the two made up ones")
        Report.same(
            listing.packed.first(where: { $0.name == ".." })?.id, root.id,
            "the entry for the parent names the directory the item was found in")

        let (moved, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "moved.txt"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        let renamed = try answer { (reply: @escaping (FSFileName?, (any Error)?) -> Void) in
            volume.renameItem(
                moved, inDirectory: root, named: FSFileName(string: "moved.txt"),
                to: FSFileName(string: "arrived.txt"), inDirectory: folder, overItem: nil,
                replyHandler: reply)
        }
        Report.same(renamed.string, "arrived.txt", "a rename answers with the name it settled on")
        Report.same(
            (moved as? BromoItem)?.parent, folder.id, "a renamed item remembers where it went")

        let (again, _) = try answer { reply in
            volume.lookupItem(
                named: FSFileName(string: "arrived.txt"), inDirectory: folder, replyHandler: reply)
        }
        Report.expect(again === moved, "the item found under the new name is the one that moved")

        try done { reply in
            volume.removeItem(
                again, named: FSFileName(string: "arrived.txt"), fromDirectory: folder,
                replyHandler: reply)
        }
        var gone = false
        volume.lookupItem(named: FSFileName(string: "arrived.txt"), inDirectory: folder) { _, _, error in
            gone = (error as? NSError)?.code == Int(ENOENT)
        }
        Report.expect(gone, "a name that was taken away is not found again")
    }

    /// An item FSKit has given back is made afresh the next time its name is asked for.
    static func reclaimingLetsTheIdBeMetAgain(_ volume: BromoVolume, _ root: BromoItem) throws {
        let (found, _) = try answer { reply in
            volume.lookupItem(named: FSFileName(string: "hello.txt"), inDirectory: root, replyHandler: reply)
        }
        try done { reply in volume.reclaimItem(found, replyHandler: reply) }
        let (after, _) = try answer { reply in
            volume.lookupItem(named: FSFileName(string: "hello.txt"), inDirectory: root, replyHandler: reply)
        }
        Report.expect(after !== found, "an item reclaimed is not the item handed out next")
        Report.same((after as? BromoItem)?.id, (found as? BromoItem)?.id, "both stand for the same record")
    }

    /// An extended attribute is a named stream, which is beside the content and never part of it.
    static func anAttributeIsAStreamBesideTheContent(_ volume: BromoVolume, _ root: BromoItem) throws {
        let made = try file("tagged.txt", in: root, of: volume)
        let content = Data("the file's own content".utf8)
        _ = try answer { (reply: @escaping (Int?, (any Error)?) -> Void) in
            volume.write(contents: content, to: made, at: 0) { put, error in reply(put, error) }
        }

        Report.same(try names(of: made, in: volume), [], "a file nobody has tagged carries no attribute")
        Report.same(
            refused { (reply: @escaping (Data?, (any Error)?) -> Void) in
                volume.getXattr(named: FSFileName(string: "user.tag"), of: made, replyHandler: reply)
            }, ENOATTR, "an attribute that was never set is not there")

        try set("user.tag", to: Data("green".utf8), on: made, in: volume)
        Report.same(try value("user.tag", of: made, in: volume), Data("green".utf8),
            "an attribute reads back as what was set")
        Report.same(try names(of: made, in: volume), ["user.tag"], "and is named by a listing")

        // A stream left at the length it had would read back as the new value with the tail of the
        // old one still behind it, which is the whole reason the old content goes first.
        try set("user.tag", to: Data("b".utf8), on: made, in: volume)
        Report.same(try value("user.tag", of: made, in: volume), Data("b".utf8),
            "a shorter value replaces the longer one whole")

        // An attribute holding nothing is still an attribute, which is not the same as one absent.
        try set("user.empty", to: Data(), on: made, in: volume)
        Report.same(try value("user.empty", of: made, in: volume), Data(),
            "an attribute set to nothing reads back as nothing")
        Report.expect(try names(of: made, in: volume).contains("user.empty"),
            "and is named by a listing like any other")

        var read = [UInt8](repeating: 0, count: content.count + 8)
        let got = try read.withUnsafeMutableBytes { buffer in try volume.read(made, at: 0, into: buffer) }
        Report.same(Data(read.prefix(got)), content, "tagging a file leaves its own content alone")
        let attributes = try answer { reply in
            volume.getAttributes(wanting([.size]), of: made, replyHandler: reply)
        }
        Report.same(attributes.size, UInt64(content.count), "and leaves the length it reports alone")

        try done { reply in
            volume.setXattr(
                named: FSFileName(string: "user.tag"), to: nil, on: made, policy: .delete,
                replyHandler: reply)
        }
        Report.same(
            refused { (reply: @escaping (Data?, (any Error)?) -> Void) in
                volume.getXattr(named: FSFileName(string: "user.tag"), of: made, replyHandler: reply)
            }, ENOATTR, "an attribute that was deleted is not there")
        Report.same(try names(of: made, in: volume), ["user.empty"], "and is gone from the listing")
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: "user.tag"), to: nil, on: made, policy: .delete,
                    replyHandler: reply)
            }, ENOATTR, "deleting an attribute that is not there is refused")
    }

    /// Each policy a caller can set an attribute under is answered as that policy promises.
    static func eachSettingPolicyIsAnsweredOnItsOwnTerms(_ volume: BromoVolume, _ root: BromoItem) throws {
        let made = try file("policy.txt", in: root, of: volume)

        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: "user.a"), to: Data("1".utf8), on: made,
                    policy: .mustReplace, replyHandler: reply)
            }, ENOATTR, "replacing an attribute that is not there is refused")

        try set("user.a", to: Data("1".utf8), on: made, in: volume, policy: .mustCreate)
        Report.same(try value("user.a", of: made, in: volume), Data("1".utf8),
            "creating an attribute that is not there is what it was given")
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: "user.a"), to: Data("2".utf8), on: made,
                    policy: .mustCreate, replyHandler: reply)
            }, EEXIST, "creating an attribute that is already there is refused")
        Report.same(try value("user.a", of: made, in: volume), Data("1".utf8),
            "and leaves the one that is there as it was")

        try set("user.a", to: Data("22".utf8), on: made, in: volume, policy: .mustReplace)
        Report.same(try value("user.a", of: made, in: volume), Data("22".utf8),
            "replacing an attribute that is there is what it was given")
        try set("user.a", to: Data("3".utf8), on: made, in: volume, policy: .mustReplace)
        Report.same(try value("user.a", of: made, in: volume), Data("3".utf8),
            "and replaces a longer value with a shorter one whole")

        try set("user.b", to: Data("x".utf8), on: made, in: volume)
        try set("user.b", to: Data("yy".utf8), on: made, in: volume)
        Report.same(try value("user.b", of: made, in: volume), Data("yy".utf8),
            "setting an attribute whatever is there makes one and replaces one")

        // Refused before anything is written, because the value would be held whole to write it.
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: "user.big"),
                    to: Data(count: volume.maximumXattrSize + 1), on: made, policy: .alwaysSet,
                    replyHandler: reply)
            }, E2BIG, "a value longer than this volume carries is refused")
        Report.expect(!(try names(of: made, in: volume).contains("user.big")),
            "and leaves no attribute behind")

        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: "user.a"), to: nil, on: made, policy: .alwaysSet,
                    replyHandler: reply)
            }, EINVAL, "an attribute given no value at all can only be deleted")
        Report.same(try value("user.a", of: made, in: volume), Data("3".utf8),
            "and the one that is there survives being asked")
    }

    /// A name NTFS cannot hold as a stream name is refused, the empty one above all.
    static func anAttributeNTFSCannotNameIsRefused(_ volume: BromoVolume, _ root: BromoItem) throws {
        let made = try file("named.txt", in: root, of: volume)
        let content = Data("not to be overwritten".utf8)
        _ = try answer { (reply: @escaping (Int?, (any Error)?) -> Void) in
            volume.write(contents: content, to: made, at: 0) { put, error in reply(put, error) }
        }

        // The unnamed stream is the file's own content: a name of nothing reaches it, so setting an
        // attribute under one would overwrite the file and reading one would hand it back.
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: ""), to: Data("wrecked".utf8), on: made,
                    policy: .alwaysSet, replyHandler: reply)
            }, EINVAL, "an attribute with no name at all is refused")
        Report.same(
            refused { (reply: @escaping (Data?, (any Error)?) -> Void) in
                volume.getXattr(named: FSFileName(string: ""), of: made, replyHandler: reply)
            }, EINVAL, "and cannot be read either")

        var read = [UInt8](repeating: 0, count: content.count + 8)
        let got = try read.withUnsafeMutableBytes { buffer in try volume.read(made, at: 0, into: buffer) }
        Report.same(Data(read.prefix(got)), content, "the file the empty name would have named is untouched")

        for name in ["user:tag", "user/tag", "user\\tag"] {
            Report.same(
                refused { reply in
                    volume.setXattr(
                        named: FSFileName(string: name), to: Data("x".utf8), on: made,
                        policy: .alwaysSet, replyHandler: reply)
                }, EINVAL, "a name holding what separates one path from another is refused")
        }
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: String(repeating: "a", count: 256)),
                    to: Data("x".utf8), on: made, policy: .alwaysSet, replyHandler: reply)
            }, ENAMETOOLONG, "a name longer than the attribute carrying it can say is refused")
        Report.same(try names(of: made, in: volume), [], "none of the refused names left an attribute")
    }

    /// Tagging a file moves the time its record changed and not the time its content did.
    ///
    /// What `setxattr` moves is the change time alone, which is what every other filesystem does and
    /// what keeps a folder of tagged files from all reading as modified today.
    static func taggingAFileIsNotChangingIt(_ volume: BromoVolume, _ root: BromoItem) throws {
        let made = try file("timed.txt", in: root, of: volume)
        let times = FSItem.SetAttributesRequest()
        times.modifyTime = timespec(tv_sec: 946_684_800, tv_nsec: 0)
        let before = try answer { reply in volume.setAttributes(times, on: made, replyHandler: reply) }

        try set("user.when", to: Data("now".utf8), on: made, in: volume)
        let after = try answer { reply in
            volume.getAttributes(wanting([.modifyTime, .changeTime]), of: made, replyHandler: reply)
        }
        Report.same(after.modifyTime.tv_sec, 946_684_800, "tagging a file does not make it modified")
        Report.expect(
            (after.changeTime.tv_sec, after.changeTime.tv_nsec)
                > (before.changeTime.tv_sec, before.changeTime.tv_nsec),
            "but does move the time the record itself changed")
    }

    /// Opening says what this volume will allow, which is where a caller asking to write learns.
    static func openingSaysWhatThisVolumeWillAllow(_ volume: BromoVolume, _ root: BromoItem) throws {
        let made = try file("opened.txt", in: root, of: volume)
        try done { reply in volume.openItem(made, modes: [.read, .write], replyHandler: reply) }
        try done { reply in volume.openItem(root, modes: .read, replyHandler: reply) }
        try done { reply in volume.closeItem(made, modes: .read, replyHandler: reply) }
        try done { reply in volume.closeItem(made, modes: [], replyHandler: reply) }

        try done { reply in
            volume.removeItem(
                made, named: FSFileName(string: "opened.txt"), fromDirectory: root, replyHandler: reply)
        }
        Report.same(
            refused { reply in volume.openItem(made, modes: .read, replyHandler: reply) }, ESTALE,
            "opening an item whose record has gone is refused as stale")
        // Closing is not, because removing a file something still holds open is how this happens.
        try done { reply in volume.closeItem(made, modes: [], replyHandler: reply) }
    }

    /// A stream larger than this volume hands over is refused rather than held whole in memory.
    ///
    /// Written through the library beneath the volume on purpose: the module's own cap refuses one
    /// this large, so a stream of this size is one Windows wrote, which is exactly the case to cover.
    static func aStreamTooLargeToHandOverIsRefused(
        _ volume: BromoVolume, _ library: NTFSVolume, _ root: BromoItem
    ) throws {
        let made = try file("oversize.bin", in: root, of: volume)
        let value = Data(count: volume.maximumXattrSize + 1)
        let written = try library.withVolume { session -> Int in
            try session.createStream("user.big", of: made.id)
            return try session.write(value, to: made.id, stream: "user.big", at: 0)
        }
        Report.same(written, value.count, "the stream the check needs was written whole")
        Report.same(
            try library.attributes(of: made.id, stream: "user.big").size, UInt64(value.count),
            "and the volume holds it at that length")

        Report.same(
            refused { (reply: @escaping (Data?, (any Error)?) -> Void) in
                volume.getXattr(named: FSFileName(string: "user.big"), of: made, replyHandler: reply)
            }, E2BIG, "a stream too large to hand over is refused rather than allocated")
        // Named by a listing all the same, since a name that cannot be read still has to be one a
        // caller can take away.
        Report.expect(try names(of: made, in: volume).contains("user.big"),
            "and is still named by a listing")
        try set("user.big", to: nil, on: made, in: volume, policy: .delete)
        Report.same(try names(of: made, in: volume), [], "and can be taken away like any other")
    }

    /// The name the volume refuses and the name the library refuses are refused the same way.
    ///
    /// Two surfaces over one volume, and a caller that met one answer here and another there would
    /// have no way to tell which was the truth. So the two answers are compared with each other, and
    /// only then with the errno both are meant to be.
    static func aNameTooLongIsOneRefusalWhicheverSurfaceIsAsked(
        _ volume: BromoVolume, _ library: NTFSVolume, _ root: BromoItem
    ) throws {
        let made = try file("surfaces.txt", in: root, of: volume)
        let tooLong = String(repeating: "s", count: 256)

        let throughVolume = refused { reply in
            volume.setXattr(
                named: FSFileName(string: tooLong), to: Data("x".utf8), on: made,
                policy: .alwaysSet, replyHandler: reply)
        }
        var throughLibrary: Int32 = 0
        do {
            try library.createStream(tooLong, of: made.id)
        } catch let refusal as NTFSError {
            throughLibrary = refusal.errnoCode
        }

        Report.same(throughVolume, throughLibrary, "one name too long is one refusal, not two")
        Report.same(throughVolume, ENAMETOOLONG, "and the refusal is the one that names the reason")
        Report.same(try names(of: made, in: volume), [], "neither surface left an attribute behind")
    }

    /// A folded `._` companion is a file of its own, so it is not an attribute of the file it is in.
    ///
    /// Reported as one it would leave the volume as literal bytes on a Finder copy rather than as a
    /// companion, and set or deleted through this surface it would be destroyed behind the back of
    /// the path that owns it.
    static func theCompanionIsNotAnAttribute(
        _ volume: BromoVolume, _ library: NTFSVolume, _ root: BromoItem
    ) throws {
        let made = try file("photo.jpg", in: root, of: volume)
        // Made the way the Finder makes one: a file whose name is the companion of another in the
        // same directory, which the library folds into that file rather than giving an entry.
        let (folded, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: "._photo.jpg"), type: .file, inDirectory: root,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        Report.expect(folded === made, "a companion is folded into the file it belongs to")

        let contents = Data("what the Finder keeps beside a file".utf8)
        _ = try library.withVolume { session in
            try session.write(contents, to: made.id, stream: NTFSVolume.companionStream, at: 0)
        }
        Report.expect(
            try library.streams(of: made.id).contains(NTFSVolume.companionStream),
            "the companion is a stream of the file")

        try set("user.tag", to: Data("green".utf8), on: made, in: volume)
        Report.same(
            try names(of: made, in: volume), ["user.tag"],
            "a listing carries the attributes and not the companion")

        let name = FSFileName(string: NTFSVolume.companionStream)
        Report.same(
            refused { (reply: @escaping (Data?, (any Error)?) -> Void) in
                volume.getXattr(named: name, of: made, replyHandler: reply)
            }, EPERM, "the companion cannot be read as an attribute")
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: name, to: Data("wrecked".utf8), on: made, policy: .alwaysSet,
                    replyHandler: reply)
            }, EPERM, "nor written as one")
        Report.same(
            refused { reply in
                volume.setXattr(named: name, to: nil, on: made, policy: .delete, replyHandler: reply)
            }, EPERM, "nor deleted as one")

        // A name NTFS resolves to the same stream is the same stream, whatever case it arrives in.
        Report.same(
            refused { reply in
                volume.setXattr(
                    named: FSFileName(string: NTFSVolume.companionStream.lowercased()),
                    to: Data("wrecked".utf8), on: made, policy: .alwaysSet, replyHandler: reply)
            }, EPERM, "nor written under a spelling that differs only in case")
        Report.same(
            try library.streams(of: made.id).count, 2,
            "and no second stream was left beside the companion")

        // What the refusals were protecting: the bytes are still there and still whole.
        Report.expect(
            try library.streams(of: made.id).contains(NTFSVolume.companionStream),
            "the companion survives every attempt on it")
        Report.same(
            try library.read(made.id, stream: NTFSVolume.companionStream, at: 0, count: 256),
            contents, "with the bytes it was given")

        try set("user.tag", to: nil, on: made, in: volume, policy: .delete)
    }

    /// Permissions set on the mount point itself are taken, and leave the volume's listing as it was.
    ///
    /// The path a `chmod` or a `chown` of `/Volumes/…` takes, which is how the volume's own record
    /// reaches the two calls that were rewriting its index entry. What a formatted volume cannot
    /// show is the cycle itself: its root already lists itself, so the rewrite replaced that entry
    /// rather than inventing one. The volume shapes that tell the two apart are in `ntfs-fs`.
    static func givingTheVolumeItselfPermissionsLeavesItsListingAlone(
        _ volume: BromoVolume, _ library: NTFSVolume, _ root: BromoItem
    ) throws {
        let before = try library.entries(in: NTFSVolume.rootItem).map(\.name).sorted()

        let request = FSItem.SetAttributesRequest()
        request.mode = 0o755
        let after = try answer { reply in
            volume.setAttributes(request, on: root, replyHandler: reply)
        }
        Report.same(after.mode, 0o755, "the volume itself takes the permissions it was given")
        Report.same(
            try library.entries(in: NTFSVolume.rootItem).map(\.name).sorted(), before,
            "the volume gained an entry of its own")
    }

    /// A volume that cannot be written refuses the open that means to, rather than the write after.
    static func aVolumeThatCannotBeWrittenSaysSoAtTheOpen(_ image: String) throws {
        let library = try NTFSVolume(device: try FileDevice(path: image), options: [.readOnly])
        let volume = BromoVolume(
            volume: library, identifier: FSVolume.Identifier(uuid: UUID()), name: "LOCKED",
            writable: false)
        let root = try volume.activate()
        try done { reply in volume.openItem(root, modes: .read, replyHandler: reply) }
        Report.same(
            refused { reply in volume.openItem(root, modes: [.read, .write], replyHandler: reply) },
            EROFS, "a volume that cannot be written refuses an open that means to write")
    }

    /// A file made in `directory`, which is what every check about one starts with.
    static func file(_ name: String, in directory: BromoItem, of volume: BromoVolume) throws -> BromoItem {
        let (made, _) = try answer { reply in
            volume.createItem(
                named: FSFileName(string: name), type: .file, inDirectory: directory,
                attributes: FSItem.SetAttributesRequest(), replyHandler: reply)
        }
        guard let file = made as? BromoItem else {
            throw NTFSError.refused(NTFSErrno.invalid, "the volume made something it does not know")
        }
        return file
    }

    /// One extended attribute, as the call FSKit makes for one.
    static func value(_ name: String, of item: BromoItem, in volume: BromoVolume) throws -> Data {
        try answer { (reply: @escaping (Data?, (any Error)?) -> Void) in
            volume.getXattr(named: FSFileName(string: name), of: item, replyHandler: reply)
        }
    }

    /// Every extended attribute an item carries, spelled as the strings they were set under.
    static func names(of item: BromoItem, in volume: BromoVolume) throws -> [String] {
        let listed = try answer { (reply: @escaping ([FSFileName]?, (any Error)?) -> Void) in
            volume.listXattrs(of: item, replyHandler: reply)
        }
        return listed.map { $0.string ?? "" }
    }

    /// Set one extended attribute, which is the call every policy below is asked through.
    static func set(
        _ name: String, to value: Data?, on item: BromoItem, in volume: BromoVolume,
        policy: FSVolume.SetXattrPolicy = .alwaysSet
    ) throws {
        try done { reply in
            volume.setXattr(
                named: FSFileName(string: name), to: value, on: item, policy: policy,
                replyHandler: reply)
        }
    }

    /// A time NTFS keeps and a time the kernel keeps are the same instant said two ways.
    static func timesSurviveTheTrip() {
        // Midnight on the first of January 2000, which is 11644473600 seconds after 1601 began.
        let ticks: UInt64 = 125_911_584_000_000_000
        let converted = timespec(from: ticks)
        Report.same(converted.tv_sec, 946_684_800, "a FILETIME is the same instant counted from 1970")
        Report.same(filetime(from: converted), ticks, "the trip back gives the same tick")
        Report.same(timespec(from: 0).tv_sec, -11_644_473_600, "a time of zero is when NTFS starts counting")
        Report.same(filetime(from: timespec(tv_sec: -1 << 62, tv_nsec: 0)), 0, "a time before 1601 cannot be kept")
    }

    /// The table hands back one item per record, and a record reused is not the same item.
    static func itemsAreOnePerRecord() {
        let table = ItemTable()
        let first = table.item(id: 40, parent: 2, sequence: 3)
        Report.expect(table.item(id: 40, parent: 2, sequence: 3) === first, "one id is one item")
        Report.expect(table.holds(first), "the table stands behind the item it just made")

        table.noticed(id: 41, sequence: 7)
        Report.same(table.count, 1, "a listing makes no item of an id nothing is holding")

        table.noticed(id: 40, sequence: 3)
        Report.expect(table.holds(first), "a listing that agrees leaves the item where it is")

        table.noticed(id: 40, sequence: 4)
        Report.expect(!table.holds(first), "an item the record has outlived is no longer stood behind")
        Report.same(table.count, 0, "and is not held in its place")

        let reused = table.item(id: 40, parent: 2, sequence: 4)
        Report.expect(reused !== first, "a record reused is a different item")
        let replaced = table.item(id: 40, parent: 2, sequence: 5)
        Report.expect(replaced !== reused, "a lookup that finds a newer record replaces the item")
        Report.expect(!table.holds(reused), "and the item it replaced is no longer stood behind")
        Report.same(table.count, 1, "one id is still one item")

        table.moved(replaced, to: 60)
        Report.same(replaced.parent, 60, "a moved item remembers where it went")

        table.forget(reused)
        Report.same(table.count, 1, "forgetting an item that was replaced leaves its replacement")
        table.forget(replaced)
        Report.same(table.count, 0, "forgetting the item that is held empties the table")
    }

    /// The options Disk Utility passes say what the library is asked to do, and nothing more.
    static func maintenanceIsAskedForWhatTheOptionsSay() {
        // First Aid and Erase reach this module as a command line, so what those arguments are read
        // to mean is the whole of the difference between a check that reports and one that writes.
        Report.expect(CheckRequest([]).options.isEmpty, "a check told nothing only reports")
        Report.expect(CheckRequest(["-y"]).options.contains(.repair), "-y asks for the mending")
        Report.expect(!CheckRequest(["-n"]).options.contains(.repair), "-n forbids it")
        Report.expect(
            !CheckRequest(["-y", "-n"]).options.contains(.repair),
            "and forbidding it beats asking for it")
        Report.expect(CheckRequest(["-q"]).options.contains(.quick), "-q asks for the quick look")
        Report.expect(
            CheckRequest(["-yf"]).options.contains(.repair)
                && CheckRequest(["-yf"]).options.contains(.force),
            "letters bunched behind one dash are still letters")
        Report.expect(
            CheckRequest(["-f"]).options == [.force],
            "force on its own forces nothing, because nothing was asked for")

        // An option list arrives the way argv does, tool name and device path and all, so anything
        // that is not an option has to be stepped over rather than read as one.
        Report.expect(
            CheckRequest(["fsck_bromo", "/dev/diskNsM", "-y"]).options.contains(.repair),
            "a command line is read past what is not an option")

        let named = try? FormatRequest(["-v", "MY DISK", "-c", "4096"])
        Report.same(named?.label, "MY DISK", "the name Disk Utility gave is the volume's name")
        Report.same(named?.clusterSize, 4096, "and the cluster size it gave is the one used")

        let joined = try? FormatRequest(["-vMY DISK", "-c65536"])
        Report.same(joined?.label, "MY DISK", "a value joined to its letter is the same value")
        Report.same(joined?.clusterSize, 65536, "for both of them")

        let beside = try? FormatRequest(["newfs_bromo", "-v", "NAMED", "/dev/diskNsM"])
        Report.same(beside?.label, "NAMED", "and a path beside the options is not one of them")

        let plain = try? FormatRequest([])
        Report.same(plain?.label, FormatRequest.unnamed, "an erase that named nothing still names it")
        Report.same(
            plain?.clusterSize, NTFSMaintenance.defaultClusterSize,
            "and takes the cluster size the volume's size calls for")

        var refused = false
        do {
            _ = try FormatRequest(["-c", "large"])
        } catch {
            refused = true
        }
        Report.expect(refused, "a cluster size that is not a number is refused rather than ignored")
    }

    /// The errno and the sentence a refusal carried, or zero when it did not refuse.
    ///
    /// Both, because the number is what Disk Utility acts on and the sentence is the only thing that
    /// tells the person holding the disk which disk the module thought it was working on.
    static func refusal(_ work: () throws -> Custody.Identity) -> (code: Int32, reason: String) {
        do {
            _ = try work()
            return (0, "")
        } catch let refusal as MaintenanceRefusal {
            return (refusal.code, refusal.reason)
        } catch {
            return (-1, "\(error)")
        }
    }

    /// A disk, made the way a resource FSKit handed over would make one.
    static func disk(_ name: String, bytes: UInt64 = 64 << 20) -> Custody.Identity {
        Custody.Identity(name: name, blockSize: 512, blockCount: bytes / 512)
    }

    /// An erase takes the whole of a disk and cannot be undone, so the module acts only on a disk
    /// FSKit can be said to have named, and refuses everything else.
    static func maintenanceActsOnlyOnADiskItCanName() {
        let one = disk("disk4s2")
        let other = disk("disk9s1", bytes: 32 << 20)

        var nothing = Custody()
        Report.same(
            refusal { try nothing.begin(writing: true) }.code, ENXIO,
            "a module handed no disk at all has nothing to work on")

        // A disk the probe rejected is still a disk this module was shown: erasing a volume that is
        // not NTFS yet is the whole point of Erase, so a rejected probe must not disqualify it.
        var rejected = Custody()
        rejected.show(other)
        Report.same(
            (try? rejected.begin(writing: true)), other,
            "a disk the probe did not recognise is still the disk")

        var twice = Custody()
        twice.show(one)
        twice.show(one)
        Report.same((try? twice.begin(writing: true)), one, "one disk shown twice is still one disk")

        var both = Custody()
        both.show(one)
        both.show(other)
        let ambiguous = refusal { try both.begin(writing: true) }
        Report.same(ambiguous.code, ENODEV, "two disks and no way to tell which is refused")
        Report.expect(
            ambiguous.reason.contains(one.name) && ambiguous.reason.contains(other.name),
            "and the refusal names both of them: \(ambiguous.reason)")

        var mounted = Custody()
        try? mounted.opening(one)
        let loaded = refusal { try mounted.begin(writing: true) }
        Report.same(loaded.code, EBUSY, "writing to a disk a volume of ours is open on is refused")
        Report.expect(loaded.reason.contains(one.name), "and says which: \(loaded.reason)")

        // A check that only reports opens the disk read-only and can damage nothing on it, and
        // First Aid is most likely asked for on a volume somebody is looking at.
        var reading = Custody()
        try? reading.opening(one)
        Report.same(
            (try? reading.begin(writing: false)), one,
            "a check that only reports runs on a disk that is mounted")
        reading.end(one)
        Report.same(
            refusal { try reading.begin(writing: true) }.code, EBUSY,
            "and the same disk still refuses the check that would mend it")

        var forgotten = Custody()
        try? forgotten.opening(one)
        forgotten.forget(named: one.name)
        Report.same(
            refusal { try forgotten.begin(writing: true) }.code, ENXIO,
            "unloading forgets the disk rather than leaving it to a later operation")

        var held = Custody()
        held.show(one)
        Report.same((try? held.begin(writing: true)), one, "the one disk shown is the one taken")
        Report.same(
            refusal { try held.begin(writing: false) }.code, EBUSY,
            "and a second operation does not run over the first")

        // The other direction of the same exclusion: FSKit's ordering is not something this module
        // can prove, so a volume being opened refuses a disk an operation is already inside.
        var opening = held
        var whileWorking: Int32 = 0
        do {
            try opening.opening(one)
        } catch let refusal as MaintenanceRefusal {
            whileWorking = refusal.code
        } catch {
            whileWorking = -1
        }
        Report.same(whileWorking, EBUSY, "a volume is not opened on a disk being checked or erased")
        Report.expect(opening.open.isEmpty, "and nothing is recorded as open on it")

        held.end(one)
        Report.same((try? held.begin(writing: true)), one, "until the first gives it back")

        // A load that failed leaves the disk shown and nothing open on it, so an erase may follow.
        var failed = Custody()
        try? failed.opening(one)
        failed.closed(one)
        Report.same(
            (try? failed.begin(writing: true)), one,
            "a volume that could not be opened leaves the disk free to be erased")

        // The claim is a single slot, so a second load on a disk already open is refused rather
        // than taken. Were it taken, the failure of that second load would give the disk away from
        // underneath the volume the first one left live, and an erase could then run beneath it.
        var twiceOpened = Custody()
        try? twiceOpened.opening(one)
        var second: Int32 = 0
        var secondReason = ""
        do {
            try twiceOpened.opening(one)
        } catch let refusal as MaintenanceRefusal {
            second = refusal.code
            secondReason = refusal.reason
        } catch {
            second = -1
        }
        Report.same(second, EBUSY, "a second volume is not opened on a disk one is already open on")
        Report.expect(
            secondReason.contains(one.name) && !secondReason.contains(other.name),
            "and the refusal names the disk that is open, not some other: \(secondReason)")
        Report.same(twiceOpened.open, [one], "and the volume that is open stays recorded")
        Report.same(
            refusal { try twiceOpened.begin(writing: true) }.code, EBUSY,
            "so an erase is still refused underneath it")
    }

    /// Two drives are two drives: what is true of one says nothing about the other.
    static func twoDisksAreTwoDisks() {
        let one = disk("disk4s2")
        let other = disk("disk9s1", bytes: 32 << 20)

        // A person with two NTFS drives mounts both. A claim that could hold only one disk would
        // refuse the second drive outright, and the only sentence they would get for it would name
        // the drive they had just plugged in rather than the one that was already there.
        var both = Custody()
        try? both.opening(one)
        var secondDrive: Int32 = 0
        do {
            try both.opening(other)
        } catch let refusal as MaintenanceRefusal {
            secondDrive = refusal.code
        } catch {
            secondDrive = -1
        }
        Report.same(secondDrive, 0, "a volume opens on a second drive while the first is mounted")
        Report.same(both.open, [one, other], "and both are recorded as open")

        both.closed(one)
        Report.same(both.open, [other], "giving one back leaves the other where it was")

        // Two disks, one of them with a volume open, is still two disks to the rule that refuses to
        // guess between them: the ambiguity is answered before the mounted one is ever considered.
        var apart = Custody()
        apart.show(one)
        try? apart.opening(other)
        Report.same(
            refusal { try apart.begin(writing: true) }.code, ENODEV,
            "two disks are still two disks to the rule that refuses to guess between them")

        // Ejecting one drive must not take the claim off another that is still mounted. The whole
        // sequence, because every step of it is ordinary: two drives mount, one is ejected, and the
        // probe that follows an erase of the other puts it back in front of the module.
        var ejected = Custody()
        try? ejected.opening(one)
        try? ejected.opening(other)
        ejected.forget(named: one.name)
        Report.same(ejected.open, [other], "ejecting one drive leaves the other's volume claimed")
        Report.same(ejected.shown, [other], "and the ejected one is what is forgotten")
        ejected.show(other)
        let underneath = refusal { try ejected.begin(writing: true) }
        Report.same(
            underneath.code, EBUSY,
            "so an erase of the drive still mounted is refused rather than authorised")
        Report.expect(
            underneath.reason.contains(other.name),
            "and says which drive it is refusing for: \(underneath.reason)")

        // A check or an erase inside one drive is no reason to refuse a mount of another, and the
        // refusal that does fire names the drive the work is inside rather than the one arriving.
        var elsewhere = Custody()
        elsewhere.show(one)
        _ = try? elsewhere.begin(writing: true)
        var mountedMeanwhile = true
        do {
            try elsewhere.opening(other)
        } catch {
            mountedMeanwhile = false
        }
        Report.expect(mountedMeanwhile, "a second drive mounts while work runs inside the first")
        Report.same(elsewhere.open, [other], "and its volume is recorded")

        // The same, for the work itself: a check of one drive is not refused because an erase is
        // still running on another. The unload in the middle is what makes the state reachable —
        // the first drive's work outlives its volume — and the probe after it is ordinary.
        var twoJobs = Custody()
        twoJobs.show(one)
        _ = try? twoJobs.begin(writing: true)
        twoJobs.forget(named: one.name)
        twoJobs.show(other)
        Report.same(
            (try? twoJobs.begin(writing: true)), other,
            "work on one drive does not refuse work on another")
        Report.same(twoJobs.working, [one, other], "and both are recorded as running")

        var sameDisk = Custody()
        sameDisk.show(one)
        _ = try? sameDisk.begin(writing: true)
        var inside = ("", Int32(0))
        do {
            try sameDisk.opening(one)
        } catch let refusal as MaintenanceRefusal {
            inside = (refusal.reason, refusal.code)
        } catch {
            inside = ("\(error)", -1)
        }
        Report.same(inside.1, EBUSY, "a volume is not opened on the drive the work is inside")
        let alreadyInside = refusal { try sameDisk.begin(writing: false) }
        Report.same(
            alreadyInside.code, EBUSY,
            "nor does a second operation run inside a drive one is already inside")
        Report.expect(
            alreadyInside.reason.contains(one.name),
            "and that refusal names the drive too: \(alreadyInside.reason)")
        Report.expect(
            inside.0.contains(one.name) && !inside.0.contains(other.name),
            "and the refusal names the drive the work is inside: \(inside.0)")

        // The same disk answering differently from one resource to the next is still one disk, or
        // a re-probe would read as a second drive and every erase after it would be an ambiguity.
        let asZeros = Custody.Identity(name: one.name, blockSize: 0, blockCount: 0)
        var reprobed = Custody()
        reprobed.show(one)
        reprobed.show(asZeros)
        Report.same(reprobed.shown.count, 1, "one disk answering differently is still one disk")
        Report.same((try? reprobed.begin(writing: true)), one, "so it is not an ambiguity")

        // And the answer it is held to is the latest one. A first probe that reported nothing would
        // otherwise be the extent every erase of that disk was measured against: a format refused
        // against a stale zero, for a disk that has no volume of ours to unload and clear it.
        var degradedFirst = Custody()
        degradedFirst.show(asZeros)
        degradedFirst.show(one)
        Report.same(
            (try? degradedFirst.begin(writing: true))?.bytes, one.bytes,
            "the extent a probe hands out is the one it was last told")

        // What the extent is, though, is a different question from which disk it is: a format writes
        // to the number it was given, so a disk that no longer reports it is not what was claimed.
        Report.expect(one.reportsSameAs(one), "a disk reporting what it reported is what was claimed")
        Report.expect(!one.reportsSameAs(asZeros), "and one reporting a different extent is not")
        // One field at a time, because a format passes the block size as its sector size and the
        // block count as its extent: a check that only watched one of them would miss the other.
        Report.expect(
            !one.reportsSameAs(
                Custody.Identity(
                    name: one.name, blockSize: one.blockSize * 2, blockCount: one.blockCount)),
            "a disk whose block size changed is not what was claimed")
        Report.expect(
            !one.reportsSameAs(
                Custody.Identity(
                    name: one.name, blockSize: one.blockSize, blockCount: one.blockCount + 1)),
            "nor one whose block count changed")

        // The sweep takes the disks nothing is held on. Work running on a disk is holding it just
        // as a volume is: that is finding A for an erase that outlived the volume it started under.
        var working = Custody()
        working.show(one)
        _ = try? working.begin(writing: true)
        working.show(other)
        working.forget(named: other.name)
        Report.same(working.shown, [one], "a disk an operation is inside stays in the list")

        // A disk probed and never loaded has no unload of its own coming, so nothing else would
        // ever take it out of the list: the ambiguity it causes would be permanent, and detaching
        // it — which is what the refusal tells the person to do — could not clear it.
        var stale = Custody()
        stale.show(other)
        try? stale.opening(one)
        Report.same(
            refusal { try stale.begin(writing: true) }.code, ENODEV,
            "two disks shown is two disks")
        stale.forget(named: one.name)
        Report.expect(stale.shown.isEmpty, "an unload drops the disks nothing is held on as well")
        stale.show(one)
        Report.same(
            (try? stale.begin(writing: true)), one,
            "so the drive that is left can be erased once it is offered again")

        // What an unload must not drop is a drive still mounted, which is the whole of finding A.
        var mixed = Custody()
        mixed.show(other)
        try? mixed.opening(one)
        try? mixed.opening(disk("disk7s1"))
        mixed.forget(named: one.name)
        Report.same(
            mixed.shown, [disk("disk7s1")], "a drive with a volume open on it stays in the list")
        Report.same(mixed.open, [disk("disk7s1")], "and keeps its claim")

        // A load this module refused is still a disk it was offered. Reachable: work begins on a
        // drive, the drive is ejected while it runs, and the drive is offered again before it ends.
        var offeredAgain = Custody()
        offeredAgain.show(one)
        _ = try? offeredAgain.begin(writing: true)
        offeredAgain.forget(named: one.name)
        var whileRunning: Int32 = 0
        do {
            try offeredAgain.opening(one)
        } catch let refusal as MaintenanceRefusal {
            whileRunning = refusal.code
        } catch {
            whileRunning = -1
        }
        Report.same(whileRunning, EBUSY, "a load lands on a drive an operation is inside")
        Report.same(
            offeredAgain.shown, [one], "and the drive it was refused for is counted all the same")

        var refusedWhileOpen = Custody()
        try? refusedWhileOpen.opening(one)
        try? refusedWhileOpen.opening(one)
        Report.same(
            refusedWhileOpen.shown, [one], "a disk offered twice is still one disk")
    }

    /// The module itself, and not only the policy inside it, refuses to work on a disk it has not
    /// been handed. Nothing here needs a device, which is the point: the refusal comes first.
    static func aModuleHandedNothingMaintainsNothing() {
        let module = BromoFileSystem()
        Report.expect(module.custodyNow.shown.isEmpty, "a module starts having been shown no disk")
        Report.expect(module.custodyNow.working.isEmpty, "and with nothing running on it")
        for writing in [true, false] {
            Report.same(
                refusal { try module.takeForMaintenance(writing: writing).1 }.code, ENXIO,
                "so there is nothing for a check or an erase to act on")
        }
        Report.expect(
            module.custodyNow.working.isEmpty,
            "and a refused operation leaves nothing taken behind it")
    }

    /// A check run beside a mounted volume says what its answer is worth, not how it was obtained.
    static func aCheckOnAMountedDiskSaysWhatItsAnswerIsWorth() {
        let one = disk("disk4s2")
        let other = disk("disk9s1", bytes: 32 << 20)
        let caveat = MountedCaveat(one)

        // Whether there is anything to qualify is a question about what this module has open, so it
        // is answered where that is known rather than in the glue that calls FSKit.
        var mounted = Custody()
        try? mounted.opening(one)
        Report.expect(
            mounted.caveat(for: one, writing: false) != nil,
            "a check that reports on a mounted drive carries the caveat")
        Report.expect(
            mounted.caveat(for: one, writing: true) == nil,
            "a check that mends does not, because it is refused on a mounted drive anyway")
        Report.expect(
            mounted.caveat(for: other, writing: false) == nil,
            "and a check of a drive nothing of ours is open on carries nothing")
        Report.expect(
            Custody().caveat(for: one, writing: false) == nil,
            "nor does one of a drive this module has never opened")

        // What a person is told and what the client is told come from one value, so that a refusal
        // cannot reach the log while an I/O error reaches Disk Utility.
        let refused = BromoFileSystem.ending(of: MaintenanceRefusal(code: ENODEV, reason: "two"))
        Report.same(
            BromoFileSystem.lastLines(refused, caveat: nil), ["two"],
            "a refusal this module made says why")
        Report.same(
            (BromoFileSystem.outcome(refused) as? NSError)?.code, Int(ENODEV),
            "and gives the client the number that refusal carried")

        let failed = BromoFileSystem.ending(of: NTFSError.refused(NTFSErrno.notEmpty, "full"))
        Report.expect(
            BromoFileSystem.lastLines(failed, caveat: nil).isEmpty,
            "a refusal the library made has already said why")
        Report.same(
            (BromoFileSystem.outcome(failed) as? NSError)?.code, Int(NTFSErrno.notEmpty),
            "and keeps the number it refused with rather than collapsing into one")

        struct Odd: Error {}
        let unknown = BromoFileSystem.ending(of: Odd())
        Report.expect(
            !BromoFileSystem.lastLines(unknown, caveat: nil).isEmpty,
            "anything else says what little it can")
        Report.same(
            (BromoFileSystem.outcome(unknown) as? NSError)?.code, Int(EIO),
            "and is the one that becomes an I/O error")
        Report.expect(
            BromoFileSystem.outcome(.done) == nil, "an operation that worked gives back no error")

        // Every way an operation can end carries the caveat, because the ending is the verdict and
        // a caveat one line earlier in a log is a caveat a person may never see. Every way, listed
        // here rather than sampled: the case that was missed is the one that would be missed again.
        let endings: [(String, Ending)] = [
            ("one that worked", .done),
            ("one this module refused", .refused(MaintenanceRefusal(code: EBUSY, reason: "no"))),
            ("one the library refused", .failed(NTFSError.refused(NTFSErrno.io, "broken"))),
            ("one that went wrong some other way", .unknown(NTFSError.refused(NTFSErrno.io, "odd"))),
        ]
        for (what, ending) in endings {
            Report.expect(
                BromoFileSystem.lastLines(ending, caveat: caveat).last == caveat.verdict,
                "\(what) beside a mounted volume ends with what that is worth")
            Report.expect(
                !BromoFileSystem.lastLines(ending, caveat: nil).contains(caveat.verdict),
                "\(what) on a disk nothing was mounted on qualifies nothing")
        }
        Report.same(
            BromoFileSystem.lastLines(
                .refused(MaintenanceRefusal(code: EBUSY, reason: "it is mounted")), caveat: caveat),
            ["it is mounted", caveat.verdict],
            "a refusal says why first and then what that is worth")
        Report.expect(
            BromoFileSystem.lastLines(.done, caveat: nil).isEmpty,
            "and a check that worked on a disk nothing was mounted on says nothing at the end")

        // The opening lines are one composition too, so the caveat cannot be dropped from the start
        // while the end still carries it.
        let opening = BromoFileSystem.firstLines(
            "checking", disk("disk4s2"), holding: "an NTFS volume", caveat: caveat)
        Report.same(opening.count, 2, "a check beside a mounted volume opens with two lines")
        Report.expect(
            opening.first?.contains("checking disk4s2") == true
                && opening.first?.contains("an NTFS volume") == true,
            "the first says what was taken and what is on it: \(opening.first ?? "")")
        Report.same(opening.last, caveat.opening, "and the second says what the answer is worth")
        Report.same(
            BromoFileSystem.firstLines(
                "erasing", disk("disk4s2"), holding: "nothing", caveat: nil
            ).count, 1,
            "an operation with nothing to qualify opens with one")

        for line in [caveat.opening, caveat.verdict] {
            Report.expect(line.contains("disk4s2"), "each line names the disk: \(line)")
            // The consequence and what to do about it. A line that only said the check reads the
            // disk rather than memory would be true and would leave a person no better off in
            // front of a red verdict.
            Report.expect(line.contains("eject it"), "and says what to do: \(line)")
            Report.expect(
                line.contains("before believing") || line.contains("before acting"),
                "and what not to do until then: \(line)")
        }
    }

    /// What the module decides about a disk it is handed, driven with one FSKit never handed over.
    ///
    /// Everything below lives between the FSKit entry points and the policy, which is where the
    /// decisions this module makes have been unreachable in every round so far.
    static func theModuleDecidesAboutTheDiskItHolds() {
        let module = BromoFileSystem()
        let drive = FakeDisk("disk4s2")
        let claimed = Custody.Identity(drive)

        try? module.claim(loading: drive)
        let reading = try? module.takeForMaintenance(writing: false)
        Report.expect(
            reading?.2 != nil, "a check that reports on a disk a volume is open on is given a caveat")
        Report.expect(
            reading?.2?.opening.contains(drive.bsdName) == true, "and it names that disk")
        if let taken = reading {
            module.releaseMaintenance(taken.1)
        }
        Report.same(
            refusal { try module.takeForMaintenance(writing: true).1 }.code, EBUSY,
            "while an erase of it is refused")

        // The resource an unload names can report a different extent from the one that was loaded.
        // Keyed on anything but the name, the claim would never come back and the drive would be
        // unusable for the life of the module.
        module.forgetResource(FakeDisk("disk4s2", blockSize: 0, blockCount: 0))
        module.remember(drive)
        Report.expect(
            (try? module.takeForMaintenance(writing: true)) != nil,
            "an unload releases the claim whatever the resource it names reports")

        // The re-read before writing, which is what holds a format to the extent it was given.
        Report.expect(
            (try? BromoFileSystem.confirm(drive, is: claimed)) != nil,
            "a disk still reporting what it reported is what was claimed")
        Report.expect(
            (try? BromoFileSystem.confirm(
                FakeDisk("disk4s2", blockSize: 512, blockCount: 16), is: claimed)) == nil,
            "one reporting a different extent is refused before anything is written")
        let revoked = FakeDisk("disk4s2")
        revoked.isRevoked = true
        Report.expect(
            (try? BromoFileSystem.confirm(revoked, is: claimed)) == nil,
            "and so is one taken away from this module")

        // The sector the log names what is about to be destroyed from.
        var boot = [UInt8](repeating: 0, count: 512)
        boot.replaceSubrange(3 ..< 11, with: Array("NTFS    ".utf8))
        let carrying = FakeDisk("disk9s1").holding(boot)
        Report.same(
            (try? BromoFileSystem.firstSector(of: carrying)).map(whatASectorHolds), "an NTFS volume",
            "what a disk holds is read from the disk")
        Report.same(
            (try? BromoFileSystem.firstSector(of: FakeDisk("disk9s1"))).map(whatASectorHolds),
            "nothing", "and an empty one says so")
    }

    /// The module keeps what it was shown, which is the whole of the interlock protecting an erase.
    ///
    /// ExtensionKit builds the principal class once per process, so custody lives as long as the
    /// process does. A module that forgot between two asks would let a startFormat run against a
    /// disk no probe confirmed.
    static func theExtensionHandsOutTheOneModule() {
        let module = BromoFileSystem()
        module.remember(FakeDisk("disk9s1"))
        Report.same(
            module.custodyNow.shown.count, 1,
            "what the module was shown is still there when the system asks again")
    }

    /// What the Finder and Disk Utility show for a drive is the name its owner gave it.
    ///
    /// The module used to answer every probe with the same word, so every NTFS drive appeared under
    /// it whatever it was called. The image these tests run against is formatted as BROMOFS.
    static func aVolumeIsShownUnderItsOwnName(_ image: String) {
        guard let device = try? FileDevice(path: image),
            let library = try? NTFSVolume(device: device)
        else {
            Report.failures.append("the formatted image would not open")
            return
        }
        Report.same(
            (try? library.label()) ?? nil, "BROMOFS",
            "a volume is read for its own name rather than given one")
    }

    /// Before an erase, the module says what is about to be destroyed rather than what it remembers.
    static func aSectorSaysWhatIsOnTheDiskBeforeItGoes(_ image: String) {
        let volume = (try? Data(contentsOf: URL(fileURLWithPath: image))).map { [UInt8]($0.prefix(512)) }
        Report.same(
            volume.map(whatASectorHolds), "an NTFS volume",
            "the volume this suite runs against reads as what it is")

        Report.same(whatASectorHolds([UInt8](repeating: 0, count: 512)), "nothing", "an empty disk")
        var signed = [UInt8](repeating: 0, count: 512)
        signed[510] = 0x55
        signed[511] = 0xAA
        Report.expect(
            whatASectorHolds(signed).contains("does not recognise"),
            "a boot signature this module cannot read is said to be something")
        Report.expect(
            whatASectorHolds([UInt8](repeating: 0xAB, count: 512)).contains("does not recognise"),
            "and so is anything else that is not zeros")
        Report.expect(
            whatASectorHolds([0, 1, 2]).contains("too little"),
            "a sector too short to read says so rather than guessing")
    }

    /// A request for exactly these attributes and no others.
    static func wanting(_ attributes: FSItem.Attribute) -> FSItem.GetAttributesRequest {
        let request = FSItem.GetAttributesRequest()
        request.wantedAttributes = attributes
        return request
    }
}
