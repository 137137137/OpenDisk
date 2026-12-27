import Foundation

final class ScanFocus: Sendable {
    struct Snapshot: Equatable, Sendable {
        var version = 0
        var prefixes: [String] = []

        func contains(_ path: String) -> Bool {
            prefixes.contains { path.isAtOrInside($0) }
        }
    }

    private let state = Mutex(Snapshot())

    var snapshot: Snapshot { state.withLock { $0 } }

    func focus(on path: String?) {
        let prefixes: [String]
        if let path, path.hasPrefix("/"), path != "/" {
            let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
            prefixes = trimmed.isInside(DataVolume.mountPoint)
                ? [trimmed, DataVolume.removingMountPoint(from: trimmed)]
                : [trimmed, DataVolume.mountPoint + trimmed]
        } else {
            prefixes = []
        }
        state.withLock { snapshot in
            guard snapshot.prefixes != prefixes else { return }
            snapshot.prefixes = prefixes
            snapshot.version &+= 1
        }
    }
}
