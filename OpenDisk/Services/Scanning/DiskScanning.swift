import Foundation

struct ScanResult: Sendable {
    let rootPath: String
    let tree: FileTree
    var unreadableDirectories: Int = 0
}

struct PartialScanResult: Sendable {
    let sequence: Int
    let tree: FileTree
}

typealias PartialTreeProvider = @Sendable () -> FileTree

enum ScanEvent: Sendable {
    case progress(ScanProgress)
    case partial(PartialScanResult)
}

/// Supplies a final tree and optional intermediate snapshots for a scan session.
///
/// Intermediate snapshots are ordered by their sequence number within one request.
/// Callers must ignore events arriving after cancellation or completion.
protocol DiskScanning: Sendable {
    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult

    func focus(on path: String?)

    func availability(of path: String) async -> VolumeAvailability
}

extension DiskScanning {
    func focus(on path: String?) {}

    func availability(of path: String) async -> VolumeAvailability { .available }
}
