import Foundation
import IOKit

/// One volume the system knows about.
struct Volume {
    let device: String
    let wholeDisk: String
    let name: String
    let mediaName: String
    let sizeBytes: Int64
    let filesystem: String
    let mountPoint: String?
    let removable: Bool
    let internalBus: Bool
    let busProtocol: String
    let smartStatus: String
    let freeBytes: Int64?
    /// What is serving it: this project's server, its extension, the system, or nothing.
    ///
    /// Decided when the list is read, never when a view is drawn. Answering it needs the mount table,
    /// and reading that from a view body launches a process inside SwiftUI's own update, which blocks
    /// the main thread mid draw and aborts the app.
    let servedBy: Served

    /// Whether this project is what mounted it, by either route.
    var servedByUs: Bool { servedBy.isOurs }

    /// Whether this library is what would have to mount it for writing.
    var isWindowsFilesystem: Bool {
        let known = ["Windows_NTFS", "ntfs", "NTFS", "Windows_FAT_32", "exfat", "ExFAT"]
        return known.contains { filesystem.localizedCaseInsensitiveContains($0) }
    }

    /// The same volume under a new name.
    ///
    /// Written out rather than mutated, because every field here is a `let` and should stay one: a
    /// volume is what was read at a moment, not something edited afterwards. Used to mount a drive
    /// back after renaming it, since the mount is found by name and the old one no longer answers.
    func renamed(to name: String) -> Volume {
        Volume(
            device: device, wholeDisk: wholeDisk, name: name, mediaName: mediaName,
            sizeBytes: sizeBytes, filesystem: filesystem, mountPoint: mountPoint,
            removable: removable, internalBus: internalBus, busProtocol: busProtocol,
            smartStatus: smartStatus, freeBytes: freeBytes, servedBy: servedBy)
    }

    /// The filesystem as a person would write it. What mounted a volume says "ntfs", the system's
    /// probe says "BromoNTFS" once this app's bundle is installed, and both mean the same thing.
    var filesystemName: String {
        if filesystem.isEmpty { return "Unknown" }
        switch filesystem.lowercased() {
        case "ntfs", "bromontfs": return "NTFS"
        case "exfat": return "ExFAT"
        default: return filesystem
        }
    }

    /// Whether this is NTFS specifically, which is the one this project can write.
    var isNTFS: Bool {
        filesystem.localizedCaseInsensitiveContains("ntfs")
    }

    /// Whether this drive is one somebody plugged in rather than part of the machine.
    var isExternal: Bool {
        !internalBus || removable
    }

    /// Whether a volume of this partition type and filesystem holds NTFS.
    ///
    /// The partition type is not the filesystem. On a master boot record the type byte for NTFS is
    /// the same one ExFAT and HPFS use, so an ExFAT stick arrives claiming `Windows_NTFS` and would
    /// be offered for mounting, then refused deep inside the reader for having no NTFS boot sector.
    /// What the volume actually holds is what decides, and the partition type is consulted only when
    /// the system could not work out what that is.
    static func holdsNTFS(content: String, filesystem: String) -> Bool {
        let named = filesystem.trimmingCharacters(in: .whitespaces)
        if !named.isEmpty {
            return named.localizedCaseInsensitiveContains("ntfs")
        }
        return content.localizedCaseInsensitiveContains("ntfs")
    }

    /// Partition types that are the machine's own plumbing rather than a drive somebody uses.
    ///
    /// Listing these would put an unnamed two hundred megabyte EFI partition beside the drive
    /// somebody plugged in, and offer to erase it.
    static func isSystemFurniture(content: String) -> Bool {
        let hidden = [
            "EFI", "Apple_Boot", "Apple_APFS", "Apple_APFS_Recovery", "Apple_APFS_ISC",
            "Apple_KernelCoreDump", "Microsoft Reserved",
        ]
        return hidden.contains { content.caseInsensitiveCompare($0) == .orderedSame }
    }

    /// Whether a volume belongs in the list of drives this app shows.
    ///
    /// Every volume on a drive somebody plugged in, whatever it holds. A drive is chosen for writing
    /// Windows media or for erasing to NTFS long before it is either, so hiding it until it already
    /// is leaves nothing to choose. Inside the machine the rule stays what it was, because the only
    /// internal volume this app has anything to say about is an NTFS one.
    static func belongsInTheList(content: String, filesystem: String, external: Bool) -> Bool {
        if isSystemFurniture(content: content) { return false }
        if external { return true }
        return holdsNTFS(content: content, filesystem: filesystem)
    }

    var isMounted: Bool {
        guard let point = mountPoint else { return false }
        return !point.isEmpty
    }

    /// Whether the system mounted it without being able to write it, which it does only to NTFS.
    var isReadOnly: Bool { isMounted && !isMountedByUs && isNTFS }

    /// True when the volume is mounted by this project rather than by the system.
    var isMountedByUs: Bool { servedByUs }

    /// What the sidebar knows this volume by, which is its device unless it shares that with its drive.
    ///
    /// A volume laid straight on a drive with no partition table, and one whose drive is held by this
    /// app's server, has the drive's own device path. The two are still two rows.
    var sidebarKey: String { device == wholeDisk ? device + " volume" : device }
}

/// One physical drive, and the volumes on it.
///
/// The distinction matters because every command that destroys anything writes a whole drive: a
/// format lays a partition table, and making installation media lays two partitions. Showing a
/// volume and then rewriting the drive it sits on is the interface telling somebody one thing while
/// doing another, which is how a person loses a partition they did not know was there.
struct Drive: Identifiable {
    /// The whole disk, such as `/dev/disk4`.
    let device: String
    /// What the maker calls it.
    let mediaName: String
    /// Bytes the whole drive holds.
    let sizeBytes: Int64
    /// How it is attached.
    let busProtocol: String
    /// What the drive says about its own health.
    let smartStatus: String
    /// Whether the medium can be taken out.
    let removable: Bool
    /// Whether it is part of the machine.
    let internalBus: Bool
    /// The kind of partition table it carries.
    let partitionMap: String
    /// The volumes on it, in the order the partition table holds them.
    var volumes: [Volume]

    var id: String { device }

    /// What to call it on screen.
    var name: String { mediaName.isEmpty ? device : mediaName }

    /// Whether this drive is one somebody plugged in.
    var isExternal: Bool { !internalBus || removable }

    /// Whether this app is holding any volume on it open for writing.
    var isServed: Bool { volumes.contains { $0.isMountedByUs } }
}

/// Which APFS volumes sit on which partition, read from the same listing as the partitions.
struct APFSContainers {
    private var byStore: [String: [String]] = [:]

    init() {}

    init(disks: [[String: Any]], roles: [String: [String]]) {
        for disk in disks {
            let stores = disk["APFSPhysicalStores"] as? [[String: Any]] ?? []
            let volumes = (disk["APFSVolumes"] as? [[String: Any]] ?? [])
                .compactMap { $0["DeviceIdentifier"] as? String }
                .filter { !Self.isSystemFurniture(roles: roles[$0] ?? []) }
            for store in stores {
                guard let identifier = store["DeviceIdentifier"] as? String else { continue }
                byStore[identifier, default: []] += volumes
            }
        }
    }

    /// The volumes whose container is stored on one partition.
    func volumes(on store: String) -> [String] { byStore[store] ?? [] }

    /// Roles that mark a volume as a macOS installation's plumbing rather than somewhere files go.
    static func isSystemFurniture(roles: [String]) -> Bool {
        let hidden = ["Preboot", "Recovery", "VM", "Update", "xART", "Hardware", "Prelogin"]
        return roles.contains { hidden.contains($0) }
    }
}

/// Reads what the system knows about the disks attached to it.
enum Disks {
    /// The volumes one disk carries, as the partition table describes them.
    static func volumesOn(
        _ disk: [String: Any], whole: String, external: Bool, serving: [String: Served],
        kinds: [String: String] = [:], containers: APFSContainers = APFSContainers()
    ) -> [Volume] {
        var found: [Volume] = []
        let partitions = disk["Partitions"] as? [[String: Any]] ?? []
        // A whole disk with no partition table carries the volume itself.
        let candidates = partitions.isEmpty ? [disk] : partitions
        for partition in candidates {
            guard let identifier = partition["DeviceIdentifier"] as? String else { continue }
            let content = partition["Content"] as? String ?? ""
            if Volume.isSystemFurniture(content: content) { continue }
            // A cheap first pass over what the partition table claims. Inside the machine only NTFS
            // is ever listed, so nothing else is worth a process launch to ask about.
            if !external, !content.localizedCaseInsensitiveContains("ntfs") { continue }
            guard let volume = info(
                for: identifier, wholeDisk: whole, serving: serving, kinds: kinds)
            else {
                continue
            }
            if Volume.belongsInTheList(
                content: content, filesystem: volume.filesystem, external: external)
            {
                found.append(volume)
            }
        }
        // An APFS partition holds no volume itself: its volumes sit on a synthesized disk of their own.
        guard external else { return found }
        for partition in partitions {
            guard let store = partition["DeviceIdentifier"] as? String else { continue }
            for identifier in containers.volumes(on: store) {
                guard let volume = info(
                    for: identifier, wholeDisk: whole, serving: serving, kinds: kinds,
                    onDrive: whole)
                else {
                    continue
                }
                found.append(volume)
            }
        }
        return found
    }

    /// Every drive worth showing, with the volumes on each: anything on a drive somebody plugged
    /// in, and NTFS anywhere. `serving` says what mounted each path, read once by the caller.
    static func attachedDrives(serving: [String: Served]) -> [Drive] {
        guard let plist = runPlist(["list", "-plist"]),
              let disks = plist["AllDisksAndPartitions"] as? [[String: Any]]
        else { return [] }

        let kinds = Mounts.kinds()
        let containers = APFSContainers(disks: disks, roles: apfsRoles())
        var found: [Drive] = []
        for disk in disks {
            let whole = disk["DeviceIdentifier"] as? String ?? ""
            guard !whole.isEmpty else { continue }
            guard let facts = info(for: whole, wholeDisk: whole, serving: serving, kinds: kinds)
            else { continue }
            let external = isExternal(whole)
            let volumes = volumesOn(
                disk, whole: whole, external: external, serving: serving, kinds: kinds,
                containers: containers)
            if volumes.isEmpty { continue }
            found.append(
                Drive(
                    device: "/dev/" + whole,
                    mediaName: facts.mediaName,
                    sizeBytes: facts.sizeBytes,
                    busProtocol: facts.busProtocol,
                    smartStatus: facts.smartStatus,
                    removable: facts.removable,
                    internalBus: facts.internalBus,
                    partitionMap: partitionMap(of: disk),
                    volumes: volumes))
        }
        return found
    }

    /// What kind of partition table a disk carries, in the words the system uses.
    private static func partitionMap(of disk: [String: Any]) -> String {
        switch disk["Content"] as? String ?? "" {
        case "GUID_partition_scheme": "GUID Partition Map"
        case "FDisk_partition_scheme": "Master Boot Record"
        case "Apple_partition_scheme": "Apple Partition Map"
        case let other where other.isEmpty: "None"
        case let other: other
        }
    }

    /// Whether a whole disk is one somebody plugged in.
    ///
    /// A mounted disk image answers every question a USB stick does: not internal, removable,
    /// ejectable. What separates them is that the system calls an image virtual. Without that the
    /// list fills with simulator runtimes and system cryptexes, each offered for erasing.
    static func isExternal(_ disk: String) -> Bool {
        guard let plist = runPlist(["info", "-plist", disk]) else { return false }
        if plist["VirtualOrPhysical"] as? String == "Virtual" { return false }
        if plist["BusProtocol"] as? String == "Disk Image" { return false }
        if let removable = plist["RemovableMedia"] as? Bool, removable { return true }
        if let removable = plist["Removable"] as? Bool, removable { return true }
        // Absent rather than false is treated as internal: a disk the system will not describe is
        // not one to start offering to erase.
        return plist["Internal"] as? Bool == false
    }

    /// How a disk is attached, naming Thunderbolt where the system only names what it carries.
    static func connection(of device: String, reported: String) -> String {
        guard reported == "PCI-Express", isTunnelled(device) else { return reported }
        return "Thunderbolt"
    }

    /// Whether a disk sits behind PCI tunnelled over Thunderbolt or USB4.
    static func isTunnelled(_ device: String) -> Bool {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, device) else { return false }
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        let found = IORegistryEntrySearchCFProperty(
            entry, kIOServicePlane, "IOPCITunnelled" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        return found as? Bool == true
    }

    /// The roles each APFS volume plays, by device identifier.
    static func apfsRoles() -> [String: [String]] {
        guard let plist = runPlist(["apfs", "list", "-plist"]) else { return [:] }
        var roles: [String: [String]] = [:]
        for container in plist["Containers"] as? [[String: Any]] ?? [] {
            for volume in container["Volumes"] as? [[String: Any]] ?? [] {
                guard let identifier = volume["DeviceIdentifier"] as? String else { continue }
                roles[identifier] = volume["Roles"] as? [String] ?? []
            }
        }
        return roles
    }

    /// Everything worth showing about one device.
    static func info(
        for device: String, wholeDisk: String = "", serving: [String: Served] = [:],
        kinds: [String: String] = [:], onDrive: String? = nil
    )
        -> Volume?
    {
        guard let plist = runPlist(["info", "-plist", device]) else { return nil }

        let mountPoint = plist["MountPoint"] as? String
        let size = plist["TotalSize"] as? Int64 ?? plist["Size"] as? Int64 ?? 0
        // Free space needs a mount to measure, and the system reports zero rather than nothing for a
        // volume that has none. Believing that made an unmounted drive read as completely full.
        let isMounted = !(mountPoint ?? "").isEmpty
        // An APFS volume shares its container's space and reports none of its own.
        let free = isMounted
            ? plist["APFSContainerFree"] as? Int64 ?? plist["FreeSpace"] as? Int64 : nil
        // An APFS volume names its synthesized container as its parent, which is not a drive.
        let parent = onDrive ?? plist["ParentWholeDisk"] as? String ?? wholeDisk

        return Volume(
            device: "/dev/" + device,
            wholeDisk: parent.isEmpty ? device : "/dev/" + parent,
            name: said(plist, "VolumeName") ?? device,
            mediaName: said(plist, "MediaName") ?? "",
            sizeBytes: size,
            // What mounted it, then what the system probed it as, then the partition type. The
            // first is the only one that cannot be wrong: macOS names an 0x07 partition ExFAT
            // whatever is really inside it, so a volume this project is at that moment mounting
            // as NTFS is described by `diskutil` as ExFAT.
            filesystem: Self.filesystem(
                device: device,
                mounted: mountPoint.flatMap { kinds[$0] },
                probed: said(plist, "FilesystemName"),
                partitionType: said(plist, "Content"),
                sniff: { isMounted ? nil : sniff($0, size: size) }),
            mountPoint: mountPoint,
            removable: plist["Removable"] as? Bool ?? plist["RemovableMedia"] as? Bool ?? false,
            internalBus: plist["Internal"] as? Bool ?? false,
            busProtocol: connection(of: device, reported: said(plist, "BusProtocol") ?? ""),
            // Reported as the system reports it. A USB bridge almost never passes SMART through,
            // and saying so is more useful than showing a blank.
            smartStatus: said(plist, "SMARTStatus") ?? "Not Supported",
            freeBytes: free,
            servedBy: mountPoint.flatMap { serving[$0] } ?? .nothing
        )
    }

    /// What the system says `key` is, counting a value that is present but empty as nothing said.
    ///
    /// `diskutil` answers with an empty string rather than leaving the key out, so `??` never
    /// reaches its fallback: a volume nothing has mounted came back with no name and drew as a
    /// blank row, and its filesystem read as empty rather than falling through to the partition
    /// content, which is what made an unmounted NTFS volume stop looking like NTFS.
    private static func said(_ plist: [String: Any], _ key: String) -> String? {
        guard let value = plist[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// Ask the system to release every volume on a disk, so this project can open the device.
    static func unmountDisk(_ device: String) -> Bool {
        run(["unmountDisk", device]) == 0
    }

    /// Ask the system to put a whole drive away, so it can be unplugged safely.
    static func ejectDisk(_ device: String) -> Bool {
        run(["eject", device]) == 0
    }

    /// Ask the system to let go of one volume, leaving the rest of its drive alone.
    static func unmountVolume(_ device: String) -> Bool {
        run(["unmount", device]) == 0
    }

    /// Take away a mount nothing answers for. Nothing can be lost: nothing is behind it to write.
    static func forceUnmountVolume(_ device: String) -> Bool {
        run(["unmount", "force", device]) == 0
    }

    /// Ask the system to mount a volume with its own driver, which for NTFS is read only.
    static func mountWithSystem(_ device: String) -> Bool {
        run(["mount", device]) == 0
    }

    private static func run(_ arguments: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus
        } catch {
            return -1
        }
    }

    private static func runPlist(_ arguments: [String]) -> [String: Any]? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return try PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any]
        } catch {
            return nil
        }
    }
}

extension Disks {
    /// What a volume holds, from the most trustworthy source that has anything to say.
    ///
    /// Three sources, in order, and the order is the whole point:
    ///
    /// 1. **What mounted it.** The only one that cannot be wrong. A filesystem serving a volume
    ///    knows what it read.
    /// 2. **What this app saw last time it was mounted.** The reason this exists is a real dead
    ///    end: on a master boot record the type byte for NTFS is the one ExFAT uses too, and with
    ///    the volume unmounted macOS resolves that ambiguity as ExFAT — `Content` says
    ///    `Windows_NTFS` while `FilesystemName` says `ExFAT` for the same volume. Renaming asks for
    ///    the drive to be ejected first; ejecting it made this app stop believing it was NTFS, so
    ///    Manage disappeared and there was no state left in which the drive could be renamed.
    /// 3. **What the system probed, then the partition type.** Guesses, in that order.
    static func filesystem(
        device: String, mounted: String?, probed: String?, partitionType: String?,
        sniff: (String) -> String? = { _ in nil }
    ) -> String {
        if let mounted, !mounted.isEmpty {
            remember(device: device, filesystem: mounted)
            return mounted
        }
        // Only where the system is guessing from a type byte it cannot read unambiguously. A volume
        // it has genuinely identified is believed, remembered or not.
        if let remembered = seen[device],
            partitionType?.localizedCaseInsensitiveContains("ntfs") == true
        {
            return remembered
        }
        // The same doubt with nothing remembered: the volume's own first sector settles it.
        if partitionType?.localizedCaseInsensitiveContains("ntfs") == true,
            let read = sniff(device), !read.isEmpty
        {
            return read
        }
        // With this app's bundle installed for Disk Utility, the system answers with the bundle's
        // own name for the filesystem, which is a label for a plist and not for a person.
        if let probed, !probed.isEmpty { return probed == "BromoNTFS" ? "NTFS" : probed }
        return partitionType ?? ""
    }

    /// What the first sector of a device says it holds, read once for each device and size.
    ///
    /// Read directly where the device allows it, which a disk image its owner attached does, and
    /// through the helper where only root may. Nothing is unmounted to find out.
    static func sniff(_ device: String, size: Int64) -> String? {
        let key = "\(device) \(size)"
        sniffLock.lock()
        let known = sniffed[key]
        sniffLock.unlock()
        if let known { return known }
        let path = "/dev/" + device
        var read: String?
        if let sector = firstSector(of: path) {
            read = bootSectorKind(sector)
        } else if Shell.isDevicePath(path), Helper.isReady {
            let said = Helper.ask(timeout: 10) { helper, answer in
                helper.filesystem(device: path, with: answer)
            }
            if said.succeeded { read = said.output }
        }
        // An answer of nothing is kept too. A failure is not: the helper may be approved later.
        if let read {
            sniffLock.lock()
            sniffed[key] = read
            sniffLock.unlock()
        }
        return read
    }

    private static var sniffed: [String: String] = [:]
    private static let sniffLock = NSLock()

    /// What each device was holding the last time something mounted it.
    ///
    /// For the life of the app only. A device identifier is handed back out when a drive is
    /// unplugged, so this is not written anywhere it would outlive the drive it describes.
    private static var seen: [String: String] = [:]

    private static func remember(device: String, filesystem: String) {
        seen[device] = filesystem
    }

    /// Forget a device, for when one is unplugged.
    static func forgetFilesystem(device: String) {
        seen.removeValue(forKey: device)
    }
}

/// Formats a byte count the way a disk utility would.
func humanBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}
