import Foundation
import Observation
import OSLog

/// Keeps the active query and its exclusions across partial and final index builds.
///
/// A replacement search cancels the prior task before it can publish its results.
@MainActor
@Observable
final class SearchSession {
    enum State { case idle, waitingForIndex, searching, completed }

    private(set) var state: State = .idle
    private(set) var results = SearchIndex.Results.empty
    private(set) var resultsArePartial = false
    private(set) var version = 0
    private var query = ""
    private var scope: SearchScope = .all
    private var excludedPaths: Set<String> = []
    @ObservationIgnored private var index: SearchIndex?
    @ObservationIgnored private var indexIsPartial = false
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    var isRunning: Bool { state == .waitingForIndex || state == .searching }

    func reset() {
        buildTask?.cancel()
        buildTask = nil
        index = nil
        clearResults()
    }

    private func clearResults() {
        searchTask?.cancel()
        searchTask = nil
        results = .empty
        resultsArePartial = false
        state = .idle
        version &+= 1
    }

    func update(query: String, scope: SearchScope, excluding paths: Set<String>, snapshot: ScanResult?, partial: Bool) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query != self.query || scope != self.scope || query.isEmpty { clearResults() }
        self.query = query
        self.scope = scope
        excludedPaths = query.isEmpty ? [] : paths
        guard !query.isEmpty else { return }
        if index != nil {
            run()
        } else {
            state = .waitingForIndex
            if let snapshot, buildTask == nil {
                receive(snapshot.tree, partial: partial)
            }
        }
    }

    func receive(_ tree: FileTree, partial: Bool) {
        if partial && (query.isEmpty || index != nil || buildTask != nil) { return }
        buildTask?.cancel()
        searchTask?.cancel()
        searchTask = nil
        index = nil
        if !query.isEmpty { state = .waitingForIndex }
        buildTask = Task { [weak self] in
            do {
                let built = try await SearchIndex.build(tree: tree)
                guard let self, !Task.isCancelled else { return }
                self.index = built
                self.indexIsPartial = partial
                self.buildTask = nil
                self.run()
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                Diagnostics.search.error("Index creation failed, code \((error as NSError).code)")
                self.buildTask = nil
                self.clearResults()
            }
        }
    }

    private func run() {
        searchTask?.cancel()
        guard !query.isEmpty, let index else { return }
        state = .searching
        searchTask = Task { [weak self, query, scope, excludedPaths, indexIsPartial] in
            let results = await index.search(query: query, scope: scope, excluding: excludedPaths)
            guard let self, !Task.isCancelled else { return }
            self.results = results
            self.resultsArePartial = indexIsPartial
            self.state = .completed
            self.version &+= 1
            self.searchTask = nil
        }
    }
}
