import CryptoKit
import Darwin
import Foundation

extension DuplicateFinder {
    static func sampleHash(of file: StatedFile, samples: Int = 2, tracker: ProgressTracker) throws -> Data? {
        try withoutMaterializing { () -> Data? in
            try Task.checkCancellation()
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard file.matches(fd) else { return nil }
            var hasher = SHA256()
            let size = file.logicalSize
            let sample = sampleSize
            var buffer = [UInt8](repeating: 0, count: sample)
            var ranges: [(offset: Int64, length: Int)] = []
            if size <= Int64(sample * samples) {
                ranges.append((offset: 0, length: Int(size)))
            } else {
                let step = (size - Int64(sample)) / Int64(samples - 1)
                for index in 0..<samples - 1 {
                    ranges.append((offset: Int64(index) * step, length: sample))
                }
                ranges.append((offset: size - Int64(sample), length: sample))
            }
            for range in ranges {
                try Task.checkCancellation()
                var done = 0
                while done < range.length {
                    let count = buffer.withUnsafeMutableBytes { bytes in
                        pread(fd, bytes.baseAddress, min(sample, range.length - done), range.offset + Int64(done))
                    }
                    guard count > 0 else { return nil }
                    hasher.update(data: buffer[0..<count])
                    done += count
                    tracker.add(Int64(count))
                }
            }
            guard file.matches(fd) else { return nil }
            return Data(hasher.finalize())
        }
    }

    private static let chunkSize = 1_048_576

    static func fullHash(of file: StatedFile, tracker: ProgressTracker) throws -> Data? {
        try withoutMaterializing { () -> Data? in
            try Task.checkCancellation()
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard file.matches(fd) else { return nil }
            _ = fcntl(fd, F_NOCACHE, 1)
            var hasher = SHA256()
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            var total: Int64 = 0
            while true {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes { bytes in
                    read(fd, bytes.baseAddress, chunkSize)
                }
                if count == 0 { break }
                guard count > 0 else { return nil }
                hasher.update(data: buffer[0..<count])
                total += Int64(count)
                tracker.add(Int64(count))
            }
            guard total == file.logicalSize else { return nil }
            guard file.matches(fd) else { return nil }
            return Data(hasher.finalize())
        }
    }

    private static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        let changes = previous >= 0 && previous != IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        if changes {
            setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            )
        }
        defer {
            if changes {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        return try body()
    }
}
