import Darwin
import Foundation

/// Captures identity without following the final symbolic link.
///
/// Regular files also record size and modification time. A directory snapshot identifies
/// the directory itself and makes no assertion about its descendants.
struct FileSnapshot: Hashable, Sendable {
    let path: String
    private let device: dev_t
    private let inode: ino_t
    private let generation: UInt32
    private let birthSeconds: Int
    private let birthNanoseconds: Int
    private let type: mode_t
    private let size: off_t
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int

    var isCurrent: Bool { (try? FileSnapshot(path: path)) == self }
    var isDirectory: Bool { type == S_IFDIR }

    init(path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.init(path: path, info: info)
    }

    init(path: String, info: stat) {
        self.path = path
        device = info.st_dev
        inode = info.st_ino
        generation = info.st_gen
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        type = info.st_mode & S_IFMT
        size = type == S_IFREG ? info.st_size : 0
        modifiedSeconds = type == S_IFREG ? info.st_mtimespec.tv_sec : 0
        modifiedNanoseconds = type == S_IFREG ? info.st_mtimespec.tv_nsec : 0
    }
}
