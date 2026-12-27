import Foundation
import Observation
import OSLog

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

    func update(query: String, scope: SearchScope, snapshot: ScanResult?, partial: Bool) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query != self.query || scope != self.scope || query.isEmpty { clearResults() }
        self.query = query
        self.scope = scope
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
        searchTask = Task { [weak self, query, scope, indexIsPartial] in
            let results = await index.search(query: query, scope: scope)
            guard let self, !Task.isCancelled else { return }
            self.results = results
            self.resultsArePartial = indexIsPartial
            self.state = .completed
            self.version &+= 1
            self.searchTask = nil
        }
    }
}
