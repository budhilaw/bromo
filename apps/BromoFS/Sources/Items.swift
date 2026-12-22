// The items the volume hands FSKit, and the table that keeps one object per item.

import FSKit
import Foundation

/// One item the volume has given out, which FSKit gives back on every call about it.
///
/// The id alone is not an identity. NTFS reuses an MFT record once the file in it is gone and marks
/// the reuse by raising the record's sequence number, so an item carries the sequence the record
/// held when the item was made. An id kept from before a reuse names a file that no longer exists,
/// and the table below tells the two apart rather than handing back whatever occupies the record now.
final class BromoItem: FSItem {
    /// The item id, in FSKit's numbering, where two is the root and no reserved record has one.
    let id: UInt64

    /// The sequence the record carried when this item was made.
    let sequence: UInt64

    /// The directory this item was last found in, which is what a listing reports as `..`.
    ///
    /// Mutable because a rename moves an item to another directory, and a directory that reported
    /// the wrong parent would send anything walking back up the tree somewhere else.
    private(set) var parent: UInt64

    /// A number no other item of this volume has had, which the record's own number is not.
    let token: UInt64

    /// What the volume keeps about content the kernel reads and writes for itself.
    ///
    /// Touched only while the volume is held, which is what orders it against everything else.
    var offload = Offload()

    init(id: UInt64, parent: UInt64, sequence: UInt64, token: UInt64) {
        self.id = id
        self.parent = parent
        self.sequence = sequence
        self.token = token
        super.init()
    }

    /// Record where the item was found, which only `ItemTable` may do and only under its lock.
    fileprivate func learn(parent: UInt64) {
        self.parent = parent
    }
}

/// The items this volume has outstanding, one object for one id.
///
/// FSKit tells items apart by object identity, so the same id must come back as the same object or
/// the kernel holds one file as two. Entries go on reclaim, which FSKit promises for every item it
/// was given once nothing refers to it any more. Nothing else may put one here: a listing hands
/// FSKit bare ids rather than items, so an item made for a listed name would never be reclaimed and
/// the table would grow by the size of every directory anybody opened.
///
/// An item this table no longer stands behind is one whose record has been freed or taken by another
/// file. It is dropped rather than corrected, because FSKit still holds the object: `holds` is what
/// every operation asks before it acts, so a call through such an item is refused instead of
/// reaching whatever now occupies the record.
///
/// The lock here is not the volume's. It is only ever held around a dictionary, never across a call
/// into the library or back into FSKit, so it can never be what anything waits on.
/// How the system reaches a file's content.
enum Route {
    /// The kernel reads and writes the clusters itself, and asks only where they are.
    case offloaded
    /// Every read and write comes through the volume.
    case inhibited
}

/// What the volume keeps about one file whose content the kernel may be reading and writing.
struct Offload {
    /// Which way FSKit was told to go, once it has been told.
    ///
    /// FSKit reads the answer with the first attributes it is given for an item and keeps to it for
    /// as long as it holds the item, so every later answer has to be the first one again, whatever
    /// the file has become since.
    var route: Route?

    /// How long the content will be once the writes the kernel has begun have landed.
    var promised: UInt64 = 0

    /// Writes the kernel has begun and not yet reported the end of.
    var writing = 0

    /// A length the file was grown to, not yet recorded because the kernel is still filling it.
    ///
    /// The kernel writes zeros over everything a file gains when it is made longer. Recorded before
    /// that lands, a power loss would leave the file that long over whatever the clusters held.
    var owed: UInt64 = 0

    /// The furthest into the file the kernel has been told where the clusters are.
    ///
    /// It may write there at any time without asking again, so nothing short of this is given back
    /// until the kernel lets go of the item.
    var mapped: UInt64 = 0

    /// Bytes the kernel has asked to be given room for, which is what says more will follow.
    var grown: UInt64 = 0

    /// Whether room was taken past what was asked, to be given back once the writer has stopped.
    var spare = false

    /// Whether a look at the spare room found the writer had asked for nothing since the last look.
    var idle = false

    /// Whether room was taken for the kernel at all, to be squared up when it lets go.
    var reserved = false

    /// Whether clusters are being kept out of use on this item's account.
    var withheld = false
}

final class ItemTable {
    private let lock = NSLock()
    private var items: [UInt64: BromoItem] = [:]
    private var tokens: UInt64 = 0

    /// The item standing for `id` as the record now stands, made if nothing answers to it yet.
    ///
    /// A sequence that differs from the one held means the record was reused since: the item that
    /// stood for the file which is gone is replaced, and never handed out again.
    func item(id: UInt64, parent: UInt64, sequence: UInt64) -> BromoItem {
        lock.lock()
        defer { lock.unlock() }
        if let held = items[id], held.sequence == sequence {
            held.learn(parent: parent)
            return held
        }
        tokens += 1
        let made = BromoItem(id: id, parent: parent, sequence: sequence, token: tokens)
        items[id] = made
        return made
    }

    /// The item standing for a record, when one is outstanding and the record is still that file.
    func held(id: UInt64, sequence: UInt64) -> BromoItem? {
        lock.lock()
        defer { lock.unlock() }
        guard let held = items[id], held.sequence == sequence else {
            return nil
        }
        return held
    }

    /// Whether this table still stands behind `item` as what its id names.
    func holds(_ item: BromoItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return items[item.id] === item
    }

    /// Take in what a listing said about `id`, dropping an item the record has outlived.
    func noticed(id: UInt64, sequence: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard let held = items[id], held.sequence != sequence else {
            return
        }
        items.removeValue(forKey: id)
    }

    /// Record that `item` now lives in another directory, which is what a rename makes true.
    func moved(_ item: BromoItem, to parent: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        item.learn(parent: parent)
    }

    /// Every item outstanding.
    func all() -> [BromoItem] {
        lock.lock()
        defer { lock.unlock() }
        return Array(items.values)
    }

    /// Forget `item`, leaving alone a newer item that has taken over its id.
    func forget(_ item: BromoItem) {
        lock.lock()
        defer { lock.unlock() }
        if items[item.id] === item {
            items.removeValue(forKey: item.id)
        }
    }

    /// Forget everything, which deactivating a volume does once FSKit has reclaimed it all.
    /// Forget every item, answering what was held so a caller can finish with each.
    @discardableResult
    func forgetAll() -> [BromoItem] {
        lock.lock()
        defer { lock.unlock() }
        let held = Array(items.values)
        items.removeAll()
        return held
    }

    /// How many items are outstanding, which is what a test asserts a listing did not add to.
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }
}
