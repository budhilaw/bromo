import Foundation

/// What the helper will and will not touch, decided here rather than by whoever is asking.
///
/// The app makes the same checks before it calls, and that is not what makes them safe: the app is a
/// client like any other and a client can be wrong or replaced. These run inside the root daemon,
/// which is the only place a refusal cannot be skipped.
enum Guard {
    /// A device path this helper will accept, or nothing.
    ///
    /// Spelled out rather than matched against a pattern, because this is the check that decides
    /// what a root process is allowed to open and it should be readable by anybody auditing it.
    /// `/dev/disk4`, `/dev/disk4s1` and their raw forms, and nothing else: no slash, no space and no
    /// `..` can survive it.
    static func device(_ path: String) -> String? {
        var rest = Substring(path)
        guard rest.hasPrefix("/dev/") else { return nil }
        rest = rest.dropFirst("/dev/".count)
        if rest.hasPrefix("r") { rest = rest.dropFirst() }
        guard rest.hasPrefix("disk") else { return nil }
        rest = rest.dropFirst("disk".count)

        let unit = rest.prefix(while: \.isNumber)
        guard (1...3).contains(unit.count) else { return nil }
        rest = rest.dropFirst(unit.count)
        if rest.isEmpty { return path }

        guard rest.hasPrefix("s") else { return nil }
        rest = rest.dropFirst()
        let slice = rest.prefix(while: \.isNumber)
        guard (1...3).contains(slice.count), rest.count == slice.count else { return nil }
        return path
    }

    /// A mount point this helper will accept, or nothing.
    ///
    /// Under `/Volumes` and nowhere else, so a mount cannot be asked for over `/System` or a home
    /// directory, and with no path traversal in it.
    static func mountPoint(_ path: String) -> String? {
        let root = "/Volumes/"
        guard path.hasPrefix(root), !path.contains(".."), path.count > root.count else { return nil }
        let name = path.dropFirst(root.count)
        return name.contains("/") ? nil : path
    }

    /// A volume name this helper will write, or nothing.
    ///
    /// Length is the filesystem's limit. The characters excluded are the ones that end an argument
    /// or start a new command, which cannot appear in a name that is only ever a name.
    static func name(_ value: String) -> String? {
        guard !value.isEmpty, value.count <= 32 else { return nil }
        let forbidden = CharacterSet(charactersIn: "\0\n\r/\\:\"'`$;|&<>")
        return value.rangeOfCharacter(from: forbidden) == nil ? value : nil
    }

    /// A file the helper will read from, or nothing.
    ///
    /// Only a regular file that exists, never a directory and never a device: an install image named
    /// as a raw disk would otherwise have the helper copy one drive over another.
    static func readableFile(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("..") else { return nil }
        guard let kind = try? FileManager.default.attributesOfItem(atPath: path)[.type],
            let type = kind as? FileAttributeType, type == .typeRegular
        else { return nil }
        return path
    }

    /// Why a whole disk may not be written over, or nothing when it may.
    ///
    /// The interlock this project holds itself to: never a disk that is internal, never one that is
    /// not removable, and never one that is mounted. Asked of the system here rather than taken from
    /// the caller, because a client carrying these checks could be a client that had been changed,
    /// and the answer has to be true at the moment of the write.
    static func refusalToErase(_ disk: String) -> String? {
        let facts = Shell.capture("/usr/sbin/diskutil", ["info", "-plist", whole(of: disk)])
        guard facts.ok, let data = facts.text.data(using: .utf8),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
            let info = plist as? [String: Any]
        else {
            return "The system would not say what \(disk) is, so it will not be written to."
        }
        if info["Internal"] as? Bool == true {
            return "\(disk) is an internal disk. Bromo only ever writes to removable drives."
        }
        let removable =
            info["Removable"] as? Bool == true
            || info["RemovableMediaOrExternalDevice"] as? Bool == true
            || info["Ejectable"] as? Bool == true
        if !removable {
            return "\(disk) is not a removable drive."
        }
        if let point = info["MountPoint"] as? String, !point.isEmpty {
            return "\(disk) is mounted at \(point). Eject it before erasing it."
        }
        return nil
    }

    /// The whole disk a partition belongs to, which is what the system is asked about.
    static func whole(of disk: String) -> String {
        guard let cut = disk.range(of: "s", options: .backwards) else { return disk }
        let head = disk[..<cut.lowerBound]
        let tail = disk[cut.upperBound...]
        // Only the slice number is dropped. The `s` in `/dev/disk4` belongs to `disk`, and cutting
        // there would turn a whole disk into something that is not a device at all.
        guard head.hasPrefix("/dev/"), head.count > "/dev/disk".count - 1,
            !tail.isEmpty, tail.allSatisfy(\.isNumber)
        else { return disk }
        return String(head)
    }
}
