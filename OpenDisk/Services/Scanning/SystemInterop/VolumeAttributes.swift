import Darwin
import Foundation

/// Queries volume-level facts the scan engine needs: where a path's
/// volume is mounted, and how many bytes are in use.
enum VolumeAttributes {

    /// The mount point of the volume containing `path`, or nil on failure.
    static func mountPoint(ofVolumeContaining path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafeBytes(of: &fs.f_mntonname) { bytes in
            String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    /// True when `path` is itself the mount point of a volume.
    static func isVolumeRoot(_ path: String) -> Bool {
        mountPoint(ofVolumeContaining: path) == path
    }

    /// The device ID (`st_dev`) of `path`, or nil if it cannot be stat'ed.
    static func deviceID(ofPath path: String) -> dev_t? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return info.st_dev
    }

    struct Mount: Sendable {
        let path: String
        let fileSystem: String
        let flags: UInt32
    }

    static let diskFileSystems: Set<String> = ["apfs", "hfs", "exfat", "msdos", "ntfs", "udf", "cd9660"]

    static func mountsWithoutWaiting() -> [Mount] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let empty = statfs()
        var mounts = Array(repeating: empty, count: Int(count))
        let filled = mounts.withUnsafeMutableBufferPointer { buffer in
            getfsstat(
                buffer.baseAddress,
                Int32(buffer.count * MemoryLayout<statfs>.stride),
                MNT_NOWAIT
            )
        }
        guard filled > 0 else { return [] }
        return mounts.prefix(Int(filled)).map { mount in
            Mount(
                path: string(mount.f_mntonname),
                fileSystem: string(mount.f_fstypename),
                flags: mount.f_flags
            )
        }
    }

    static func browsableMountPointsWithoutWaiting() -> Set<String> {
        Set(mountsWithoutWaiting().filter { $0.flags & UInt32(MNT_DONTBROWSE) == 0 }.map(\.path))
    }

    static func isOnDiskFileSystemWithoutWaiting(_ path: String) -> Bool {
        isOnDiskFileSystem(path, mounts: mountsWithoutWaiting())
    }

    static func isOnDiskFileSystem(_ path: String, mounts: [Mount]) -> Bool {
        let containing = mounts
            .filter { mount in
                mount.path == "/" || path == mount.path || path.hasPrefix(mount.path + "/")
            }
            .max { $0.path.utf8.count < $1.path.utf8.count }
        guard let containing else { return false }
        return diskFileSystems.contains(containing.fileSystem)
    }

    private static func string<Field>(_ field: Field) -> String {
        withUnsafeBytes(of: field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
