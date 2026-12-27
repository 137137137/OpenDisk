import Foundation

extension String {
    var directoryPrefix: String {
        hasSuffix("/") ? self : self + "/"
    }

    func isInside(_ directory: String) -> Bool {
        hasPrefix(directory.directoryPrefix)
    }

    func isAtOrInside(_ directory: String) -> Bool {
        self == directory || isInside(directory)
    }

    var withoutTrailingSlashes: String {
        var path = self
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    var parentDirectories: [String] {
        var parents: [String] = []
        var end = endIndex
        while let slash = self[..<end].lastIndex(of: "/"), slash > startIndex {
            parents.append(String(self[..<slash]))
            end = slash
        }
        return parents
    }
}

enum DataVolume {
    static let mountPoint = "/System/Volumes/Data"

    static func removingMountPoint(from path: String) -> String {
        if path == mountPoint { return "/" }
        return path.isInside(mountPoint) ? String(path.dropFirst(mountPoint.count)) : path
    }
}
