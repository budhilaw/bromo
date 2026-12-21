// The package against a real volume, which is the only way to prove it agrees with the library
// underneath it. The volume is a formatted image loaded into memory, so nothing here touches a
// drive and the writes below land in an array that is thrown away with the test.

import CNTFS
import Foundation
import XCTest

@testable import NTFSVolume

/// A volume held in memory, served to the library through the two callbacks it opens on.
final class MemoryDevice: NTFSDevice {
    /// Reads answered since this device was opened, which is how a test sees the callbacks run.
    private(set) var reads = 0
    /// What the device holds now, so a test can see what a call left on it.
    private(set) var bytes: [UInt8]

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    func readBytes(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws {
        let at = try span(offset, buffer.count)
        reads += 1
        bytes.withUnsafeBytes { source in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: source[at ..< at + buffer.count]))
        }
    }

    func writeBytes(at offset: UInt64, from buffer: UnsafeRawBufferPointer) throws {
        let at = try span(offset, buffer.count)
        bytes.withUnsafeMutableBytes { destination in
            UnsafeMutableRawBufferPointer(rebasing: destination[at ..< at + buffer.count])
                .copyMemory(from: buffer)
        }
    }

    /// Where a request starts, refusing anything that would run off the end of the image.
    private func span(_ offset: UInt64, _ len: Int) throws -> Int {
        guard let at = Int(exactly: offset), at >= 0, at + len <= bytes.count else {
            throw NTFSError.refused(NTFSErrno.io, "the request runs past the end of the image")
        }
        return at
    }
}

/// A device that cannot write, which is how a caller holding read-only storage says so.
final class ReadOnlyMemoryDevice: NTFSDevice {
    private let bytes: [UInt8]

    var isWritable: Bool { false }

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    func readBytes(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard let at = Int(exactly: offset), at + buffer.count <= bytes.count else {
            throw NTFSError.refused(NTFSErrno.io, "the request runs past the end of the image")
        }
        bytes.withUnsafeBytes { source in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: source[at ..< at + buffer.count]))
        }
    }

    func writeBytes(at offset: UInt64, from buffer: UnsafeRawBufferPointer) throws {
        throw NTFSError.refused(NTFSErrno.readOnly, "this device cannot write")
    }
}

/// A device that refuses everything with an error of the caller's choosing.
final class FailingDevice: NTFSDevice {
    private let error: Error

    init(error: Error) {
        self.error = error
    }

    func readBytes(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws {
        throw error
    }

    func writeBytes(at offset: UInt64, from buffer: UnsafeRawBufferPointer) throws {
        throw error
    }
}

final class VolumeTests: XCTestCase {
    /// The formatted image every test opens, read once because formatting one costs a second.
    private static let image: [UInt8] = (try? Fixture.bytes()) ?? []

    /// A volume on a fresh copy of the image, so what one test writes no other test sees.
    private func openVolume(options: NTFSVolume.OpenOptions = []) throws -> NTFSVolume {
        let image = VolumeTests.image
        guard !image.isEmpty else {
            throw NTFSError.refused(NTFSErrno.noSuchItem, Fixture.instructions)
        }
        return try NTFSVolume(device: MemoryDevice(bytes: image), options: options)
    }

    /// Everything a maintenance call said, which is all a host is ever given of one.
    private final class Heard {
        var steps: [(UInt64, UInt64)] = []
        var lines: [String] = []

        /// True when some line said this, which is how a test reads a report a person would read.
        func said(_ fragment: String) -> Bool {
            lines.contains { $0.contains(fragment) }
        }
    }

    /// Check `device`, keeping what the call had to say whether or not it refused.
    private func checking(
        _ device: NTFSDevice, options: NTFSCheckOptions = []
    ) -> (heard: Heard, failure: (any Error)?) {
        let heard = Heard()
        do {
            try NTFSMaintenance.check(
                device, options: options,
                progress: { heard.steps.append(($0, $1)) },
                report: { heard.lines.append($0) })
            return (heard, nil)
        } catch {
            return (heard, error)
        }
    }

    func testAVolumeFormattedThroughThePackageOpensAndListsItsRoot() throws {
        let device = MemoryDevice(bytes: [UInt8](repeating: 0, count: 32 << 20))
        let heard = Heard()

        try NTFSMaintenance.format(
            device, bytes: 32 << 20, sectorSize: 512, label: "SWIFT MADE",
            progress: { heard.steps.append(($0, $1)) },
            report: { heard.lines.append($0) })

        XCTAssertEqual(heard.steps.map(\.0), [0, 1, 2], "every stage is reported, in order")
        XCTAssertEqual(heard.steps.map(\.1), [2, 2, 2], "against one total that does not move")
        XCTAssertTrue(heard.said("clusters of"), "\(heard.lines)")

        let volume = try NTFSVolume(device: device)
        let page = try volume.enumerate(in: NTFSVolume.rootItem, from: 0, capacity: 8)
        XCTAssertFalse(page.entries.isEmpty, "the root of a new volume lists its metadata")
        XCTAssertNotEqual(try volume.statistics().serial, 0)
    }

    func testACheckOfASoundVolumeSaysSoAndReachesEveryStage() throws {
        let image = VolumeTests.image
        try XCTSkipIf(image.isEmpty, Fixture.instructions)

        let (heard, failure) = checking(MemoryDevice(bytes: image))

        XCTAssertNil(failure, "\(heard.lines)")
        XCTAssertTrue(heard.said("agree with each other"), "\(heard.lines)")
        XCTAssertEqual(heard.steps.first?.0, 0)
        XCTAssertEqual(heard.steps.last.map { $0.0 == $0.1 }, true, "the last stage is the total")
    }

    func testACheckOfStorageHoldingNoVolumeSaysWhyRatherThanOnlyRefusing() throws {
        // The reason has nowhere else to go: a maintenance call opens no handle, so there is no
        // volume afterwards for `ntfs_last_error` to be asked what the code stood for.
        let (heard, failure) = checking(MemoryDevice(bytes: [UInt8](repeating: 0, count: 1 << 20)))

        let refusal = try XCTUnwrap(failure as? NTFSError)
        XCTAssertFalse(refusal.message.isEmpty, "the refusal carries what the library said")
        XCTAssertEqual(heard.lines.last, refusal.message)
    }

    func testAFormatRefusesALabelLongerThanTheRecordThatHasToCarryIt() throws {
        let device = MemoryDevice(bytes: [UInt8](repeating: 0, count: 16 << 20))

        XCTAssertThrowsError(
            try NTFSMaintenance.format(
                device, bytes: 16 << 20, sectorSize: 512, label: String(repeating: "l", count: 129))
        ) { error in
            XCTAssertEqual((error as? NTFSError)?.errnoCode, NTFSErrno.nameTooLong)
        }
        XCTAssertTrue(
            device.bytes.allSatisfy { $0 == 0 }, "a label refused reaches the storage as nothing")
    }

    func testAVolumeOpenedThroughThePackageListsItsRoot() throws {
        let volume = try openVolume()

        let counted = try volume.countEntries(in: NTFSVolume.rootItem)
        XCTAssertGreaterThan(counted, 0)

        let entries = try volume.entries(in: NTFSVolume.rootItem)
        XCTAssertEqual(entries.count, counted)

        // The volume's own files are withheld below this package, so none may reach a listing.
        for entry in entries {
            XCTAssertFalse(entry.name.hasPrefix("$"), "the volume's own \(entry.name) reached a listing")
        }

        // The listing the ABI gives is passed on whole, dot included, for the caller to decide about.
        XCTAssertTrue(entries.contains { $0.name == "." && $0.id == NTFSVolume.rootItem })
    }

    func testTheRootIsItemTwoAndIsADirectory() throws {
        let volume = try openVolume()

        let root = try volume.attributes(of: NTFSVolume.rootItem)
        XCTAssertEqual(root.id, NTFSVolume.rootItem)
        XCTAssertEqual(root.kind, .directory)

        let statistics = try volume.statistics()
        XCTAssertGreaterThanOrEqual(statistics.blockSize, 512)
        XCTAssertGreaterThan(statistics.totalBytes, 0)
        XCTAssertLessThan(statistics.freeBytes, statistics.totalBytes)
    }

    func testAFileCreatedThroughThePackageReadsBackWhatWasWrittenToIt() throws {
        let volume = try openVolume()

        let id = try volume.create("report.txt", in: NTFSVolume.rootItem, kind: .file)
        XCTAssertGreaterThan(id, NTFSVolume.rootItem)

        guard let content = "the quick brown fox".data(using: .utf8) else {
            return XCTFail("the test's own content is not UTF-8")
        }
        let written = try volume.write(content, to: id, at: 0)
        XCTAssertEqual(written, content.count)

        let found = try volume.lookup("report.txt", in: NTFSVolume.rootItem)
        XCTAssertEqual(found.id, id)
        XCTAssertEqual(found.attributes.kind, .file)
        XCTAssertEqual(found.attributes.size, UInt64(content.count))

        XCTAssertEqual(try volume.read(id, at: 0, count: 64), content)

        try volume.truncate(id, to: 4)
        XCTAssertEqual(try volume.read(id, at: 0, count: 64), content.prefix(4))

        try volume.synchronize()
    }

    func testAnEnumerationResumesFromTheCookieItWasGiven() throws {
        let volume = try openVolume()
        for name in ["one.txt", "two.txt", "six.txt"] {
            _ = try volume.create(name, in: NTFSVolume.rootItem, kind: .file)
        }

        let whole = try volume.entries(in: NTFSVolume.rootItem)
        var seen: [DirectoryEntry] = []
        var cookie: UInt64 = 0
        while true {
            let page = try volume.enumerate(in: NTFSVolume.rootItem, from: cookie, capacity: 1)
            if page.entries.isEmpty {
                break
            }
            seen.append(contentsOf: page.entries)
            cookie = page.cookie
        }
        XCTAssertEqual(seen, whole)
        XCTAssertEqual(Set(whole.map(\.name)).intersection(["one.txt", "two.txt", "six.txt"]).count, 3)
    }

    func testANamedStreamIsMadeListedWrittenReadBackAndTakenAway() throws {
        let volume = try openVolume()
        let id = try volume.create("tagged.txt", in: NTFSVolume.rootItem, kind: .file)
        let content = Data("the file's own content".utf8)
        XCTAssertEqual(try volume.write(content, to: id, at: 0), content.count)

        XCTAssertEqual(try volume.streams(of: id), [])

        try volume.createStream("user.tag", of: id)
        XCTAssertEqual(try volume.streams(of: id), ["user.tag"])
        XCTAssertEqual(try volume.attributes(of: id, stream: "user.tag").size, 0)

        let value = Data("green".utf8)
        XCTAssertEqual(try volume.write(value, to: id, stream: "user.tag", at: 0), value.count)
        XCTAssertEqual(try volume.read(id, stream: "user.tag", at: 0, count: 64), value)
        XCTAssertEqual(try volume.attributes(of: id, stream: "user.tag").size, UInt64(value.count))

        // The object's own content is a different stream, and none of the above went near it.
        XCTAssertEqual(try volume.read(id, at: 0, count: 64), content)
        XCTAssertEqual(try volume.attributes(of: id).size, UInt64(content.count))

        XCTAssertThrowsError(try volume.createStream("user.tag", of: id)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.exists)
        }

        try volume.removeStream("user.tag", of: id)
        XCTAssertEqual(try volume.streams(of: id), [])
        XCTAssertEqual(try volume.read(id, at: 0, count: 64), content)
        XCTAssertThrowsError(try volume.removeStream("user.tag", of: id)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.noSuchItem)
        }
        XCTAssertThrowsError(try volume.read(id, stream: "user.tag", at: 0, count: 8)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.noSuchItem)
        }
    }

    func testAListOfStreamNamesTooLongForTheFirstBufferIsStillGivenWhole() throws {
        let volume = try openVolume()
        let id = try volume.create("many.bin", in: NTFSVolume.rootItem, kind: .file)
        // Two names spelling more bytes than the package's first buffer holds, one of them as long
        // as a stream name can be: the library writes nothing into a buffer too small, so getting
        // both back is what proves the package asks again with the length it was told.
        let names = [String(repeating: "a", count: 255), "b"]
        for name in names {
            try volume.createStream(name, of: id)
        }
        XCTAssertGreaterThan(names.reduce(0) { $0 + $1.utf8.count + 1 }, 256)
        XCTAssertEqual(Set(try volume.streams(of: id)), Set(names))
    }

    func testALinkTargetTooLongForTheFirstBufferIsStillReadBackWhole() throws {
        let volume = try openVolume()
        // Longer than the buffer the package asks with first, and short enough for a reparse point
        // to fit the record: the library writes nothing into a buffer too small, so reading this
        // back whole is what proves the package asks again with the length it was told.
        let target = String(repeating: "somewhere/", count: 15) + "else"

        let id = try volume.create("shortcut", in: NTFSVolume.rootItem, kind: .symlink, target: target)
        XCTAssertGreaterThan(target.utf8.count, 128)
        XCTAssertEqual(try volume.linkTarget(of: id), target)
    }

    func testEachRefusalArrivesAsTheErrnoThatNamesItAndKeepsItsMessage() throws {
        let volume = try openVolume()

        XCTAssertThrowsError(try volume.lookup("nothing-here", in: NTFSVolume.rootItem)) { raised in
            guard let error = raised as? NTFSError else {
                return XCTFail("a refusal arrived as \(raised) rather than an NTFSError")
            }
            XCTAssertEqual(error.errnoCode, NTFSErrno.noSuchItem)
            XCTAssertEqual(error.code, -NTFSErrno.noSuchItem)
            XCTAssertFalse(error.message.isEmpty)
        }

        let folder = try volume.create("holder", in: NTFSVolume.rootItem, kind: .directory)
        _ = try volume.create("child.txt", in: folder, kind: .file)
        XCTAssertThrowsError(try volume.remove("holder", in: NTFSVolume.rootItem)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.notEmpty)
        }

        let taken = try volume.create("taken.txt", in: NTFSVolume.rootItem, kind: .file)
        XCTAssertThrowsError(try volume.create("taken.txt", in: NTFSVolume.rootItem, kind: .file)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.exists)
        }
        XCTAssertThrowsError(try volume.countEntries(in: taken)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.notDirectory)
        }
    }

    func testRenameMovesANameAndRemoveTakesItOutAgain() throws {
        let volume = try openVolume()
        let folder = try volume.create("archive", in: NTFSVolume.rootItem, kind: .directory)
        let id = try volume.create("draft.txt", in: NTFSVolume.rootItem, kind: .file)

        try volume.rename("draft.txt", in: NTFSVolume.rootItem, to: "final.txt", in: folder)
        XCTAssertEqual(try volume.lookupID("final.txt", in: folder), id)
        XCTAssertThrowsError(try volume.lookupID("draft.txt", in: NTFSVolume.rootItem))

        try volume.remove("final.txt", in: folder)
        XCTAssertThrowsError(try volume.lookupID("final.txt", in: folder))
    }

    func testSetattrChangesWhatItNamesAndLeavesTheRestAlone() throws {
        let volume = try openVolume()
        let id = try volume.create("ledger.dat", in: NTFSVolume.rootItem, kind: .file)
        let before = try volume.attributes(of: id)

        var changes = AttributeChanges()
        changes.size = 4096
        changes.mode = 0o640
        changes.modified = 132_000_000_000_000_000
        let after = try volume.setAttributes(changes, of: id)

        XCTAssertEqual(after.id, id)
        XCTAssertEqual(after.size, 4096)
        XCTAssertEqual(after.mode, 0o640)
        XCTAssertEqual(after.modified, 132_000_000_000_000_000)
        XCTAssertEqual(after.created, before.created)

        // The remaining bits, which a wrong one would fail as a field this version does not define.
        var rest = AttributeChanges()
        rest.accessed = 132_100_000_000_000_000
        rest.owner = 501
        rest.group = 20
        // Owner and group are write-only through this ABI: ntfs_attrs carries neither, so nothing
        // below can read them back and a wrong bit shows up as a field this version does not define.
        let later = try volume.setAttributes(rest, of: id)
        XCTAssertEqual(later.accessed, 132_100_000_000_000_000)
        XCTAssertEqual(later.size, 4096)
        XCTAssertEqual(later.modified, 132_000_000_000_000_000)
    }

    func testAnOperationHoldsTheVolumeForTheWholeOfItsLength() throws {
        let volume = try openVolume()
        let before = try volume.countEntries(in: NTFSVolume.rootItem)

        let waiting = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let inside = try volume.withVolume { session -> Int in
            DispatchQueue.global().async {
                waiting.signal()
                _ = try? volume.create("intruder.txt", in: NTFSVolume.rootItem, kind: .file)
                done.signal()
            }
            // The other thread is running and wants this volume. What the session reads next has to
            // be what it read first, or an operation is not one thing after all.
            waiting.wait()
            Thread.sleep(forTimeInterval: 0.2)
            return try session.countEntries(in: NTFSVolume.rootItem)
        }
        XCTAssertEqual(inside, before, "a write landed in the middle of somebody else's operation")

        XCTAssertEqual(done.wait(timeout: .now() + 5), .success, "the waiting write never ran")
        XCTAssertEqual(
            try volume.countEntries(in: NTFSVolume.rootItem), before + 1,
            "the write that waited never happened")
    }

    func testAnIdentityCarriesTheSequenceOfTheRecordItNames() throws {
        let volume = try openVolume()
        let id = try volume.create("first.txt", in: NTFSVolume.rootItem, kind: .file)

        let found = try volume.lookup("first.txt", in: NTFSVolume.rootItem)
        XCTAssertEqual(found.id, id)
        XCTAssertGreaterThan(found.attributes.sequence, 0, "a live record carries a sequence")
        XCTAssertEqual(
            try volume.attributes(of: id).sequence, found.attributes.sequence,
            "a lookup and a stat agree about which incarnation the record is")

        // The record is freed and the next file takes it, which is the case an id alone cannot tell
        // apart from the file that was there before.
        try volume.remove("first.txt", in: NTFSVolume.rootItem)
        let reused = try volume.create("second.txt", in: NTFSVolume.rootItem, kind: .file)
        XCTAssertEqual(reused, id, "the freed record is the one handed out next")
        XCTAssertNotEqual(
            try volume.attributes(of: id).sequence, found.attributes.sequence,
            "a reference from before the reuse does not match the record it named")
    }

    func testTheKindsThisPackageNamesAreTheCodesTheHeaderDefines() {
        XCTAssertEqual(ItemKind.file.rawValue, NTFS_KIND_FILE)
        XCTAssertEqual(ItemKind.directory.rawValue, NTFS_KIND_DIRECTORY)
        XCTAssertEqual(ItemKind.symlink.rawValue, NTFS_KIND_SYMLINK)
    }

    func testANamedStreamIsWrittenAndReadBackUnderItsOwnName() throws {
        let volume = try openVolume()
        let id = try volume.create("host.txt", in: NTFSVolume.rootItem, kind: .file)
        // A stream comes into being by the companion fold, which is the route a resource fork takes:
        // the companion is not a file of its own but a named stream of the file it belongs to.
        XCTAssertEqual(try volume.create("._host.txt", in: NTFSVolume.rootItem, kind: .file), id)
        let stream = "AFP_AppleDouble"
        guard let fork = "resource fork bytes".data(using: .utf8) else {
            return XCTFail("the test's own content is not UTF-8")
        }

        XCTAssertEqual(try volume.write(fork, to: id, stream: stream, at: 0), fork.count)
        XCTAssertEqual(try volume.read(id, stream: stream, at: 0, count: 64), fork)

        // Naming a stream must not report the file's own content, which is the whole of the point.
        XCTAssertEqual(try volume.attributes(of: id, stream: stream).size, UInt64(fork.count))
        XCTAssertEqual(try volume.attributes(of: id).size, 0)

        try volume.truncate(id, stream: stream, to: 4)
        XCTAssertEqual(try volume.attributes(of: id, stream: stream).size, 4)
        XCTAssertEqual(try volume.attributes(of: id).size, 0)

        XCTAssertThrowsError(try volume.attributes(of: id, stream: "NoSuchStream")) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.noSuchItem)
        }
    }

    func testADeviceRefusalKeepsItsOwnErrnoRatherThanCollapsingIntoOne() throws {
        // Read at the callback itself, because the library folds every code a device returns into
        // EIO before a caller could see it: what this proves is that the number leaves Swift intact.
        func codeFor(_ error: Error) throws -> Int32 {
            let (descriptor, context) = DeviceBridge.retaining(FailingDevice(error: error))
            defer { DeviceBridge.release(context) }
            let read = try XCTUnwrap(descriptor.read)
            var byte: UInt8 = 0
            return withUnsafeMutablePointer(to: &byte) { read(context, 0, $0, 1) }
        }

        // What a device built on FSBlockDeviceResource raises, which is not an NTFSError.
        XCTAssertEqual(try codeFor(POSIXError(.ENXIO)), -ENXIO)
        XCTAssertEqual(try codeFor(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), -ENOSPC)
        XCTAssertEqual(try codeFor(NTFSError.refused(NTFSErrno.readOnly, "no")), -NTFSErrno.readOnly)

        // Anything else is a failure this package cannot name, which the device said nothing about.
        struct Unknown: Error {}
        XCTAssertEqual(try codeFor(Unknown()), -NTFSErrno.io)
        XCTAssertEqual(try codeFor(NSError(domain: NSCocoaErrorDomain, code: 4)), -NTFSErrno.io)

        // A device that cannot write is handed to the library with no write callback at all.
        let (readOnly, context) = DeviceBridge.retaining(ReadOnlyMemoryDevice(bytes: []))
        defer { DeviceBridge.release(context) }
        XCTAssertNil(readOnly.write)
    }

    func testOneVolumeServesManyThreadsWithoutTwoOfThemInsideItAtOnce() throws {
        let volume = try openVolume()
        let workers = 8
        let each = 8

        // The handle takes the volume exclusively for the length of every call, so this is the test
        // that the package's own lock is what stands between FSKit's threads and that exclusivity.
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for step in 0 ..< each {
                let name = "worker-\(worker)-\(step).txt"
                guard let content = name.data(using: .utf8) else {
                    return XCTFail("a test name is not UTF-8")
                }
                do {
                    let id = try volume.create(name, in: NTFSVolume.rootItem, kind: .file)
                    XCTAssertEqual(try volume.write(content, to: id, at: 0), content.count)
                    XCTAssertEqual(try volume.read(id, at: 0, count: 128), content)
                    XCTAssertEqual(try volume.attributes(of: id).size, UInt64(content.count))
                    _ = try volume.entries(in: NTFSVolume.rootItem)
                } catch {
                    XCTFail("a worker was refused: \(error)")
                }
            }
        }

        let listed = Set(try volume.entries(in: NTFSVolume.rootItem).map(\.name))
        for worker in 0 ..< workers {
            for step in 0 ..< each {
                XCTAssertTrue(listed.contains("worker-\(worker)-\(step).txt"))
            }
        }
    }

    func testAVolumeOpenedForReadingRefusesEveryCallThatWouldChangeIt() throws {
        let volume = try openVolume(options: .readOnly)

        XCTAssertGreaterThan(try volume.countEntries(in: NTFSVolume.rootItem), 0)
        XCTAssertThrowsError(try volume.create("nope.txt", in: NTFSVolume.rootItem, kind: .file)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.readOnly)
        }
        // Nothing was written, so there is nothing to make durable and syncing is not an error.
        try volume.synchronize()
    }

    func testADeviceThatCannotWriteOpensReadOnlyWithoutBeingAsked() throws {
        guard !VolumeTests.image.isEmpty else {
            throw NTFSError.refused(NTFSErrno.noSuchItem, Fixture.instructions)
        }
        let volume = try NTFSVolume(device: ReadOnlyMemoryDevice(bytes: VolumeTests.image))

        XCTAssertGreaterThan(try volume.countEntries(in: NTFSVolume.rootItem), 0)
        XCTAssertThrowsError(try volume.create("nope.txt", in: NTFSVolume.rootItem, kind: .file)) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.readOnly)
        }
    }

    func testTheDeviceLivesExactlyAsLongAsTheVolumeReadingThroughIt() throws {
        guard !VolumeTests.image.isEmpty else {
            throw NTFSError.refused(NTFSErrno.noSuchItem, Fixture.instructions)
        }
        weak var observed: MemoryDevice?

        try autoreleasepool {
            var volume: NTFSVolume? = try {
                // The only strong reference to the device is the one the volume takes, so a volume
                // that failed to retain it would read through freed memory below rather than here.
                let device = MemoryDevice(bytes: VolumeTests.image)
                observed = device
                return try NTFSVolume(device: device)
            }()
            XCTAssertNotNil(observed)
            XCTAssertGreaterThan(try XCTUnwrap(volume).countEntries(in: NTFSVolume.rootItem), 0)
            XCTAssertGreaterThan(try XCTUnwrap(observed).reads, 0)
            volume = nil
            XCTAssertNil(observed, "the volume held on to the device after closing it")
        }
    }

    func testAnErrorRaisedByTheDeviceStopsTheOpenRatherThanCrossingIt() throws {
        // Ten bytes are not a boot sector, so the first read runs off the end and the device refuses.
        XCTAssertThrowsError(try NTFSVolume(device: MemoryDevice(bytes: [UInt8](repeating: 0, count: 10)))) { raised in
            XCTAssertEqual((raised as? NTFSError)?.errnoCode, NTFSErrno.io)
        }
    }
}

/// The formatted image the tests open, made by `test.sh` before `swift test` runs.
enum Fixture {
    static let instructions = """
        no formatted image to test against: run apps/NTFSVolume/test.sh, which formats one and \
        points NTFS_VOLUME_TEST_IMAGE at it
        """

    static func bytes() throws -> [UInt8] {
        let path = ProcessInfo.processInfo.environment["NTFS_VOLUME_TEST_IMAGE"] ?? fallback
        return [UInt8](try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))
    }

    /// Where `test.sh` leaves the image, so `swift test` on its own finds the last one made.
    private static var fallback: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/fixture/volume.img")
            .path
    }
}
