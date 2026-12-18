import Foundation
import Testing
@testable import OpenDisk

@Suite("Review prompt")
@MainActor
struct ReviewPromptTests {
    private func makeDefaults() -> UserDefaults {
        let name = "ReviewPromptTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func asksOnTheThirdCompletedScan() {
        let prompt = ReviewPrompt(defaults: makeDefaults(), version: "1.6.2")
        #expect(prompt.recordCompletedScan() == false)
        #expect(prompt.recordCompletedScan() == false)
        #expect(prompt.recordCompletedScan() == true)
    }

    @Test func asksOnlyOncePerVersion() {
        let defaults = makeDefaults()
        let prompt = ReviewPrompt(defaults: defaults, version: "1.6.2")
        #expect(prompt.recordCleanup(freedBytes: 2_000_000_000) == true)
        #expect(prompt.recordCleanup(freedBytes: 2_000_000_000) == false)
        for _ in 0..<5 { #expect(prompt.recordCompletedScan() == false) }
        let nextVersion = ReviewPrompt(defaults: defaults, version: "1.7")
        #expect(nextVersion.recordCleanup(freedBytes: 2_000_000_000) == true)
    }

    @Test func smallCleanupsDoNotAsk() {
        let prompt = ReviewPrompt(defaults: makeDefaults(), version: "1.6.2")
        #expect(prompt.recordCleanup(freedBytes: 0) == false)
        #expect(prompt.recordCleanup(freedBytes: ReviewPrompt.minimumFreedBytes - 1) == false)
        #expect(prompt.recordCleanup(freedBytes: ReviewPrompt.minimumFreedBytes) == true)
    }
}
