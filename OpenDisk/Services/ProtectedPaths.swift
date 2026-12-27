import Foundation

enum ProtectedPaths {
    private static let systemRoots = Set([
        "/", "/System", "/Library", "/usr", "/bin", "/sbin", "/private",
        "/etc", "/var", "/tmp", "/cores", "/opt", "/dev", "/Network",
        "/Volumes", "/Applications", "/Users",
        "/System/Volumes", "/System/Applications", "/System/Library",
    ].map { $0.lowercased() })

    enum Reason: Equatable {
        case diskRoot
        case systemFolder
        case homeFolder
        case userLibrary
        case userAccount
        case mountedVolume
        case systemVolume
        case containsSystemFiles
        case containsHomeFolder
    }

    /// Identifies protected system, volume and user locations, including selected ancestors.
    ///
    /// Checks use lowercase paths and normalize known Data volume and `/private` aliases.
    /// A `nil` result only means the path passed this policy. ``FileDisposal`` also checks
    /// the path through its resolved parent and verifies the target's identity.
    private static let home = normalized(UserHome.path)
    private static let deepestProtectedDepth = max(3, depth(of: home) + 1)

    private static func depth(of path: String) -> Int {
        path.utf8.reduce(0) { $1 == UInt8(ascii: "/") ? $0 + 1 : $0 }
    }

    private static func isTooDeepToBeProtected(_ path: String) -> Bool {
        let (slash, dot) = (UInt8(ascii: "/"), UInt8(ascii: "."))
        var depth = 0
        var component = -1
        var dots = 0
        var index = 0
        var mayHavePrefix = false
        for byte in path.utf8 {
            if index == 1 { mayHavePrefix = byte | 0x20 == UInt8(ascii: "s") || byte | 0x20 == UInt8(ascii: "p") }
            index += 1
            if byte == slash {
                if component == 0 || (component > 0 && component == dots && dots <= 2) { return false }
                depth += 1
                component = 0
                dots = 0
            } else {
                guard component >= 0 else { return false }
                component += 1
                if byte == dot { dots += 1 }
            }
        }
        guard component > 0, !(component == dots && dots <= 2) else { return false }
        return depth > deepestProtectedDepth + (mayHavePrefix ? 3 : 0)
    }

    static func reason(for path: String) -> Reason? {
        if isTooDeepToBeProtected(path) { return nil }
        let p = normalized(path)

        if p == "/" { return .diskRoot }
        if systemRoots.contains(p) { return .systemFolder }

        if p == home { return .homeFolder }
        if p == home + "/library" { return .userLibrary }

        switch parent(of: p) {
        case "/users":          return .userAccount
        case "/volumes":        return .mountedVolume
        case "/system/volumes": return .systemVolume
        default: break
        }

        for root in systemRoots where root.isInside(p) {
            return .containsSystemFiles
        }
        if home.isInside(p) { return .containsHomeFolder }

        return nil
    }

    static func message(for path: String, name: String) -> String? {
        switch reason(for: path) {
        case nil: nil
        case .diskRoot: String(localized: "“\(name)” is the disk root and can't be deleted")
        case .systemFolder: String(localized: "“\(name)” is a macOS system folder and can't be deleted")
        case .homeFolder: String(localized: "“\(name)” is your home folder and can't be deleted")
        case .userLibrary: String(localized: "“\(name)” is your Library and can't be deleted")
        case .userAccount: String(localized: "“\(name)” is a user account folder and can't be deleted")
        case .mountedVolume: String(localized: "“\(name)” is a mounted volume and can't be deleted")
        case .systemVolume: String(localized: "“\(name)” is a macOS system volume and can't be deleted")
        case .containsSystemFiles: String(localized: "“\(name)” contains macOS system files and can't be deleted")
        case .containsHomeFolder: String(localized: "“\(name)” contains your home folder and can't be deleted")
        }
    }

    static func isProtected(_ path: String) -> Bool { reason(for: path) != nil }

    private static func normalized(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath.lowercased()
        let dataVolume = DataVolume.mountPoint.lowercased()
        let p = (standardized.isInside(dataVolume) ? String(standardized.dropFirst(dataVolume.count)) : standardized)
            .withoutTrailingSlashes
        switch p {
        case "/private/tmp", "/private/etc", "/private/var": return String(p.dropFirst("/private".count))
        default: return p
        }
    }

    private static func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }
}
