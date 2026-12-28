import Foundation
import Observation
import OSLog

/// Publishes progress and results for one duplicate search at a time.
///
/// Starting a new search cancels the previous task. Clearing or completing a search
/// advances its version so queued progress callbacks cannot overwrite newer state.
@MainActor
@Observable
final class DuplicateSession {
    private enum State {
        case idle
        case running(String, DuplicateSearchProgress)
        case completed(String, [DuplicateGroup])
    }

    private var state: State = .idle
    private(set) var version = 0
    @ObservationIgnored var onComplete: ((String, [DuplicateGroup]) -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var hidden: (path: String, groups: [DuplicateGroup])?

    var path: String? {
        switch state {
        case .idle: nil
        case .running(let path, _), .completed(let path, _): path
        }
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    var progress: DuplicateSearchProgress {
        if case .running(_, let progress) = state { return progress }
        return DuplicateSearchProgress()
    }

    var groups: [DuplicateGroup] {
        if case .completed(_, let groups) = state { return groups }
        return []
    }

    func start(tree: FileTree, node: FileTree.NodeID, path: String) {
        if let hidden, hidden.path == path {
            clear()
            state = .completed(path, hidden.groups)
            return
        }
        clear()
        state = .running(path, DuplicateSearchProgress())
        let version = version
        let onProgress: @Sendable (DuplicateSearchProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.version == version, self.isRunning else { return }
                self.state = .running(path, progress)
            }
        }
        task = Task { [weak self] in
            do {
                let candidates = try await inBackground { DuplicateFinder.candidates(in: tree, under: node) }
                let groups = try await DuplicateFinder.findDuplicates(among: candidates, onProgress: onProgress)
                guard let self, !Task.isCancelled, self.version == version else { return }
                self.state = .completed(path, groups)
                self.version &+= 1
                self.task = nil
                self.onComplete?(path, groups)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                Diagnostics.search.error("Duplicate search failed, code \((error as NSError).code)")
                self.clear()
            }
        }
    }

    func hide() {
        let shown: (path: String, groups: [DuplicateGroup])?
        if case .completed(let path, let groups) = state { shown = (path, groups) } else { shown = nil }
        clear()
        hidden = shown
    }

    func wait(for path: String) {
        clear()
        state = .running(path, DuplicateSearchProgress())
    }

    func clear() {
        task?.cancel()
        task = nil
        hidden = nil
        state = .idle
        version &+= 1
    }
}
