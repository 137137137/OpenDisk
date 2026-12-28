import Foundation
import UniformTypeIdentifiers

enum FileKind {
    private static let cache = Mutex<[String: String]>([:])

    static func description(for item: FolderItem) -> String {
        if item.location == .hiddenSpace { return String(localized: "Hidden") }
        if [.purgeableSpace, .systemPurgeable].contains(item.location) { return String(localized: "Purgeable") }
        if item.location == .duplicateFiles { return String(localized: "Duplicates") }
        if item.location.filePath == nil { return item.isDirectory ? String(localized: "Folder") : "—" }
        let ext = (item.name as NSString).pathExtension.lowercased()
        let key = (item.isDirectory ? "d:" : "f:") + ext
        if let cached = cache.withLock({ $0[key] }) { return cached }
        let resolved = resolve(ext: ext, isDirectory: item.isDirectory)
        cache.withLock { $0[key] = resolved }
        return resolved
    }

    static func isPackage(_ item: FolderItem) -> Bool {
        guard item.isDirectory, item.location.filePath != nil else { return false }
        let ext = (item.name as NSString).pathExtension
        guard !ext.isEmpty,
              let type = UTType(filenameExtension: ext, conformingTo: .directory)
        else { return false }
        return type.conforms(to: .package)
    }

    private static func resolve(ext: String, isDirectory: Bool) -> String {
        guard !ext.isEmpty else { return isDirectory ? String(localized: "Folder") : String(localized: "Document") }
        let type = isDirectory
            ? UTType(filenameExtension: ext, conformingTo: .directory)
            : UTType(filenameExtension: ext)
        guard let type, !type.isDynamic, let description = type.localizedDescription else {
            return isDirectory ? String(localized: "Folder") : String(localized: "Document")
        }
        if isDirectory && !type.conforms(to: .package) { return String(localized: "Folder") }
        return description.prefix(1).uppercased() + description.dropFirst()
    }
}
