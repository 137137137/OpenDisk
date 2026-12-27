import Foundation

final class ProgressTracker: Sendable {
    private let state: Mutex<(progress: DuplicateSearchProgress, lastReport: UInt64)>
    private let onProgress: @Sendable (DuplicateSearchProgress) -> Void

    init(_ progress: DuplicateSearchProgress, onProgress: @escaping @Sendable (DuplicateSearchProgress) -> Void) {
        state = Mutex((progress, 0))
        self.onProgress = onProgress
    }

    func add(_ bytes: Int64) {
        state.withLock { $0.progress.bytesRead += bytes }
        report(force: false)
    }

    func setRemaining(_ bytes: Int64) {
        state.withLock { $0.progress.bytesToRead = $0.progress.bytesRead + bytes }
        report(force: true)
    }

    func report(force: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        let snapshot: DuplicateSearchProgress? = state.withLock {
            guard force || now &- $0.lastReport >= 100_000_000 else { return nil }
            $0.lastReport = now
            return $0.progress
        }
        if let snapshot { onProgress(snapshot) }
    }

    func finish() {
        state.withLock { $0.progress.bytesRead = $0.progress.bytesToRead }
        report(force: true)
    }
}
