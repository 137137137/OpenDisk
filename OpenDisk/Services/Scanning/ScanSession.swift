import Foundation
import Observation
import OSLog

/// Owns one scan request from access preparation through its final progress update.
///
/// A generation rejects callbacks from previous requests. Sequence numbers reject
/// out-of-order partial trees within the current request.
@MainActor
@Observable
final class ScanSession {
    enum State: Equatable {
        case idle, checkingAvailability, permissionRequired, scanning, completed, cancelled
        case unavailable(VolumeAvailability)
    }

    enum Update {
        case started
        case partial(FileTree)
        case finished(ScanResult)
        case failed, cancelled
    }

    private(set) var state: State = .idle
    private(set) var progress = ScanProgress(scannedBytes: 0, itemsScanned: 0)
    private(set) var startDate: Date?
    private(set) var duration: TimeInterval = 0
    private(set) var hasExclusions = false
    private let scanner: any DiskScanning
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var partialSequence: Int?

    init(scanner: any DiskScanning) {
        self.scanner = scanner
    }

    var unavailability: VolumeAvailability? {
        guard case .unavailable(let reason) = state else { return nil }
        return reason
    }

    func focus(on path: String?) {
        if state == .scanning { scanner.focus(on: path) }
    }

    /// Invalidates the request before cancelling its task, including a pending availability check.
    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
        if state == .checkingAvailability || state == .scanning {
            state = .cancelled
            startDate = nil
        }
    }

    func start(
        path: String, prepare: @escaping @MainActor () async -> Bool,
        update: @escaping @MainActor (Update) -> Void
    ) -> Task<Void, Never> {
        cancel()
        let generation = generation
        state = .checkingAvailability
        startDate = nil
        duration = 0
        hasExclusions = false
        progress = ScanProgress(scannedBytes: 0, itemsScanned: 0)
        partialSequence = nil
        let request = Task { [weak self, scanner] in
            guard let self else { return }
            defer {
                if self.generation == generation {
                    self.task = nil
                    if Task.isCancelled {
                        Diagnostics.scanning.debug("Scan request cancelled by its caller")
                        self.state = .cancelled
                        self.startDate = nil
                        update(.cancelled)
                    }
                }
            }
            guard !Task.isCancelled else { return }
            let granted = await prepare()
            guard !Task.isCancelled, self.generation == generation else { return }
            guard granted else {
                Diagnostics.scanning.error("Access grant unavailable for \(path, privacy: .private)")
                self.state = .unavailable(.unavailable(errno: EACCES))
                update(.failed)
                return
            }
            if !ScanAccess.isSandboxed && path == "/" {
                let fullAccess = try? await inBackground { FullDiskAccess.isGranted }
                guard !Task.isCancelled, self.generation == generation else { return }
                guard fullAccess == true else {
                    self.state = .permissionRequired
                    update(.failed)
                    return
                }
            }
            let availability = await scanner.availability(of: path)
            guard !Task.isCancelled, self.generation == generation else { return }
            guard availability.isAvailable else {
                Diagnostics.scanning.notice("Volume check failed for \(path, privacy: .private), reason \(String(describing: availability), privacy: .public)")
                self.state = .unavailable(availability)
                update(.failed)
                return
            }
            self.state = .scanning
            self.hasExclusions = !ScanExclusions.stored().isEmpty
            let start = Date()
            self.startDate = start
            scanner.focus(on: nil)
            update(.started)
            let result = await scanner.scan(path: path) { [weak self] event in
                Task { @MainActor in
                    guard let self, self.generation == generation, self.task?.isCancelled == false, self.state == .scanning else { return }
                    switch event {
                    case .progress(let progress):
                        self.progress = progress
                    case .partial(let partial):
                        if let last = self.partialSequence, partial.sequence <= last { return }
                        self.partialSequence = partial.sequence
                        update(.partial(partial.tree))
                    }
                }
            }
            guard !Task.isCancelled, self.generation == generation else { return }
            self.progress = ScanProgress(
                scannedBytes: result.tree.size(of: FileTree.rootID),
                itemsScanned: result.tree.itemCount
            )
            self.duration = Date().timeIntervalSince(start)
            self.startDate = nil
            if result.unreadableDirectories > 0 {
                Diagnostics.scanning.notice("Scan completed with \(result.unreadableDirectories) unreadable directories")
            }
            self.state = .completed
            update(.finished(result))
        }
        task = request
        return request
    }
}
