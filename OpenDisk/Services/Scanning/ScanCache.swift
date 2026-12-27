import Darwin
import Foundation
import OSLog

/// Stores snapshots by scan root and exclusions.
///
/// A valid header identifies the root and device. It does not guarantee that the tree
/// can be decoded or that filesystem event history still covers the snapshot.
enum ScanCache {
    struct Header: Sendable {
        let eventID: UInt64
        let capturedAt: Date
        let fullScanSeconds: TimeInterval
    }

    struct Entry {
        let tree: FileTree
        let header: Header
    }

    private static let formatVersion: UInt32 = 4

    struct Snapshot: Sendable {
        let header: Header
        let fileBytes: Int
        fileprivate let rootPath: String
        fileprivate let treeData: Data

        func entry() -> Entry? {
            guard let tree = FileTree(serializedData: treeData) else {
                Diagnostics.cache.notice("Invalid tree in cache for \(rootPath, privacy: .private)")
                return nil
            }
            return Entry(tree: tree, header: header)
        }
    }

    static func open(forRoot rootPath: String, exclusions: ScanExclusions = .none) -> Snapshot? {
        guard let data = readCache(rootPath, exclusions: exclusions),
              let parsed = parseHeader(data, forRoot: rootPath) else { return nil }
        return Snapshot(
            header: parsed.header, fileBytes: data.count, rootPath: rootPath, treeData: data[parsed.treeStart...]
        )
    }

    static func load(forRoot rootPath: String, exclusions: ScanExclusions = .none) -> Entry? {
        open(forRoot: rootPath, exclusions: exclusions)?.entry()
    }

    static func peek(
        forRoot rootPath: String, exclusions: ScanExclusions = .none
    ) -> (header: Header, fileBytes: Int)? {
        open(forRoot: rootPath, exclusions: exclusions).map { ($0.header, $0.fileBytes) }
    }

    private static func readCache(_ path: String, exclusions: ScanExclusions) -> Data? {
        guard let url = cacheFileURL(forRoot: path, exclusions: exclusions) else { return nil }
        do {
            return try Data(contentsOf: url, options: .mappedIfSafe)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            Diagnostics.cache.error("Cache read failed for \(path, privacy: .private), code \((error as NSError).code)")
            return nil
        }
    }

    private static func parseHeader(
        _ data: Data, forRoot rootPath: String
    ) -> (header: Header, treeStart: Data.Index)? {
        var offset = data.startIndex
        func read<T>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.endIndex else { return nil }
            defer { offset += size }
            return data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset - data.startIndex, as: T.self)
            }
        }

        guard read(UInt32.self) == formatVersion,
              let eventID = read(UInt64.self),
              let capturedAt = read(Double.self), capturedAt.isFinite, capturedAt > 0,
              let fullScanSeconds = read(Double.self), fullScanSeconds.isFinite, fullScanSeconds >= 0,
              let savedDevice = read(UInt64.self),
              let pathLength = read(UInt32.self),
              offset + Int(pathLength) <= data.endIndex else {
            Diagnostics.cache.debug("Invalid or obsolete cache header for \(rootPath, privacy: .private)")
            return nil
        }

        let savedPath = String(bytes: data[offset..<(offset + Int(pathLength))], encoding: .utf8)
        offset += Int(pathLength)

        guard savedPath == rootPath,
              let device = VolumeAttributes.deviceID(ofPath: rootPath),
              UInt64(bitPattern: Int64(device)) == savedDevice else {
            Diagnostics.cache.notice("Cache root or device changed for \(rootPath, privacy: .private)")
            return nil
        }
        let header = Header(
            eventID: eventID,
            capturedAt: Date(timeIntervalSince1970: capturedAt),
            fullScanSeconds: fullScanSeconds
        )
        return (header, offset)
    }

    static func save(
        tree: FileTree, forRoot rootPath: String,
        exclusions: ScanExclusions = .none, header cacheHeader: Header
    ) {
        guard let url = cacheFileURL(forRoot: rootPath, exclusions: exclusions),
              let device = VolumeAttributes.deviceID(ofPath: rootPath) else {
            Diagnostics.cache.error("Unable to determine cache destination or device for \(rootPath, privacy: .private)")
            return
        }

        var header = Data()
        func append<T>(_ value: T) {
            withUnsafeBytes(of: value) { header.append(contentsOf: $0) }
        }
        append(formatVersion)
        append(cacheHeader.eventID)
        append(cacheHeader.capturedAt.timeIntervalSince1970)
        append(cacheHeader.fullScanSeconds)
        append(UInt64(bitPattern: Int64(device)))
        let pathBytes = Data(rootPath.utf8)
        append(UInt32(pathBytes.count))
        header.append(pathBytes)

        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
                Diagnostics.cache.error("Could not create temporary cache for \(rootPath, privacy: .private)")
                return
            }
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try handle.write(contentsOf: header)
                try handle.write(contentsOf: tree.serializedData())
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            prune(directory: directory, keeping: url)
        } catch {
            Diagnostics.cache.error("Cache save failed for \(rootPath, privacy: .private), code \((error as NSError).code)")
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    private static let maxCacheFiles = 8
    private static let maxCacheBytes: Int64 = 4 << 30

    private static func prune(directory: URL, keeping justWritten: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys)
        ) else { return }

        var caches: [(url: URL, modified: Date, size: Int64)] = []
        for url in entries {
            let values = try? url.resourceValues(forKeys: keys)
            let modified = values?.contentModificationDate ?? .distantPast
            if url.pathExtension == "tmp" {
                if modified < Date(timeIntervalSinceNow: -3600) {
                    try? FileManager.default.removeItem(at: url)
                }
                continue
            }
            guard url.pathExtension == "dmscan" else { continue }
            caches.append((url, modified, Int64(values?.fileSize ?? 0)))
        }

        caches.sort { $0.modified > $1.modified }
        var kept = 0
        var bytes: Int64 = 0
        for entry in caches {
            kept += 1
            bytes += entry.size
            if (kept > maxCacheFiles || bytes > maxCacheBytes),
               entry.url != justWritten {
                try? FileManager.default.removeItem(at: entry.url)
            }
        }
    }

    static func cacheFileURL(forRoot rootPath: String, exclusions: ScanExclusions) -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask
        ).first else { return nil }
        let bundle = Bundle.main.bundleIdentifier ?? "OpenDisk"
        return caches
            .appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("ScanCache", isDirectory: true)
            .appendingPathComponent("\(stableHash(cacheKey(rootPath, exclusions))).dmscan")
    }

    private static func cacheKey(_ rootPath: String, _ exclusions: ScanExclusions) -> String {
        exclusions.isEmpty ? rootPath : rootPath + "\u{0}" + exclusions.fingerprint
    }

    private static func stableHash(_ string: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(format: "%016llx", hash)
    }
}
