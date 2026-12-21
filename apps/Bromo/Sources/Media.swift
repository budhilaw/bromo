import Foundation

/// Making a drive a PC will boot Windows from, and what has to be true before it happens.
///
/// Kept apart from the sheet that presents it so the rules can be checked without drawing anything.
/// The layout is one FAT32 partition inside a GPT, holding the image copied whole. FAT32 because
/// that is the only filesystem every UEFI firmware can read, and the four gigabyte file limit that
/// comes with it is why `sources/install.wim` is split into the `.swm` parts Windows Setup reads by
/// itself.
enum Media {
    /// What the drive is called once it has been made.
    ///
    /// Eleven characters at most and upper case, because that is all a FAT32 label can hold.
    static let volumeLabel = "WINDOWS"

    /// Largest file FAT32 can hold, which is what makes a Windows image need splitting.
    static let fileLimit: Int64 = 4_294_967_295

    /// Largest part this app asks for, left well short of the limit.
    static let partSize: Int64 = 3_800_000_000

    /// Room left over the image itself, for the partition table and the filesystem.
    static let slack: Int64 = 600_000_000

    /// A Windows installation image, once it has been looked inside.
    struct Source: Equatable {
        /// The `.iso` on disk.
        let path: String
        /// Where it is attached while the media is being made.
        let mountPoint: String
        /// Bytes the whole image holds.
        let sizeBytes: Int64
        /// The `sources` directory inside it, in the case the image actually uses.
        let sourcesDirectory: String
        /// The install image inside that, `install.wim` or `install.esd`.
        let installImage: String
        /// Bytes that install image holds.
        let installBytes: Int64
        /// Why the install image cannot be split, or nothing when it can or need not be.
        let splitProblem: String?

        /// What to call this image on screen.
        var name: String { (path as NSString).lastPathComponent }

        /// Whether the install image is too large for one file on FAT32.
        var needsSplitting: Bool { installBytes > Media.fileLimit }

        /// How a drive has to be laid out to carry this image.
        var layout: Layout {
            if !needsSplitting { return .fat32(splitting: false) }
            if splitProblem == nil { return .fat32(splitting: true) }
            return .ntfs
        }
    }

    /// How a drive is laid out to carry an installation image.
    ///
    /// FAT32 wherever it will do, because one partition that every firmware reads by itself is a
    /// better thing to hand somebody than two partitions and a boot loader nobody here wrote. The
    /// other layout exists for the images FAT32 cannot hold.
    enum Layout: Equatable {
        /// One FAT32 partition, with the install image split into parts if it is too large for one.
        case fat32(splitting: Bool)
        /// NTFS for the installation, and a boot loader on a small partition at the end of the disk.
        case ntfs

        /// What to call it on screen.
        var name: String {
            switch self {
            case .fat32: "FAT32"
            case .ntfs: "NTFS"
            }
        }
    }

    /// A failure, said in words meant for the person holding the drive.
    ///
    /// An empty reason is somebody pressing cancel or dismissing the password prompt, which is a
    /// failure to the code and nothing at all to the person who did it.
    struct Problem: Error, Equatable {
        /// What to tell them.
        let reason: String
    }

    /// A failure carrying `reason`, in whatever result the caller is returning.
    static func fail<Success>(_ reason: String) -> Result<Success, Problem> {
        .failure(Problem(reason: reason))
    }

    /// Somebody stopped it, which is not something to report.
    static func stopped<Success>() -> Result<Success, Problem> {
        .failure(Problem(reason: ""))
    }

    /// Why media cannot be made on this drive right now, or nothing when it can.
    enum Refusal: Equatable {
        /// The volume is mounted by this app, which is holding the device open.
        case mountedByUs
        /// The device path is not one this app should ever write to.
        case notADevice
        /// The drive is part of the machine rather than something plugged into it.
        case internalDrive
        /// The drive is not large enough for the image.
        case tooSmall(needed: Int64, available: Int64)
        /// Something this app started is already writing the drive.
        case alreadyBeingWritten(count: Int)

        /// What to tell somebody, in terms of what they can do about it.
        var reason: String {
            switch self {
            case .mountedByUs:
                "Eject this drive first. Bromo is holding it open for writing, and the device "
                    + "cannot be repartitioned while that is true."
            case .notADevice:
                "This drive does not have a device path this app can write to."
            case .internalDrive:
                "This is a drive inside the machine. Bromo only makes installation media on a "
                    + "drive you plugged in."
            case .tooSmall(let needed, let available):
                "This drive holds \(humanBytes(available)) in total. The image needs "
                    + "\(humanBytes(needed)) once the filesystem is on it."
            case .alreadyBeingWritten(let count):
                "Bromo is already writing this drive\(count > 1 ? " from \(count) processes" : ""). "
                    + "Let it finish, or eject the drive to stop it. Two writes at once leave a "
                    + "drive that looks whole and is not."
            }
        }
    }

    /// Whether `drive` can be turned into installation media for an image of `imageBytes`.
    ///
    /// Measured against the drive, because the drive is what gets repartitioned. Asked of a volume
    /// instead, a sixty gigabyte stick carrying one small partition would be refused as too small
    /// for an image it has room for several times over.
    static func refusal(for drive: Drive, imageBytes: Int64) -> Refusal? {
        guard Shell.isDevicePath(drive.device) else { return .notADevice }
        if drive.isServed { return .mountedByUs }
        if !drive.isExternal { return .internalDrive }
        // Checked before the size, because a drive already being written is the one refusal that
        // stops a second writer from quietly destroying what the first one is making.
        let holding = Mounts.toolPids(holding: drive.device)
        if !holding.isEmpty { return .alreadyBeingWritten(count: holding.count) }
        let needed = imageBytes + slack
        // A drive whose size the system would not report is not refused on a guess.
        if drive.sizeBytes > 0, drive.sizeBytes < needed {
            return .tooSmall(needed: needed, available: drive.sizeBytes)
        }
        return nil
    }

    // MARK: looking inside an image

    /// Attach `path` read only and say what it holds, or why it is not a Windows image.
    ///
    /// `tool` is this project's own command, asked whether the install image can be split. Asked
    /// here rather than when the build reaches the split, because by then the drive is erased.
    static func inspect(_ path: String, tool: String) -> Result<Source, Problem> {
        guard path.hasSuffix(".iso") || path.hasSuffix(".ISO") else {
            return fail("That is not a disc image. Choose the .iso file you downloaded.")
        }
        let attached = run("/usr/bin/hdiutil", [
            "attach", "-readonly", "-nobrowse", "-noverify", "-plist", path,
        ])
        guard attached.status == 0, let point = mountPoint(fromPlist: attached.output) else {
            return fail(
                firstLine(attached.output, whenEmpty: "macOS could not open that disc image."))
        }

        guard let sources = locate(["sources"], under: point) else {
            detach(point)
            return fail(
                "That image has no sources folder, so it is not Windows installation media.")
        }
        guard let install = locate(["install.wim"], under: sources)
            ?? locate(["install.esd"], under: sources)
        else {
            detach(point)
            return fail(
                "That image has no install.wim or install.esd, so Windows Setup would find "
                    + "nothing to install.")
        }
        // Without this the firmware has nothing to start. An image missing it is a repair disc or a
        // Windows release too old to boot the way every machine now boots.
        guard locate(["efi", "boot", "bootx64.efi"], under: point) != nil else {
            detach(point)
            return fail(
                "That image carries no 64 bit UEFI boot loader, so no current PC would start from "
                    + "it.")
        }

        let installBytes = fileSize(install)
        return .success(
            Source(
                path: path,
                mountPoint: point,
                sizeBytes: fileSize(path),
                sourcesDirectory: sources,
                installImage: install,
                installBytes: installBytes,
                splitProblem: installBytes > fileLimit
                    ? splitProblem(for: install, tool: tool, beside: point)
                    : nil))
    }

    /// Why `install` cannot be split into parts that fit on FAT32, or nothing when it can.
    ///
    /// The tool is asked to rehearse the split rather than to describe the image, so the answer is
    /// the one the real split would give. `beside` is a directory it is told to write into and will
    /// not, because a rehearsal writes nothing. This decides which layout a drive gets, not whether
    /// the image can be used at all.
    private static func splitProblem(for install: String, tool: String, beside: String) -> String? {
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            return "Bromo cannot find its own command line tool."
        }
        let probe = run(tool, [
            "wim", "split", install, beside, "--part-size", String(partSize), "--dry-run",
        ])
        guard probe.status != 0 else { return nil }
        return firstLine(probe.output, whenEmpty: "this image cannot be split")
            .replacingOccurrences(of: "bromo: ", with: "")
            .replacingOccurrences(of: "unsupported: ", with: "")
    }

    /// The boot loader image the NTFS layout writes to the end of a drive.
    ///
    /// Not this project's work. What it is and whose it is are in `uefi-ntfs.txt` beside it.
    static var loaderImage: String? {
        if let inside = Bundle.main.path(forResource: "uefi-ntfs", ofType: "img") { return inside }
        // Running from a build directory rather than a bundle.
        let beside = FileManager.default.currentDirectoryPath + "/apps/Bromo/Resources/uefi-ntfs.img"
        return FileManager.default.fileExists(atPath: beside) ? beside : nil
    }

    /// Let go of an image attached by `inspect`.
    static func detach(_ mountPoint: String) {
        guard !mountPoint.isEmpty else { return }
        _ = run("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
    }

    /// Follow `components` down from `root`, matching each name without regard to case.
    ///
    /// A Windows image carries its files twice, once in ISO 9660 and once in UDF, and which of them
    /// macOS shows decides whether the directories arrive as `sources` or `SOURCES`. Neither case is
    /// the right one to hard code.
    static func locate(_ components: [String], under root: String) -> String? {
        var at = root
        for wanted in components {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: at)) ?? []
            guard let match = entries.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame })
            else { return nil }
            at = (at as NSString).appendingPathComponent(match)
        }
        return at
    }

    /// The mount point in what `hdiutil attach -plist` printed.
    static func mountPoint(fromPlist text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]]
        else { return nil }
        for entity in entities {
            if let point = entity["mount-point"] as? String, !point.isEmpty { return point }
        }
        return nil
    }

    // MARK: running the build

    /// What is happening now, for the sheet to show.
    struct Progress: Equatable {
        /// The step being worked on.
        let step: String
        /// What within that step, such as the file being copied.
        let detail: String
        /// How far through the whole build, between zero and one.
        let fraction: Double
        /// Whether the work being done now can be stopped between one file and the next.
        let stoppable: Bool
    }

    /// Make installation media on `volume` from `source`.
    ///
    /// Runs where it is called, which is never the main queue. Which layout the drive gets is the
    /// image's to decide, not the caller's: FAT32 wherever it will do, and NTFS with a boot loader
    /// for the images FAT32 cannot hold.
    static func build(
        onto drive: Drive, from source: Source, tool: String, loader: String?,
        cancelled: @escaping () -> Bool,
        report: @escaping (Progress) -> Void
    ) -> Result<String, Problem> {
        switch source.layout {
        case .fat32:
            return buildFat32(
                onto: drive, from: source, tool: tool, cancelled: cancelled, report: report)
        case .ntfs:
            guard let loader else {
                return fail(
                    "This image needs a drive laid out with NTFS, and Bromo cannot find the boot "
                        + "loader it writes for that. The application bundle is incomplete; "
                        + "reinstalling it puts the loader back.")
            }
            return buildNTFS(
                onto: drive, from: source, tool: tool, loader: loader, report: report)
        }
    }

    /// One FAT32 partition holding the image, with the install image split if it has to be.
    ///
    /// `cancelled` is asked between files, which is as often as a copy can be stopped without
    /// leaving half a file behind.
    private static func buildFat32(
        onto drive: Drive, from source: Source, tool: String,
        cancelled: @escaping () -> Bool,
        report: @escaping (Progress) -> Void
    ) -> Result<String, Problem> {
        report(Progress(step: "Preparing the drive", detail: drive.device, fraction: 0.02, stoppable: true))
        guard Shell.isDevicePath(drive.device) else {
            return fail("\(drive.device) is not a device path.")
        }
        let disk = drive.device
        let partitioned = Helper.ask(timeout: 600) { helper, answer in
            helper.partitionForWindows(disk: disk, label: volumeLabel, with: answer)
        }
        guard partitioned.succeeded else {
            if partitioned.output.contains("User canceled") { return stopped() }
            return fail(
                firstLine(partitioned.output, whenEmpty: "The drive could not be repartitioned."))
        }
        guard let destination = waitForVolume(on: drive.device) else {
            return fail(
                "The drive was repartitioned but the new volume did not appear. Unplug it and "
                    + "plug it back in.")
        }
        if cancelled() { return stopped() }
        stopIndexing(at: destination)

        // Measured before anything is copied, so the fraction reported means bytes and not files.
        let total = max(Int64(1), directorySize(source.mountPoint))
        var copied: Int64 = 0
        let span = 0.90
        let progress: (String, String) -> Void = { step, detail in
            let done = 0.05 + span * (Double(copied) / Double(total))
            report(Progress(step: step, detail: detail, fraction: min(0.95, done), stoppable: true))
        }

        // Everything except the install image, which is either split or copied afterwards.
        let skipped = (source.installImage as NSString).lastPathComponent
        let sourcesName = (source.sourcesDirectory as NSString).lastPathComponent
        let root = (try? FileManager.default.contentsOfDirectory(atPath: source.mountPoint)) ?? []
        for entry in root.sorted() {
            if cancelled() { return stopped() }
            if entry.hasPrefix(".") { continue }
            if entry.caseInsensitiveCompare(sourcesName) == .orderedSame { continue }
            let from = (source.mountPoint as NSString).appendingPathComponent(entry)
            progress("Copying the image", entry)
            if let problem = copy(from, into: destination) { return fail(problem) }
            copied += directorySize(from)
        }

        let intoSources = (destination as NSString).appendingPathComponent(sourcesName)
        do {
            try FileManager.default.createDirectory(
                atPath: intoSources, withIntermediateDirectories: true)
        } catch {
            return fail("The sources folder could not be made on the drive: \(error.localizedDescription)")
        }
        let inside = (try? FileManager.default.contentsOfDirectory(atPath: source.sourcesDirectory)) ?? []
        for entry in inside.sorted() {
            if cancelled() { return stopped() }
            if entry.hasPrefix(".") { continue }
            if entry == skipped { continue }
            let from = (source.sourcesDirectory as NSString).appendingPathComponent(entry)
            progress("Copying the image", "\(sourcesName)/\(entry)")
            if let problem = copy(from, into: intoSources) { return fail(problem) }
            copied += directorySize(from)
        }
        if cancelled() { return stopped() }

        var note = ""
        if source.needsSplitting {
            report(
                Progress(
                    step: "Splitting \(skipped)",
                    detail: "\(humanBytes(source.installBytes)), too large for one FAT32 file",
                    fraction: 0.95, stoppable: false))
            let split = run(tool, [
                "wim", "split", source.installImage, intoSources,
                "--part-size", String(partSize),
            ])
            guard split.status == 0 else {
                return fail(firstLine(split.output, whenEmpty: "The Windows image could not be split."))
            }
            let parts = split.output.split(separator: "\n").count
            note = "\(skipped) was split into \(parts) parts."
        } else {
            progress("Copying the image", "\(sourcesName)/\(skipped)")
            if let problem = copy(source.installImage, into: intoSources) { return fail(problem) }
        }

        report(Progress(step: "Tidying up", detail: destination, fraction: 0.96, stoppable: false))
        sweep(destination)

        report(Progress(step: "Checking what was written", detail: destination, fraction: 0.97, stoppable: false))
        if let problem = verify(source: source, at: destination, sourcesName: sourcesName) {
            return fail(problem)
        }

        report(Progress(step: "Finishing", detail: destination, fraction: 1, stoppable: false))
        let where_ = (destination as NSString).lastPathComponent
        let built = "\(where_) is ready to boot Windows from."
        return .success(note.isEmpty ? built : "\(built) \(note)")
    }

    // MARK: the NTFS layout

    /// Where the privileged command writes what it is doing, named after the drive.
    static func logPath(for drive: Drive) -> String {
        let name = drive.device.replacingOccurrences(of: "/dev/", with: "")
        return "/tmp/bromo-media-\(name).log"
    }

    /// Lay the drive out with NTFS and a boot loader, and copy the whole image onto it.
    ///
    /// Nothing is split and nothing is left out: the installation image goes on whole, which is the
    /// only reason to take this layout rather than the simpler one.
    private static func buildNTFS(
        onto drive: Drive, from source: Source, tool: String, loader: String,
        report: @escaping (Progress) -> Void
    ) -> Result<String, Problem> {
        let log = logPath(for: drive)
        try? FileManager.default.removeItem(atPath: log)
        guard Shell.isDevicePath(drive.device) else {
            return fail("\(drive.device) is not a device path.")
        }
        // The tool and the loader are the helper's own copies, found beside it rather than passed
        // from here: a root process told which loader to write is a root process writing whatever
        // its caller chose to the front of a disk.
        _ = tool
        _ = loader

        report(
            Progress(
                step: "Laying out the drive", detail: drive.device, fraction: 0.02,
                stoppable: false))

        // What it is doing is read from the log it writes rather than from what it prints. A command
        // run through the system's authentication prompt hands its output back only once it has
        // finished, and this one runs for minutes.
        let done = MediaStopped()
        DispatchQueue.global(qos: .utility).async {
            while !done.isSet {
                if let progress = progress(fromLog: log, total: source.sizeBytes) {
                    report(progress)
                }
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
        let disk = drive.device
        let from = source.mountPoint
        let outcome = Helper.ask(timeout: 7200) { helper, answer in
            helper.buildWindowsInstaller(
                disk: disk, source: from, label: volumeLabel, with: answer)
        }
        done.set()

        guard outcome.succeeded else {
            if outcome.output.contains("User canceled") { return stopped() }
            let said = lastProblem(inLog: log)
            return fail(
                said
                    ?? firstLine(outcome.output, whenEmpty: "The drive could not be written."))
        }

        report(
            Progress(
                step: "Finishing", detail: drive.device, fraction: 1, stoppable: false))
        return .success(
            "\(volumeLabel) is ready to boot Windows from. The installation is on an NTFS "
                + "partition, because \((source.installImage as NSString).lastPathComponent) is too "
                + "large for FAT32 and cannot be split.")
    }

    /// How far the privileged command has got, read from the log it writes.
    ///
    /// Every file the copy writes is one line of bytes and path, so the sum of them is what has been
    /// written. Anything else in the log is a line this does not recognise and skips.
    private static func progress(fromLog log: String, total: Int64) -> Progress? {
        guard total > 0, let text = try? String(contentsOfFile: log, encoding: .utf8) else {
            return nil
        }
        var written: Int64 = 0
        var last = ""
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let bytes = Int64(parts[0]), parts[1].hasPrefix("/") else {
                continue
            }
            written += bytes
            last = String(parts[1])
        }
        if last.isEmpty {
            return Progress(
                step: "Laying out the drive", detail: "one partition for Windows, one for the "
                    + "boot loader", fraction: 0.04, stoppable: false)
        }
        let fraction = 0.05 + 0.92 * (Double(written) / Double(total))
        return Progress(
            step: "Copying the image", detail: last, fraction: min(0.97, fraction),
            stoppable: false)
    }

    /// The last thing the log says that reads like a reason, for a command that failed.
    private static func lastProblem(inLog log: String) -> String? {
        guard let text = try? String(contentsOfFile: log, encoding: .utf8) else { return nil }
        return text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { line in
                !line.isEmpty && Int64(line.split(separator: " ").first ?? "") == nil
            }
            .map { $0.replacingOccurrences(of: "bromo: ", with: "") }
    }

    /// Copy one file or directory into `directory`, keeping nothing FAT32 cannot hold.
    ///
    /// Resource forks, extended attributes and the quarantine flag all become `._` files on a
    /// filesystem that cannot store them, and Windows Setup then finds files it does not expect.
    private static func copy(_ path: String, into directory: String) -> String? {
        let name = (path as NSString).lastPathComponent
        let to = (directory as NSString).appendingPathComponent(name)
        let outcome = run("/usr/bin/ditto", ["--norsrc", "--noextattr", "--noqtn", path, to])
        guard outcome.status != 0 else { return nil }
        return firstLine(outcome.output, whenEmpty: "\(name) could not be copied to the drive.")
    }

    /// Ask Spotlight to leave the drive alone.
    ///
    /// Left in place rather than swept with the rest. It is empty and invisible to Windows Setup,
    /// and taking it off would only let the indexer start littering the drive again the moment this
    /// finishes.
    private static func stopIndexing(at destination: String) {
        let marker = (destination as NSString).appendingPathComponent(".metadata_never_index")
        FileManager.default.createFile(atPath: marker, contents: nil)
    }

    /// Take off everything macOS leaves on a FAT volume that Windows has no use for.
    ///
    /// The FAT driver writes an AppleDouble companion for every file, whatever wrote it: a part
    /// written by this project's own tool gets one exactly as a copied file does, and no flag to
    /// `ditto` prevents it because nothing about the copy is the cause. So they are swept once at
    /// the end, when nothing is going to touch the files again.
    private static func sweep(_ destination: String) {
        let manager = FileManager.default
        for name in [".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems", ".DS_Store"] {
            try? manager.removeItem(atPath: (destination as NSString).appendingPathComponent(name))
        }
        guard let walker = manager.enumerator(atPath: destination) else { return }
        // Collected before anything is removed. Deleting while an enumerator is walking the same
        // tree is not something the enumerator promises to survive.
        var doubles: [String] = []
        for case let relative as String in walker {
            if (relative as NSString).lastPathComponent.hasPrefix("._") { doubles.append(relative) }
        }
        for relative in doubles {
            try? manager.removeItem(atPath: (destination as NSString).appendingPathComponent(relative))
        }
    }

    /// Check that everything that was meant to be written is there and the right size.
    private static func verify(source: Source, at destination: String, sourcesName: String) -> String? {
        let skipped = (source.installImage as NSString).lastPathComponent
        let manager = FileManager.default
        guard let walker = manager.enumerator(atPath: source.mountPoint) else {
            return "The image could not be read back to check what was copied."
        }
        for case let relative as String in walker {
            // A path with a hidden component was never copied, so it is not missing.
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
            let name = (relative as NSString).lastPathComponent
            let from = (source.mountPoint as NSString).appendingPathComponent(relative)
            var directory: ObjCBool = false
            guard manager.fileExists(atPath: from, isDirectory: &directory), !directory.boolValue
            else { continue }
            // The install image is the one file that is deliberately not copied as itself.
            if name == skipped, relative.contains(sourcesName) { continue }
            let to = (destination as NSString).appendingPathComponent(relative)
            guard manager.fileExists(atPath: to) else { return "\(relative) did not reach the drive." }
            if fileSize(to) != fileSize(from) {
                return "\(relative) reached the drive the wrong size."
            }
        }

        guard source.needsSplitting else { return nil }
        let into = (destination as NSString).appendingPathComponent(sourcesName)
        let parts = ((try? manager.contentsOfDirectory(atPath: into)) ?? [])
            .filter { $0.hasSuffix(".swm") }
        if parts.isEmpty { return "The Windows image was split but no parts reached the drive." }
        for part in parts where fileSize((into as NSString).appendingPathComponent(part)) > fileLimit {
            return "\(part) came out too large for FAT32."
        }
        return nil
    }

    /// Where the new FAT32 volume on `disk` was mounted, once the system has caught up.
    ///
    /// Partitioning returns before disk arbitration has mounted what it made, and the name is read
    /// back rather than assumed: a drive already called WINDOWS makes the system pick another name.
    private static func waitForVolume(on disk: String, seconds: Int = 20) -> String? {
        for _ in 0..<(seconds * 4) {
            if let point = newVolume(on: disk) { return point }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    /// The mounted FAT32 volume on `disk`, if the system has one.
    private static func newVolume(on disk: String) -> String? {
        let identifier = disk.replacingOccurrences(of: "/dev/", with: "")
        let outcome = run("/usr/sbin/diskutil", ["list", "-plist", identifier])
        guard outcome.status == 0, let data = outcome.output.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any],
              let disks = plist["AllDisksAndPartitions"] as? [[String: Any]]
        else { return nil }
        for entry in disks {
            for partition in entry["Partitions"] as? [[String: Any]] ?? [] {
                let content = partition["Content"] as? String ?? ""
                if content.caseInsensitiveCompare("EFI") == .orderedSame { continue }
                guard let name = partition["DeviceIdentifier"] as? String,
                      let volume = Disks.info(for: name), volume.isMounted,
                      let point = volume.mountPoint
                else { continue }
                return point
            }
        }
        return nil
    }

    // MARK: small things

    /// Bytes one file holds, or zero where the system will not say.
    static func fileSize(_ path: String) -> Int64 {
        let values = try? FileManager.default.attributesOfItem(atPath: path)
        return (values?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Bytes everything under `path` holds, following no links.
    static func directorySize(_ path: String) -> Int64 {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { return 0 }
        if !directory.boolValue { return fileSize(path) }
        guard let walker = FileManager.default.enumerator(atPath: path) else { return 0 }
        var total: Int64 = 0
        for case let relative as String in walker {
            total += fileSize((path as NSString).appendingPathComponent(relative))
        }
        return total
    }

    /// The first line worth showing out of what a command printed.
    static func firstLine(_ text: String, whenEmpty: String) -> String {
        let line = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return line ?? whenEmpty
    }

    /// Run a command and collect what it said, on both streams.
    private static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return (task.terminationStatus, String(decoding: data, as: UTF8.self))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
