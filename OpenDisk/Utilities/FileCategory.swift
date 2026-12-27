import Foundation

enum TreemapColoring: String {
    case folder, kind

    static let defaultsKey = "treemap_coloring"
}

enum FileCategory: Int, CaseIterable, Sendable {
    case video, audio, image, document, code, archive, app, other, folder

    var name: String {
        switch self {
        case .video: String(localized: "Video")
        case .audio: String(localized: "Audio")
        case .image: String(localized: "Images")
        case .document: String(localized: "Documents")
        case .code: String(localized: "Code")
        case .archive: String(localized: "Archives")
        case .app: String(localized: "Apps")
        case .other: String(localized: "Other")
        case .folder: String(localized: "Folders")
        }
    }

    var color: UInt32 {
        switch self {
        case .video: 0xEE698E
        case .audio: 0xA47AE8
        case .image: 0x20B79D
        case .document: 0x4385EB
        case .code: 0x8AC54C
        case .archive: 0xFDA551
        case .app: 0x38B5D8
        case .other: 0x9A9AA2
        case .folder: 0x6F7682
        }
    }

    private static let extensions: [String: FileCategory] = {
        let groups: [(FileCategory, [String])] = [
            (.video, ["mp4", "mov", "m4v", "mkv", "avi", "webm", "wmv", "flv", "mpg", "mpeg", "mts", "m2ts", "braw", "prproj", "fcpbundle", "imovielibrary", "tvlibrary"]),
            (.audio, ["mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "ogg", "opus", "wma", "caf", "mid", "midi", "logicx", "band", "musiclibrary"]),
            (.image, ["jpg", "jpeg", "png", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp", "svg", "cr2", "cr3", "nef", "arw", "dng", "orf", "raf", "psd", "psb", "ai", "sketch", "fig", "icns", "photoslibrary", "photolibrary"]),
            (.document, ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf", "rtfd", "md", "epub", "mobi", "csv", "odt", "ods", "odp", "tex"]),
            (.code, ["swift", "m", "mm", "h", "c", "cc", "cpp", "hpp", "rs", "go", "py", "rb", "js", "mjs", "ts", "tsx", "jsx", "java", "kt", "cs", "php", "html", "css", "scss", "json", "xml", "yaml", "yml", "toml", "sh", "sql", "lua", "dart", "o", "a", "dylib", "so", "pyc", "class", "jar", "wasm", "xcodeproj", "xcworkspace", "framework", "xcframework", "db", "sqlite", "pack", "idx", "map", "lock"]),
            (.archive, ["zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "dmg", "iso", "img", "pkg", "xip", "sparseimage", "sparsebundle", "vmdk", "vdi", "qcow2", "vhd", "vhdx", "raw", "ipsw", "backup", "bak"]),
            (.app, ["app", "appex", "kext", "plugin", "bundle", "prefpane", "saver", "exe", "msi", "ipa", "apk"]),
        ]
        var table: [String: FileCategory] = [:]
        for (category, names) in groups {
            for name in names where table[name] == nil { table[name] = category }
        }
        return table
    }()

    static func of(name: String, isDirectory: Bool) -> FileCategory {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return isDirectory ? .folder : .other
        }
        let ext = name[name.index(after: dot)...].lowercased()
        return extensions[ext] ?? (isDirectory ? .folder : .other)
    }

    static func dominant(in item: ChartItem) -> FileCategory {
        let own = of(name: item.name, isDirectory: item.kind == .directory)
        guard item.kind == .directory, own == .folder, !item.children.isEmpty else { return own }
        var bytes = [Int64](repeating: 0, count: allCases.count)
        var listed: Int64 = 0
        for child in item.children {
            bytes[dominant(in: child).rawValue] += child.size
            listed += child.size
        }
        bytes[FileCategory.folder.rawValue] += max(0, item.size - listed)
        let best = bytes.indices.max { bytes[$0] < bytes[$1] } ?? FileCategory.folder.rawValue
        return FileCategory(rawValue: best) ?? .folder
    }
}
