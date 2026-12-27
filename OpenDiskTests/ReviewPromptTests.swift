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

    @Test func asksOnTheFirstCompletedScan() {
        let prompt = ReviewPrompt(defaults: makeDefaults(), version: "1.6.3")
        #expect(prompt.recordCompletedScan() == true)
        #expect(prompt.recordCompletedScan() == false)
    }

    @Test func asksOnlyOncePerVersion() {
        let defaults = makeDefaults()
        let prompt = ReviewPrompt(defaults: defaults, version: "1.6.2")
        #expect(prompt.recordCleanup(removedBytes: 2_000_000_000) == true)
        #expect(prompt.recordCleanup(removedBytes: 2_000_000_000) == false)
        for _ in 0..<5 { #expect(prompt.recordCompletedScan() == false) }
        let nextVersion = ReviewPrompt(defaults: defaults, version: "1.7")
        #expect(nextVersion.recordCleanup(removedBytes: 2_000_000_000) == true)
    }

    @Test func neverAsksWhileTurnedOff() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: ReviewPrompt.enabledKey)
        let prompt = ReviewPrompt(defaults: defaults, version: "1.6.6")
        #expect(prompt.recordCompletedScan() == false)
        #expect(prompt.recordCleanup(removedBytes: 2_000_000_000) == false)
        defaults.set(true, forKey: ReviewPrompt.enabledKey)
        #expect(prompt.recordCompletedScan() == true)
    }

    @Test func smallCleanupsDoNotAsk() {
        let prompt = ReviewPrompt(defaults: makeDefaults(), version: "1.6.2")
        #expect(prompt.recordCleanup(removedBytes: 0) == false)
        #expect(prompt.recordCleanup(removedBytes: ReviewPrompt.minimumRemovedBytes - 1) == false)
        #expect(prompt.recordCleanup(removedBytes: ReviewPrompt.minimumRemovedBytes) == true)
    }
}
