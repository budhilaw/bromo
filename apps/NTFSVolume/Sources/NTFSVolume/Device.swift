// The storage a volume is opened on, and the one place in this package that holds a raw pointer.

import CNTFS
import Foundation

/// The storage a volume reads and writes through, which belongs entirely to the caller.
///
/// A device that says it cannot write is opened for reading however the volume was asked for, which
/// is how a caller holding read-only storage says so without a flag.
///
/// A device is only ever called by the volume that is already holding its lock, so it needs no lock
/// of its own and must do nothing but read and write its storage: a call back into that volume
/// would wait for a lock its own caller holds.
public protocol NTFSDevice: AnyObject {
    /// Fill `buffer` from `offset`, throwing rather than filling part of it.
    func readBytes(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws

    /// Write `buffer` at `offset`, throwing rather than writing part of it.
    func writeBytes(at offset: UInt64, from buffer: UnsafeRawBufferPointer) throws

    /// Whether this device may be written at all.
    var isWritable: Bool { get }
}

public extension NTFSDevice {
    var isWritable: Bool { true }
}

/// The device as the C side sees it: a context pointer and two functions that take it back.
///
/// A Swift closure that captures anything cannot become a C function pointer, so the two functions
/// below capture nothing and recover the device from the context instead. That context is an
/// `Unmanaged` reference rather than a pointer borrowed from a frame, because the library keeps it
/// for the whole life of the handle, which outlives every frame that could have owned the device:
/// the retain is taken when the descriptor is made and given back only once `ntfs_close` has
/// returned. Anything less is a use after free that reads as random corruption rather than a crash.
final class DeviceBridge {
    private let device: NTFSDevice

    private init(device: NTFSDevice) {
        self.device = device
    }

    /// A descriptor onto `device`, and the context whoever holds it must give back when done.
    static func retaining(_ device: NTFSDevice) -> (descriptor: ntfs_device, context: UnsafeMutableRawPointer) {
        let context = Unmanaged.passRetained(DeviceBridge(device: device)).toOpaque()
        // The whole descriptor is chosen rather than the write function, because a C function
        // pointer may only be formed from a name or a literal closure: choosing between two of them
        // with a conditional is not a form the compiler accepts.
        let descriptor =
            device.isWritable
            ? ntfs_device(ctx: context, read: serveRead, write: serveWrite)
            : ntfs_device(ctx: context, read: serveRead, write: nil)
        return (descriptor, context)
    }

    /// Give back the retain `retaining` took, which the handle reading through it must have released.
    static func release(_ context: UnsafeMutableRawPointer) {
        Unmanaged<DeviceBridge>.fromOpaque(context).release()
    }

    /// Run `work` against the device behind `context`, as a code rather than as an error.
    ///
    /// A Swift error thrown through a C frame is undefined behaviour, so every one of them stops
    /// here and becomes the number the library opposite this file already knows how to read.
    static func serve(_ context: UnsafeMutableRawPointer?, _ work: (NTFSDevice) throws -> Void) -> Int32 {
        guard let context else {
            return -NTFSErrno.badAddress
        }
        do {
            try work(Unmanaged<DeviceBridge>.fromOpaque(context).takeUnretainedValue().device)
            return 0
        } catch let refusal as NTFSError where refusal.code < 0 {
            return refusal.code
        } catch let posix as POSIXError {
            return -posix.code.rawValue
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain {
            // A device built on FSBlockDeviceResource fails this way, and the kernel that is told
            // about it can only tell no space from a bad medium if the number survives the trip.
            guard let errnoCode = Int32(exactly: error.code), errnoCode > 0 else {
                return -NTFSErrno.io
            }
            return -errnoCode
        } catch {
            return -NTFSErrno.io
        }
    }
}

/// Fill the library's buffer from the caller's device.
private func serveRead(
    _ context: UnsafeMutableRawPointer?,
    _ offset: UInt64,
    _ buffer: UnsafeMutableRawPointer?,
    _ length: Int
) -> Int32 {
    DeviceBridge.serve(context) { device in
        guard let buffer else {
            throw NTFSError.refused(NTFSErrno.badAddress, "the read buffer is null")
        }
        try device.readBytes(at: offset, into: UnsafeMutableRawBufferPointer(start: buffer, count: length))
    }
}

/// Put the library's bytes on the caller's device.
private func serveWrite(
    _ context: UnsafeMutableRawPointer?,
    _ offset: UInt64,
    _ buffer: UnsafeRawPointer?,
    _ length: Int
) -> Int32 {
    DeviceBridge.serve(context) { device in
        guard let buffer else {
            throw NTFSError.refused(NTFSErrno.badAddress, "the write buffer is null")
        }
        try device.writeBytes(at: offset, from: UnsafeRawBufferPointer(start: buffer, count: length))
    }
}
