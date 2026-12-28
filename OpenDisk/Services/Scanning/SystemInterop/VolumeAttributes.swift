import Darwin
import Foundation

enum VolumeAttributes {
    static func filesystemType(ofVolumeContaining path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafeBytes(of: &fs.f_fstypename) { bytes in
            String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    static func mountPoint(ofVolumeContaining path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafeBytes(of: &fs.f_mntonname) { bytes in
            String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    static func isVolumeRoot(_ path: String) -> Bool {
        mountPoint(ofVolumeContaining: path) == path
    }

    static func deviceID(ofPath path: String) -> dev_t? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return info.st_dev
    }

    static func fileID(ofPath path: String) -> UInt64 {
        var info = stat()
        guard stat(path, &info) == 0 else { return 0 }
        return UInt64(info.st_ino)
    }

    static func usedBytes(ofVolumeAt path: String) -> Int64? {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_SPACEUSED)
        var reply = [UInt8](repeating: 0, count: MemoryLayout<UInt32>.size + MemoryLayout<off_t>.size)
        guard getattrlist(path, &request, &reply, reply.count, 0) == 0 else { return nil }
        return reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: Int64.self) }
    }

    struct Mount: Sendable {
        let path: String
        let fileSystem: String
        let flags: UInt32
        var device = ""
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
                flags: mount.f_flags,
                device: string(mount.f_mntfromname)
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
            .filter { path.isAtOrInside($0.path) }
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
