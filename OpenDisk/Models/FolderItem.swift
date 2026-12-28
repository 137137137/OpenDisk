import Foundation

struct FolderItem: Identifiable, Hashable, Sendable {
    var id: String { path }

    let name: String
    let location: StorageLocation
    var path: String { location.id }
    let size: Int64
    let isDirectory: Bool
    let itemCount: Int
    var sizeIsKnown: Bool = true
    var sizeIsEstimate = false
    var detail: String?

    init(name: String, path: String, size: Int64, isDirectory: Bool, itemCount: Int, sizeIsKnown: Bool = true) {
        self.name = name
        self.location = StorageLocation(id: path)
        self.size = size
        self.isDirectory = isDirectory
        self.itemCount = itemCount
        self.sizeIsKnown = sizeIsKnown
    }

    var formattedSize: String {
        (sizeIsEstimate && size > 0 ? "~" : "") + ByteFormatter.formatFileSize(size)
    }
}
