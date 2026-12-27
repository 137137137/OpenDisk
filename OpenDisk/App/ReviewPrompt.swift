import AppKit
import Foundation

@MainActor
struct ReviewPrompt {
    static let writeReviewURL = URL(string: "macappstore://apps.apple.com/app/id6793260558?action=write-review")!
    static let minimumRemovedBytes: Int64 = 500_000_000
    static let scansBeforeAsking = 1

    static var isAvailable: Bool {
        #if canImport(Sparkle)
        false
        #else
        true
        #endif
    }

    static let enabledKey = "review_prompt_enabled"
    private static let completedScansKey = "review_completed_scans"
    private static let promptedVersionKey = "review_prompted_version"

    private let defaults: UserDefaults
    private let version: String

    init(
        defaults: UserDefaults = .standard,
        version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    ) {
        self.defaults = defaults
        self.version = version
    }

    private var isEnabled: Bool {
        defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    private var alreadyAskedThisVersion: Bool {
        defaults.string(forKey: Self.promptedVersionKey) == version
    }

    func recordCompletedScan() -> Bool {
        let scans = defaults.integer(forKey: Self.completedScansKey) + 1
        defaults.set(scans, forKey: Self.completedScansKey)
        return claim(if: scans >= Self.scansBeforeAsking)
    }

    func recordCleanup(removedBytes: Int64) -> Bool {
        claim(if: removedBytes >= Self.minimumRemovedBytes)
    }

    private func claim(if due: Bool) -> Bool {
        guard due, isEnabled, !alreadyAskedThisVersion else { return false }
        defaults.set(version, forKey: Self.promptedVersionKey)
        return true
    }

    static func openWriteReview() {
        NSWorkspace.shared.open(writeReviewURL)
    }
}
