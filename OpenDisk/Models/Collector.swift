import Foundation
import Observation
import OSLog

/// Stages filesystem targets for review and tracks undo history until disposal starts.
@MainActor
@Observable
final class Collector {
    private(set) var revision = 0
    private var targets = CollectedTargets()
    var items: [CollectedFile] { targets.list.map(\.file) }
    var isDeleting: Bool { deletionProgress != nil }
    private(set) var blockedNotice: String?
    private var noticeTask: Task<Void, Never>?
    private(set) var deletionProgress: DeletionProgress?
    private(set) var failureMessages: [String: String] = [:]

    private var discovered: [String: [CollectedFile]] = [:]
    private var restricted: [String: [String]] = [:]
    @ObservationIgnored private var lookups: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var knownSize: (@MainActor (String) -> Int64?)?
    @ObservationIgnored var duplicateGroups: (@MainActor () -> [DuplicateGroup])?

    struct RelatedSuggestion: Equatable {
        let files: [CollectedFile]
        let coveredCount: Int
        let restricted: [String]
        var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    struct DeletionProgress: Equatable {
        var disposal: Disposal
        var currentName: String
        var completed: Int
        var total: Int
        var processedBytes: Int64
    }

    typealias Disposal = FileDisposal.Method
    private let service: FileDisposal

    init(
        trasher: @escaping FileDisposal.Operation = FileDisposal().trash,
        remover: @escaping FileDisposal.Operation = FileDisposal().remove
    ) {
        service = FileDisposal(trash: trasher, remove: remover)
    }

    private var undoStack: [[CollectedTargets.Edit]] = []
    private static let maxUndo = 50

    var canUndo: Bool { !isDeleting && !undoStack.isEmpty }

    var isEmpty: Bool { targets.list.isEmpty }
    var count: Int { targets.list.count }
    var totalBytes: Int64 { targets.list.reduce(0) { $0 + $1.file.size } }
    var formattedTotal: String { ByteFormatter.formatFileSize(totalBytes) }

    @discardableResult
    func add(_ files: [CollectedFile]) -> Bool {
        let previous = revision
        recordingUndo { appendKeepingOneCopy(files) }
        return revision != previous
    }

    private func appendKeepingOneCopy(_ files: [CollectedFile]) {
        let groups = duplicateGroups?() ?? []
        guard !groups.isEmpty else {
            files.forEach { appendOne($0) }
            return
        }
        let requested = Dictionary(files.map { ($0.path, $0) }) { first, _ in first }
        var grouped = Set<String>()
        var keptRequestedCopy = false
        for group in groups {
            var wanted = group.files.filter { requested[$0.path] != nil }
            guard !wanted.isEmpty else { continue }
            grouped.formUnion(wanted.map(\.path))
            let spare = group.files.lazy
                .filter { [targets] file in
                    requested[file.path] == nil && !targets.contains(path: file.path)
                        && !targets.containsDirectory(above: file.path)
                }
                .compactMap(\.snapshot)
                .first(where: \.isCurrent)
            let kept: FileSnapshot
            if let spare {
                kept = spare
            } else if let index = wanted.firstIndex(where: { $0.snapshot?.isCurrent == true }),
                      let snapshot = wanted[index].snapshot {
                kept = snapshot
                wanted.remove(at: index)
                keptRequestedCopy = true
            } else {
                flagBlocked(FileDisposal.Failure.changed.localizedDescription)
                continue
            }
            for duplicate in wanted {
                guard let snapshot = duplicate.snapshot, let file = requested[duplicate.path] else { continue }
                appendOne(file, protection: .init(duplicate: snapshot, kept: kept))
            }
        }
        for file in files where !grouped.contains(file.path) { appendOne(file) }
        if keptRequestedCopy { flagBlocked(String(localized: "One copy of each duplicate was kept")) }
    }

    func add(_ file: CollectedFile) { add([file]) }

    /// Collects unchanged duplicates while protecting the selected copy through disposal.
    ///
    /// Collecting a containing folder later must retain the checks for every covered pair.
    func addDuplicates(in group: DuplicateGroup, keeping path: String) -> [CollectedFile] {
        guard let copy = group.files.first(where: { $0.path == path })?.snapshot,
              copy.path == path, copy.isCurrent,
              !targets.contains(path: path), !targets.containsParent(of: path) else {
            flagBlocked(FileDisposal.Failure.changed.localizedDescription)
            return []
        }

        var added: [CollectedFile] = []
        recordingUndo {
            for duplicate in group.files where duplicate.path != path {
                guard let snapshot = duplicate.snapshot else { continue }
                let file = CollectedFile(duplicate.folderItem)
                let count = targets.list.count
                appendOne(file, protection: .init(duplicate: snapshot, kept: copy))
                if targets.list.count > count { added.append(file) }
            }
        }
        return added
    }

    private func appendOne(_ file: CollectedFile, protection: FileDisposal.DuplicateProtection? = nil) {
        guard file.location.filePath != nil, !contains(path: file.path) else { return }
        if let message = ProtectedPaths.message(for: file.path, name: file.name) {
            flagBlocked(message)
            return
        }
        guard !targets.containsDirectory(above: file.path) else { return }
        if targets.keeps(file) {
            flagBlocked(FileDisposal.Failure.invalid.localizedDescription)
            return
        }
        if isDeleting && file.isDirectory && targets.containsDescendant(of: file.path) {
            return
        }
        do {
            var target = try FileDisposal.Target(file, protection: protection)
            if file.isDirectory {
                for child in targets.removeDescendants(of: file.path) { target.inheritProtections(from: child) }
            }
            targets.append(target)
        } catch {
            Diagnostics.files.error("Collection validation failed for \(file.path, privacy: .private), code \((error as NSError).code)")
            if (error as? POSIXError)?.code != .ENOENT { flagBlocked(error.localizedDescription) }
        }
    }

    private func flagBlocked(_ message: String) {
        blockedNotice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.blockedNotice = nil
        }
    }

    func remove(_ file: CollectedFile) { removeAll([file.path]) }

    func clear() {
        guard !isDeleting else { return }
        recordingUndo { targets.removeAll() }
    }

    func removeAll(_ paths: Set<String>) {
        guard !isDeleting else { return }
        recordingUndo {
            targets.removeAll { paths.contains($0.file.path) || $0.file.relatedApp.map(paths.contains) == true }
        }
    }

    private func recordingUndo(_ change: () -> Void) {
        targets.beginRecording()
        change()
        let edits = targets.endRecording()
        guard !edits.isEmpty else { return }
        collectionDidChange()
        guard !isDeleting else { return }
        undoStack.append(edits)
        if undoStack.count > Self.maxUndo { undoStack.removeFirst() }
    }

    func undo() {
        guard canUndo, let previous = undoStack.popLast() else { return }
        targets.revert(previous)
        collectionDidChange()
    }

    private func collectionDidChange() {
        revision &+= 1
        if !failureMessages.isEmpty {
            let remaining = pathSet
            failureMessages = failureMessages.filter { remaining.contains($0.key) }
        }
        refreshRelatedFiles()
    }

    var relatedSuggestions: [String: RelatedSuggestion] {
        guard !discovered.isEmpty else { return [:] }
        let paths = pathSet
        let directories = items.filter(\.isDirectory).map { $0.path + "/" }
        var suggestions: [String: RelatedSuggestion] = [:]
        for app in items where app.isApp {
            guard let found = discovered[app.path] else { continue }
            let pending = found.filter { !paths.contains($0.path) }
            let files = pending.filter { file in !directories.contains { file.path.hasPrefix($0) } }
            guard !files.isEmpty else { continue }
            suggestions[app.path] = RelatedSuggestion(
                files: files,
                coveredCount: pending.count - files.count,
                restricted: restricted[app.path] ?? []
            )
        }
        return suggestions
    }

    func addRelatedFiles(for appPath: String) {
        guard !isDeleting, let suggestion = relatedSuggestions[appPath] else { return }
        recordingUndo { suggestion.files.forEach(insertRelated) }
    }

    var includesAppData: Bool { items.contains { $0.relatedKind?.mayHoldUserData == true } }

    private func insertRelated(_ file: CollectedFile) {
        guard let app = file.relatedApp, !contains(path: file.path) else { return }
        appendOne(file)
        guard targets.list.last?.file.path == file.path,
              let appIndex = targets.list.firstIndex(where: { $0.file.path == app }) else { return }
        let added = targets.removeLast()
        var index = appIndex + 1
        while index < targets.list.count, targets.list[index].file.relatedApp == app { index += 1 }
        targets.insert(added, at: index)
    }

    private func refreshRelatedFiles() {
        let apps = targets.list.lazy.map(\.file).filter(\.isApp)
        let active = Set(apps.map(\.path))
        for path in lookups.keys where !active.contains(path) {
            lookups.removeValue(forKey: path)?.cancel()
        }
        discovered = discovered.filter { active.contains($0.key) }
        restricted = restricted.filter { active.contains($0.key) }
        for app in apps where discovered[app.path] == nil && lookups[app.path] == nil {
            let appPath = app.path
            lookups[appPath] = Task { [weak self] in
                guard let discovery = try? await inBackground({ RelatedFiles.discover(appAt: appPath) }),
                      let self, !Task.isCancelled else { return }
                let files = await self.sizedFiles(for: discovery.candidates, appPath: appPath)
                guard !Task.isCancelled else { return }
                self.restricted[appPath] = discovery.restricted
                self.discovered[appPath] = files
                self.lookups[appPath] = nil
            }
        }
    }

    private func sizedFiles(for candidates: [RelatedFiles.Candidate], appPath: String) async -> [CollectedFile] {
        guard !candidates.isEmpty else { return [] }
        var sizes: [String: Int64] = [:]
        if let knownSize {
            for candidate in candidates { sizes[candidate.path] = knownSize(candidate.path) }
        }
        let missing = candidates.map(\.path).filter { sizes[$0] == nil }
        if !missing.isEmpty {
            let measured = await RelatedFiles.measure(missing)
            sizes.merge(measured) { $1 }
        }
        return candidates.map { candidate in
            CollectedFile(
                path: candidate.path,
                name: (candidate.path as NSString).lastPathComponent,
                size: sizes[candidate.path] ?? 0,
                isDirectory: candidate.isDirectory,
                relatedKind: candidate.kind,
                relatedApp: appPath
            )
        }
    }

    func contains(path: String) -> Bool { targets.contains(path: path) }

    @ObservationIgnored private var cachedPaths: (changes: Int, paths: Set<String>)?

    var pathSet: Set<String> {
        let changes = targets.changes
        if let cachedPaths, cachedPaths.changes == changes { return cachedPaths.paths }
        let paths = Set(targets.list.lazy.map(\.file.path))
        cachedPaths = (changes, paths)
        return paths
    }

    struct Failure: Sendable { let path: String; let error: String }
    struct Result: Sendable {
        let disposal: Disposal
        let processedBytes: Int64
        let processedCount: Int
        let failures: [Failure]

        var removedBytes: Int64 { disposal == .delete ? processedBytes : 0 }
        var trashedBytes: Int64 { disposal == .trash ? processedBytes : 0 }
    }

    private func cancelled(_ batch: ArraySlice<FileDisposal.Target>) -> [Failure] {
        let message = CocoaError(.userCancelled).localizedDescription
        return batch.map { Failure(path: $0.file.path, error: message) }
    }

    /// Processes the confirmed batch only if its revision still matches the collection.
    ///
    /// Returns `nil` if the confirmation is stale or the batch cannot start.
    /// Failed targets and items added during processing remain available for review.
    func deleteAll(_ disposal: Disposal, confirmedAt revision: Int) async -> Result? {
        guard revision == self.revision, !isDeleting, !isEmpty, !Task.isCancelled else { return nil }
        return await deleteAll(disposal)
    }

    func deleteAll(_ disposal: Disposal) async -> Result {
        guard !isDeleting else {
            return Result(disposal: disposal, processedBytes: 0, processedCount: 0, failures: [])
        }
        if Task.isCancelled {
            return Result(disposal: disposal, processedBytes: 0, processedCount: 0, failures: cancelled(targets.list[...]))
        }
        revision &+= 1
        let batch = targets.list
        undoStack.removeAll()
        var processedBytes: Int64 = 0
        var succeeded = Set<String>()
        var failures: [Failure] = []
        var changed = false
        for (index, target) in batch.enumerated() {
            guard !Task.isCancelled else {
                failures += cancelled(batch[index...])
                break
            }
            let file = target.file
            deletionProgress = DeletionProgress(
                disposal: disposal, currentName: file.name, completed: index, total: batch.count,
                processedBytes: processedBytes
            )
            do {
                try await service.dispose(target, using: disposal)
                processedBytes += file.size
                succeeded.insert(file.path)
            } catch is CancellationError {
                failures += cancelled(batch[index...])
                break
            } catch {
                Diagnostics.files.error("Disposal failed for \(file.path, privacy: .private), code \((error as NSError).code)")
                if case FileDisposal.Failure.changed = error { changed = true }
                failures.append(Failure(path: file.path, error: error.localizedDescription))
            }
        }

        targets.removeAll { succeeded.contains($0.file.path) }
        failureMessages = Dictionary(uniqueKeysWithValues: failures.map { ($0.path, $0.error) })
        refreshRelatedFiles()
        deletionProgress = nil
        if changed { flagBlocked(FileDisposal.Failure.changed.localizedDescription) }
        return Result(disposal: disposal, processedBytes: processedBytes, processedCount: succeeded.count, failures: failures)
    }
}
