// What the volume says about the things it holds, in Swift's terms rather than the ABI's.

import CNTFS

/// What an item is.
///
/// The raw values are the header's `NTFS_KIND_` codes. They are written as an enum's own numbering
/// because a case's raw value has to be a literal, so a test asserts the two agree rather than a
/// comment asking the reader to believe it.
public enum ItemKind: UInt32, Sendable {
    case file
    case directory
    case symlink

    /// The kind behind one of the ABI's codes, refusing a code this version does not define.
    init(code: UInt64) throws {
        guard let exact = UInt32(exactly: code), let kind = ItemKind(rawValue: exact) else {
            throw NTFSError.refused(NTFSErrno.invalid, "the volume reported a kind this version does not define")
        }
        self = kind
    }
}

/// What a volume holds and how much of it is left.
public struct VolumeStatistics: Equatable, Sendable {
    /// Bytes in one allocation unit.
    public let blockSize: UInt64
    /// Allocation units the volume spans.
    public let totalBlocks: UInt64
    /// Allocation units still free.
    public let freeBlocks: UInt64
    /// Bytes the volume spans.
    public let totalBytes: UInt64
    /// Bytes still free.
    public let freeBytes: UInt64
    /// The volume's serial number.
    public let serial: UInt64

    init(_ out: ntfs_statfs_out) {
        blockSize = out.block_size
        totalBlocks = out.total_blocks
        freeBlocks = out.free_blocks
        totalBytes = out.total_bytes
        freeBytes = out.free_bytes
        serial = out.volume_serial
    }
}

/// One item's metadata, read from the record itself.
public struct ItemAttributes: Equatable, Sendable {
    /// The item id, in FSKit's numbering.
    public let id: UInt64
    /// What this item is, which the record is the authority on.
    public let kind: ItemKind
    /// Content length of the stream that was asked about.
    public let size: UInt64
    /// Bytes the content occupies on the medium, which is not the length rounded up to a cluster.
    ///
    /// A sparse stream holds nothing where nothing was written, and a compressed one holds less
    /// than it reads as, so this is the answer to what a file costs rather than what it contains.
    public let occupied: UInt64
    /// Creation time, in Windows FILETIME units, which is 100 nanosecond ticks since 1601.
    public let created: UInt64
    /// Content modification time.
    public let modified: UInt64
    /// Last access time.
    public let accessed: UInt64
    /// When the record itself last changed, which a cache watches rather than the content time.
    public let changed: UInt64
    /// The DOS attribute bits.
    public let dosAttributes: UInt64
    /// How many names refer to this item.
    public let hardLinkCount: UInt64
    /// Unix permissions, or nothing when this item has never been given any.
    public let mode: UInt32?
    /// The sequence the record carries now, which is what says the id still names the same file.
    ///
    /// NTFS puts a record back to use once the file in it is gone and raises this each time, so an
    /// identity is the pair and not the id alone.
    public let sequence: UInt64

    init(_ attrs: ntfs_attrs) throws {
        id = attrs.id
        kind = try ItemKind(code: attrs.kind)
        size = attrs.size
        occupied = attrs.occupied
        created = attrs.created
        modified = attrs.modified
        accessed = attrs.accessed
        changed = attrs.changed
        dosAttributes = attrs.dos_attributes
        hardLinkCount = attrs.hard_link_count
        sequence = attrs.sequence
        guard attrs.mode_valid != 0 else {
            mode = nil
            return
        }
        guard let permissions = UInt32(exactly: attrs.mode) else {
            throw NTFSError.refused(NTFSErrno.overflow, "the volume reported permissions too wide for the field holding them")
        }
        mode = permissions
    }
}

/// One entry of a directory listing.
public struct DirectoryEntry: Equatable, Sendable {
    /// The item id, in FSKit's numbering.
    public let id: UInt64
    /// What the directory index caches this entry as, which calls every reparse point a link
    /// although not every reparse point is one. Ask the volume for `attributes(of:)` to be certain.
    public let kind: ItemKind
    /// Content length as the directory caches it.
    public let size: UInt64
    /// The sequence number the record is expected to carry.
    public let sequence: UInt64
    /// The name, which for the entry standing for the directory itself is a single dot.
    public let name: String

    init(_ entry: ntfs_entry) throws {
        var entry = entry
        guard let length = Int(exactly: entry.name_len), length <= MemoryLayout.size(ofValue: entry.name) else {
            throw NTFSError.refused(NTFSErrno.nameTooLong, "an entry claims a name longer than it can carry")
        }
        id = entry.id
        kind = try ItemKind(code: entry.kind)
        size = entry.size
        sequence = entry.sequence
        name = withUnsafeBytes(of: &entry.name) { String(decoding: $0.prefix(length), as: UTF8.self) }
    }
}

/// What a change of metadata asks for, where nothing means leave that field as it is.
public struct AttributeChanges: Equatable, Sendable {
    /// The new length of the unnamed stream.
    public var size: UInt64?
    /// The new modification time, in Windows FILETIME units.
    public var modified: UInt64?
    /// The new access time.
    public var accessed: UInt64?
    /// The new Unix permission bits.
    public var mode: UInt32?
    /// The new owning user.
    public var owner: UInt32?
    /// The new owning group.
    public var group: UInt32?

    public init() {}

    /// Which fields carry a value, as the header's `NTFS_SET_` bits.
    ///
    /// The bits are spelled out here rather than taken from the header, whose `UINT64_C` form is one
    /// of the few Swift's importer will not read. Nothing else in this package restates the ABI.
    private enum Field {
        static let size: UInt64 = 1 << 0
        static let modified: UInt64 = 1 << 1
        static let accessed: UInt64 = 1 << 2
        static let mode: UInt64 = 1 << 3
        static let owner: UInt64 = 1 << 4
        static let group: UInt64 = 1 << 5
    }

    /// The request the ABI takes.
    func request() -> ntfs_setattr_in {
        var request = ntfs_setattr_in()
        if let size {
            request.valid |= Field.size
            request.size = size
        }
        if let modified {
            request.valid |= Field.modified
            request.modified = modified
        }
        if let accessed {
            request.valid |= Field.accessed
            request.accessed = accessed
        }
        if let mode {
            request.valid |= Field.mode
            request.mode = UInt64(mode)
        }
        if let owner {
            request.valid |= Field.owner
            request.owner = UInt64(owner)
        }
        if let group {
            request.valid |= Field.group
            request.group = UInt64(group)
        }
        return request
    }
}

/// One stretch of a file's content and where it sits on the device, all in bytes.
public struct Stretch: Equatable, Sendable {
    /// Where the stretch begins within the file.
    public let logical: UInt64
    /// Where it begins on the device.
    public let physical: UInt64
    /// How long it is.
    public let length: UInt64

    /// Where the stretch ends within the file.
    public var end: UInt64 { logical + length }
}
