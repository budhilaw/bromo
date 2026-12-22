// An open volume, which is the whole of this package's surface.

import CNTFS
import Foundation

/// A volume opened on a device, closed when the last reference to it goes.
///
/// One handle is one cursor through a volume and the library takes it exclusively for the length of
/// every call, so two threads inside it at once is undefined behaviour with no diagnostic. This
/// class therefore holds a lock of its own and every call takes it, which is what makes the type
/// safe to share: what runs in parallel is the waiting, not the volume. It is per volume
/// rather than per module because a lock over a whole module deadlocks a client that legitimately
/// holds two things open at once.
///
/// A caller whose operation is made of more than one call takes the volume for the whole of it with
/// `withVolume`, because an operation that lets go between a read and the write it decided on is one
/// that can act on an answer another thread has already made untrue.
///
/// The lock is not recursive, so a device that called back into the volume that is calling it would
/// stop rather than corrupt. A device must only read and write its own storage.
public final class NTFSVolume: @unchecked Sendable {
    /// How a volume is to be opened.
    public struct OpenOptions: OptionSet, Sendable {
        public let rawValue: UInt32

        public init(rawValue: UInt32) {
            self.rawValue = rawValue
        }

        /// Open for reading only, however capable the device is.
        public static let readOnly = OpenOptions(rawValue: NTFS_OPEN_READ_ONLY)
        /// Open a volume Windows left marked as needing repair.
        public static let allowDirty = OpenOptions(rawValue: NTFS_OPEN_ALLOW_DIRTY)
        /// Open a volume holding a Windows hibernation image.
        public static let allowHibernated = OpenOptions(rawValue: NTFS_OPEN_ALLOW_HIBERNATED)
    }

    /// One page of a listing, and the cookie the call after it resumes from.
    public struct Page: Equatable, Sendable {
        /// The entries this call produced, fewer than asked for when the listing has ended.
        public let entries: [DirectoryEntry]
        /// What the next call passes as its cookie.
        public let cookie: UInt64
    }

    /// A name that was found, with the metadata of whatever it names.
    public struct Found: Equatable, Sendable {
        public let id: UInt64
        public let attributes: ItemAttributes
    }

    /// The item id the root directory answers to, which is FSKit's numbering and not NTFS's.
    public static let rootItem: UInt64 = 2

    /// The stream the library keeps a folded `._` companion's bytes in.
    ///
    /// Not an extended attribute: it is the body of a file that has its own path, so a caller
    /// presenting streams as attributes hides it. Taken from the header rather than spelled again.
    public static let companionStream = NTFS_COMPANION_STREAM

    /// Bytes a first attempt at a link target asks for. A target has to fit the reparse point inside
    /// a 1024 byte MFT record, so it is rarely longer than this, and a longer one costs one call more.
    fileprivate static let targetGuess = 128

    /// Bytes a first attempt at a recorded message asks for, a message being a sentence.
    fileprivate static let messageGuess = 256

    /// Bytes a first attempt at a list of stream names asks for. A file carrying more names than
    /// this fits costs one call more, which is what the library's buffer rule asks of every caller.
    /// A label is at most 128 UTF-16 units, so this holds every one without a second call.
    fileprivate static let labelGuess = 512

    fileprivate static let streamsGuess = 256

    private let lock = NSLock()
    fileprivate let handle: OpaquePointer
    private let deviceContext: UnsafeMutableRawPointer

    /// Open the volume on `device`, which is read and written until this object goes.
    ///
    /// A device that cannot write opens read-only whether or not `readOnly` was asked for.
    public init(device: NTFSDevice, options: OpenOptions = []) throws {
        var (descriptor, context) = DeviceBridge.retaining(device)
        var opened: OpaquePointer?
        // The descriptor is read during the open and never kept; only the context outlives this call.
        let code = withUnsafePointer(to: &descriptor) { ntfs_open($0, options.rawValue, &opened) }
        guard code == 0, let opened else {
            DeviceBridge.release(context)
            throw NTFSError(
                code: code < 0 ? code : -NTFSErrno.io,
                message: "the volume on this device could not be opened"
            )
        }
        handle = opened
        deviceContext = context
    }

    deinit {
        // Nothing else can hold a reference by now, so the lock has no one to exclude. The retain on
        // the device is given back only after the close, which is the last call that can reach it.
        ntfs_close(handle)
        DeviceBridge.release(deviceContext)
    }

    /// Take the volume for the whole of `work`, which is how an operation of several calls is made
    /// one: nothing else reaches the volume in between, so no call acts on an answer that has since
    /// stopped being true.
    ///
    /// The session is only valid inside `work`. It carries no lock of its own, so one kept past the
    /// closure would reach the volume with nothing held. Nor may `work` call back into whatever is
    /// waiting on this volume from another thread, for the same reason a device may not.
    public func withVolume<R>(_ work: (Session) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try work(Session(volume: self))
    }

    /// How large the volume is and how much of it is left.
    public func statistics() throws -> VolumeStatistics {
        try withVolume { try $0.statistics() }
    }

    /// What the volume is called, or nothing when it carries no label.
    public func label() throws -> String? {
        try withVolume { try $0.label() }
    }

    /// Find `name` in `parent`, with the metadata of what it names.
    public func lookup(_ name: String, in parent: UInt64) throws -> Found {
        try withVolume { try $0.lookup(name, in: parent) }
    }

    /// Find `name` in `parent` and ask for nothing but its id, which costs no second read.
    public func lookupID(_ name: String, in parent: UInt64) throws -> UInt64 {
        try withVolume { try $0.lookupID(name, in: parent) }
    }

    /// What `id` is, which is the record itself rather than what a directory remembers of it.
    public func attributes(of id: UInt64, stream: String? = nil) throws -> ItemAttributes {
        try withVolume { try $0.attributes(of: id, stream: stream) }
    }

    /// Change what `changes` names and leave the rest alone, reporting what `id` looks like after.
    @discardableResult
    public func setAttributes(_ changes: AttributeChanges, of id: UInt64) throws -> ItemAttributes {
        try withVolume { try $0.setAttributes(changes, of: id) }
    }

    /// How many entries a listing of `directory` would produce.
    public func countEntries(in directory: UInt64) throws -> Int {
        try withVolume { try $0.countEntries(in: directory) }
    }

    /// One page of a listing of `directory`, resuming from `cookie`.
    public func enumerate(in directory: UInt64, from cookie: UInt64, capacity: Int) throws -> Page {
        try withVolume { try $0.enumerate(in: directory, from: cookie, capacity: capacity) }
    }

    /// Every entry of `directory`, the listing followed to its end under one hold of the lock.
    public func entries(in directory: UInt64) throws -> [DirectoryEntry] {
        try withVolume { try $0.entries(in: directory) }
    }

    /// Read up to `count` bytes of `id` from `offset`, which is short at the end of the stream.
    public func read(_ id: UInt64, stream: String? = nil, at offset: UInt64, count: Int) throws -> Data {
        try withVolume { try $0.read(id, stream: stream, at: offset, count: count) }
    }

    /// Write `data` into `id` at `offset`, reporting how much of it was taken.
    @discardableResult
    public func write(_ data: Data, to id: UInt64, stream: String? = nil, at offset: UInt64) throws -> Int {
        try withVolume { try $0.write(data, to: id, stream: stream, at: offset) }
    }

    /// Create `name` in `parent`, where a link needs the `target` it is to point at.
    @discardableResult
    public func create(_ name: String, in parent: UInt64, kind: ItemKind, target: String? = nil) throws -> UInt64 {
        try withVolume { try $0.create(name, in: parent, kind: kind, target: target) }
    }

    /// Give `id` a second name, `name` inside `parent`, which is what a hard link is.
    ///
    /// Answers with the record linked to rather than a new one. The object is the same afterwards
    /// and only the count of names pointing at it has changed.
    @discardableResult
    public func link(_ id: UInt64, as name: String, in parent: UInt64) throws -> UInt64 {
        try withVolume { try $0.link(id, as: name, in: parent) }
    }

    /// Take `name` out of `parent`.
    public func remove(_ name: String, in parent: UInt64) throws {
        try withVolume { try $0.remove(name, in: parent) }
    }

    /// Move `name` out of `parent` and into `newParent` under `newName`.
    public func rename(_ name: String, in parent: UInt64, to newName: String, in newParent: UInt64) throws {
        try withVolume { try $0.rename(name, in: parent, to: newName, in: newParent) }
    }

    /// Set the length of a stream of `id`, which zero extends it when it grows.
    public func truncate(_ id: UInt64, stream: String? = nil, to length: UInt64) throws {
        try withVolume { try $0.truncate(id, stream: stream, to: length) }
    }

    /// Turn compression on or off for a stream of `id`.
    ///
    /// Turning it on rewrites the content already there, so a long file costs a pass over all of it.
    public func setCompressed(_ id: UInt64, stream: String? = nil, _ compressed: Bool) throws {
        try withVolume { try $0.setCompressed(id, stream: stream, compressed) }
    }

    /// Turn sparseness on or off for a stream of `id`.
    ///
    /// Turning it off fills every hole with zeros, which needs the space those holes were saving.
    public func setSparse(_ id: UInt64, stream: String? = nil, _ sparse: Bool) throws {
        try withVolume { try $0.setSparse(id, stream: stream, sparse) }
    }

    /// Give back the space a range of a sparse stream occupies, leaving it reading as zeros.
    public func punchHole(_ id: UInt64, stream: String? = nil, at offset: UInt64, length: UInt64)
        throws
    {
        try withVolume { try $0.punchHole(id, stream: stream, at: offset, length: length) }
    }

    /// Make a named stream on `id`, which is how one comes into being before anything is written.
    public func createStream(_ stream: String, of id: UInt64) throws {
        try withVolume { try $0.createStream(stream, of: id) }
    }

    /// Take one named stream away from `id`, leaving the object itself.
    public func removeStream(_ stream: String, of id: UInt64) throws {
        try withVolume { try $0.removeStream(stream, of: id) }
    }

    /// The names of every named stream on `id`, the object's own content not among them.
    public func streams(of id: UInt64) throws -> [String] {
        try withVolume { try $0.streams(of: id) }
    }

    /// Where the link at `id` points.
    public func linkTarget(of id: UInt64) throws -> String {
        try withVolume { try $0.linkTarget(of: id) }
    }

    /// Make everything written through this volume durable.
    public func synchronize() throws {
        try withVolume { try $0.synchronize() }
    }

    /// Settle every write on the medium, leaving the volume marked as in use.
    ///
    /// The difference from `synchronize` is the dirty mark. Taking the mark back says no writer is
    /// in flight, which is true when a volume is let go of and not while it is still mounted for
    /// writing: the next write sets it again, and during a copy that is a rewrite of `$Volume`,
    /// twice, for every file.
    public func flush() throws {
        try withVolume { try $0.flush() }
    }

    /// What the volume said about the last code it returned, empty when it recorded nothing.
    public func lastErrorMessage() -> String {
        withVolume { $0.lastErrorMessage() }
    }
}

public extension NTFSVolume {
    /// The volume with its lock already held, which is what every call is made through.
    ///
    /// Nothing here takes the lock, which is what keeps an operation built out of several calls from
    /// waiting on itself. A session is handed out by `withVolume` and is only good inside it.
    struct Session {
        fileprivate let volume: NTFSVolume

        private var handle: OpaquePointer { volume.handle }

        /// How large the volume is and how much of it is left.
        public func statistics() throws -> VolumeStatistics {
            var out = ntfs_statfs_out()
            try check(ntfs_statfs(handle, &out))
            return VolumeStatistics(out)
        }

        /// What the cache has asked of the drive since the volume was opened, in one line.
        public func cacheReport() throws -> String {
            var out = ntfs_cache_out()
            try check(ntfs_cache(handle, &out))
            return "read \(out.clusters_read) clusters, wrote \(out.clusters_written) in "
                + "\(out.device_writes) calls, \(out.barriers) barriers, \(out.clashes) clashes "
                + "(last at \(out.clash_lcn), \(out.clash_tiers >> 32) met "
                + "\(out.clash_tiers & 0xFFFF_FFFF)), \(out.overlaps) overlaps"
        }

        /// Find `name` in `parent`, with the metadata of what it names.
        public func lookup(_ name: String, in parent: UInt64) throws -> Found {
            var id: UInt64 = 0
            var attrs = ntfs_attrs()
            try withName(name) { bytes, length in
                try check(ntfs_lookup(handle, parent, bytes, length, &id, &attrs))
            }
            return Found(id: id, attributes: try ItemAttributes(attrs))
        }

        /// Find `name` in `parent` and ask for nothing but its id, which costs no second read.
        public func lookupID(_ name: String, in parent: UInt64) throws -> UInt64 {
            var id: UInt64 = 0
            try withName(name) { bytes, length in
                try check(ntfs_lookup(handle, parent, bytes, length, &id, nil))
            }
            return id
        }

        /// What `id` is, which is the record itself rather than what a directory remembers of it.
        public func attributes(of id: UInt64, stream: String? = nil) throws -> ItemAttributes {
            var attrs = ntfs_attrs()
            try withOptionalName(stream) { name, nameLength in
                try check(ntfs_getattr(handle, id, name, nameLength, &attrs))
            }
            return try ItemAttributes(attrs)
        }

        /// Change what `changes` names and leave the rest alone, reporting what `id` looks like after.
        @discardableResult
        public func setAttributes(_ changes: AttributeChanges, of id: UInt64) throws -> ItemAttributes {
            var request = changes.request()
            var attrs = ntfs_attrs()
            try check(ntfs_setattr(handle, id, &request, &attrs))
            return try ItemAttributes(attrs)
        }

        /// How many entries a listing of `directory` would produce.
        public func countEntries(in directory: UInt64) throws -> Int {
            var count = 0
            try check(ntfs_count(handle, directory, &count))
            return count
        }

        /// One page of a listing of `directory`, resuming from `cookie`.
        ///
        /// Fewer entries than `capacity` means the listing has ended. A capacity of zero would never
        /// advance, so it is refused here rather than asked for.
        public func enumerate(in directory: UInt64, from cookie: UInt64, capacity: Int) throws -> Page {
            guard capacity > 0 else {
                throw NTFSError.refused(NTFSErrno.invalid, "a listing with no room for an entry would never advance")
            }
            var slots = [ntfs_entry](repeating: ntfs_entry(), count: capacity)
            var produced = 0
            var next = cookie
            try slots.withUnsafeMutableBufferPointer { buffer in
                try check(
                    ntfs_enumerate(handle, directory, cookie, buffer.baseAddress, buffer.count, &produced, &next)
                )
            }
            return Page(entries: try slots.prefix(produced).map { try DirectoryEntry($0) }, cookie: next)
        }

        /// Every entry of `directory`, the listing followed to its end.
        ///
        /// What comes back is what the library gives, which includes `.` as the directory itself. NFS
        /// wants that entry and FSKit usually synthesises its own, so the caller decides whether to keep
        /// it. Each entry's kind is what the directory index caches, which calls every reparse point a
        /// link though not every reparse point is one: ask `attributes(of:)` where it has to be right.
        public func entries(in directory: UInt64) throws -> [DirectoryEntry] {
            let capacity = max(try countEntries(in: directory), 1)
            var all: [DirectoryEntry] = []
            var cookie: UInt64 = 0
            while true {
                let page = try enumerate(in: directory, from: cookie, capacity: capacity)
                if page.entries.isEmpty {
                    return all
                }
                all.append(contentsOf: page.entries)
                cookie = page.cookie
            }
        }

        /// Read up to `count` bytes of `id` from `offset`, which is short at the end of the stream.
        public func read(_ id: UInt64, stream: String? = nil, at offset: UInt64, count: Int) throws -> Data {
            guard count > 0 else {
                return Data()
            }
            var bytes = [UInt8](repeating: 0, count: count)
            var got = 0
            try withOptionalName(stream) { name, nameLength in
                try bytes.withUnsafeMutableBufferPointer { buffer in
                    try check(
                        ntfs_read(handle, id, name, nameLength, offset, buffer.baseAddress, buffer.count, &got)
                    )
                }
            }
            return Data(bytes.prefix(got))
        }

        /// Write `data` into `id` at `offset`, reporting how much of it was taken.
        @discardableResult
        public func write(_ data: Data, to id: UInt64, stream: String? = nil, at offset: UInt64) throws -> Int {
            var written = 0
            try withOptionalName(stream) { name, nameLength in
                try data.withUnsafeBytes { buffer in
                    try check(
                        ntfs_write(handle, id, name, nameLength, offset, buffer.baseAddress, buffer.count, &written)
                    )
                }
            }
            return written
        }

        /// Create `name` in `parent`, where a link needs the `target` it is to point at.
        @discardableResult
        public func create(_ name: String, in parent: UInt64, kind: ItemKind, target: String? = nil) throws -> UInt64 {
            var id: UInt64 = 0
            try withName(name) { nameBytes, nameLength in
                try withOptionalName(target) { targetBytes, targetLength in
                    try check(
                        ntfs_create(
                            handle, parent, nameBytes, nameLength, kind.rawValue, targetBytes, targetLength, &id
                        )
                    )
                }
            }
            return id
        }

        /// Give `id` a second name, `name` inside `parent`.
        @discardableResult
        public func link(_ id: UInt64, as name: String, in parent: UInt64) throws -> UInt64 {
            var linked: UInt64 = 0
            try withName(name) { bytes, length in
                try check(ntfs_link(handle, id, parent, bytes, length, &linked))
            }
            return linked
        }

        /// Turn compression on or off for a stream of `id`.
        public func setCompressed(_ id: UInt64, stream: String?, _ compressed: Bool) throws {
            try withOptionalName(stream) { bytes, length in
                try check(ntfs_set_compressed(handle, id, bytes, length, compressed))
            }
        }

        /// Turn sparseness on or off for a stream of `id`.
        public func setSparse(_ id: UInt64, stream: String?, _ sparse: Bool) throws {
            try withOptionalName(stream) { bytes, length in
                try check(ntfs_set_sparse(handle, id, bytes, length, sparse))
            }
        }

        /// Give back the space a range of a sparse stream occupies.
        public func punchHole(_ id: UInt64, stream: String?, at offset: UInt64, length: UInt64)
            throws
        {
            try withOptionalName(stream) { bytes, nameLength in
                try check(ntfs_punch_hole(handle, id, bytes, nameLength, offset, length))
            }
        }

        /// Take `name` out of `parent`.
        public func remove(_ name: String, in parent: UInt64) throws {
            try withName(name) { bytes, length in
                try check(ntfs_remove(handle, parent, bytes, length))
            }
        }

        /// Move `name` out of `parent` and into `newParent` under `newName`.
        public func rename(_ name: String, in parent: UInt64, to newName: String, in newParent: UInt64) throws {
            try withName(name) { from, fromLength in
                try withName(newName) { to, toLength in
                    try check(ntfs_rename(handle, parent, from, fromLength, newParent, to, toLength))
                }
            }
        }

        /// Set the length of a stream of `id`, which zero extends it when it grows.
        public func truncate(_ id: UInt64, stream: String? = nil, to length: UInt64) throws {
            try withOptionalName(stream) { name, nameLength in
                try check(ntfs_truncate(handle, id, name, nameLength, length))
            }
        }

        /// Whether the host may read and write the content of `id` on the device itself.
        public func isOffloadable(_ id: UInt64) throws -> Bool {
            var answer = false
            try check(ntfs_offloadable(handle, id, &answer))
            return answer
        }

        /// Where the content of `id` sits on the device from `offset` on, at most `most` stretches.
        ///
        /// As far as the content goes, or as far as `until` when that is further.
        public func extents(
            of id: UInt64, from offset: UInt64, until: UInt64 = 0, most: Int
        ) throws -> [Stretch] {
            var found = [ntfs_extent](repeating: ntfs_extent(), count: most)
            var count = 0
            try found.withUnsafeMutableBufferPointer { buffer in
                try check(
                    ntfs_extents(handle, id, offset, until, buffer.baseAddress, most, &count))
            }
            return found.prefix(count).map {
                Stretch(logical: $0.logical, physical: $0.physical, length: $0.length)
            }
        }

        /// Give `id` clusters for everything up to `end`, leaving its length where it is.
        ///
        /// `spare` is how much further to reach when clusters have to be taken at all.
        public func reserve(_ id: UInt64, upTo end: UInt64, spare: UInt64 = 0) throws {
            try check(ntfs_reserve(handle, id, end, spare))
        }

        /// Record that `id` holds content up to `end`, which the host wrote itself.
        public func settle(_ id: UInt64, upTo end: UInt64) throws {
            try check(ntfs_settle(handle, id, end))
        }

        /// Give back the clusters of `id` past `keep`, or past its length when that is further.
        public func trim(_ id: UInt64, keeping keep: UInt64) throws {
            try check(ntfs_trim(handle, id, keep))
        }

        /// Keep the clusters of `id` out of use once it is removed, until `key` is released.
        public func withhold(_ id: UInt64, under key: UInt64) throws {
            try check(ntfs_withhold(handle, id, key))
        }

        /// Hand back the clusters withheld under `key`.
        public func release(_ key: UInt64) throws {
            try check(ntfs_release(handle, key))
        }

        /// Make a named stream on `id`, which is how one comes into being before anything is written.
        ///
        /// A write to a stream that is not there is refused rather than making one, so this is the
        /// only way a caller adds one. A name already taken is reported as such.
        public func createStream(_ stream: String, of id: UInt64) throws {
            try withName(stream) { name, nameLength in
                try check(ntfs_create_stream(handle, id, name, nameLength))
            }
        }

        /// Take one named stream away from `id`, leaving the object itself.
        public func removeStream(_ stream: String, of id: UInt64) throws {
            try withName(stream) { name, nameLength in
                try check(ntfs_remove_stream(handle, id, name, nameLength))
            }
        }

        /// The names of every named stream on `id`, the object's own content not among them.
        public func streams(of id: UInt64) throws -> [String] {
            var found = 0
            let answer = grown(first: NTFSVolume.streamsGuess) { buffer, capacity, needed in
                ntfs_list_streams(handle, id, buffer, capacity, needed, &found)
            }
            try check(answer.code)
            let names = answer.bytes.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            // The library says how many names it found as well as how many bytes they took, so a
            // list that does not carry every one of them is caught here rather than read as complete.
            guard names.count == found else {
                throw NTFSError.refused(
                    NTFSErrno.io, "the volume named \(found) streams and listed \(names.count)")
            }
            return names
        }

        /// Where the link at `id` points.
        public func linkTarget(of id: UInt64) throws -> String {
            let answer = grown(first: NTFSVolume.targetGuess) { buffer, capacity, needed in
                ntfs_readlink(handle, id, buffer, capacity, needed)
            }
            try check(answer.code)
            return String(decoding: answer.bytes, as: UTF8.self)
        }

        /// What the volume is called, or nothing when it carries no label.
        public func label() throws -> String? {
            let answer = grown(first: NTFSVolume.labelGuess) { buffer, capacity, needed in
                ntfs_volume_label(handle, buffer, capacity, needed)
            }
            try check(answer.code)
            return answer.bytes.isEmpty ? nil : String(decoding: answer.bytes, as: UTF8.self)
        }

        /// Make everything written through this volume durable.
        public func synchronize() throws {
            try check(ntfs_sync(handle))
        }

        /// Settle every write on the medium, leaving the volume marked as in use.
        public func flush() throws {
            try check(ntfs_flush(handle))
        }

        /// What the volume said about the last code it returned, empty when it recorded nothing.
        public func lastErrorMessage() -> String {
            let answer = grown(first: NTFSVolume.messageGuess) { buffer, capacity, needed in
                ntfs_last_error(handle, buffer, capacity, needed)
            }
            guard answer.code == 0 else {
                return ""
            }
            return String(decoding: answer.bytes, as: UTF8.self)
        }

        /// Turn a code the library returned into an error carrying what it said about it.
        private func check(_ code: Int32) throws {
            guard code != 0 else {
                return
            }
            throw NTFSError(code: code, message: lastErrorMessage())
        }

        /// Ask `answer` for something whose length is not known, growing the buffer once it says.
        ///
        /// The library writes nothing into a buffer too small, so the first attempt is a guess and the
        /// second is exact. Retrying is the caller's job precisely because the library never allocates.
        private func grown(
            first: Int,
            _ answer: (UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>) -> Int32
        ) -> (code: Int32, bytes: [UInt8]) {
            var needed = 0
            var bytes = [UInt8](repeating: 0, count: first)
            var code = bytes.withUnsafeMutableBufferPointer { answer($0.baseAddress, $0.count, &needed) }
            if code == -NTFSErrno.range {
                bytes = [UInt8](repeating: 0, count: needed)
                code = bytes.withUnsafeMutableBufferPointer { answer($0.baseAddress, $0.count, &needed) }
            }
            guard code == 0 else {
                return (code, [])
            }
            return (0, Array(bytes.prefix(needed)))
        }

        /// Pass `name` as the bytes and length the ABI takes, which is never a terminated C string.
        private func withName<R>(_ name: String, _ body: (UnsafePointer<UInt8>?, Int) throws -> R) rethrows -> R {
            try Array(name.utf8).withUnsafeBufferPointer { try body($0.baseAddress, $0.count) }
        }

        /// The same, where nothing means the unnamed stream or no link target at all.
        private func withOptionalName<R>(_ name: String?, _ body: (UnsafePointer<UInt8>?, Int) throws -> R) rethrows -> R {
            guard let name else {
                return try body(nil, 0)
            }
            return try withName(name, body)
        }
    }
}
