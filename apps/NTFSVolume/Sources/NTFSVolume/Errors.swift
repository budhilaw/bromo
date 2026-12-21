// What a refusal looks like on this side of the boundary.

import CNTFS

/// The errno values the library returns, as the positive numbers the names stand for.
///
/// These are Darwin's, which is what makes them worth preserving: FSKit hands the number straight to
/// the kernel, so a wrapper that flattened them all into one error would lose the answer.
public enum NTFSErrno {
    /// No such file or directory.
    public static let noSuchItem = NTFS_ENOENT
    /// The device failed, or the volume is inconsistent.
    public static let io = NTFS_EIO
    /// A pointer that cannot be followed.
    public static let badAddress = NTFS_EFAULT
    /// A name that was to be created is taken.
    public static let exists = NTFS_EEXIST
    /// A file was given where a directory was needed.
    public static let notDirectory = NTFS_ENOTDIR
    /// A directory was given where a file was needed.
    public static let isDirectory = NTFS_EISDIR
    /// An argument is not one the call accepts.
    public static let invalid = NTFS_EINVAL
    /// The volume is open for reading only.
    public static let readOnly = NTFS_EROFS
    /// The buffer supplied is too small for the answer.
    public static let range = NTFS_ERANGE
    /// The volume understands what was asked and refuses to do it.
    public static let notSupported = NTFS_ENOTSUP
    /// A name is longer than the entry that has to carry it.
    public static let nameTooLong = NTFS_ENAMETOOLONG
    /// A directory still holds entries.
    public static let notEmpty = NTFS_ENOTEMPTY
    /// A value does not fit the type that has to hold it.
    public static let overflow = NTFS_EOVERFLOW
}

/// A call the volume refused, carrying both the code it refused with and what it said about it.
public struct NTFSError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The value the ABI returned, which is a negative errno.
    public let code: Int32

    /// What the volume recorded about it, empty when it recorded nothing.
    public let message: String

    /// The errno itself, which is the number a filesystem hands the kernel.
    public var errnoCode: Int32 { -code }

    public init(code: Int32, message: String) {
        self.code = code
        self.message = message
    }

    /// A refusal phrased from the errno's own name, which is how a device reports its own failures.
    public static func refused(_ errnoCode: Int32, _ message: String) -> NTFSError {
        NTFSError(code: -abs(errnoCode), message: message)
    }

    public var description: String {
        message.isEmpty ? "the volume refused the call with errno \(errnoCode)" : "\(message) (errno \(errnoCode))"
    }
}
