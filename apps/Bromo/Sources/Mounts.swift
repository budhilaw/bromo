import Foundation

/// What is serving a mounted path.
enum Served: Equatable {
    /// Nothing: the path is not mounted at all.
    case nothing
    /// This project's file system extension, mounted by the system itself.
    case module
    /// This project's extension, serving a volume it opened for reading because of its mark.
    case moduleReadOnly
    /// A read only NTFS mount, which nothing here can attribute to one implementation or the other.
    case unattributableNTFS
    /// The system's own driver.
    case system

    /// Decides Eject, the writable badge and whether an erase is refused, so a mount that cannot
    /// be attributed is never one of ours.
    var isOurs: Bool { self == .module }
}

/// Mounting a volume for writing, and finding the ones already mounted that way.
enum Mounts {
    /// Where a volume is mounted, given its label.
    static func mountPoint(forLabel label: String) -> String {
        let safe = label.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return "/Volumes/" + (safe.isEmpty ? "bromo" : safe)
    }

    /// The mount table, one line per mount.
    static func table() -> [String] {
        output(of: "/sbin/mount", []).split(separator: "\n").map(String.init)
    }

    /// What one line of the mount table says about the path it names.
    ///
    /// Both NTFS implementations answer to `ntfs`, so only writability attributes one: the system's
    /// driver cannot write. Read only attributes neither, since this module opens read only for a
    /// locked disk and for a resource handed over for reading alike. A running extension proves
    /// some volume is ours and never which, so only its absence is conclusive.
    static func classify(_ line: String, moduleIsRunning: Bool)
        -> (path: String, by: Served, from: String, kind: String)?
    {
        guard let on = line.range(of: " on ") else { return nil }
        let from = String(line[..<on.lowerBound])
        let rest = line[on.upperBound...]
        // The options are the last bracketed group on the line, found from the end. A volume can be
        // named "Backup (old)", and searching forwards would read its name as the option list.
        guard rest.hasSuffix(")"), let open = rest.range(of: " (", options: .backwards) else {
            return nil
        }
        let path = String(rest[..<open.lowerBound])
        guard !path.isEmpty else { return nil }
        let options = rest[open.upperBound..<rest.index(before: rest.endIndex)]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let kind = options.first else { return nil }
        guard kind.caseInsensitiveCompare("ntfs") == .orderedSame else {
            return (path, .system, from, kind)
        }
        if !options.contains("read-only") { return (path, .module, from, kind) }
        return (path, moduleIsRunning ? .unattributableNTFS : .system, from, kind)
    }

    /// Matched on the path inside the bundle, so the app itself does not count as its extension.
    static func isModuleProcess(_ arguments: String) -> Bool {
        arguments.contains("BromoFS.appex/Contents/MacOS/BromoFS")
    }

    /// Whether the extension is running, which is what says a native NTFS mount is this module's.
    static func moduleIsRunning() -> Bool {
        output(of: "/bin/ps", ["-axo", "args="])
            .split(separator: "\n")
            .contains { isModuleProcess(String($0)) }
    }

    /// NTFS mounts left behind by an extension that died, as the device and path of each.
    ///
    /// The kernel keeps the mount when its extension goes, and the system's own unmount of it is
    /// refused, so the path stays in the table answering nothing and the drive cannot be mounted
    /// again until it is forced off. `answer` is the error reading the path gives, or nil.
    static func dead(in table: [String], answer: (String) -> Int32?) -> [(device: String, path: String)] {
        table.compactMap { line in
            guard let read = classify(line, moduleIsRunning: false),
                read.kind.caseInsensitiveCompare("ntfs") == .orderedSame,
                Shell.isDevicePath(read.from), let error = answer(read.path), isDead(error)
            else { return nil }
            return (read.from, read.path)
        }
    }

    /// Whether an error reading a mount means nothing is behind it any more.
    static func isDead(_ error: Int32) -> Bool {
        [EIO, ESTALE, ENXIO].contains(error)
    }

    /// The mount table read from the kernel, in the lines `mount` prints, without a subprocess.
    static func kernelTable() -> [String] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        guard count > 0, let list else { return [] }
        return (0..<Int(count)).map { index in
            var entry = list[index]
            let from = withUnsafeBytes(of: &entry.f_mntfromname) { text($0) }
            let path = withUnsafeBytes(of: &entry.f_mntonname) { text($0) }
            let kind = withUnsafeBytes(of: &entry.f_fstypename) { text($0) }
            return "\(from) on \(path) (\(kind))"
        }
    }

    /// A fixed C character array read as a string, up to its terminator.
    private static func text(_ bytes: UnsafeRawBufferPointer) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// The error opening a directory gives, or nil when it opens.
    static func errorReading(_ path: String) -> Int32? {
        guard let directory = opendir(path) else { return errno }
        closedir(directory)
        return nil
    }

    /// What is serving each mounted path.
    ///
    /// The extension is asked about once for the whole table rather than once per line.
    static func serving() -> [String: Served] {
        let running = moduleIsRunning()
        var found: [String: Served] = [:]
        for line in table() {
            guard let read = classify(line, moduleIsRunning: running) else { continue }
            found[read.path] = settled(read.by, at: read.path)
        }
        return found
    }

    /// What a mount is once the volume itself has been asked whether it takes writes.
    ///
    /// The mount table cannot say. A volume marked for a check is opened for reading by the
    /// extension under a mount the system made for writing, and only its root says which it is.
    static func settled(_ by: Served, at path: String) -> Served {
        by == .module && access(path, W_OK) != 0 ? .moduleReadOnly : by
    }

    /// What each mounted path is actually held by, as the mount table names it.
    ///
    /// A better answer than what the partition table was probed into saying. On a master boot
    /// record the type byte for NTFS is the one ExFAT uses too, and macOS resolves that ambiguity
    /// the other way: a volume this project formatted as NTFS, and is at that moment mounting as
    /// NTFS, is described by `diskutil` as ExFAT. What mounted it cannot be wrong about what it is.
    static func kinds() -> [String: String] {
        var found: [String: String] = [:]
        for line in table() {
            guard let read = classify(line, moduleIsRunning: false) else { continue }
            found[read.path] = read.kind
        }
        return found
    }

    /// True when this project is what mounted the given path, through its extension.
    static func isServedByUs(_ path: String) -> Bool {
        serving()[path]?.isOurs ?? false
    }

    /// Every path this project currently has mounted, through its extension.
    static func servedPaths() -> [String] {
        serving().filter { $0.value.isOurs }.map(\.key)
    }

    /// Where `device` is mounted and what serves it, whoever that is.
    ///
    /// Found by device because the system picks the mount point for a volume its extension serves.
    /// Takes the table so the answer can be tested without one.
    static func mount(ofDevice device: String, in table: [String], moduleIsRunning: Bool)
        -> (path: String, by: Served)?
    {
        for line in table {
            guard let read = classify(line, moduleIsRunning: moduleIsRunning), read.from == device
            else { continue }
            return (read.path, read.by)
        }
        return nil
    }

    /// Whether anything of ours is mounted at all.
    static var anythingServed: Bool { !servedPaths().isEmpty }

    /// Every process of this project's own tool that is holding `device`, whatever it is doing.
    ///
    /// Not only the mount servers. Two writers on one raw device produce a volume whose damage is
    /// scattered and looks like a filesystem bug, so the second one must never start: a copy that is
    /// still running keeps writing at its own offsets even after the drive is repartitioned under it.
    static func toolPids(holding device: String) -> [Int32] {
        var pids: [Int32] = []
        for line in output(of: "/bin/ps", ["-axo", "pid=,args="]).split(separator: "\n") {
            let text = String(line).trimmingCharacters(in: .whitespaces)
            guard let space = text.firstIndex(of: " "), let pid = Int32(text[..<space]) else {
                continue
            }
            let words = String(text[space...]).split(separator: " ").map(String.init)
            guard words.first(where: { $0.hasSuffix("bromo") }) != nil else { continue }
            // The device may be named as the whole disk or as a partition on it.
            guard words.contains(where: { $0 == device || $0.hasPrefix(device + "s") }) else {
                continue
            }
            pids.append(pid)
        }
        return pids
    }

    /// Run a command and return what it printed.
    private static func output(of executable: String, _ arguments: [String]) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
