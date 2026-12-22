// The volume FSKit mounts, and the storage it reads through.

import FSKit
import Foundation
import NTFSVolume

/// Where a listing puts what it found.
///
/// FSKit's packer cannot be made outside FSKit, so the one call `enumerateDirectory` needs of it is
/// named here and the framework's packer is taught to answer it. That is what lets a test drive a
/// listing at all.
protocol EntryPacker {
    /// Take one entry, answering false when there is no room for it and the listing must stop.
    func pack(
        name: FSFileName,
        type: FSItem.ItemType,
        id: FSItem.Identifier,
        nextCookie: FSDirectoryCookie,
        attributes: FSItem.Attributes?
    ) -> Bool
}

extension FSDirectoryEntryPacker: EntryPacker {
    func pack(
        name: FSFileName,
        type: FSItem.ItemType,
        id: FSItem.Identifier,
        nextCookie: FSDirectoryCookie,
        attributes: FSItem.Attributes?
    ) -> Bool {
        packEntry(name: name, itemType: type, itemID: id, nextCookie: nextCookie, attributes: attributes)
    }
}

/// A block device as storage the library can read and write.
///
/// Every call arrives with the volume's lock already held, so this type takes none of its own. It
/// does nothing but move bytes, which is what keeps it from ever waiting on its own caller.
final class BlockDevice: NTFSDevice {
    private let resource: DiskResource

    init(resource: DiskResource) {
        self.resource = resource
    }

    var isWritable: Bool { resource.isWritable }

    func readBytes(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard let start = off_t(exactly: offset) else {
            throw NTFSError.refused(NTFSErrno.overflow, "the offset asked for is past what the device can address")
        }
        let got = try resource.read(into: buffer, startingAt: start, length: buffer.count)
        guard got == buffer.count else {
            throw NTFSError.refused(NTFSErrno.io, "the device gave back fewer bytes than were asked of it")
        }
    }

    func writeBytes(at offset: UInt64, from buffer: UnsafeRawBufferPointer) throws {
        guard let start = off_t(exactly: offset) else {
            throw NTFSError.refused(NTFSErrno.overflow, "the offset asked for is past what the device can address")
        }
        let put = try resource.write(from: buffer, startingAt: start, length: buffer.count)
        guard put == buffer.count else {
            throw NTFSError.refused(NTFSErrno.io, "the device took fewer bytes than were given to it")
        }
    }
}

/// An NTFS volume, as the operations FSKit asks of one.
///
/// The library behind this is one cursor through a volume, and what serialises this class is that
/// volume's lock, taken once per operation rather than once per call: an operation that let go
/// between a read and the write it decided on would act on an answer another thread had already
/// made untrue. Nothing here holds it across a call back into FSKit. A listing reads a page and
/// everything it needs about that page under one hold, lets go, and only then packs, because the
/// packer is FSKit's and calling into it under a lock stops a client that legitimately has two
/// things open.
@objc(BromoVolume)
final class BromoVolume: FSVolume, FSVolume.Operations, FSVolume.PathConfOperations,
    FSVolume.ReadWriteOperations, FSVolume.XattrOperations,
    FSVolumeKernelOffloadedIOOperations, FSVolume.PreallocateOperations, FSVolume.ItemDeactivation
{
    /// Entries one page of a listing asks the library for.
    ///
    /// Each slot is the better part of a kilobyte, so a page is a trade between the space it costs
    /// and how often a listing gives up the volume's lock. A directory of any size takes several.
    private static let pageSize = 32

    /// The positions a listing spends on the two entries it makes up itself.
    private static let syntheticEntries: UInt64 = 2

    /// The longest name NTFS stores, in UTF-16 code units.
    ///
    /// A file name and a stream name are both counted by a single byte in the structure carrying
    /// them, so this is the limit for an extended attribute's name as much as for a file's.
    private static let nameLimit = 255

    /// The one stream that is not an extended attribute.
    ///
    /// A `._` companion folded into the file it belongs to lives here, and it is reachable as that
    /// file in its own right. Reported as an attribute it would be copied off the volume as literal
    /// bytes instead of as a companion, and set or deleted through the attribute surface it would be
    /// destroyed behind the back of the path that owns it.
    private static let companion = NTFSVolume.companionStream

    /// The attribute macOS uses to note which program wrote a file, which this volume does not keep.
    private static let provenance = "com.apple.provenance"

    /// The largest extended attribute this volume carries.
    ///
    /// An extended attribute is read and written whole, here and in the kernel above, so a value
    /// larger than this is refused rather than allocated: a named stream may be as large as the
    /// volume, and nothing the Finder writes as one comes near this.
    private static let xattrLimit: UInt64 = 16 << 20

    /// How many names NTFS lets one file answer to.
    private static let linkLimit = 1024
    /// NTFS keeps a file's size in a signed sixty four bit field.
    private static let fileSizeBits = 64

    /// The bits of a mode NTFS keeps, which are the permissions and the three beside them.
    private static let modeBits: UInt32 = 0o7777

    /// The DOS bit that hides a name, which is the one bit of them the kernel has a flag for.
    private static let dosHidden: UInt64 = 0x2

    /// The DOS bit that refuses writes, kept as the closest thing NTFS has to a permission.
    private static let dosReadOnly: UInt64 = 0x1

    private let volume: NTFSVolume
    private let items = ItemTable()

    /// Who everything on the volume belongs to.
    ///
    /// NTFS stores no Unix owner, so somebody has to be named, and it is whoever is running this
    /// extension rather than root: the Finder checks ownership before it writes, so a volume owned
    /// by root is one the terminal can write and the Finder cannot.
    private let owner = getuid()

    /// The group everything belongs to, named for the same reason and from the same process.
    private let group = getgid()

    /// Whether the storage underneath can take a write at all.
    ///
    /// A locked disk or a resource the system handed over for reading opens read-only without the
    /// mount saying so, which leaves this class as the only thing that can refuse an open for write.
    private let writable: Bool

    /// The disk itself, which is what the kernel is pointed at when it reads and writes for itself.
    ///
    /// Absent only under test, where the volume is an image file and nothing asks for extents.
    private let resource: FSBlockDeviceResource?

    init(
        volume: NTFSVolume, identifier: FSVolume.Identifier, name: String, writable: Bool,
        resource: FSBlockDeviceResource? = nil
    ) {
        self.volume = volume
        self.writable = writable
        self.resource = resource
        super.init(volumeID: identifier, volumeName: FSFileName(string: name))
    }

    // MARK: - What the volume is

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let capabilities = FSVolume.SupportedCapabilities()
        // Only what this module actually does. A journal and sparse files are both things NTFS has
        // and this module does not use, and claiming either would have the kernel skip work of its
        // own on the strength of it.
        capabilities.supportsSymbolicLinks = true
        capabilities.supportsHiddenFiles = true
        capabilities.supports2TBFiles = true
        capabilities.supports64BitObjectIDs = true
        capabilities.doesNotSupportImmutableFiles = true
        capabilities.caseFormat = .insensitiveCasePreserving
        return capabilities
    }

    var volumeStatistics: FSStatFSResult {
        let result = FSStatFSResult(fileSystemTypeName: "ntfs")
        guard let statistics = try? volume.statistics() else {
            return result
        }
        result.blockSize = Int(clamping: statistics.blockSize)
        result.ioSize = Int(clamping: statistics.blockSize)
        result.totalBlocks = statistics.totalBlocks
        result.freeBlocks = statistics.freeBlocks
        result.availableBlocks = statistics.freeBlocks
        result.usedBlocks = statistics.totalBlocks - min(statistics.freeBlocks, statistics.totalBlocks)
        result.totalBytes = statistics.totalBytes
        result.freeBytes = statistics.freeBytes
        result.availableBytes = statistics.freeBytes
        result.usedBytes = statistics.totalBytes - min(statistics.freeBytes, statistics.totalBytes)
        return result
    }

    var maximumLinkCount: Int { Self.linkLimit }

    var maximumNameLength: Int { Self.nameLimit }

    var restrictsOwnershipChanges: Bool { false }

    var truncatesLongNames: Bool { false }

    var maximumXattrSize: Int { Int(Self.xattrLimit) }

    /// Left unsaid, the system reads the limit as nothing and the Finder refuses any file over 4 GB.
    var maximumFileSizeInBits: Int { Self.fileSizeBits }

    // MARK: - Coming and going

    func activate(options: FSTaskOptions, replyHandler: @escaping (FSItem?, (any Error)?) -> Void) {
        do {
            replyHandler(try activate(), nil)
        } catch {
            replyHandler(nil, failure(error))
        }
    }

    func deactivate(options: FSDeactivateOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        // Nothing maps the volume from here, so whatever room was taken for the kernel and never
        // written goes back now rather than staying on the drive as space no file is using.
        for item in items.forgetAll() {
            finish(with: item, held: true)
        }
        try? volume.withVolume { _ in
            sparing.removeAll()
            spareWatch?.cancel()
            spareWatch = nil
        }
        replyHandler(nil)
    }

    func mount(options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        // Nothing to do that activation has not done. The volume is open, and refusing here rather
        // than there would leave the open handle with nobody to close it.
        replyHandler(nil)
    }

    func unmount(replyHandler: @escaping () -> Void) {
        do {
            try volume.synchronize()
            let report = (try? volume.withVolume { try $0.cacheReport() }) ?? "no report"
            Events.closed("unmounted, settled: \(report)")
        } catch {
            Events.refused((error as? NTFSError)?.errnoCode ?? EIO, "the settle at unmount: \(error)")
        }
        replyHandler()
    }

    /// The file at the root that asks for writes to be held back.
    ///
    /// Kept on the volume rather than in a setting because that is the granularity it belongs at:
    /// it is a statement about one drive, it travels with the drive, and it needs nothing shared
    /// between the app and this extension, which are separate sandboxed processes with no common
    /// container. A file rather than a stream on the root, because a directory holds no streams
    /// here; and named so that somebody who finds it on Windows can tell what it is and delete it.
    static let deferMarker = ".bromo-fast-copying"

    /// Whether this volume asked for writes to be held back, read once when it was activated.
    ///
    /// Read once rather than per call: it is a property of the drive, and a setting that changed
    /// under a copy would make the copy mean two different things at once. Taking it off takes
    /// effect the next time the drive is mounted.
    private var defersWrites = false

    /// Files holding room taken ahead of their writer. Touched only inside the volume's lock.
    private var sparing: [UInt64: BromoItem] = [:]

    /// What looks at those files, running only while there are any.
    private var spareWatch: DispatchSourceTimer?

    /// Seconds between looks. Room is given back at the second look that finds its writer stopped.
    private static let spareLook = 2

    /// Start looking at spare room, if nothing is already. Called inside the volume's lock.
    private func watchSpare() {
        guard spareWatch == nil else {
            return
        }
        let watch = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watch.schedule(
            deadline: .now() + .seconds(Self.spareLook), repeating: .seconds(Self.spareLook))
        watch.setEventHandler { [weak self] in
            self?.giveBackSpare()
        }
        spareWatch = watch
        watch.resume()
    }

    /// Give back room taken ahead of writers that have stopped.
    ///
    /// The kernel says nothing when a file it was writing is closed unless asked to for every file,
    /// and being asked for every file is a round trip for each one that was only read. So the room
    /// is watched instead: a writer that begins nothing and asks for nothing between two looks has
    /// stopped, and one that had not simply takes the room again with its next request.
    private func giveBackSpare() {
        try? volume.withVolume { session in
            for (id, item) in sparing {
                guard item.offload.spare, items.holds(item) else {
                    sparing.removeValue(forKey: id)
                    continue
                }
                // A write still on its way lands inside what is kept, so it is not waited for.
                guard item.offload.idle else {
                    item.offload.idle = true
                    continue
                }
                sparing.removeValue(forKey: id)
                item.offload.spare = false
                // The kernel still holds the item, and with it everything it was told of.
                try? session.trim(
                    id,
                    keeping: max(item.offload.mapped, item.offload.promised, item.offload.owed))
            }
            if sparing.isEmpty {
                spareWatch?.cancel()
                spareWatch = nil
            }
        }
    }

    /// Settle the volume, as hard as the caller asked for.
    ///
    /// The flags come from `mount.h` and mean what they mean there. `noWait` starts the work without
    /// waiting on the medium, which is what the periodic syncer asks for and what a copy triggers
    /// again and again; answering every one of those with a full durable settle is what made writing
    /// a directory of small files cost a pass over the metadata per file rather than per batch.
    ///
    /// Neither answer touches the volume's dirty mark. That mark says a writer is in flight, which
    /// stays true for as long as the volume is mounted for writing, and it is taken back on unmount
    /// where it belongs.
    func synchronize(flags: FSSyncFlags, replyHandler: @escaping ((any Error)?) -> Void) {
        do {
            // Read as a mask rather than compared, because the header says so: these are the flags
            // from `mount.h` and more than one of them can be set. Asking for no wait is only worth
            // honouring when nothing in the same call asked to be waited for.
            // A drive told to hold writes back answers every settle at once. What that gives up is
            // exactly what it sounds like: a program that asked for its file to be on the medium is
            // told yes before it is. Copying a directory calls that once per file, and honouring
            // each one costs a pass over the medium per file rather than per batch — the difference
            // between minutes and an hour on a slow drive. The writes still land, on this volume's
            // own schedule; what is lost is the promise about when. Unplugging mid-copy loses more
            // than it otherwise would, which is why nothing turns this on by itself.
            if defersWrites {
                replyHandler(nil)
                return
            }
            let asked = flags.rawValue
            let mustWait =
                asked & FSSyncFlags.wait.rawValue != 0 || asked & FSSyncFlags.dWait.rawValue != 0
            if !mustWait && asked & FSSyncFlags.noWait.rawValue != 0 {
                // Started, not waited for: the cache writes on its own as it fills, and the work
                // reaches the medium without a barrier being paid for on every file.
                replyHandler(nil)
                return
            }
            // A length still owed with no write on its way is one the kernel had nothing to fill for,
            // and a program that asked for its file to be on the medium is asking for that too.
            try volume.withVolume { session in
                for item in items.all() where item.offload.owed > 0 && item.offload.writing == 0 {
                    try session.settle(item.id, upTo: item.offload.owed)
                    item.offload.owed = 0
                }
            }
            try volume.flush()
            replyHandler(nil)
        } catch {
            replyHandler(failure(error))
        }
    }

    /// Open the root, which FSKit keeps for the life of the volume as the start of every path.
    func activate() throws -> BromoItem {
        // Read the root before answering: a volume whose root cannot be read is one that should
        // fail to mount rather than fail at the first listing.
        let root = try volume.withVolume { try $0.attributes(of: NTFSVolume.rootItem) }
        defersWrites = (try? volume.withVolume {
            try $0.lookupID(Self.deferMarker, in: NTFSVolume.rootItem)
        }) != nil
        return items.item(
            id: NTFSVolume.rootItem,
            parent: FSItem.Identifier.parentOfRoot.rawValue,
            sequence: root.sequence
        )
    }

    // MARK: - Metadata

    func getAttributes(
        _ desired: FSItem.GetAttributesRequest,
        of item: FSItem,
        replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            let (attributes, shown) = try volume.withVolume { session in
                let attributes = try session.attributes(of: found.id)
                try verify(found, against: attributes)
                return (attributes, try shown(for: found, being: attributes, in: session))
            }
            replyHandler(describe(attributes, parent: found.parent, as: shown), nil)
        } catch {
            replyHandler(nil, failure(error))
        }
    }

    func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest,
        on item: FSItem,
        replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            let (attributes, shown) = try volume.withVolume { session in
                let current = try session.attributes(of: found.id)
                try verify(found, against: current)
                let attributes = try apply(
                    newAttributes, to: found.id, held: found, being: current, in: session)
                return (attributes, try shown(for: found, being: attributes, in: session))
            }
            replyHandler(describe(attributes, parent: found.parent, as: shown), nil)
        } catch {
            replyHandler(nil, failure(error))
        }
    }

    // MARK: - Names

    func lookupItem(
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        do {
            let parent = try known(directory)
            let wanted = try spelling(of: name)
            let found = try volume.withVolume { try $0.lookup(wanted, in: parent.id) }
            let item = items.item(
                id: found.id, parent: parent.id, sequence: found.attributes.sequence)
            replyHandler(item, FSFileName(string: wanted), nil)
        } catch {
            replyHandler(nil, nil, failure(error))
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler: @escaping ((any Error)?) -> Void) {
        if let ours = item as? BromoItem {
            finish(with: ours, held: items.holds(ours))
            items.forget(ours)
        }
        replyHandler(nil)
    }

    func readSymbolicLink(
        _ item: FSItem,
        replyHandler: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            let target = try volume.withVolume { try $0.linkTarget(of: found.id) }
            replyHandler(FSFileName(string: target), nil)
        } catch {
            replyHandler(nil, failure(error))
        }
    }

    func createItem(
        named name: FSFileName,
        type: FSItem.ItemType,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        do {
            guard let kind = ItemKind(type) else {
                throw NTFSError.refused(NTFSErrno.invalid, "that kind of item cannot be created on NTFS")
            }
            let (item, name) = try make(name, in: directory, kind: kind, target: nil, with: newAttributes)
            replyHandler(item, name, nil)
        } catch {
            replyHandler(nil, nil, failure(error))
        }
    }

    func createSymbolicLink(
        named name: FSFileName,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        linkContents contents: FSFileName,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        do {
            let target = try spelling(of: contents)
            let (item, name) = try make(
                name, in: directory, kind: .symlink, target: target, with: newAttributes)
            replyHandler(item, name, nil)
        } catch {
            replyHandler(nil, nil, failure(error))
        }
    }

    func createLink(
        to item: FSItem,
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        do {
            let linked = try known(item)
            let parent = try known(directory)
            let wanted = try spelling(of: name)
            _ = try volume.withVolume { try $0.link(linked.id, as: wanted, in: parent.id) }
            // No new item: both names reach the record the caller already holds, and handing back a
            // second item for it would have FSKit treating one object as two.
            replyHandler(FSFileName(string: wanted), nil)
        } catch {
            replyHandler(nil, failure(error))
        }
    }

    func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        fromDirectory directory: FSItem,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        do {
            let parent = try known(directory)
            let gone = try known(item)
            let doomed = try spelling(of: name)
            try volume.withVolume { session in
                try withhold(gone, in: session)
                try session.remove(doomed, in: parent.id)
            }
            // The record is free from here, so the item standing for it must not be handed out for
            // whatever takes the record next, and a call still holding it is told so.
            items.forget(gone)
            replyHandler(nil)
        } catch {
            replyHandler(failure(error))
        }
    }

    func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        to destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?,
        replyHandler: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        do {
            let moved = try known(item)
            let from = try known(sourceDirectory)
            let to = try known(destinationDirectory)
            let wanted = try spelling(of: destinationName)
            let leaving = try spelling(of: sourceName)
            try volume.withVolume { session in
                if let replaced = overItem as? BromoItem, items.holds(replaced) {
                    try withhold(replaced, in: session)
                }
                try session.rename(leaving, in: from.id, to: wanted, in: to.id)
            }
            // The library clears the way for the new name itself, so whatever stood there is gone
            // and its item must stop standing for the record.
            if let replaced = overItem as? BromoItem {
                items.forget(replaced)
            }
            items.moved(moved, to: to.id)
            replyHandler(FSFileName(string: wanted), nil)
        } catch {
            replyHandler(nil, failure(error))
        }
    }

    // MARK: - Listing

    func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        replyHandler: @escaping (FSDirectoryVerifier, (any Error)?) -> Void
    ) {
        do {
            let current = try enumerate(
                directory, startingAt: cookie, verifier: verifier, attributes: attributes,
                into: packer)
            replyHandler(current, nil)
        } catch {
            replyHandler(verifier, failure(error))
        }
    }

    /// Pack what `directory` holds from `cookie` on, answering the version the listing saw.
    ///
    /// The cookie is a position in a sequence of this volume's own making: the two entries a caller
    /// with no attributes wants come first, then the library's own listing. The version is the time
    /// the directory's record last changed, which every change to the index moves, and it is read
    /// again under the same hold as every page: a cookie names a position, and a page read after the
    /// directory shifted is a page of somewhere else.
    func enumerate(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        into packer: some EntryPacker
    ) throws -> FSDirectoryVerifier {
        let found = try known(directory)
        var position = cookie.rawValue
        var current = try volume.withVolume { session -> FSDirectoryVerifier in
            let read = try session.attributes(of: found.id)
            try verify(found, against: read)
            return try version(of: read, matching: verifier)
        }

        if attributes == nil {
            // A caller that asked for attributes synthesises these two itself, and packing them
            // here as well would have it see each of them twice.
            if position == 0 {
                guard pack(".", found.id, .directory, after: 1, into: packer) else {
                    return current
                }
                position = 1
            }
            if position == 1 {
                guard pack("..", found.parent, .directory, after: 2, into: packer) else {
                    return current
                }
                position = 2
            }
        } else {
            position = max(position, Self.syntheticEntries)
        }

        var next = position - Self.syntheticEntries
        while true {
            // One hold covers the version, the page and everything the page's entries need, so what
            // is packed below is one consistent view of the directory rather than several.
            let read = try volume.withVolume { session -> (entries: [Packed], cookie: UInt64) in
                current = try version(of: try session.attributes(of: found.id), matching: current)
                let page = try session.enumerate(in: found.id, from: next, capacity: Self.pageSize)
                var packed: [Packed] = []
                for (offset, entry) in page.entries.enumerated() {
                    // The directory itself is already packed above under the name a caller expects,
                    // and only the root holds an entry for it.
                    if entry.name == "." {
                        continue
                    }
                    packed.append(
                        try prepare(
                            entry, in: found.id,
                            after: next + UInt64(offset) + 1 + Self.syntheticEntries,
                            attributes: attributes, in: session))
                }
                return (packed, page.cookie)
            }
            if read.cookie == next {
                return current
            }
            for entry in read.entries {
                guard packer.pack(
                    name: FSFileName(string: entry.name), type: entry.type,
                    id: identifier(entry.id), nextCookie: FSDirectoryCookie(rawValue: entry.after),
                    attributes: entry.attributes)
                else {
                    return current
                }
            }
            next = read.cookie
        }
    }

    // MARK: - Content

    func read(
        from item: FSItem,
        at offset: off_t,
        length: Int,
        into buffer: FSMutableFileDataBuffer,
        replyHandler: @escaping (Int, (any Error)?) -> Void
    ) {
        do {
            let got = try buffer.withUnsafeMutableBytes { raw in
                try read(item, at: offset, into: UnsafeMutableRawBufferPointer(rebasing: raw.prefix(length)))
            }
            replyHandler(got, nil)
        } catch {
            replyHandler(0, failure(error))
        }
    }

    func write(
        contents: Data,
        to item: FSItem,
        at offset: off_t,
        replyHandler: @escaping (Int, (any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            guard let start = UInt64(exactly: offset) else {
                throw NTFSError.refused(NTFSErrno.invalid, "a write cannot start before the file does")
            }
            let written = try volume.withVolume { try $0.write(contents, to: found.id, at: start) }
            replyHandler(written, nil)
        } catch {
            replyHandler(0, failure(error))
        }
    }

    /// Fill `buffer` from `item`, which is short at the end of the file and empty past it.
    func read(_ item: FSItem, at offset: off_t, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let found = try known(item)
        guard let start = UInt64(exactly: offset) else {
            throw NTFSError.refused(NTFSErrno.invalid, "a read cannot start before the file does")
        }
        let content = try volume.withVolume { try $0.read(found.id, at: start, count: buffer.count) }
        content.copyBytes(to: buffer.bindMemory(to: UInt8.self), count: content.count)
        return content.count
    }

    // MARK: - Opening and closing

    // Neither is answered here, on purpose. A volume that does not take them is not asked, and each
    // was a round trip to this process for every file touched while doing nothing the other calls
    // do not: a write to a read only volume is refused where it is made, and nothing is held open.

    // MARK: - Extended attributes

    func getXattr(
        named name: FSFileName,
        of item: FSItem,
        replyHandler: @escaping (Data?, (any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            let stream = try streamName(of: name)
            let value = try volume.withVolume { session -> Data in
                let held = try session.attributes(of: found.id, stream: stream)
                // The stream's own record is what was just read, so this costs no read of its own.
                try verify(found, against: held)
                guard held.size <= Self.xattrLimit, let count = Int(exactly: held.size) else {
                    throw NTFSError.refused(E2BIG, "the stream is longer than an attribute can carry")
                }
                let value = try session.read(found.id, stream: stream, at: 0, count: count)
                // A value handed over short would read as the whole of it, since nothing above knows
                // what length was asked for.
                guard value.count == count else {
                    throw NTFSError.refused(NTFSErrno.io, "the stream gave back less than it holds")
                }
                return value
            }
            replyHandler(value, nil)
        } catch {
            replyHandler(nil, absence(error))
        }
    }

    func setXattr(
        named name: FSFileName,
        to value: Data?,
        on item: FSItem,
        policy: FSVolume.SetXattrPolicy,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            let stream = try streamName(of: name)
            try volume.withVolume { session in
                guard policy != .delete else {
                    return try session.removeStream(stream, of: found.id)
                }
                guard let value else {
                    throw NTFSError.refused(
                        NTFSErrno.invalid, "an attribute with no value can only be deleted")
                }
                guard UInt64(value.count) <= Self.xattrLimit else {
                    throw NTFSError.refused(E2BIG, "the value is longer than an attribute can carry")
                }
                try store(value, as: stream, on: found.id, policy: policy, in: session)
            }
            replyHandler(nil)
        } catch {
            replyHandler(absence(error))
        }
    }

    func listXattrs(
        of item: FSItem,
        replyHandler: @escaping ([FSFileName]?, (any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            let names = try volume.withVolume { session in try session.streams(of: found.id) }
            replyHandler(
                names.filter { $0 != Self.companion }.map { FSFileName(string: $0) }, nil)
        } catch {
            replyHandler(nil, failure(error))
        }
    }

    // MARK: - Turning one side's terms into the other's

    /// One entry read under the hold that produced it, ready to be packed outside it.
    private struct Packed {
        let name: String
        let type: FSItem.ItemType
        let id: UInt64
        let after: UInt64
        let attributes: FSItem.Attributes?
    }

    /// The item behind what FSKit handed back, which must still be the one this volume stands by.
    ///
    /// An item FSKit holds outlives the file it names whenever the record is freed or reused, and
    /// the table stops standing behind it the moment that is known. Reading or writing through such
    /// an item would reach whatever now occupies the record, so it is refused as stale instead.
    private func known(_ item: FSItem) throws -> BromoItem {
        guard let ours = item as? BromoItem else {
            throw NTFSError.refused(NTFSErrno.invalid, "that item was not handed out by this volume")
        }
        guard items.holds(ours) else {
            throw fs_errorForPOSIXError(ESTALE)
        }
        return ours
    }

    /// Check an item against the record it names, now that the record has actually been read.
    ///
    /// This is the case the table cannot catch on its own: a record freed and taken by another file
    /// without anything having listed the directory in between. Reads and writes do not read the
    /// record and so do not pay for this, which costs them nothing, because a record can only be
    /// reused here after a removal this volume made and forgot the item for.
    private func verify(_ item: BromoItem, against attributes: ItemAttributes) throws {
        guard item.sequence == attributes.sequence else {
            items.forget(item)
            throw fs_errorForPOSIXError(ESTALE)
        }
    }

    /// The version a listing reports, refusing a caller resuming against one that has gone.
    private func version(
        of attributes: ItemAttributes, matching held: FSDirectoryVerifier
    ) throws -> FSDirectoryVerifier {
        // A version of zero is the one FSKit reserves for a listing that has not begun, so a
        // directory carrying no time at all is given the first version that is not that.
        let current = FSDirectoryVerifier(rawValue: attributes.changed == 0 ? 1 : attributes.changed)
        guard held == .initial || held == current else {
            throw NSError(
                domain: FSKitErrorDomain, code: FSError.Code.invalidDirectoryCookie.rawValue,
                userInfo: nil)
        }
        return current
    }

    /// Make `name` in `directory` and give it the attributes asked for, or leave nothing behind.
    private func make(
        _ name: FSFileName,
        in directory: FSItem,
        kind: ItemKind,
        target: String?,
        with request: FSItem.SetAttributesRequest
    ) throws -> (FSItem, FSFileName) {
        let parent = try known(directory)
        let wanted = try spelling(of: name)
        let made = try volume.withVolume { session -> (id: UInt64, attributes: ItemAttributes) in
            let id = try session.create(wanted, in: parent.id, kind: kind, target: target)
            do {
                let current = try session.attributes(of: id)
                return (id, try apply(request, to: id, held: nil, being: current, in: session))
            } catch {
                // FSKit is about to be told nothing was made. A name left on the volume that it does
                // not know about is one that answers the next attempt at it with EEXIST from nowhere.
                try? session.remove(wanted, in: parent.id)
                throw error
            }
        }
        return (
            items.item(id: made.id, parent: parent.id, sequence: made.attributes.sequence),
            FSFileName(string: wanted)
        )
    }

    /// Put `value` in `stream`, making or replacing it as `policy` asks.
    ///
    /// The old content goes before the new arrives: a stream left longer than what is written over
    /// it would read back as the new value with the tail of the old one still behind it.
    private func store(
        _ value: Data,
        as stream: String,
        on id: UInt64,
        policy: FSVolume.SetXattrPolicy,
        in session: NTFSVolume.Session
    ) throws {
        // Taken and not kept. macOS sets it on every file a program writes, and a stream a file
        // is two more rewrites of its directory's index per file, plus a stream Windows shows.
        if stream == Self.provenance {
            return
        }
        switch policy {
        case .mustCreate:
            // A stream that is already there is what this reports, and it is made empty.
            try session.createStream(stream, of: id)
        case .mustReplace:
            // The stream's own length is what says it is there, which the library refuses to give
            // for a stream that is not.
            _ = try session.attributes(of: id, stream: stream)
            try session.truncate(id, stream: stream, to: 0)
        default:
            // Setting a value whatever is there now. A write to an absent stream is refused rather
            // than making one, so the create comes first and being told it exists is an answer.
            do {
                try session.createStream(stream, of: id)
            } catch let refusal as NTFSError where refusal.errnoCode == NTFSErrno.exists {
                try session.truncate(id, stream: stream, to: 0)
            }
        }
        guard !value.isEmpty else {
            return
        }
        let written = try session.write(value, to: id, stream: stream, at: 0)
        guard written == value.count else {
            throw NTFSError.refused(NTFSErrno.io, "the volume took only part of the value given")
        }
    }

    /// The stream an extended attribute names, refusing what NTFS cannot hold as a stream name.
    ///
    /// A name of no characters is the unnamed stream, which is the file's own content: letting one
    /// through would have a read of an attribute hand back the file and a write of one overwrite it.
    private func streamName(of name: FSFileName) throws -> String {
        let spelled = try spelling(of: name)
        guard !spelled.isEmpty else {
            throw NTFSError.refused(
                NTFSErrno.invalid, "an attribute with no name is the file's own content")
        }
        guard !spelled.contains(where: { $0 == ":" || $0 == "/" || $0 == "\\" }) else {
            throw NTFSError.refused(
                NTFSErrno.invalid, "a stream name holds none of the characters that separate a path")
        }
        guard spelled.utf16.count <= Self.nameLimit else {
            throw NTFSError.refused(
                NTFSErrno.nameTooLong, "the name is longer than the attribute carrying it can say")
        }
        // Compared without case, because NTFS resolves a name through `$UpCase` and Windows would
        // read a differently cased spelling as the same stream. An exact compare lets one through
        // to sit beside the companion as a second name for what the volume treats as one.
        guard spelled.caseInsensitiveCompare(Self.companion) != .orderedSame else {
            throw NTFSError.refused(EPERM, "that stream is a file of its own, not an attribute")
        }
        return spelled
    }

    /// The error an attribute call reports, where a stream that is not there is the ordinary answer.
    ///
    /// The library says no such file about a stream it cannot find, and every caller of `getxattr`
    /// reads absence as `ENOATTR`: no such file there is the file itself being gone, which it is not.
    private func absence(_ error: any Error) -> any Error {
        guard let refusal = error as? NTFSError, refusal.errnoCode == NTFSErrno.noSuchItem else {
            return failure(error)
        }
        return fs_errorForPOSIXError(ENOATTR)
    }

    /// The name as this volume spells it, refusing bytes that are not a name at all.
    private func spelling(of name: FSFileName) throws -> String {
        guard let spelled = name.string else {
            throw NTFSError.refused(NTFSErrno.invalid, "the name given is not text this volume can store")
        }
        return spelled
    }

    /// Read what packing one entry needs, which is the record itself where the index is not enough.
    private func prepare(
        _ entry: DirectoryEntry,
        in directory: UInt64,
        after: UInt64,
        attributes: FSItem.GetAttributesRequest?,
        in session: NTFSVolume.Session
    ) throws -> Packed {
        // A listing hands FSKit ids rather than items, so nothing is made here; an item already
        // outstanding takes in the sequence, and one the record has outlived is dropped.
        items.noticed(id: entry.id, sequence: entry.sequence)
        // The index caches a kind that calls every reparse point a link, and a listing that says
        // link about a plain file has whatever reads it asking for a target there is none of. Only
        // the entries the index doubts cost the extra read.
        var kind = entry.kind
        var known: ItemAttributes?
        var shown = Shown()
        if attributes != nil || kind == .symlink {
            let read = try session.attributes(of: entry.id)
            kind = read.kind
            known = read
            if attributes != nil {
                let held = items.held(id: entry.id, sequence: read.sequence)
                shown = try self.shown(for: held, being: read, in: session)
            }
        }
        return Packed(
            name: entry.name,
            type: type(of: kind),
            id: entry.id,
            after: after,
            attributes: attributes == nil
                ? nil : known.map { describe($0, parent: directory, as: shown) }
        )
    }

    /// Pack one of the two entries a listing makes up for itself.
    private func pack(
        _ name: String, _ id: UInt64, _ kind: FSItem.ItemType, after: UInt64, into packer: some EntryPacker
    ) -> Bool {
        packer.pack(
            name: FSFileName(string: name),
            type: kind,
            id: identifier(id),
            nextCookie: FSDirectoryCookie(rawValue: after),
            attributes: nil
        )
    }

    /// Change what `request` asks for and report what the item looks like after.
    ///
    /// `being` is the record as it stands, read under the same hold: the length of a directory or a
    /// link is not something to be set, FSKit asks for it to be left alone rather than refused, and
    /// only the record says which of the three this is.
    private func apply(
        _ request: FSItem.SetAttributesRequest,
        to id: UInt64,
        held item: BromoItem?,
        being current: ItemAttributes,
        in session: NTFSVolume.Session
    ) throws -> ItemAttributes {
        var changes = AttributeChanges()
        var consumed: FSItem.Attribute = []
        var resized = false
        if request.isValid(.size), current.kind == .file {
            if let item, item.offload.route == .offloaded {
                try resize(item, from: current.size, to: request.size, in: session)
                resized = true
            } else {
                changes.size = request.size
            }
            consumed.insert(.size)
        }
        if request.isValid(.modifyTime) {
            changes.modified = filetime(from: request.modifyTime)
            consumed.insert(.modifyTime)
        }
        if request.isValid(.accessTime) {
            changes.accessed = filetime(from: request.accessTime)
            consumed.insert(.accessTime)
        }
        if request.isValid(.mode) {
            let asked = request.mode & Self.modeBits
            // The mode an item with none stored already answers is not a change. Every new file
            // arrives asking for exactly that, and storing it costs a rewrite of its folder's index.
            // Nor is the mode it already has: a copy sets the same one several times over.
            let answered = current.mode.map { $0 & Self.modeBits } ?? permissions(of: current)
            if asked != answered {
                changes.mode = asked
            }
            consumed.insert(.mode)
        }
        // Owner and group are not among them. NTFS stores neither, so consuming them would report a
        // chown that took and then answer every later stat with the same owner as before.
        request.consumedAttributes = consumed
        guard consumed != [] else {
            return current
        }
        guard changes != AttributeChanges() else {
            return resized ? try session.attributes(of: id) : current
        }
        return try session.setAttributes(changes, of: id)
    }

    /// What the volume said about an item, in the terms FSKit reads it in.
    private func describe(
        _ attributes: ItemAttributes, parent: UInt64, as shown: Shown
    ) -> FSItem.Attributes {
        let described = FSItem.Attributes()
        described.type = type(of: attributes.kind)
        described.fileID = identifier(attributes.id)
        described.parentID = identifier(parent)
        // The length on the volume trails what the kernel has begun writing, and the kernel must not
        // be told its own file is shorter than it already knows it to be.
        described.size = max(attributes.size, shown.promised)
        described.inhibitKernelOffloadedIO = shown.inhibited
        // What the stream actually costs, counted from the extents backing it rather than from its
        // length. A sparse stream holds nothing where nothing was written and a compressed one
        // holds less than it reads as, so a length rounded up to a cluster is the one answer that
        // is wrong for both, and it is this number that `du` and the Finder report.
        described.allocSize = attributes.occupied
        described.linkCount = UInt32(clamping: attributes.hardLinkCount)
        described.uid = owner
        described.gid = group
        // Nothing can be written through a volume opened for reading, and saying so in the mode
        // is what lets the Finder and anything asking `access` know before they try.
        let mode = attributes.mode ?? permissions(of: attributes)
        described.mode = writable ? mode : mode & ~0o222
        described.flags = attributes.dosAttributes & Self.dosHidden != 0 ? UInt32(UF_HIDDEN) : 0
        described.modifyTime = timespec(from: attributes.modified)
        described.accessTime = timespec(from: attributes.accessed)
        described.changeTime = timespec(from: attributes.changed)
        described.birthTime = timespec(from: attributes.created)
        described.addedTime = timespec(from: attributes.created)
        return described
    }

    /// Permissions for an item nobody has ever given any, which is every file Windows wrote.
    private func permissions(of attributes: ItemAttributes) -> UInt32 {
        let full: UInt32 = attributes.kind == .directory ? 0o755 : 0o644
        return attributes.dosAttributes & Self.dosReadOnly != 0 ? full & ~0o222 : full
    }


    /// An item id as FSKit's type for one, which has no value it refuses.
    private func identifier(_ id: UInt64) -> FSItem.Identifier {
        FSItem.Identifier(rawValue: id) ?? .invalid
    }

    /// What the library calls an item, as what FSKit calls one.
    private func type(of kind: ItemKind) -> FSItem.ItemType {
        switch kind {
        case .file: .file
        case .directory: .directory
        case .symlink: .symlink
        }
    }

    /// The error FSKit takes, which is the errno the library refused with.
    private func failure(_ error: any Error) -> any Error {
        guard let refusal = error as? NTFSError else {
            return error
        }
        Events.refused(refusal.errnoCode, refusal.description)
        return fs_errorForPOSIXError(refusal.errnoCode)
    }
}

extension ItemKind {
    /// The kind FSKit asked for, or nothing for the kinds NTFS has no record shape for.
    init?(_ type: FSItem.ItemType) {
        switch type {
        case .file: self = .file
        case .directory: self = .directory
        case .symlink: self = .symlink
        default: return nil
        }
    }
}

/// Seconds between the start of 1601, which NTFS counts from, and the start of 1970.
private let filetimeEpoch: Int64 = 11_644_473_600

/// Ticks of a hundred nanoseconds in one second, which is the unit NTFS keeps time in.
private let ticksPerSecond: UInt64 = 10_000_000

/// A Windows FILETIME as the kernel's time, which is the same instant counted from 1970.
func timespec(from filetime: UInt64) -> timespec {
    let seconds = Int64(filetime / ticksPerSecond) - filetimeEpoch
    let ticks = filetime % ticksPerSecond
    return timespec(tv_sec: Int(clamping: seconds), tv_nsec: Int(ticks * 100))
}

/// The kernel's time as a Windows FILETIME, which cannot count anything before 1601.
func filetime(from time: timespec) -> UInt64 {
    let seconds = Int64(time.tv_sec) + filetimeEpoch
    guard seconds > 0 else {
        return 0
    }
    return UInt64(seconds) * ticksPerSecond + UInt64(max(time.tv_nsec, 0) / 100)
}

/// Extended attributes through the protocol that replaced the one above.
///
/// Same three operations, and the difference is entirely in what comes back. The older protocol
/// answers a set with nothing, so FSKit has to work out for itself what the volume looks like
/// afterwards, and its own header says what that costs: "this behavior may lead to degraded
/// performance". Measured, it is worse than that sounds. FSKit settles the whole volume after every
/// extended attribute write, synchronously, and macOS writes `com.apple.provenance` to every file
/// it copies — so a copy paid a full durable flush per file and nothing could ever be batched. A
/// directory of 583 small files took 64 seconds; with the settling removed it took 5.7.
///
/// Answering with the free space is what makes that unnecessary. It is read inside the same hold
/// that did the write, which is the isolation `populate(bytes:)` asks for, and it costs nothing:
/// the allocator keeps the count rather than scanning for it.
///
/// The older conformance stays for systems that have only the older protocol.
@available(macOS 27.0, *)
extension BromoVolume: FSVolume.XattrHandler {
    func getXattr(
        named name: FSFileName,
        of item: FSItem,
        context: FSContext,
        replyHandler: @escaping (FSGetXattrResult?, (any Error)?) -> Void
    ) {
        getXattr(named: name, of: item) { value, error in
            guard let value, error == nil else {
                return replyHandler(nil, error)
            }
            replyHandler(FSGetXattrResult(xattrValue: value), nil)
        }
    }

    func setXattr(
        named name: FSFileName,
        to value: Data?,
        on item: FSItem,
        policy: FSVolume.SetXattrPolicy,
        context: FSContext,
        replyHandler: @escaping (FSSetXattrResult?, (any Error)?) -> Void
    ) {
        do {
            let found = try known(item)
            let stream = try streamName(of: name)
            let space = FSFreeSpace()
            try volume.withVolume { session in
                if policy == .delete {
                    try session.removeStream(stream, of: found.id)
                } else {
                    guard let value else {
                        throw NTFSError.refused(
                            NTFSErrno.invalid, "an attribute with no value can only be deleted")
                    }
                    guard UInt64(value.count) <= Self.xattrLimit else {
                        throw NTFSError.refused(
                            E2BIG, "the value is longer than an attribute can carry")
                    }
                    try store(value, as: stream, on: found.id, policy: policy, in: session)
                }
                // Inside the hold, after the write: the number handed back has to be the volume as
                // it is now, or FSKit goes and finds out for itself.
                space.populate(bytes: try session.statistics().freeBytes)
            }
            replyHandler(FSSetXattrResult(freeSpace: space), nil)
        } catch {
            replyHandler(nil, absence(error))
        }
    }

    func listXattrs(
        of item: FSItem,
        context: FSContext,
        replyHandler: @escaping (FSListXattrsResult?, (any Error)?) -> Void
    ) {
        listXattrs(of: item) { names, error in
            guard let names, error == nil else {
                return replyHandler(nil, error)
            }
            replyHandler(FSListXattrsResult(xattrNames: names), nil)
        }
    }
}

// MARK: - Content the kernel reads and writes for itself

extension BromoVolume {
    /// What FSKit is told about reaching an item's content.
    fileprivate struct Shown {
        /// Whether reads and writes are to come through the volume.
        var inhibited = true
        /// How long the content will be once the writes already begun have landed.
        var promised: UInt64 = 0
    }

    /// Stretches one reply carries, past which the kernel asks again from where they stopped.
    private static let stretchesPerReply = 8

    /// The most room taken ahead of a writer in one go.
    private static let mostSpare: UInt64 = 1 << 30

    /// Asked for where a removed file's clusters are given back. Asked for every file it was a
    /// round trip for each one only read; room taken ahead of a writer is watched for instead.
    var itemDeactivationPolicy: FSVolume.ItemDeactivationOptions { .forRemovedItems }

    /// Decide once which way FSKit reaches the content of an item, and read what it is told now.
    ///
    /// A file is handed to the kernel when all of its content is plain clusters on the drive, or
    /// there is none yet. Everything else keeps coming through the volume: a small file held in its
    /// record has no clusters to point at, and a compressed or sparse one does not hold what it
    /// reads as.
    fileprivate func shown(
        for item: BromoItem?, being attributes: ItemAttributes, in session: NTFSVolume.Session
    ) throws -> Shown {
        guard attributes.kind == .file else {
            return Shown()
        }
        guard let item else {
            return Shown(inhibited: !(try session.isOffloadable(attributes.id)))
        }
        if item.offload.route == nil {
            item.offload.route = try session.isOffloadable(item.id) ? .offloaded : .inhibited
        }
        return Shown(
            inhibited: item.offload.route != .offloaded,
            promised: max(item.offload.promised, item.offload.owed))
    }

    /// Set the length of a file the kernel writes for itself.
    ///
    /// Growing gives it clusters and nothing else. Nothing is written to them here: the kernel fills
    /// what it has not written with zeros itself, and a cluster written from both sides is a cluster
    /// holding whichever arrived last. The new length is recorded when the kernel says that landed.
    fileprivate func resize(
        _ item: BromoItem, from current: UInt64, to length: UInt64, in session: NTFSVolume.Session
    ) throws {
        if length > current {
            try session.reserve(item.id, upTo: length)
            item.offload.reserved = true
            item.offload.owed = length
        } else if length < current {
            try session.truncate(item.id, to: length)
            item.offload.mapped = min(item.offload.mapped, length)
        }
        if length <= current {
            item.offload.owed = 0
        }
        item.offload.promised = 0
    }

    /// Keep an item's clusters out of use past its removal, while the kernel may still write them.
    fileprivate func withhold(_ item: BromoItem, in session: NTFSVolume.Session) throws {
        guard item.offload.route == .offloaded, !item.offload.withheld else {
            return
        }
        try session.withhold(item.id, under: item.token)
        item.offload.withheld = true
    }

    /// Square up with an item the kernel has let go of.
    ///
    /// `held` says the item still stands for its record. One that does not names a record that may
    /// be another file's by now, so nothing is done to the record on its account.
    fileprivate func finish(with item: BromoItem, held: Bool) {
        try? volume.withVolume { session in
            if item.offload.withheld {
                item.offload.withheld = false
                try session.release(item.token)
            }
            guard held, item.offload.reserved else {
                return
            }
            // The kernel never said the zeros landed, and the length it was shown is still owed.
            if item.offload.owed > 0 {
                try session.settle(item.id, upTo: item.offload.owed)
            }
            item.offload = Offload(route: item.offload.route)
            if sparing[item.id] === item {
                sparing.removeValue(forKey: item.id)
            }
            try session.trim(item.id, keeping: 0)
        }
    }

    func deactivateItem(_ item: FSItem, replyHandler: @escaping ((any Error)?) -> Void) {
        guard let ours = item as? BromoItem else {
            replyHandler(nil)
            return
        }
        // Whatever it could not do is done when the item is reclaimed, so nothing is reported.
        try? volume.withVolume { session in
            if ours.offload.withheld {
                ours.offload.withheld = false
                try session.release(ours.token)
            }
            guard ours.offload.spare, items.holds(ours) else {
                return
            }
            ours.offload.spare = false
            sparing.removeValue(forKey: ours.id)
            // The kernel still holds the item, and with it everything it was told of.
            try session.trim(
                ours.id,
                keeping: max(ours.offload.mapped, ours.offload.promised, ours.offload.owed))
        }
        replyHandler(nil)
    }

    func blockmapFile(
        _ file: FSItem,
        offset: off_t,
        length: Int,
        flags: FSBlockmapFlags,
        operationID: FSOperationID,
        packer: FSExtentPacker,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        do {
            let found = try known(file)
            guard let start = UInt64(exactly: offset), let span = UInt64(exactly: length) else {
                throw fs_errorForPOSIXError(EINVAL)
            }
            let (end, overflow) = start.addingReportingOverflow(span)
            guard !overflow else {
                throw fs_errorForPOSIXError(EFBIG)
            }
            let writing = flags.contains(.write)
            if writing, !writable {
                throw fs_errorForPOSIXError(EROFS)
            }
            let stretches = try volume.withVolume { session -> [Stretch] in
                var state = found.offload
                if writing {
                    // More than was asked once a writer has shown it keeps coming, so that most of
                    // its requests find the room already there and change nothing on the volume.
                    let spare = min(Self.mostSpare, state.grown)
                    try session.reserve(found.id, upTo: end, spare: spare)
                    state.reserved = true
                    state.spare = state.spare || spare > 0
                    state.idle = false
                    if state.spare {
                        sparing[found.id] = found
                        watchSpare()
                    }
                    if end > state.mapped {
                        state.grown += end - max(state.mapped, start)
                    }
                    if operationID != .unspecified {
                        state.promised = max(state.promised, end)
                        state.writing += 1
                    }
                }
                let reach = max(state.mapped, state.promised, state.owed, writing ? end : 0)
                let stretches = try session.extents(
                    of: found.id, from: aligned(start), until: reach, most: Self.stretchesPerReply)
                if let last = stretches.last {
                    state.mapped = max(state.mapped, last.end)
                }
                found.offload = state
                return stretches
            }
            guard !stretches.isEmpty else {
                throw fs_errorForPOSIXError(EINVAL)
            }
            guard let resource else {
                throw fs_errorForPOSIXError(ENOTSUP)
            }
            for stretch in stretches {
                guard let logical = off_t(exactly: stretch.logical),
                    let physical = off_t(exactly: stretch.physical),
                    let length = Int(exactly: stretch.length)
                else {
                    throw fs_errorForPOSIXError(EOVERFLOW)
                }
                let room = packer.packExtent(
                    resource: resource, type: .data, logicalOffset: logical,
                    physicalOffset: physical, length: length)
                if !room {
                    break
                }
            }
            replyHandler(nil)
        } catch {
            replyHandler(failure(error))
        }
    }

    func completeIO(
        for file: FSItem,
        offset: off_t,
        length: Int,
        status: any Error,
        flags: FSCompleteIOFlags,
        operationID: FSOperationID,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        // Reads change nothing here, and a file removed while it was written has no record left to
        // tell: what was written went to clusters kept out of use until the kernel lets go.
        guard flags.contains(.write), let found = file as? BromoItem, items.holds(found),
            let start = UInt64(exactly: offset), let span = UInt64(exactly: length)
        else {
            replyHandler(nil)
            return
        }
        let failed = Self.code(of: status) != 0
        do {
            try volume.withVolume { session in
                var state = found.offload
                if operationID != .unspecified, state.writing > 0 {
                    state.writing -= 1
                }
                defer {
                    // Nothing else is on its way, so the length on the volume is the whole truth.
                    if state.writing == 0 {
                        state.promised = 0
                    }
                    found.offload = state
                }
                if !failed {
                    try session.settle(found.id, upTo: start + span)
                    if start + span >= state.owed {
                        state.owed = 0
                    }
                }
            }
            replyHandler(nil)
        } catch {
            replyHandler(failure(error))
        }
    }

    /// The error number a finished transfer carries, which is nothing at all when it succeeded.
    ///
    /// FSKit declares the status as always present and passes none for success, so it is looked at
    /// as the object it may not be before anything is asked of it.
    private static func code(of status: any Error) -> Int {
        guard let object = unsafeBitCast(status, to: AnyObject?.self) else {
            return 0
        }
        return (object as? NSError)?.code ?? Int(EIO)
    }

    func createFile(
        name: FSFileName,
        in directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        packer: FSExtentPacker,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        // A new file has no clusters, so there is nothing to tell the kernel ahead of its asking.
        createItem(
            named: name, type: .file, inDirectory: directory, attributes: newAttributes,
            replyHandler: replyHandler)
    }

    func lookupItem(
        name: FSFileName,
        in directory: FSItem,
        packer: FSExtentPacker,
        replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        // Which way the content is reached is settled with the first attributes, which come after
        // this, and a file that turns out to come through the volume must not have been mapped.
        lookupItem(named: name, inDirectory: directory, replyHandler: replyHandler)
    }

    func preallocateSpace(
        for item: FSItem,
        at offset: off_t,
        length: Int,
        flags: FSVolume.PreallocateFlags,
        replyHandler: @escaping (Int, (any Error)?) -> Void
    ) {
        do {
            let taken = try preallocate(item, length: length)
            replyHandler(taken.count, nil)
        } catch {
            replyHandler(0, failure(error))
        }
    }

    func preallocateSpace(
        for item: FSItem,
        at offset: off_t,
        length: Int,
        flags: FSVolume.PreallocateFlags,
        packer: FSExtentPacker,
        replyHandler: @escaping (Int, (any Error)?) -> Void
    ) {
        do {
            let taken = try preallocate(item, length: length)
            guard let resource else {
                throw fs_errorForPOSIXError(ENOTSUP)
            }
            for stretch in taken.stretches {
                guard let logical = off_t(exactly: stretch.logical),
                    let physical = off_t(exactly: stretch.physical),
                    let length = Int(exactly: stretch.length),
                    packer.packExtent(
                        resource: resource, type: .data, logicalOffset: logical,
                        physicalOffset: physical, length: length)
                else {
                    break
                }
            }
            replyHandler(taken.count, nil)
        } catch {
            replyHandler(0, failure(error))
        }
    }

    /// Take `length` bytes of room past what a file already has, answering what was taken.
    ///
    /// Counted from the end of the clusters the file holds rather than from its length, which is
    /// the only way the system asks. The room is there for whoever is about to fill the file, so
    /// it is all told of at once and the copy that follows never has to ask where to write.
    private func preallocate(
        _ item: FSItem, length: Int
    ) throws -> (count: Int, stretches: [Stretch]) {
        let found = try known(item)
        guard writable else {
            throw fs_errorForPOSIXError(EROFS)
        }
        guard let wanted = UInt64(exactly: length) else {
            throw fs_errorForPOSIXError(EINVAL)
        }
        return try volume.withVolume { session in
            guard found.offload.route == .offloaded else {
                throw fs_errorForPOSIXError(ENOTSUP)
            }
            let before = try session.attributes(of: found.id).occupied
            let (end, overflow) = before.addingReportingOverflow(wanted)
            guard !overflow else {
                throw fs_errorForPOSIXError(EFBIG)
            }
            try session.reserve(found.id, upTo: end)
            found.offload.reserved = true
            let after = try session.attributes(of: found.id).occupied
            let stretches = try session.extents(
                of: found.id, from: before, until: after, most: Self.stretchesPerReply)
            if let last = stretches.last {
                found.offload.mapped = max(found.offload.mapped, last.end)
            }
            return (Int(clamping: after - min(after, before)), stretches)
        }
    }

    /// Where the block holding `offset` begins, since the kernel is given whole blocks.
    private func aligned(_ offset: UInt64) -> UInt64 {
        let block = UInt64(max(resource?.blockSize ?? 1, 1))
        return offset - offset % block
    }
}
