// Checking storage, and writing a new volume onto it.

import CNTFS
import Foundation

/// What a check is asked to do.
public struct NTFSCheckOptions: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Mend what has one right answer rather than only saying what is wrong.
    public static let repair = NTFSCheckOptions(rawValue: NTFS_CHECK_REPAIR)
    /// Read the flag Windows leaves behind and nothing else, which costs one record rather than a walk.
    public static let quick = NTFSCheckOptions(rawValue: NTFS_CHECK_QUICK)
    /// Mend a volume Windows marked as needing its own check, which cannot be done safely.
    public static let force = NTFSCheckOptions(rawValue: NTFS_CHECK_FORCE)
}

/// Checking and formatting, which run against storage rather than against an open volume.
///
/// Neither call opens a volume the caller is given, so neither contends for a volume's lock. What
/// writes — a format, and a check asked to mend — must have the whole of the storage to itself: a
/// volume open above it holds caches that such a call would write underneath. A check that only
/// reports opens the storage read-only and may run beside one, and what it reads is the storage
/// rather than whatever that volume holds in memory.
///
/// Both report as they go. Progress arrives as stages rather than bytes, because nothing below this
/// package counts finer and a bar built from a number invented here would be a bar that lies, and
/// every sentence a check has to say arrives as it is found. The reason a call failed is the last
/// sentence reported and is carried on the error as well, since there is no handle afterwards to
/// ask for it.
public enum NTFSMaintenance {
    /// Let the format choose the cluster size Windows would choose for storage of that size.
    public static let defaultClusterSize = NTFS_CLUSTER_DEFAULT

    /// Check the volume on `device`, mending what can be mended when the options ask for it.
    public static func check(
        _ device: NTFSDevice,
        options: NTFSCheckOptions = [],
        progress: ((UInt64, UInt64) -> Void)? = nil,
        report: ((String) -> Void)? = nil
    ) throws {
        try run(device, progress: progress, report: report) { descriptor, context in
            ntfs_check(descriptor, options.rawValue, serveLine, context, serveStep, context)
        }
    }

    /// Write a new volume over the whole of `device`, `bytes` of it in sectors that size.
    ///
    /// The extent is the caller's to state because a volume that does not exist yet cannot be asked
    /// how large it is, and nothing this call writes falls outside it.
    public static func format(
        _ device: NTFSDevice,
        bytes: UInt64,
        sectorSize: UInt32,
        label: String,
        clusterSize: UInt32 = defaultClusterSize,
        progress: ((UInt64, UInt64) -> Void)? = nil,
        report: ((String) -> Void)? = nil
    ) throws {
        try run(device, progress: progress, report: report) { descriptor, context in
            Array(label.utf8).withUnsafeBufferPointer { name in
                ntfs_format(
                    descriptor, bytes, sectorSize, name.baseAddress, name.count, clusterSize,
                    serveLine, context, serveStep, context
                )
            }
        }
    }

    /// Serve `work` a device descriptor and a context to report through, and turn its code into a
    /// Swift error carrying the last thing the call said.
    private static func run(
        _ device: NTFSDevice,
        progress: ((UInt64, UInt64) -> Void)?,
        report: ((String) -> Void)?,
        _ work: (UnsafePointer<ntfs_device>, UnsafeMutableRawPointer) -> Int32
    ) throws {
        var (descriptor, context) = DeviceBridge.retaining(device)
        defer { DeviceBridge.release(context) }
        let watcher = Watcher(progress: progress, report: report)
        // Unretained because the call below is synchronous: the watcher outlives it by construction,
        // which a retain taken and given back around it would only restate.
        let watching = Unmanaged.passUnretained(watcher).toOpaque()
        let code = withExtendedLifetime(watcher) {
            withUnsafePointer(to: &descriptor) { work($0, watching) }
        }
        guard code == 0 else {
            throw NTFSError(code: code, message: watcher.last)
        }
    }
}

/// Where a maintenance call's two callbacks land, reached from C through the context pointer.
///
/// Neither closure escapes the call that was given it: both are served on the thread that made the
/// call, in the middle of it, which is why neither has to be safe to send anywhere.
final class Watcher {
    private let progress: ((UInt64, UInt64) -> Void)?
    private let report: ((String) -> Void)?

    /// The last line reported, which is the reason when the call ends in a refusal.
    private(set) var last = ""

    init(progress: ((UInt64, UInt64) -> Void)?, report: ((String) -> Void)?) {
        self.progress = progress
        self.report = report
    }

    /// Pass on how far the call has got.
    func stepped(_ done: UInt64, of total: UInt64) {
        progress?(done, total)
    }

    /// Keep one line and pass it on.
    func said(_ line: String) {
        last = line
        report?(line)
    }
}

/// Hand the caller's closure how far the call has got.
///
/// A Swift error thrown through a C frame is undefined behaviour, so nothing here may throw. The
/// library is inside this call and holds the storage, so nothing here may reach back into it either.
private func serveStep(_ context: UnsafeMutableRawPointer?, _ done: UInt64, _ total: UInt64) {
    guard let context else {
        return
    }
    Unmanaged<Watcher>.fromOpaque(context).takeUnretainedValue().stepped(done, of: total)
}

/// Hand the caller's closure one line of what the call found.
private func serveLine(_ context: UnsafeMutableRawPointer?, _ text: UnsafePointer<UInt8>?, _ length: Int) {
    guard let context, let text else {
        return
    }
    let line = String(decoding: UnsafeBufferPointer(start: text, count: length), as: UTF8.self)
    Unmanaged<Watcher>.fromOpaque(context).takeUnretainedValue().said(line)
}
