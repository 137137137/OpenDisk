import Foundation

/// Identifies a filesystem entry, a virtual storage row or an unrecognized identifier.
///
/// Use `id` for navigation and row identity. Only `filePath` supplies a path for
/// filesystem operations. Virtual identifiers stay stable across language changes.
enum StorageLocation: Hashable, Codable, Sendable {
    case file(String)
    case purgeableSpace
    case systemPurgeable
    case hiddenSpace
    case otherVolume(String)
    case unreadableSpace
    case duplicateFiles
    case freeSpace
    case invalid(String)

    init(id: String) {
        switch id {
        case Self.purgeableSpace.id: self = .purgeableSpace
        case Self.systemPurgeable.id: self = .systemPurgeable
        case Self.hiddenSpace.id: self = .hiddenSpace
        case Self.unreadableSpace.id: self = .unreadableSpace
        case Self.duplicateFiles.id: self = .duplicateFiles
        case Self.freeSpace.id: self = .freeSpace
        default:
            if id.hasPrefix(Self.volumePrefix) {
                self = .otherVolume(String(id.dropFirst(Self.volumePrefix.count)))
            } else {
                self = id.hasPrefix("/") ? .file(id) : .invalid(id)
            }
        }
    }

    private static let volumePrefix = "opendisk:volume:"

    var id: String {
        switch self {
        case .file(let path), .invalid(let path): path
        case .purgeableSpace: "opendisk:purgeable"
        case .systemPurgeable: "opendisk:system-purgeable"
        case .hiddenSpace: "opendisk:hidden"
        case .otherVolume(let path): Self.volumePrefix + path
        case .unreadableSpace: "opendisk:unreadable"
        case .duplicateFiles: "opendisk:duplicates"
        case .freeSpace: "opendisk:free"
        }
    }

    var filePath: String? {
        guard case .file(let path) = self else { return nil }
        return path
    }

    var displayName: String {
        switch self {
        case .file(let path), .otherVolume(let path): (path as NSString).lastPathComponent
        case .purgeableSpace: String(localized: "Purgeable Space")
        case .systemPurgeable: String(localized: "Snapshots and System Files")
        case .hiddenSpace: String(localized: "Hidden Space")
        case .unreadableSpace: String(localized: "Unreadable and System Data")
        case .duplicateFiles: String(localized: "Duplicates")
        case .freeSpace: String(localized: "Free Space")
        case .invalid: ""
        }
    }

    var explanation: String? {
        self == .systemPurgeable ? String(localized: "macOS frees this when it needs space.") : nil
    }
}

enum FreeSpaceInfo {
    static let defaultsKey = "chart_show_free_space"
}

enum CleanableCacheCatalog {
    struct Location {
        let name: String
        let path: String
    }

    static let locations = locations(home: UserHome.path, environment: ProcessInfo.processInfo.environment)

    static func locations(home: String, environment: [String: String]) -> [Location] {
        func normalized(_ path: String) -> String {
            let expanded = path.hasPrefix("~/") ? home + path.dropFirst() : path
            let url = URL(fileURLWithPath: expanded, isDirectory: false).standardizedFileURL
            return DataVolume.removingMountPoint(from: url.path).lowercased()
        }

        let cache = environment["XDG_CACHE_HOME"] ?? home + "/.cache"
        let hubHome = environment["HF_HOME"] ?? cache + "/huggingface"
        let protected = [hubHome, environment["HF_TOKEN_PATH"]].compactMap { path -> String? in
            guard let path, !path.isEmpty else { return nil }
            return normalized(path)
        }

        let candidates = [
            Location(name: String(localized: "Homebrew Cache"), path: home + "/Library/Caches/Homebrew"),
            Location(name: String(localized: "npm Cache"), path: home + "/.npm/_cacache"),
            Location(name: String(localized: "Yarn Cache"), path: home + "/Library/Caches/Yarn"),
            Location(name: String(localized: "pnpm Store"), path: home + "/Library/pnpm/store"),
            Location(name: String(localized: "pip Cache"), path: home + "/Library/Caches/pip"),
            Location(name: String(localized: "Cargo Registry Cache"), path: home + "/.cargo/registry/cache"),
            Location(name: String(localized: "Go Build Cache"), path: home + "/Library/Caches/go-build"),
            Location(name: String(localized: "Go Module Cache"), path: home + "/go/pkg/mod/cache"),
            Location(name: String(localized: "Gradle Cache"), path: home + "/.gradle/caches"),
            Location(name: String(localized: "CocoaPods Cache"), path: home + "/Library/Caches/CocoaPods"),
            Location(name: String(localized: "Composer Cache"), path: home + "/.composer/cache"),
            Location(name: String(localized: "Xcode DerivedData"), path: home + "/Library/Developer/Xcode/DerivedData"),
            Location(name: String(localized: "Xcode iOS DeviceSupport"), path: home + "/Library/Developer/Xcode/iOS DeviceSupport"),
            Location(name: String(localized: "Playwright Browsers"), path: home + "/.cache/ms-playwright"),
            Location(name: String(localized: "Puppeteer Browsers"), path: home + "/.cache/puppeteer"),
            Location(name: String(localized: "Chrome Cache"), path: home + "/Library/Caches/Google/Chrome"),
            Location(name: String(localized: "Safari Cache"), path: home + "/Library/Caches/com.apple.Safari"),
            Location(name: String(localized: "PyTorch Hub Cache"), path: home + "/.cache/torch"),
            Location(name: String(localized: "User Logs"), path: home + "/Library/Logs"),
            Location(name: String(localized: "System Caches"), path: "/Library/Caches"),
        ]
        return candidates.filter { candidate in
            let directory = normalized(candidate.path)
            return !protected.contains { $0.isAtOrInside(directory) }
        }
    }
}
