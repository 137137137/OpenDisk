import CoreServices
import Foundation
import OSLog

enum FSEventsChangeJournal {
    struct Changes {
        var changedDirectories: [String] = []
        var subtreesToRescan: [String] = []

        var totalCount: Int { changedDirectories.count + subtreesToRescan.count }
    }

    private static let maxUsefulChanges = 40_000

    private final class Collector: @unchecked Sendable {
        var changedDirectories = Set<String>()
        var subtreesToRescan = Set<String>()
        var unreliable = false
        let rootPrefix: String
        let changeLimit = maxUsefulChanges

        var distinctCount: Int { changedDirectories.count + subtreesToRescan.count }

        private struct Waiter {
            var continuation: CheckedContinuation<Bool, Never>?
            var result: Bool?
        }
        private let waiter = Mutex(Waiter())

        init(rootPrefix: String) {
            self.rootPrefix = rootPrefix
        }

        func finish(completed: Bool) {
            let continuation = waiter.withLock { state -> CheckedContinuation<Bool, Never>? in
                guard state.result == nil else { return nil }
                state.result = completed
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(returning: completed)
        }

        var isFinished: Bool {
            waiter.withLock { $0.result != nil }
        }

        func install(_ continuation: CheckedContinuation<Bool, Never>) {
            let immediate = waiter.withLock { state -> Bool? in
                if let result = state.result { return result }
                state.continuation = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }

    /// Replays filesystem events under a root since the cached snapshot's event ID.
    ///
    /// - Returns: A change set with separate lists for directory updates and recursive rescans.
    ///   An empty set means replay finished with no relevant events. A `nil` result means
    ///   replay was cancelled, incomplete, or unreliable. Fall back to traversal if the scan
    ///   is still active.
    static func changes(
        since eventID: UInt64, under rootPath: String, timeout: TimeInterval
    ) async -> Changes? {
        let collector = Collector(rootPrefix: rootPath.directoryPrefix)

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(collector).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, eventCount, eventPaths, eventFlags, _ in
            guard let info else { return }
            let collector = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            guard !collector.isFinished else { return }
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths)
                .takeUnretainedValue() as? [String] ?? []

            for index in 0..<eventCount {
                let flags = eventFlags[index]

                if flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                    collector.finish(completed: true)
                    return
                }
                if flags & UInt32(
                    kFSEventStreamEventFlagEventIdsWrapped
                        | kFSEventStreamEventFlagUserDropped
                        | kFSEventStreamEventFlagKernelDropped
                        | kFSEventStreamEventFlagRootChanged
                ) != 0 {
                    collector.unreliable = true
                    collector.finish(completed: false)
                    return
                }

                guard index < paths.count else {
                    collector.unreliable = true
                    collector.finish(completed: false)
                    return
                }
                let path = paths[index]
                guard path.hasPrefix(collector.rootPrefix)
                        || path + "/" == collector.rootPrefix else { continue }

                let normalized = path.hasSuffix("/") && path.count > 1
                    ? String(path.dropLast()) : path
                if flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                    collector.subtreesToRescan.insert(normalized)
                } else {
                    collector.changedDirectories.insert(normalized)
                }
            }
            if collector.distinctCount > collector.changeLimit {
                collector.finish(completed: false)
            }
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [rootPath] as CFArray,
            eventID,
            0.05,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)
        ) else {
            Diagnostics.scanning.notice("Could not create the filesystem event stream")
            return nil
        }

        let queue = DispatchQueue(label: "OpenDisk.FSEventsChangeJournal", qos: .userInitiated)
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            Diagnostics.scanning.notice("Could not start the filesystem event stream")
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }

        let timeoutItem = DispatchWorkItem { collector.finish(completed: false) }
        let completed = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                collector.install(continuation)
                queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
            }
        } onCancel: {
            collector.finish(completed: false)
        }
        timeoutItem.cancel()

        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)

        let (directories, subtrees, unreliable) = queue.sync {
            (collector.changedDirectories, collector.subtreesToRescan, collector.unreliable)
        }

        guard !Task.isCancelled else { return nil }
        guard !unreliable else {
            Diagnostics.scanning.notice("Filesystem events were dropped or the volume changed")
            return nil
        }
        guard directories.count + subtrees.count <= maxUsefulChanges else {
            Diagnostics.scanning.debug("Filesystem change count exceeded the replay limit")
            return nil
        }
        guard completed else {
            Diagnostics.scanning.notice("Filesystem change replay exceeded its time budget")
            return nil
        }
        return Changes(
            changedDirectories: Self.sortedByDepth(directories),
            subtreesToRescan: Array(subtrees)
        )
    }

    static func sortedByDepth(_ directories: some Sequence<String>) -> [String] {
        let slash = UInt8(ascii: "/")
        return directories
            .map { path in (path: path, depth: path.utf8.reduce(0) { $1 == slash ? $0 + 1 : $0 }) }
            .sorted { $0.depth < $1.depth }
            .map(\.path)
    }

    static var currentEventID: UInt64 {
        FSEventsGetCurrentEventId()
    }
}
