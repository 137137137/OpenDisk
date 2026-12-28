import Foundation

struct DuplicateFile: Identifiable, Hashable, Sendable {
    let path: String
    let allocatedSize: Int64
    var clone: CloneInfo? = nil
    var snapshot: FileSnapshot? = nil

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folderItem: FolderItem {
        FolderItem(name: name, path: path, size: allocatedSize, isDirectory: false, itemCount: 0)
    }
}

struct DuplicateGroup: Identifiable, Hashable, Sendable {
    let id: String
    let logicalSize: Int64
    let files: [DuplicateFile]

    var reclaimableBytes: Int64 {
        var storage: [Int64] = []
        var clusters: [UInt64: [DuplicateFile]] = [:]
        for file in files {
            if let clone = file.clone {
                clusters[clone.cloneID, default: []].append(file)
            } else {
                storage.append(file.allocatedSize)
            }
        }
        for cluster in clusters.values {
            storage.append(cluster.count > 1
                ? cluster.map(\.allocatedSize).max() ?? 0
                : cluster[0].clone?.privateSize ?? cluster[0].allocatedSize)
        }
        return storage.reduce(0, +) - (storage.max() ?? 0)
    }

    var sharesStorage: Bool { files.contains { $0.clone != nil } }
}

struct DuplicateTotal: Equatable, Sendable {
    let bytes: Int64
    let isEstimate: Bool
}

struct DuplicateSearchProgress: Equatable, Sendable {
    var filesToCompare = 0
    var bytesToRead: Int64 = 0
    var bytesRead: Int64 = 0

    var fraction: Double? {
        bytesToRead > 0 ? min(1, Double(bytesRead) / Double(bytesToRead)) : nil
    }
}
