import FSKit
import Foundation
import NTFSVolume

/// The file system this module provides.
///
/// Probing reads one sector and decides from the boot sector's own fields, because the partition
/// type byte is shared with ExFAT and HPFS and says nothing about what the volume actually holds.
@objc(BromoFileSystem)
final class BromoFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    /// Where the boot sector carries the serial, which is what names the volume between mounts.
    private static let serialOffset = 72

    /// What a volume with no label of its own is shown as.
    ///
    /// NTFS lets a volume carry no name, and something has to be shown for one. This is only ever a
    /// fallback: a volume that names itself is shown by that name.
    private static let unnamedVolume = "NTFS"

    /// Guards the two below, since FSKit probes, loads and maintains from its own threads.
    private let held = NSLock()

    /// Which disks this module has been shown, and whether one of them may be worked on.
    private var custody = Custody()

    /// The resource behind the disk last shown, which is the object a maintenance operation reads
    /// and writes through. What may be done with it is `custody`'s to say, not this reference's.
    private var given: DiskResource?

    /// What this module has been shown so far, which is what says whether it may act.
    var custodyNow: Custody {
        held.lock()
        defer { held.unlock() }
        return custody
    }

    /// Note a disk FSKit handed over, whatever it handed it over for.
    func remember(_ device: DiskResource) {
        held.lock()
        defer { held.unlock() }
        custody.show(Custody.Identity(device))
        given = device
    }

    /// Take the disk for a volume about to be opened on it, which an operation inside it refuses.
    func claim(loading device: DiskResource) throws {
        held.lock()
        defer { held.unlock() }
        try custody.opening(Custody.Identity(device))
        given = device
    }

    /// Give this disk back when the volume could not be opened after all, since nothing is on it now.
    func releaseLoading(_ device: DiskResource) {
        held.lock()
        defer { held.unlock() }
        custody.closed(Custody.Identity(device))
    }

    /// Forget the disk being unloaded, and only it.
    ///
    /// The resource FSKit names is the one whose volume is going. Another drive's volume is not,
    /// and taking the claim off that one would let an erase run over a volume still held live.
    func forgetResource(_ device: DiskResource) {
        held.lock()
        defer { held.unlock() }
        custody.forget(named: device.bsdName)
        if given?.bsdName == device.bsdName {
            given = nil
        }
    }

    /// Take the one disk a maintenance operation may act on, held until `releaseMaintenance`.
    func takeForMaintenance(writing: Bool) throws
        -> (DiskResource, Custody.Identity, MountedCaveat?)
    {
        held.lock()
        defer { held.unlock() }
        let disk = try custody.begin(writing: writing)
        guard let device = given, Custody.Identity(device) == disk else {
            custody.end(disk)
            throw MaintenanceRefusal(
                code: ENXIO, reason: "the disk this module was shown is not the one it is holding")
        }
        return (device, disk, custody.caveat(for: disk, writing: writing))
    }

    /// Give this disk back, whether the operation finished or failed.
    func releaseMaintenance(_ disk: Custody.Identity) {
        held.lock()
        defer { held.unlock() }
        custody.end(disk)
    }

    func probeResource(
        resource: FSResource,
        replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void
    ) {
        guard let device = resource as? FSBlockDeviceResource else {
            replyHandler(.notRecognized, nil)
            return
        }
        remember(device)
        var sector = [UInt8](repeating: 0, count: 512)
        do {
            _ = try sector.withUnsafeMutableBytes { buffer in
                try device.read(into: buffer, startingAt: 0, length: 512)
            }
        } catch {
            replyHandler(nil, error)
            return
        }
        // "NTFS    " at offset 3 is the OEM name every NTFS volume carries.
        let oem = Array(sector[3..<11])
        guard oem == Array("NTFS    ".utf8) else {
            replyHandler(.notRecognized, nil)
            return
        }
        replyHandler(
            .usable(
                name: name(of: device),
                containerID: FSContainerIdentifier(uuid: identity(serial: serial(of: sector)))), nil)
    }

    /// What to call the volume on `device`, which is what the Finder and Disk Utility show for it.
    ///
    /// Read from the volume rather than assumed, because a probe's name is the one the system keeps:
    /// answering with a constant has every NTFS drive show up under the same word whatever its owner
    /// called it. A volume that cannot be opened far enough to ask is still a volume this module
    /// recognised, so it takes the fallback name rather than failing the probe.
    private func name(of device: DiskResource) -> String {
        guard
            let opened = try? NTFSVolume(
                device: BlockDevice(resource: device), options: [.readOnly, .allowDirty]),
            let label = try? opened.label(), !label.isEmpty
        else {
            return Self.unnamedVolume
        }
        return label
    }

    func loadResource(
        resource: FSResource, options: FSTaskOptions,
        replyHandler: @escaping (FSVolume?, (any Error)?) -> Void
    ) {
        guard let device = resource as? FSBlockDeviceResource else {
            replyHandler(nil, fs_errorForPOSIXError(ENOTSUP))
            return
        }
        do {
            // The disk is taken before the volume is built rather than after, so a maintenance
            // operation cannot start in the window between deciding to open one and having it.
            try claim(loading: device)
        } catch let refusal as MaintenanceRefusal {
            replyHandler(nil, fs_errorForPOSIXError(refusal.code))
            return
        } catch {
            replyHandler(nil, error)
            return
        }
        do {
            // A device that cannot be written opens read-only, which is how a locked disk or a
            // resource the system handed over for reading says so without a mount option.
            let storage = BlockDevice(resource: device)
            // A volume still wearing the mark of a writer that died opens for reading rather than
            // not opening at all. Refusing it outright is the wrong answer to the one situation it
            // exists for: somebody whose drive was pulled mid-write wants their files, and telling
            // them the drive is unreadable until they repair it is telling them to gamble on a
            // repair before they have seen what is there. Reading changes nothing, so it is safe to
            // offer; writing is what waits for the check.
            // Reading is offered whatever mark the volume carries. Refusing outright is the wrong
            // answer to the one situation the mark exists for: somebody whose drive was pulled
            // mid-write wants their files, and telling them the drive is unreadable until they
            // repair it asks them to gamble on a repair before seeing what is there. Reading
            // changes nothing, so it is always safe to offer; writing is what waits for the check.
            let forReading: NTFSVolume.OpenOptions = [.readOnly, .allowDirty]
            var writable = device.isWritable
            let opened: NTFSVolume
            var heldBack: String?
            do {
                opened = try NTFSVolume(device: storage, options: writable ? [] : forReading)
            } catch let refusal where writable {
                heldBack = (refusal as? NTFSError)?.description ?? "\(refusal)"
                // If reading is refused too, the first refusal is the one worth reporting: it
                // describes the volume, where the second only says the retry did not help either.
                guard let readable = try? NTFSVolume(device: storage, options: forReading) else {
                    throw refusal
                }
                opened = readable
                writable = false
            }
            let serial = try opened.statistics().serial
            let label = (try? opened.label()).flatMap { $0 } ?? Self.unnamedVolume
            let volume = BromoVolume(
                volume: opened,
                identifier: FSVolume.Identifier(uuid: identity(serial: serial)),
                name: label,
                writable: writable,
                resource: device
            )
            // FSKit refuses the load while the container is still notReady, which is where it
            // starts; a block device file system is the thing that has to move it.
            containerStatus = FSContainerStatus.ready
            Events.opened(label, writable: writable, why: heldBack)
            // Last in this block deliberately: anything that threw after the volume was handed over
            // would reach the catches below, which give the disk back to an erase while FSKit holds
            // a live volume on it.
            replyHandler(volume, nil)
        } catch let refusal as NTFSError {
            releaseLoading(device)
            Events.refusedToOpen(refusal.description)
            replyHandler(nil, fs_errorForPOSIXError(refusal.errnoCode))
        } catch {
            releaseLoading(device)
            Events.refusedToOpen("\(error)")
            replyHandler(nil, error)
        }
    }

    func unloadResource(
        resource: FSResource, options: FSTaskOptions,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        // The disk goes with the volume. What this module was shown of that disk says nothing about
        // what it will be asked to check or erase after the unload, and a resource remembered past
        // its own unload is a resource a later operation could act on by mistake. Only that disk:
        // another drive's volume is still open and its claim is still the only thing refusing an
        // erase underneath it.
        if let device = resource as? FSBlockDeviceResource {
            forgetResource(device)
        }
        containerStatus = FSContainerStatus.notReady(status: fs_errorForPOSIXError(ENODEV))
        Events.closed("unloaded a volume")
        replyHandler(nil)
    }

    /// The serial the boot sector carries, which NTFS writes little endian like every other field.
    private func serial(of sector: [UInt8]) -> UInt64 {
        var value: UInt64 = 0
        for offset in (0..<8).reversed() {
            value = value << 8 | UInt64(sector[Self.serialOffset + offset])
        }
        return value
    }

    /// The identifier a volume answers to, which is the same for one volume at every mount.
    ///
    /// Made from the serial rather than drawn fresh, because FSKit takes the identifier as what says
    /// two mounts are of the same thing: a new one each time is a new volume each time, and nothing
    /// the system remembers about the last mount is found again.
    private func identity(serial: UInt64) -> UUID {
        var bytes = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &bytes) { buffer in
            for offset in 0..<8 {
                buffer[offset] = UInt8(truncatingIfNeeded: serial >> (8 * (7 - offset)))
            }
            // The rest is this module's own mark, so a serial that is zero on a volume never given
            // one still makes an identifier nothing else answers to.
            buffer[8...].copyBytes(from: Array("BROMONTF".utf8))
            // Version 4 and the RFC 4122 variant, because the mount path hands this identifier to
            // the file provider as a domain and one that is not a well formed UUID is refused.
            buffer[6] = buffer[6] & 0x0F | 0x40
            buffer[8] = buffer[8] & 0x3F | 0x80
        }
        return UUID(uuid: bytes)
    }
}

extension Custody.Identity {
    /// The disk behind a resource FSKit handed over, in the terms FSKit gives for one.
    init(_ resource: DiskResource) {
        self.init(
            name: resource.bsdName, blockSize: resource.blockSize, blockCount: resource.blockCount)
    }
}
