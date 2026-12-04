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

    static func browsableMountPointsWithoutWaiting() -> Set<String> {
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
        var points = Set<String>()
        for var mount in mounts.prefix(Int(filled))
        where mount.f_flags & UInt32(MNT_DONTBROWSE) == 0 {
            points.insert(withUnsafeBytes(of: &mount.f_mntonname) { bytes in
                String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
            })
        }
        return points
    }
}
