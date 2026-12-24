import Foundation

public enum SessionHarness: String, CaseIterable, Codable, Sendable {
    case claudeDesktop = "claude-desktop"
    case claudeCode = "claude-code"
    case codex = "codex"
    case kimi = "kimi"
    case cursor = "cursor"
    case goose = "goose"
    case openCode = "opencode"
    case antigravity = "antigravity"
    case qwen = "qwen"
    case gemini = "gemini"

    public var displayName: String {
        switch self {
        case .claudeDesktop: "Claude Desktop"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .kimi: "Kimi Code"
        case .cursor: "Cursor"
        case .goose: "Goose"
        case .openCode: "OpenCode"
        case .antigravity: "Antigravity"
        case .qwen: "Qwen"
        case .gemini: "Gemini"
        }
    }

    public var requiresUnarchivedOptIn: Bool {
        [.antigravity, .qwen, .gemini].contains(self)
    }

    public var supportsPruning: Bool {
        self != .codex && self != .antigravity
    }

    public static var archivedByDefault: [Self] {
        allCases.filter { !$0.requiresUnarchivedOptIn && $0.supportsPruning }
    }
}

public struct SessionQuery: Sendable {
    public let homeDirectory: URL
    public let now: Date
    public let olderThanDays: Int
    public let includeUnarchived: Bool
    public let harnesses: [SessionHarness]?

    public init(
        homeDirectory: URL,
        now: Date = Date(),
        olderThanDays: Int = 2,
        includeUnarchived: Bool = false,
        harnesses: [SessionHarness]? = nil
    ) {
        self.homeDirectory = homeDirectory.resolvingSymlinksInPath()
        self.now = now
        self.olderThanDays = olderThanDays
        self.includeUnarchived = includeUnarchived
        self.harnesses = harnesses
    }

    func includes(_ date: Date?) -> Bool {
        guard (0...3650).contains(olderThanDays), let date else { return false }
        return now.timeIntervalSince(date) > Double(olderThanDays) * 86_400
    }
}

public struct SessionPruneRequest: Codable, Hashable, Sendable {
    public let harness: SessionHarness
    public let homeDirectory: URL
    public let olderThanDays: Int
    public let sourcePath: String
    public let sessions: [SessionRecord]

    public init(
        harness: SessionHarness,
        homeDirectory: URL,
        olderThanDays: Int = 2,
        sourcePath: String = "",
        sessions: [SessionRecord] = []
    ) {
        self.harness = harness
        self.homeDirectory = homeDirectory
        self.olderThanDays = olderThanDays
        self.sourcePath = sourcePath
        self.sessions = sessions
    }

    func query(now: Date = Date()) -> SessionQuery {
        SessionQuery(
            homeDirectory: homeDirectory,
            now: now,
            olderThanDays: olderThanDays
        )
    }
}

public struct SessionScanFailure: Codable, Hashable, Sendable {
    public let harness: SessionHarness
    public let error: String
}

public struct SessionScanReport: Sendable {
    public let groups: [SessionGroup]
    public let failures: [SessionScanFailure]
}

public struct SessionRecord: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let modifiedAt: Date?
    public let sourcePath: String
    public let filePaths: [String]
    public let sizeBytes: Int64

    public init(
        id: String,
        title: String,
        modifiedAt: Date?,
        sourcePath: String,
        filePaths: [String] = [],
        sizeBytes: Int64 = 0
    ) {
        self.id = id
        self.title = title
        self.modifiedAt = modifiedAt
        self.sourcePath = sourcePath
        self.filePaths = filePaths
        self.sizeBytes = sizeBytes
    }
}

public struct SessionGroup: Identifiable, Codable, Hashable, Sendable {
    public let harness: SessionHarness
    public let sourcePath: String
    public let sessions: [SessionRecord]

    public init(harness: SessionHarness, sourcePath: String, sessions: [SessionRecord]) {
        self.harness = harness
        self.sourcePath = sourcePath
        self.sessions = sessions
    }

    public var id: String { harness.rawValue }
    public var totalBytes: Int64 { sessions.reduce(0) { $0 + $1.sizeBytes } }

    func pruneRequest(query: SessionQuery) -> SessionPruneRequest {
        SessionPruneRequest(
            harness: harness,
            homeDirectory: query.homeDirectory,
            olderThanDays: query.olderThanDays,
            sourcePath: sourcePath,
            sessions: sessions
        )
    }
}
