import Foundation
import UniformTypeIdentifiers

extension DuplicateFinder {
    private static let skippedRoots: Set<String> = [
        "/System", "/Library", "/usr", "/bin", "/sbin", "/private", "/etc",
        "/var", "/tmp", "/cores", "/opt", "/dev", "/Applications", "/Volumes",
    ]

    static func skipsDirectory(at path: String) -> Bool {
        let path = DataVolume.removingMountPoint(from: path)
        if skippedRoots.contains(path) { return true }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        return components.count == 3 && components[0] == "Users" && components[2] == "Library"
    }

    private static let searchableLibraryFolders: Set<String> = ["Mobile Documents", "CloudStorage"]

    private static let searchableRoots = ["/Volumes", "/tmp", "/var/folders", "/var/tmp"]

    static func skipsContents(of path: String) -> Bool {
        var path = DataVolume.removingMountPoint(from: path)
        if path.hasPrefix("/private/") { path.removeFirst("/private".count) }
        let components = path.split(separator: "/").map(String.init)
        if components.contains(where: { $0.hasPrefix(".") || isPackage($0) }) { return true }
        if components.count >= 3, skipsDirectory(at: "/" + components.prefix(3).joined(separator: "/")) {
            return components.count == 3 || !searchableLibraryFolders.contains(components[3])
        }
        guard let root = components.first, skippedRoots.contains("/" + root) else { return false }
        return !searchableRoots.contains { path.isAtOrInside($0) }
    }

    private static let packageExtensions = Mutex<[String: Bool]>([:])

    static func isPackage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if let known = packageExtensions.withLock({ $0[ext] }) { return known }
        let isPackage = UTType(filenameExtension: ext, conformingTo: .directory)?
            .conforms(to: .package) ?? false
        packageExtensions.withLock { $0[ext] = isPackage }
        return isPackage
    }
}
