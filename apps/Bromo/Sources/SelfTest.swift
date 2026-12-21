import AppKit
import CryptoKit
import Foundation

/// Checks that nothing hostile reaches a privileged shell.
///
/// Everything privileged runs through a shell, because the system's authentication prompt takes a
/// command rather than an argument list. The quoting and the device path check are therefore the whole
/// defence, and a volume label is written by whoever wrote the disk, so it is treated as an attack.
enum SelfTest {
    /// Run every check, printing what failed.
    static func run() -> Bool {
        var failures: [String] = []

        func expect(_ condition: Bool, _ what: String) {
            if !condition { failures.append(what) }
        }

        for good in ["/dev/disk0", "/dev/disk7", "/dev/disk7s1", "/dev/disk12s3"] {
            expect(Shell.isDevicePath(good), "\(good) should be accepted")
        }
        for bad in [
            "/dev/disk7; rm -rf /", "/dev/disk7 && curl evil", "/dev/disk7`whoami`",
            "/dev/disk7$(id)", "/dev/disk7\'", "/dev/../etc/passwd", "/dev/rdisk7", "/dev/disk",
            "/dev/disks7", "/dev/disk7s", "/dev/disk7s1s2", "", "disk7",
        ] {
            expect(!Shell.isDevicePath(bad), "\(bad) should be refused")
        }

        // The partition type byte for NTFS on a master boot record is the one ExFAT and HPFS use
        // too, so what the partition claims is not what the volume holds. An ExFAT stick offered as
        // an NTFS volume is refused deep inside the reader, with a message about a boot sector that
        // tells the person holding the stick nothing.
        expect(
            Volume.holdsNTFS(content: "Windows_NTFS", filesystem: "NTFS"),
            "an NTFS volume is recognised as NTFS")
        for other in ["ExFAT", "exfat", "MS-DOS FAT32", "HFS+", "APFS"] {
            expect(
                !Volume.holdsNTFS(content: "Windows_NTFS", filesystem: other),
                "\(other) is not NTFS however the partition is typed")
        }
        // A volume the system could not identify is still offered, because an NTFS volume too
        // damaged to mount is exactly the one somebody needs this for.
        expect(
            Volume.holdsNTFS(content: "Windows_NTFS", filesystem: ""),
            "an unidentified volume of the right partition type is still offered")
        expect(
            !Volume.holdsNTFS(content: "Apple_APFS", filesystem: ""),
            "and one of the wrong type is not")

        // A drive somebody plugged in is listed whatever it holds, because it is chosen for erasing
        // or for writing Windows media before it is anything this app can read.
        for filesystem in ["MS-DOS FAT32", "ExFAT", "HFS+", "NTFS", ""] {
            expect(
                Volume.belongsInTheList(
                    content: "Windows_FAT_32", filesystem: filesystem, external: true),
                "an external \(filesystem) volume belongs in the list")
        }
        // Inside the machine the rule stays what it was.
        expect(
            !Volume.belongsInTheList(content: "Apple_APFS", filesystem: "APFS", external: false),
            "the machine's own APFS volume stays out of the list")
        expect(
            Volume.belongsInTheList(content: "Windows_NTFS", filesystem: "NTFS", external: false),
            "an internal NTFS volume is still listed")
        // The machine's own plumbing is never a drive, however it is attached.
        for furniture in ["EFI", "Apple_Boot", "Apple_APFS_Recovery", "Microsoft Reserved"] {
            expect(
                !Volume.belongsInTheList(content: furniture, filesystem: "", external: true),
                "\(furniture) is not a drive somebody plugged in")
        }

        // An APFS drive's volumes are listed under a synthesized disk, tied back by its store.
        let listing: [[String: Any]] = [
            ["DeviceIdentifier": "disk8", "Partitions": [["DeviceIdentifier": "disk8s2"]]],
            [
                "DeviceIdentifier": "disk9",
                "APFSPhysicalStores": [["DeviceIdentifier": "disk8s2"]],
                "APFSVolumes": [
                    ["DeviceIdentifier": "disk9s1"], ["DeviceIdentifier": "disk9s2"],
                    ["DeviceIdentifier": "disk9s3"],
                ],
            ],
        ]
        let containers = APFSContainers(
            disks: listing, roles: ["disk9s1": ["Data"], "disk9s2": ["Preboot"]])
        expect(
            containers.volumes(on: "disk8s2") == ["disk9s1", "disk9s3"],
            "an APFS partition offers its container's volumes, without the boot plumbing")
        expect(containers.volumes(on: "disk8s1").isEmpty, "a partition that stores no container has none")

        for hostile in ["a b", "a\'b", "a;b", "a`b`", "a$(b)", "a&&b", "a|b", "a\nb", "*"] {
            let quoted = Shell.quote(hostile)
            expect(quoted.hasPrefix("\'") && quoted.hasSuffix("\'"), "\(hostile) should be quoted")
            expect(shellEcho(quoted) == hostile, "\(hostile) did not survive a shell")
        }

        for label in ["../../etc", "a; rm -rf /", "a b", "a\'b", ""] {
            let point = Mounts.mountPoint(forLabel: label)
            expect(point.hasPrefix("/Volumes/"), "\(label) escaped /Volumes")
            expect(!point.contains(".."), "\(label) reached a parent directory")
            expect(Shell.isMountPoint(point), "\(label) produced no usable mount point")
            let tail = point.replacingOccurrences(of: "/Volumes/", with: "")
            expect(
                tail.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" },
                "\(label) left something else in the name")
        }

        let hostile = Volume(
            device: "/dev/disk7; rm -rf /", wholeDisk: "/dev/disk7; rm -rf /", name: "x",
            mediaName: "", sizeBytes: 0, filesystem: "ntfs", mountPoint: nil, removable: true,
            internalBus: false, busProtocol: "USB", smartStatus: "", freeBytes: nil,
            servedBy: .nothing)
        // Nothing that is not a device path gets as far as the helper. These used to assert that a
        // hostile name survived shell quoting; there is no shell now, and what the helper is given
        // is checked inside the helper, which its own self test covers.
        expect(!Driver.mountReadWrite(hostile).succeeded, "a hostile device was mounted")
        expect(!Driver.validate(hostile).succeeded, "a hostile device was validated")
        expect(!Driver.repair(hostile).succeeded, "a hostile device was repaired")
        expect(!Driver.unmount(hostile).succeeded, "a hostile device was unmounted")
        expect(!Driver.rename(hostile, to: "X").succeeded, "a hostile device was renamed")

        let real = Volume(
            device: "/dev/disk9s1", wholeDisk: "/dev/disk9", name: "MY DRIVE", mediaName: "SanDisk",
            sizeBytes: 1000, filesystem: "ntfs", mountPoint: "/Volumes/MY DRIVE", removable: true,
            internalBus: false, busProtocol: "USB", smartStatus: "", freeBytes: 500,
            servedBy: .nothing)
        let served = Volume(
            device: "/dev/disk9s1", wholeDisk: "/dev/disk9", name: "MY DRIVE", mediaName: "SanDisk",
            sizeBytes: 1000, filesystem: "ntfs", mountPoint: "/Volumes/MY DRIVE", removable: true,
            internalBus: false, busProtocol: "USB", smartStatus: "", freeBytes: 500,
            servedBy: .module)

        /// A drive carrying one volume, for the commands that write whole drives.
        func drive(_ device: String, named name: String, holding volumes: [Volume]) -> Drive {
            Drive(
                device: device, mediaName: name, sizeBytes: 61_530_439_680, busProtocol: "USB",
                smartStatus: "Not Supported", removable: true, internalBus: false,
                partitionMap: "GUID Partition Map", volumes: volumes)
        }
        let realDrive = drive("/dev/disk9", named: "SanDisk", holding: [real])
        let servedDrive = drive("/dev/disk9", named: "SanDisk", holding: [served])
        let hostileDrive = drive("/dev/disk7; rm -rf /", named: "x", holding: [hostile])

        // Making installation media reaches a shell with two paths in it that nothing here chose:
        // the mount point of an image somebody picked, and a boot loader inside the bundle. Both are
        // quoted, and a hostile device produces no command at all.
        let picked = Media.Source(
            path: "/tmp/a b'; rm -rf /.iso", mountPoint: "/Volumes/W11 x64; rm -rf /",
            sizeBytes: 6_000_000_000, sourcesDirectory: "/Volumes/W11 x64; rm -rf //sources",
            installImage: "/Volumes/W11 x64; rm -rf //sources/install.esd",
            installBytes: 5_000_000_000, splitProblem: "solid")
        expect(picked.layout == .ntfs, "a solid image too large for FAT32 should ask for NTFS")
        // A hostile mount point used to be checked for surviving shell quoting. It reaches the
        // helper as one argument now, and the helper refuses anything that is not under /Volumes.
        _ = realDrive
        _ = hostileDrive

        // The layout is the image's to force, and an image FAT32 can hold must never ask for the
        // other one: it would put a boot loader nobody here wrote on a drive that did not need it.
        let ordinary = Media.Source(
            path: "/tmp/win.iso", mountPoint: "/Volumes/WIN", sizeBytes: 5_000_000_000,
            sourcesDirectory: "/Volumes/WIN/sources", installImage: "/Volumes/WIN/sources/install.wim",
            installBytes: 3_000_000_000, splitProblem: nil)
        expect(ordinary.layout == .fat32(splitting: false), "a small image should stay on FAT32")
        let splittable = Media.Source(
            path: "/tmp/win.iso", mountPoint: "/Volumes/WIN", sizeBytes: 6_000_000_000,
            sourcesDirectory: "/Volumes/WIN/sources", installImage: "/Volumes/WIN/sources/install.wim",
            installBytes: 5_000_000_000, splitProblem: nil)
        expect(splittable.layout == .fat32(splitting: true), "a splittable image should stay on FAT32")

        // Erasing a drive. The gate in front of it is the whole safety of the feature, so it is
        // checked the way the quoting is: by trying to get past it.
        let spare = Volume(
            device: "/dev/disk9s1", wholeDisk: "/dev/disk9", name: "BROMO", mediaName: "SanDisk",
            sizeBytes: 1000, filesystem: "ntfs", mountPoint: nil, removable: true,
            internalBus: false, busProtocol: "USB", smartStatus: "", freeBytes: 500,
            servedBy: .nothing)

        // What is typed is the drive's name, because the drive is what an erase destroys. Typing
        // the name of one volume would confirm the loss of every other volume beside it.
        let spareDrive = drive("/dev/disk9", named: "BROMO", holding: [spare])
        expect(Erase.confirms("BROMO", drive: spareDrive), "the exact name should confirm")
        for near in ["bromo", "BROM", "BROMO ", " BROMO", "", "BROMO\n", "Bromo"] {
            expect(
                !Erase.confirms(near, drive: spareDrive),
                "\(near.debugDescription) should not confirm an erase")
        }
        // A drive with no name has nothing to type, so it can never be confirmed rather than being
        // confirmed by pressing nothing.
        let nameless = drive("", named: "", holding: [spare])
        expect(!Erase.confirms("", drive: nameless), "an unnamed drive is never confirmable")

        // A mounted volume is refused before anything is typed, because the device cannot be opened
        // while something holds it.
        expect(Erase.refusal(for: spareDrive) == nil, "an ejected drive can be erased")
        expect(
            Erase.refusal(for: servedDrive) == .mounted,
            "a drive this app is holding open cannot be erased")
        // macOS remounts an NTFS volume read only within milliseconds of it being freed, so a drive
        // somebody has just ejected is mounted again by the time they press anything. The system
        // gives it up when asked, so that is released rather than refused.
        let systemMounted = Volume(
            device: "/dev/disk9s1", wholeDisk: "/dev/disk9", name: "BROMO", mediaName: "SanDisk",
            sizeBytes: 1000, filesystem: "ntfs", mountPoint: "/Volumes/BROMO", removable: true,
            internalBus: false, busProtocol: "USB", smartStatus: "", freeBytes: 500,
            servedBy: .nothing)
        let systemMountedDrive = drive("/dev/disk9", named: "SanDisk", holding: [systemMounted])
        expect(
            Erase.refusal(for: systemMountedDrive) == nil,
            "a volume the system mounted read only is released rather than refused")
        let bogus = Volume(
            device: "/dev/disk9s1", wholeDisk: "/etc/passwd", name: "X", mediaName: "",
            sizeBytes: 1, filesystem: "ntfs", mountPoint: nil, removable: true,
            internalBus: false, busProtocol: "USB", smartStatus: "", freeBytes: nil,
            servedBy: .nothing)
        let bogusDrive = drive("/etc/passwd", named: "X", holding: [bogus])
        expect(Erase.refusal(for: bogusDrive) == .notADevice, "only a device path can be erased")

        // Naming a drive like an option, and naming it something a shell would have read as a
        // second command, are both the helper's to refuse now: it puts the name after the end of
        // options marker and rejects the characters outright. `BromoHelper --self-test` covers it.
        expect(!Driver.rename(bogus, to: "X").succeeded, "a path that is not a device was renamed")
        _ = spare
        _ = spareDrive
        _ = bogusDrive
        // And the label arrives at the tool as the characters that were typed, not as anything a
        // shell rewrote on the way.
        expect(
            shellEcho(Shell.quote("a'; rm -rf / #")) == "a'; rm -rf / #",
            "a hostile label must survive quoting unchanged")


        // The mount table is the only thing that can say which NTFS implementation served a mount,
        // and Apple's read only driver answers to the same name ours does. Every line here is one a
        // real `mount` prints, so the reading is checked against the shape it must survive.
        //
        // The `ntfs` lines are the one shape here that has never been seen printed, because the
        // module has never mounted anything: they are what `mount` prints for the system's driver
        // with the filesystem name the module also declares. If FSKit prints something else, these
        // pass and every module mount is still read as the system's, so they are not proof.
        let lines: [(String, Served, String)] = [
            (
                "localhost:/BROMO on /Volumes/BROMO (nfs, nodev, nosuid, mounted by budhilaw)",
                .system, "/Volumes/BROMO"
            ),
            (
                "/dev/disk4s1 on /Volumes/MY DRIVE (ntfs, local, nodev, nosuid, noowners)",
                .module, "/Volumes/MY DRIVE"
            ),
            (
                "/dev/disk4s1 on /Volumes/MY DRIVE"
                    + " (ntfs, local, nodev, nosuid, read-only, noowners)",
                .system, "/Volumes/MY DRIVE"
            ),
            ("/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)", .system, "/"),
            (
                "/dev/disk5s1 on /Volumes/STICK (msdos, local, nodev, nosuid, noowners)",
                .system, "/Volumes/STICK"
            ),
            // A volume whose own name carries the words the reading looks for, which is a name
            // somebody can give a drive and therefore a name that must not change the answer.
            (
                "/dev/disk6s1 on /Volumes/read-only on tour (ntfs, local, noowners)",
                .module, "/Volumes/read-only on tour"
            ),
            // And a name carrying brackets of its own, which is where the option list begins if the
            // reading looks for it from the wrong end.
            (
                "/dev/disk7s1 on /Volumes/Backup (old) (ntfs, local, noowners)",
                .module, "/Volumes/Backup (old)"
            ),
        ]
        for (line, expected, path) in lines {
            let read = Mounts.classify(line, moduleIsRunning: false)
            expect(read?.by == expected, "\(line) should read as \(expected)")
            expect(read?.path == path, "\(line) should name \(path)")
        }
        for nonsense in ["", "map -hosts", "/dev/disk4s1 /Volumes/X (ntfs)"] {
            expect(
                Mounts.classify(nonsense, moduleIsRunning: false) == nil,
                "\(nonsense.debugDescription) is not a mount")
        }

        // What mounted a volume is what it is. On a master boot record the type byte for NTFS is
        // the one ExFAT uses too, and macOS resolves that the other way: a volume this project
        // formatted, and is at that moment mounting as NTFS, is reported by `diskutil` as ExFAT,
        // which took it out of the list of volumes this app will touch at all.
        expect(
            Mounts.classify(
                "/dev/disk4s1 on /Volumes/BROMO (ntfs, local, noowners)", moduleIsRunning: false
            )?.kind == "ntfs",
            "the mount table names the filesystem that actually mounted the volume")
        let contradicted = Volume(
            device: "/dev/disk4s1", wholeDisk: "/dev/disk4", name: "BROMO", mediaName: "",
            sizeBytes: 1, filesystem: "ntfs", mountPoint: "/Volumes/BROMO", removable: true,
            internalBus: false, busProtocol: "USB", smartStatus: "", freeBytes: nil,
            servedBy: .module)
        expect(
            contradicted.isNTFS,
            "a volume the mount table calls ntfs is one this app offers its NTFS actions for")

        // Which implementation served a mount is what the details panel reports, and the system's
        // own read only NTFS driver serves a mount that otherwise looks like success.
        func mounted(_ by: Served, ntfs: Bool = true) -> Volume {
            Volume(
                device: "/dev/disk9s1", wholeDisk: "/dev/disk9", name: "X", mediaName: "",
                sizeBytes: 1, filesystem: ntfs ? "NTFS" : "MS-DOS FAT32",
                mountPoint: "/Volumes/X", removable: true, internalBus: false, busProtocol: "USB",
                smartStatus: "", freeBytes: nil, servedBy: by)
        }

        // A read only NTFS mount cannot be attributed at all. This module opens read only for a
        // locked disk AND for a resource the system hands over for reading — FileSystem.swift says
        // so in as many words — so neither the mount nor the medium separates it from Apple's
        // driver. The extension running is conclusive only when it is not.
        let readOnlyNTFS = "/dev/disk8s1 on /Volumes/LOCKED (ntfs, local, read-only, noowners)"
        expect(
            Mounts.classify(readOnlyNTFS, moduleIsRunning: false)?.by == .system,
            "no extension running means no read only NTFS mount of ours")
        expect(
            Mounts.classify(readOnlyNTFS, moduleIsRunning: true)?.by == .unattributableNTFS,
            "an extension running says some volume is ours, never which, so this one is not claimed")
        // The one direction that is certain, and the reason it is: Apple's driver cannot write.
        expect(
            Mounts.classify(
                "/dev/disk8s1 on /Volumes/RW (ntfs, local, noowners)", moduleIsRunning: false
            )?.by == .module,
            "a writable NTFS mount is this module's whether or not the module was seen running")
        // A mount nothing can attribute is never treated as one this app holds open for writing:
        // that decides Eject, the writable badge, and whether an erase is refused, and each of
        // those is worse done on a guess.
        expect(!Served.unattributableNTFS.isOurs, "a mount that cannot be attributed is not ours")
        expect(Served.module.isOurs, "a mount the extension made for writing is ours")
        expect(!Served.system.isOurs && !Served.nothing.isOurs, "and nothing else is")
        let unattributed = InfoSheet.mounter(of: mounted(.unattributableNTFS))
        expect(
            unattributed != InfoSheet.mounter(of: mounted(.system)),
            "a mount that cannot be attributed is not described as the system's")
        for named in ["extension", "macOS", "read only"] {
            expect(
                unattributed.localizedCaseInsensitiveContains(named),
                "a mount that cannot be attributed names \(named) rather than choosing one")
        }

        // Waiting for a mount and attributing one are two questions, and the extension route must
        // not answer the first with the second: it can lose a probe it was meant to win, and a
        // volume the system then mounts read only has still mounted. Driven over a whole table, so
        // the wiring is what is tested and not only the rule inside it.
        let appleLine = "/dev/disk9s1 on /Volumes/MYDRIVE (ntfs, local, read-only, noowners)"
        let oursLine = "/dev/disk9s1 on /Volumes/MYDRIVE (ntfs, local, noowners)"
        let elsewhere = "/dev/disk1s1 on /Volumes/OTHER (apfs, local)"

        func landed(_ table: [String], running: Bool = false) -> (path: String, by: Served)? {
            VolumeStore.landed(device: "/dev/disk9s1", table: table, moduleIsRunning: running)
        }
        expect(
            landed([appleLine])?.by == .system,
            "a mount the system made is still the mount the extension route was waiting for")
        expect(
            landed([appleLine])?.path == "/Volumes/MYDRIVE",
            "and it is reported at the path the system chose, not one this app would have picked")
        expect(
            landed([oursLine])?.by == .module, "so is one the extension made")
        expect(
            landed([appleLine], running: true)?.by == .unattributableNTFS,
            "and so is one nothing can attribute")
        expect(landed([elsewhere]) == nil, "a device that is not mounted has not landed")
        expect(landed([]) == nil, "and neither has one on an empty table")
        // What a mount that asked for writing and did not get it says. Only the system's driver is
        // named, because only that one is ever known.
        let locked = mounted(.unattributableNTFS)
        expect(
            VolumeStore.readOnlyNote(for: locked, landed: .module) == nil,
            "a mount that got what it asked for says nothing")
        expect(
            VolumeStore.readOnlyNote(for: locked, landed: .system)?
                .localizedCaseInsensitiveContains("macOS") == true,
            "the system's driver is named where it is known")
        let unsure = VolumeStore.readOnlyNote(for: locked, landed: .unattributableNTFS)
        expect(unsure != nil, "a read only mount nothing can attribute is still worth saying")
        expect(
            unsure?.localizedCaseInsensitiveContains("cannot tell") == true,
            "and says it cannot tell rather than naming one of them")
        // Both causes, because being told the app is unsure and nothing else leaves somebody with a
        // drive that will not take writes and no idea what to try.
        expect(
            unsure?.localizedCaseInsensitiveContains("ejected") == true,
            "the note names the drive that left Windows uncleanly")
        expect(
            unsure?.localizedCaseInsensitiveContains("updated") == true,
            "and the approval an update takes away")
        expect(
            VolumeStore.settledByTheSwitch(.unattributableNTFS),
            "the extension switch is offered where it could settle the matter")
        expect(
            !VolumeStore.settledByTheSwitch(.system),
            "and not where macOS's own driver took the volume")

        // A volume mounted by hand that lands read only is not writable, so the automatic path would
        // take it again and the refresh behind that would clear what the first one reported.
        let onSight = VolumeStore.remembers(locked)
        let watching = VolumeStore(previewing: [locked], mountedOnSight: [onSight])
        expect(
            watching.nextToMountOnSight()?.device == locked.device,
            "a remembered volume that is not writable is one the automatic path would take")
        watching.mount(locked)
        expect(watching.wasOffered(locked.device), "mounting by hand marks the device as tried")
        expect(
            watching.nextToMountOnSight() == nil,
            "so the automatic path leaves it alone and its message stands")

        // One falsified condition each, because the case above passes however many of them are
        // dropped: the setting itself is one of them, and without this it could be deleted unseen.
        expect(
            VolumeStore(previewing: [locked]).nextToMountOnSight() == nil,
            "a volume nobody asked to be mounted on sight is left alone")
        let ours = mounted(.module)
        expect(
            VolumeStore(previewing: [ours], mountedOnSight: [VolumeStore.remembers(ours)])
                .nextToMountOnSight() == nil,
            "a volume already mounted for writing is not mounted again")
        let notNTFS = mounted(.system, ntfs: false)
        expect(
            VolumeStore(previewing: [notNTFS], mountedOnSight: [VolumeStore.remembers(notNTFS)])
                .nextToMountOnSight() == nil,
            "a volume this app cannot write is never taken on sight")

        // A mount whose extension died stays in the table and answers nothing. Only such a mount
        // is forced off: a healthy one, another filesystem and a network mount are left alone.
        let mountTable = [
            "/dev/disk9s1 on /Volumes/Untitled (ntfs, local, nodev, nosuid, noowners, fskit)",
            "/dev/disk8s1 on /Volumes/GOOD (ntfs, local, nodev, nosuid, noowners, fskit)",
            "/dev/disk7s1 on /Volumes/PHOTOS (exfat, local, nodev, nosuid, noowners)",
            "host:/share on /Volumes/share (nfs, nodev, nosuid)",
        ]
        let answers: [String: Int32] = [
            "/Volumes/Untitled": EIO, "/Volumes/PHOTOS": EIO, "/Volumes/share": ESTALE,
        ]
        let dead = Mounts.dead(in: mountTable) { answers[$0] }
        expect(
            dead.count == 1 && dead.first?.device == "/dev/disk9s1"
                && dead.first?.path == "/Volumes/Untitled",
            "only an NTFS mount of a device that answers nothing is dead, found \(dead)")
        expect(
            Mounts.dead(in: mountTable) { $0 == "/Volumes/GOOD" ? EACCES : nil }.isEmpty,
            "a mount that refuses for another reason is not dead")
        expect(
            Mounts.kernelTable().contains { Mounts.classify($0, moduleIsRunning: false)?.path == "/" },
            "the kernel's own table lists the root and reads the way the printed one does")
        expect(Mounts.isDead(EIO) && Mounts.isDead(ESTALE) && !Mounts.isDead(EACCES),
            "a refusal is not a dead mount, an answer of nothing is")
        expect(Mounts.errorReading("/") == nil, "a directory that opens gives no error")
        expect(
            Mounts.errorReading("/nothing-is-here-at-all") == ENOENT,
            "and one that is absent gives the error it failed with")

        // A master boot record gives NTFS and ExFAT one type byte and the system guesses ExFAT, so
        // an NTFS volume never yet mounted is settled by its own first sector.
        var ntfsSector = [UInt8](repeating: 0, count: 512)
        ntfsSector.replaceSubrange(3..<11, with: Array("NTFS    ".utf8))
        var exfatSector = ntfsSector
        exfatSector.replaceSubrange(3..<11, with: Array("EXFAT   ".utf8))
        expect(bootSectorKind(ntfsSector) == "ntfs", "an NTFS boot sector is read as NTFS")
        expect(bootSectorKind(exfatSector) == "exfat", "an ExFAT boot sector is read as ExFAT")
        expect(bootSectorKind([UInt8](repeating: 0, count: 512)).isEmpty, "a blank sector as nothing")
        expect(bootSectorKind([1, 2, 3]).isEmpty, "and a short read as nothing")
        expect(
            Disks.filesystem(
                device: "disk96s1", mounted: nil, probed: "BromoNTFS", partitionType: nil) == "NTFS",
            "the bundle's own name for NTFS is shown as NTFS")
        let named = Volume(
            device: "/dev/disk96s1", wholeDisk: "/dev/disk96", name: "x", mediaName: "", sizeBytes: 0,
            filesystem: "ntfs", mountPoint: nil, removable: true, internalBus: false,
            busProtocol: "USB", smartStatus: "", freeBytes: nil, servedBy: .nothing)
        expect(named.filesystemName == "NTFS", "and so is the name the mount itself gives")
        expect(
            Disks.filesystem(
                device: "disk97s1", mounted: nil, probed: "ExFAT", partitionType: "Windows_NTFS",
                sniff: { _ in "ntfs" }) == "ntfs",
            "the first sector overrules a guess made from the partition type")
        expect(
            Disks.filesystem(
                device: "disk97s2", mounted: nil, probed: "ExFAT", partitionType: "Windows_NTFS",
                sniff: { _ in nil }) == "ExFAT",
            "a sector that could not be read leaves the system's answer standing")
        expect(
            Disks.filesystem(
                device: "disk97s3", mounted: nil, probed: "APFS", partitionType: "Apple_APFS",
                sniff: { _ in "ntfs" }) == "APFS",
            "and a type the system reads unambiguously is never second-guessed")

        // There is one way to mount. With the extension off a mount says so and tries nothing.
        let unavailable = VolumeStore(previewing: [locked], module: .off)
        unavailable.mount(locked)
        expect(
            unavailable.problem?.contains("extension") == true,
            "a mount with the extension off must say the extension is what is missing")
        expect(
            unavailable.needsExtensionApproval, "and offer the switch, since off can be turned on")
        let tooOld = VolumeStore(previewing: [locked], module: .systemTooOld("14.6.0"))
        tooOld.mount(locked)
        expect(tooOld.problem != nil, "a Mac too old for the extension is told so")
        expect(!tooOld.needsExtensionApproval, "and is offered no switch, since there is none")
        let ready = VolumeStore(previewing: [locked], module: .ready)
        ready.mount(locked)
        expect(ready.problem == nil, "a ready extension raises nothing before the mount is tried")

        // What counts as the extension running is the executable inside the extension's bundle, not
        // anything that merely carries the name.
        expect(
            Mounts.isModuleProcess(
                "/Applications/Bromo.app/Contents/Extensions/BromoFS.appex/Contents/MacOS/BromoFS"),
            "the extension's own executable is the extension")
        for decoy in [
            "/Applications/Bromo.app/Contents/MacOS/Bromo",
            "/usr/bin/grep BromoFS",
            "/Applications/Bromo.app/Contents/Extensions/BromoFS.appex",
            "",
        ] {
            expect(
                !Mounts.isModuleProcess(decoy),
                "\(decoy.debugDescription) is not the extension running")
        }

        // Mounting runs a plain command: nothing of ours opens the device, so nothing needs root.
        let throughModule = Driver.moduleMountCommand(for: real)
        expect(parses(throughModule), "the extension mount command is not valid shell")
        expect(
            throughModule.contains(Shell.quote(real.device)),
            "the extension mount command must name the volume's own device")
        expect(
            !throughModule.contains("--i-know-this-erases"),
            "nothing of ours opens the device through the extension")
        expect(
            !throughModule.contains(Driver.executable),
            "the extension mount command must not run this app's tool")
        expect(
            Driver.moduleMountCommand(for: hostile).isEmpty,
            "a hostile device produced an extension mount command")

        for broken: Module.State in [
            .checking, .off, .missing, .notOurBuild, .unregistered, .systemTooOld("14.6.0"),
            .refused("no"),
        ] {
            expect(!broken.isReady, "\(broken) is not a state that can serve a mount")
        }
        // Every state explains itself except the one where nothing has been asked yet, which must
        // put no advice on screen at all: advice about a state nobody looked up may not apply.
        for explains: Module.State in [
            .off, .missing, .notOurBuild, .unregistered, .systemTooOld("14.6.0"), .refused("no"),
        ] {
            expect(!explains.reason.isEmpty, "\(explains) must say why it cannot be used")
        }
        expect(Module.State.checking.reason.isEmpty, "a state nobody has asked about says nothing")
        expect(
            !Module.State.checking.canBeTurnedOn,
            "nothing is offered to turn on before the system has been asked")
        expect(Module.State.ready.reason.isEmpty, "a ready extension has nothing to explain")

        // The way back in is offered only where there is a switch behind it. A Mac too old for
        // FSKit and a build carrying no extension both have nothing to turn on.
        for hasASwitch: Module.State in [.off, .unregistered, .refused("no")] {
            expect(hasASwitch.canBeTurnedOn, "\(hasASwitch) can be turned on from inside the app")
        }
        for hasNone: Module.State in [.ready, .missing, .notOurBuild, .systemTooOld("14.6.0")] {
            expect(!hasNone.canBeTurnedOn, "\(hasNone) has nothing behind a button")
        }

        // The order the questions are asked in is what makes the advice usable, so it is read here
        // rather than inferred from the app's behaviour on one machine.
        expect(
            Module.state(
                enabled: true, refusal: nil, ourTeam: false, knownToTheSystem: false, bundled: false)
                == .ready,
            "FSKit saying the module is enabled settles it whatever else is true")
        expect(
            Module.state(
                enabled: false, refusal: "busy", ourTeam: true, knownToTheSystem: true,
                bundled: true) == .refused("busy"),
            "a refusal is reported rather than guessed past")
        // A refusal is the expected answer for a copy FSKit will not discuss, so it must not be
        // reported as one: `.refused` offers a Turn-on button, which is the single thing
        // `.notOurBuild` exists to keep away from somebody it cannot help.
        expect(
            Module.state(
                enabled: false, refusal: "busy", ourTeam: false, knownToTheSystem: false,
                bundled: true) == .notOurBuild,
            "a wrong team build that FSKit also refused is still a wrong team build")
        expect(
            Module.state(
                enabled: false, refusal: "busy", ourTeam: false, knownToTheSystem: false,
                bundled: true).canBeTurnedOn == false,
            "and is offered no button it cannot act on")
        expect(
            Module.state(
                enabled: false, refusal: "busy", ourTeam: true, knownToTheSystem: false,
                bundled: false) == .missing,
            "a build carrying no extension says so even when FSKit refused as well")
        expect(
            Module.state(
                enabled: false, refusal: nil, ourTeam: true, knownToTheSystem: true, bundled: false)
                == .missing,
            "a build carrying no extension says so before anything about switches")
        // The one this exists for: an unsigned build is told nothing by FSKit whether the module is
        // on or off, so it must not be sent to System Settings to press a switch.
        expect(
            Module.state(
                enabled: false, refusal: nil, ourTeam: false, knownToTheSystem: false, bundled: true)
                == .notOurBuild,
            "a copy signed by another team cannot be told, and says so")
        expect(
            Module.state(
                enabled: false, refusal: nil, ourTeam: false, knownToTheSystem: true, bundled: true)
                == .notOurBuild,
            "and says so even where the extension point lists the module")
        expect(
            Module.state(
                enabled: false, refusal: nil, ourTeam: true, knownToTheSystem: true, bundled: true)
                == .off,
            "our own build, listed but not enabled, is switched off")
        expect(
            Module.state(
                enabled: false, refusal: nil, ourTeam: true, knownToTheSystem: false, bundled: true)
                == .unregistered,
            "our own build that nothing lists is unregistered")

        expect(mounted(.module).isMountedByUs, "an extension mount is one of ours")
        expect(!mounted(.system).isMountedByUs, "a mount the system made is not ours")
        expect(!mounted(.nothing).isMountedByUs, "an unmounted volume is not ours")
        expect(
            InfoSheet.mounter(of: mounted(.module)) != InfoSheet.mounter(of: mounted(.moduleReadOnly)),
            "a volume held for reading is not described as one mounted for writing")
        expect(
            InfoSheet.mounter(of: mounted(.system)).contains("read only"),
            "an NTFS volume the system mounted is read only")
        expect(
            !InfoSheet.mounter(of: mounted(.system, ntfs: false)).contains("read only"),
            "a FAT volume the system mounted is not read only")

        // What a licence key is, and what it is not. The check symbol is the whole reason a
        // mistyped key is refused here rather than by a server that has never heard of it.
        let minted = LicenceKey.minted()
        expect(minted != nil, "a key can be made")
        if let minted {
            expect(minted.compact.count == LicenceKey.symbols, "a key is twenty symbols")
            expect(minted.formatted.hasPrefix(LicenceKey.prefix + "-"), "a key shows its prefix")
            expect(
                minted.formatted.filter { $0 == "-" }.count == 4,
                "a key is shown in four groups after the prefix")
            expect(LicenceKey(minted.formatted) == minted, "a key survives being shown and read")
            expect(
                LicenceKey(minted.compact) == minted,
                "and being typed without the prefix or the dashes")
            expect(
                LicenceKey(minted.formatted.lowercased()) == minted,
                "and being typed in lower case")

            // Every single-symbol error at every position, rather than one of them. Checking one
            // is how a checksum that misses five per cent of typos passes its own test: the first
            // version of this checked position four with the symbol 7, and the errors it could not
            // see were the ones it never tried.
            var missedTypos: [String] = []
            for position in 0..<minted.compact.count {
                for symbol in LicenceKey.alphabet {
                    var wrong = Array(minted.compact)
                    if wrong[position] == symbol { continue }
                    wrong[position] = symbol
                    if LicenceKey(String(wrong)) != nil {
                        missedTypos.append("\(position):\(symbol)")
                    }
                }
            }
            expect(
                missedTypos.isEmpty,
                "every single-symbol typo is refused; \(missedTypos.count) were not: \(missedTypos.prefix(4))")

            // And every swap of two neighbours, which is the second commonest way to mistype
            // something and the reason the sum is weighted by position at all.
            var missedSwaps: [Int] = []
            for position in 0..<(minted.compact.count - 1) {
                var swapped = Array(minted.compact)
                if swapped[position] == swapped[position + 1] { continue }
                swapped.swapAt(position, position + 1)
                if LicenceKey(String(swapped)) != nil { missedSwaps.append(position) }
            }
            expect(
                missedSwaps.isEmpty,
                "every swap of two neighbours is refused; these were not: \(missedSwaps)")
        }

        for nonsense in ["", "BROMO", "BROMO-1234", String(repeating: "Z", count: 20), "hello"] {
            expect(LicenceKey(nonsense) == nil, "\(nonsense.isEmpty ? "an empty key" : nonsense) is not a key")
        }

        // The pairs no font tells apart are folded rather than refused, because somebody reading a
        // key off an invoice cannot be expected to know which of O and 0 was printed.
        if let folded = LicenceKey("BROMO" + String(repeating: "0", count: 19) + "0") {
            expect(
                LicenceKey(folded.formatted.replacingOccurrences(of: "0", with: "O")) == folded,
                "O is read as zero")
        }
        // The dead end this was written for: a drive is renamed only while it is ejected, and
        // ejecting it used to make the app stop believing it was NTFS, which took Rename away. On a
        // master boot record the type byte for NTFS is the one ExFAT uses, so with the volume
        // unmounted macOS says Content=Windows_NTFS and FilesystemName=ExFAT about the same drive.
        let mounted = Disks.filesystem(
            device: "/dev/disk4s1", mounted: "ntfs", probed: "ExFAT", partitionType: "Windows_NTFS")
        expect(mounted == "ntfs", "what mounted a volume outranks what the system guessed")

        let ejected = Disks.filesystem(
            device: "/dev/disk4s1", mounted: nil, probed: "ExFAT", partitionType: "Windows_NTFS")
        expect(
            ejected.localizedCaseInsensitiveContains("ntfs"),
            "a volume seen as NTFS is still NTFS once it is ejected, got \(ejected)")

        // And the false positive the ordering exists to avoid: a genuine ExFAT stick on the same
        // ambiguous type byte, which this app has never mounted, is not claimed as NTFS.
        let stranger = Disks.filesystem(
            device: "/dev/disk9s1", mounted: nil, probed: "ExFAT", partitionType: "Windows_NTFS")
        expect(
            !stranger.localizedCaseInsensitiveContains("ntfs"),
            "a drive this app never mounted is taken as the system found it, got \(stranger)")

        // Forgetting is what stops a device identifier handed to the next drive carrying the last
        // drive's filesystem with it.
        Disks.forgetFilesystem(device: "/dev/disk4s1")
        let afterUnplug = Disks.filesystem(
            device: "/dev/disk4s1", mounted: nil, probed: "ExFAT", partitionType: "Windows_NTFS")
        expect(
            !afterUnplug.localizedCaseInsensitiveContains("ntfs"),
            "an unplugged drive is forgotten rather than remembered as what was there before")

        // A volume the system genuinely identified is believed whatever is remembered, because
        // then it is reporting what it read rather than guessing from a byte.
        _ = Disks.filesystem(
            device: "/dev/disk5s1", mounted: "ntfs", probed: nil, partitionType: nil)
        let reformatted = Disks.filesystem(
            device: "/dev/disk5s1", mounted: nil, probed: "ExFAT", partitionType: "Windows_FAT_32")
        expect(
            !reformatted.localizedCaseInsensitiveContains("ntfs"),
            "a drive reformatted to something else is not still called NTFS, got \(reformatted)")

        reportChecks(expect)
        licenceChecks(expect)
        updateChecks(expect)
        sharedVectorChecks(expect)

        for failure in failures {
            print("FAILED: \(failure)")
        }
        print(failures.isEmpty ? "self test passed" : "\(failures.count) checks failed")
        return failures.isEmpty
    }

    /// That an outcome is shown as what it was.
    ///
    /// These exist because the verdict used to be worked out in the view by searching the message
    /// for the word "clean", which put a successful rename under a warning and told somebody their
    /// drive was worth a look when nothing had gone wrong. A check on the words alone would have
    /// gone on passing, so these check the verdict a real outcome produces.
    private static func reportChecks(_ expect: (Bool, String) -> Void) {
        let renamed = Report(
            Privileged.Outcome(succeeded: true, output: ""), good: "Renamed",
            bad: "The name was not changed", silence: "The drive is now called Flashdrive.")
        expect(renamed.verdict == .good, "a rename that worked is good news")
        expect(renamed.title == "Renamed", "and says so, rather than All good")
        expect(
            renamed.text == "The drive is now called Flashdrive.",
            "a command that succeeded silently still says what it did")

        let refused = Report(
            Privileged.Outcome(succeeded: false, output: "the label could not be written"),
            good: "Renamed", bad: "The name was not changed", silence: "unused")
        expect(refused.verdict == .failed, "a rename that did not work is a failure")
        expect(refused.text == "the label could not be written", "shown in the tool's own words")

        // Nothing is blank, whatever a command does or does not print. An empty banner is worse
        // than a wrong one: there is nothing in it to act on or to send on.
        let mute = Report(
            Privileged.Outcome(succeeded: false, output: "  \n "), good: "Repaired",
            bad: "Worth a look", silence: "Nothing reported.", badly: .attention)
        expect(mute.text == Report.noReason, "a failure that printed nothing still reads as one")
        expect(mute.verdict == .attention, "and keeps the verdict the caller asked for")

        // A check that finds problems has done its job. Calling that a failure would put a red
        // cross on the one operation whose whole purpose is to come back with a list.
        let found = Report(
            Privileged.Outcome(succeeded: false, output: "3 problems found"), good: "All good",
            bad: "Worth a look", silence: "Nothing reported.", badly: .attention)
        expect(found.verdict == .attention, "a check with problems in it is not a failed check")

        let clean = Report(
            Privileged.Outcome(succeeded: true, output: "clean"), good: "All good",
            bad: "Worth a look", silence: "Nothing reported.", badly: .attention)
        expect(clean.verdict == .good, "and a clean one is good")

        // Each verdict has its own glyph and colour, and the filled circle the compact banner
        // draws exists for all four. A name that is not a symbol renders as nothing at all.
        let all: [Report.Verdict] = [.good, .attention, .failed, .plain]
        var glyphs: Set<String> = []
        for verdict in all {
            let report = Report(verdict, "title", "text")
            glyphs.insert(report.glyph)
            expect(
                NSImage(systemSymbolName: report.symbol, accessibilityDescription: nil) != nil,
                "\(report.symbol) is a symbol that exists")
            expect(
                NSImage(systemSymbolName: report.glyph, accessibilityDescription: nil) != nil,
                "\(report.glyph) is a symbol that exists")
        }
        expect(glyphs.count == all.count, "no two verdicts look the same")
    }

    /// Everything about a signed entitlement, checked against a key made here for the purpose.
    ///
    /// The signing key is ephemeral rather than the one the server holds, which is the point: the
    /// app has no private key and must never have one. Verification takes the public key as an
    /// argument precisely so these checks can be made without one.
    /// What the updater decides without a network: reading a feed, ordering versions, and who signed what.
    private static func updateChecks(_ expect: (Bool, String) -> Void) {
        let digest = String(repeating: "ab", count: 32)
        func feed(_ url: String, version: String = "1.2.0", sha: String? = nil) -> Data {
            Data(
                "{\"version\":\"\(version)\",\"url\":\"\(url)\",\"sha256\":\"\(sha ?? digest)\"}".utf8)
        }
        let read = Update.parse(feed("https://bromo.app/Bromo-1.2.0.dmg"))
        expect(read?.version == "1.2.0" && read?.sha256 == digest, "a feed is read")
        expect(Update.parse(feed("http://bromo.app/Bromo.dmg")) == nil, "a download over plain HTTP is refused")
        expect(Update.parse(feed("file:///tmp/Bromo.dmg")) == nil, "a download from a file is refused")
        expect(Update.parse(feed("https://bromo.app/b.dmg", sha: "abc")) == nil, "a short digest is refused")
        expect(
            Update.parse(feed("https://bromo.app/b.dmg", sha: String(repeating: "zz", count: 32))) == nil,
            "a digest that is not hexadecimal is refused")
        expect(Update.parse(Data("[]".utf8)) == nil, "a feed that is not a release is refused")

        expect(Update.isNewer("0.10.0", than: "0.9.0"), "0.10.0 is newer than 0.9.0")
        expect(Update.isNewer("1.0.1", than: "1.0"), "1.0.1 is newer than 1.0")
        expect(!Update.isNewer("1.0", than: "1.0.0"), "1.0 is not newer than 1.0.0")
        expect(!Update.isNewer("0.9.9", than: "1.0.0"), "an older version is not newer")
        expect(!Update.isNewer("rubbish", than: "0.1.0"), "a version that is no number is not newer")

        let old = Update.Release(
            version: "9.0", url: URL(fileURLWithPath: "/"), sha256: digest, notes: "", minimumSystem: "10.0")
        let future = Update.Release(
            version: "9.0", url: URL(fileURLWithPath: "/"), sha256: digest, notes: "", minimumSystem: "999.0")
        expect(Update.runsHere(old), "a release for an older macOS runs here")
        expect(!Update.runsHere(future), "a release for a macOS not yet made is not offered")

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("bromo-selftest-\(UUID().uuidString)")
        try? Data("abc".utf8).write(to: scratch)
        expect(
            Update.digest(of: scratch) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "a file's digest is its SHA-256")
        try? FileManager.default.removeItem(at: scratch)

        expect(
            Update.refusal(for: URL(fileURLWithPath: "/System/Applications/Calculator.app")) != nil,
            "an app signed by somebody else is not a Bromo release")
        expect(
            Update.refusal(for: URL(fileURLWithPath: "/nonexistent/Bromo.app")) != nil,
            "an app that is not there is not a Bromo release")

        expect(VolumeStore.wentOff(.off, wasOn: true), "an extension that was on and is off went off")
        expect(!VolumeStore.wentOff(.off, wasOn: false), "one never switched on did not go off")
        expect(!VolumeStore.wentOff(.systemTooOld("14.0"), wasOn: true), "a Mac too old has no switch to restore")
        expect(!VolumeStore.wentOff(.ready, wasOn: true), "an extension that is on did not go off")
    }

    private static func licenceChecks(_ expect: (Bool, String) -> Void) {
        // Nothing here is forced. A check that traps takes the whole run down and says only which
        // function it was in; a check that fails names itself and lets the rest run, which is the
        // difference between a crash report and a diagnosis.
        let signer = Curve25519.Signing.PrivateKey()
        let publicKey = signer.publicKey.rawRepresentation
        guard let key = LicenceKey.minted() else {
            expect(false, "a licence key could not be made at all")
            return
        }
        let machine = Machine.digest(of: "00000000-0000-1000-8000-00DEADBEEF00")
        guard let fingerprint = LicenceStore.hexData(machine) else {
            expect(false, "a fingerprint of \(machine.count) characters did not become bytes")
            return
        }
        guard let otherKey = LicenceKey.minted() else {
            expect(false, "a second licence key could not be made")
            return
        }
        let elsewhere = LicenceStore.hexData(
            Machine.digest(of: "11111111-2222-3333-4444-555555555555"))
        guard let elsewhere else {
            expect(false, "a second fingerprint did not become bytes")
            return
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        /// One entitlement, signed, ready to be taken apart.
        func make(
            key keyText: String = key.compact,
            machine bound: Data = fingerprint,
            tier: UInt8 = 1,
            expires: Date = now.addingTimeInterval(30 * 24 * 3600),
            features: UInt32 = 0x7,
            version: UInt8 = 1,
            signedBy: Curve25519.Signing.PrivateKey? = nil
        ) -> Data {
            var body = Data("BROMOENT".utf8)
            body.append(version)
            body.append(Data(keyText.utf8))
            body.append(bound)
            body.append(tier)
            for value in [UInt64(now.timeIntervalSince1970), UInt64(expires.timeIntervalSince1970)] {
                for shift in stride(from: 56, through: 0, by: -8) {
                    body.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
                }
            }
            for shift in stride(from: 24, through: 0, by: -8) {
                body.append(UInt8(truncatingIfNeeded: features >> UInt32(shift)))
            }
            guard let signature = try? (signedBy ?? signer).signature(for: body) else {
                expect(false, "signing an entitlement of \(body.count) bytes failed")
                return Data()
            }
            return body + signature
        }

        func verify(_ raw: Data, at moment: Date = now, grace: TimeInterval = 0)
            -> Result<Entitlement, Entitlement.Refusal>
        {
            Entitlement.verify(
                raw, expecting: key.compact, on: fingerprint, publicKey: publicKey,
                at: moment, grace: grace)
        }
        let good = make()
        expect(good.count == Entitlement.totalBytes, "an entitlement is a hundred and forty six bytes")
        switch verify(good) {
        case .success(let entitlement):
            expect(entitlement.isPro, "a signed pro entitlement is pro")
            expect(entitlement.key == key.compact, "and names the licence it was issued for")
            expect(entitlement.grants(.bitlocker), "and grants the features its bits are set for")
            expect(entitlement.grants(.backup), "every one of them")
        case .failure(let refusal):
            expect(false, "a well formed entitlement should verify, got \(refusal)")
        }

        // Every byte of the signed region. Flipping any one of them has to break the signature,
        // which is what says the whole record is covered rather than merely most of it.
        var tampered = 0
        for offset in 0..<Entitlement.signedBytes {
            var altered = good
            altered[offset] ^= 0x01
            if case .failure = verify(altered) { tampered += 1 }
        }
        expect(
            tampered == Entitlement.signedBytes,
            "every byte the signature covers is refused when altered: \(tampered) of \(Entitlement.signedBytes)")

        // The signature itself.
        var brokenSignature = good
        brokenSignature[Entitlement.signedBytes + 10] ^= 0xFF
        expect(verify(brokenSignature).refusal == .badSignature, "an altered signature is refused")

        // Signed by somebody else entirely, which is what a forged server produces.
        expect(
            verify(make(signedBy: Curve25519.Signing.PrivateKey())).refusal == .badSignature,
            "an entitlement signed by another key is refused")

        // A licence for a different Mac, which is what copying the keychain item achieves.
        expect(
            verify(make(machine: elsewhere)).refusal == .forAnotherMachine,
            "an entitlement issued for another machine is refused")

        // A licence for a different key, which is what pairing a stolen entitlement with your own
        // licence would be.
        expect(
            verify(make(key: otherKey.compact)).refusal == .forAnotherKey,
            "an entitlement for another licence is refused")

        // Time.
        let ran_out = make(expires: now.addingTimeInterval(-1))
        expect(verify(ran_out).refusal == .expired(on: now.addingTimeInterval(-1)), "an expired entitlement is refused")
        expect(
            verify(ran_out, grace: 3600).isSuccess,
            "and is honoured inside the grace period, so a flight does not end a licence")
        expect(
            !verify(make(expires: now.addingTimeInterval(-7200)), grace: 3600).isSuccess,
            "but not past it")

        // Shapes that are not entitlements at all.
        expect(verify(Data()).refusal == .malformed, "nothing is not an entitlement")
        expect(verify(good.prefix(100)).refusal == .malformed, "a truncated entitlement is refused")
        expect(verify(good + Data([0])).refusal == .malformed, "a lengthened one is refused")
        var wrongMagic = good
        // Not 0x42: that is the letter B the magic already starts with, and an assignment that
        // changes nothing tests nothing.
        wrongMagic[0] = 0x58
        expect(verify(wrongMagic).refusal == .badSignature || verify(wrongMagic).refusal == .malformed,
            "a record that is not ours is refused")
        expect(
            verify(make(version: 2)).refusal == .badSignature || verify(make(version: 2)).refusal == .wrongVersion(2),
            "a format this build cannot read is refused rather than guessed at")

        // A free tier entitlement is a real, signed answer that simply grants nothing.
        if case .success(let free) = verify(make(tier: 0)) {
            expect(!free.isPro, "a free entitlement is not pro")
            expect(!free.grants(.backup), "and grants nothing, whatever its feature bits say")
        } else {
            expect(false, "a free entitlement should still verify")
        }

        // When the app decides to go back to the server.
        let fresh = Entitlement.verify(
            make(), expecting: key.compact, on: fingerprint, publicKey: publicKey, at: now)
        if case .success(let entitlement) = fresh {
            expect(
                !LicenceStore.shouldRenew(.pro(entitlement), at: now),
                "a licence with weeks left is not renewed yet")
            expect(
                LicenceStore.shouldRenew(.pro(entitlement), at: entitlement.expires.addingTimeInterval(-3600)),
                "one about to run out is")
            expect(LicenceStore.shouldRenew(.refused(.badSignature)), "a refused one always is")
            expect(!LicenceStore.shouldRenew(.free), "and a free copy never is")
            expect(LicenceStore.State.pro(entitlement).isPro, "pro is pro")
            expect(
                LicenceStore.State.proOffline(entitlement, until: now).isPro,
                "and stays pro while the server cannot be reached")
            expect(!LicenceStore.State.free.isPro, "free is not")
            expect(!LicenceStore.State.refused(.expired(on: now)).isPro, "and neither is refused")
        }
    }

    /// The entitlement the Go server's tests produced, verified here by the app that must read it.
    ///
    /// One layout, two implementations, in two languages, either of which can drift. Each checked
    /// against itself proves only that it agrees with itself; checked against a file the other one
    /// wrote, a field moved by a byte is a failed test here rather than every licence in the world
    /// refused after a deployment.
    ///
    /// Skipped, not failed, when the file is absent: the app ships without the server's source, and
    /// a check that cannot run is not a check that found something.
    private static func sharedVectorChecks(_ expect: (Bool, String) -> Void) {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Sources
            .deletingLastPathComponent()  // Bromo
            .deletingLastPathComponent()  // apps
            .deletingLastPathComponent()  // the repository root
            .appendingPathComponent("fixtures/licence-vector.json")
        guard let data = try? Data(contentsOf: path) else {
            // Absent is a skip, but absent because the path was built wrongly is a check that never
            // ran and always passed. Saying so is what tells those two apart.
            FileHandle.standardError.write(
                Data("licence vector not read at \(path.path); cross-language check skipped\n".utf8))
            return
        }
        guard let vector = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            expect(false, "the shared licence vector is not readable JSON")
            return
        }
        guard let publicKey = (vector["publicKey"] as? String).flatMap({ Data(base64Encoded: $0) }),
            let record = (vector["entitlement"] as? String).flatMap({ Data(base64Encoded: $0) }),
            let key = vector["key"] as? String,
            let machineHex = vector["machineHex"] as? String,
            let fingerprint = LicenceStore.hexData(machineHex),
            let expires = vector["expires"] as? Int,
            let tier = vector["tier"] as? Int,
            let features = vector["features"] as? Int
        else {
            expect(false, "the shared licence vector is missing fields")
            return
        }

        expect(
            record.count == Entitlement.totalBytes,
            "the vector is \(Entitlement.totalBytes) bytes, not \(record.count)")

        // Before it expires, so the check is about the layout rather than about the clock.
        let moment = Date(timeIntervalSince1970: TimeInterval(expires) - 1)
        switch Entitlement.verify(
            record, expecting: key, on: fingerprint, publicKey: publicKey, at: moment)
        {
        case .success(let entitlement):
            expect(
                entitlement.tier.rawValue == UInt8(tier),
                "the vector's tier reads as \(entitlement.tier.rawValue), not \(tier)")
            expect(
                entitlement.features == UInt32(features),
                "the vector's features read as \(entitlement.features), not \(features)")
            expect(
                Int(entitlement.expires.timeIntervalSince1970) == expires,
                "the vector's expiry reads as \(Int(entitlement.expires.timeIntervalSince1970)), not \(expires)")
            expect(entitlement.key == key, "the vector's licence key reads back unchanged")
        case .failure(let refusal):
            expect(
                false,
                "the entitlement the server signs is refused by the app that must read it: \(refusal)")
        }
    }

    /// True when a shell can parse the command without running it.
    private static func parses(_ command: String) -> Bool {
        if command.isEmpty { return false }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-n", "-c", command]
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    /// Ask a shell what one quoted argument turns into.
    private static func shellEcho(_ quoted: String) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "printf %s \(quoted)"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Reading a verification result without unwrapping it at every check.
extension Result where Success == Entitlement, Failure == Entitlement.Refusal {
    /// The refusal, or nothing when it was accepted.
    var refusal: Entitlement.Refusal? {
        if case .failure(let refusal) = self { return refusal }
        return nil
    }

    /// Whether it was accepted.
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
