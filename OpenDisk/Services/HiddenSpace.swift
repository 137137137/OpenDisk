import Darwin
import Foundation

struct HiddenSpace: Equatable, Sendable {
    typealias Measure = @Sendable (Request) async -> HiddenSpace?

    struct Request: Sendable {
        let rootPath: String
        let scannedBytes: Int64?
        let unreadableDirectories: Int
    }

    struct Volume: Equatable, Sendable {
        let path: String
        let usedBytes: Int64
    }

    let purgeableBytes: Int64
    let hiddenPurgeableBytes: Int64
    let volumes: [Volume]
    let unreadableBytes: Int64
    let unreadableDirectories: Int
    let snapshotCount: Int

    static let minimumBytes: Int64 = 100_000_000

    init(
        capacity: VolumeCapacity, scannedBytes: Int64?, volumes: [Volume],
        unreadableDirectories: Int, snapshotCount: Int
    ) {
        purgeableBytes = capacity.purgeable >= Self.minimumBytes ? capacity.purgeable : 0
        var remaining = scannedBytes.map { max(0, capacity.total - capacity.free - $0) } ?? 0
        var visible: [Volume] = []
        for volume in volumes.sorted(by: { $0.usedBytes > $1.usedBytes }) {
            let bytes = min(volume.usedBytes, remaining)
            guard bytes >= Self.minimumBytes else { continue }
            visible.append(Volume(path: volume.path, usedBytes: bytes))
            remaining -= bytes
        }
        self.volumes = visible
        let system = min(purgeableBytes, remaining)
        hiddenPurgeableBytes = system >= Self.minimumBytes ? system : 0
        remaining -= hiddenPurgeableBytes
        unreadableBytes = remaining >= Self.minimumBytes ? remaining : 0
        self.unreadableDirectories = unreadableDirectories
        self.snapshotCount = snapshotCount
    }

    var items: [FolderItem] {
        var items = volumes.map { volume in
            let location = StorageLocation.otherVolume(volume.path)
            var item = FolderItem(
                name: location.displayName, path: location.id, size: volume.usedBytes, isDirectory: false, itemCount: 0
            )
            item.detail = String(localized: "Another volume on this disk")
            return item
        }
        if let system = systemItem(bytes: hiddenPurgeableBytes) { items.append(system) }
        if unreadableBytes > 0 {
            var item = Self.item(.unreadableSpace, bytes: unreadableBytes)
            if unreadableDirectories > 0 {
                item.detail = String(localized: "Folders that couldn't be read: \(unreadableDirectories)")
            }
            items.append(item)
        }
        return items
    }

    var purgeableItem: FolderItem? { systemItem(bytes: purgeableBytes) }

    private func systemItem(bytes: Int64) -> FolderItem? {
        guard bytes > 0 else { return nil }
        var item = Self.item(.systemPurgeable, bytes: bytes)
        if snapshotCount > 0 { item.detail = String(localized: "Local snapshots: \(snapshotCount)") }
        return item
    }

    private static func item(_ location: StorageLocation, bytes: Int64) -> FolderItem {
        var item = FolderItem(
            name: location.displayName, path: location.id, size: bytes, isDirectory: false, itemCount: 0
        )
        item.sizeIsEstimate = true
        return item
    }

    private struct Usage: Sendable {
        let capacity: VolumeCapacity
        let volumes: [Volume]
    }

    static let measure: Measure = { request in
        let path = request.rootPath
        let probe = VolumeProbe.shared
        guard VolumeAttributes.isOnDiskFileSystemWithoutWaiting(path),
              let usage = await probe.run("hidden-space:" + path, timeout: VolumeProbe.timeout, { usage(ofVolumeAt: path) }),
              let usage else { return nil }
        var snapshotCount = 0
        if usage.capacity.purgeable > 0 {
            snapshotCount = await probe.run("snapshots:" + path, timeout: VolumeProbe.timeout) {
                localSnapshotCount(at: path)
            } ?? 0
        }
        return HiddenSpace(
            capacity: usage.capacity, scannedBytes: request.scannedBytes, volumes: usage.volumes,
            unreadableDirectories: request.unreadableDirectories, snapshotCount: snapshotCount
        )
    }

    private static func usage(ofVolumeAt path: String) -> Usage? {
        guard VolumeAttributes.isVolumeRoot(path),
              let capacity = DeviceMonitor.volumeCapacity(ofPath: path) else { return nil }
        let others = otherVolumes(sharing: path, mounts: VolumeAttributes.mountsWithoutWaiting())
        return Usage(capacity: capacity, volumes: others.compactMap { path in
            VolumeAttributes.usedBytes(ofVolumeAt: path).map { Volume(path: path, usedBytes: $0) }
        })
    }

    static func otherVolumes(sharing root: String, mounts: [VolumeAttributes.Mount]) -> [String] {
        guard let own = mounts.first(where: { $0.path == root }), own.fileSystem == "apfs",
              let container = containerName(ofDevice: own.device) else { return [] }
        return mounts.filter { mount in
            mount.path != root && mount.fileSystem == "apfs"
                && containerName(ofDevice: mount.device) == container
                && !(root == "/" && mount.path.isAtOrInside("/System/Volumes"))
        }.map(\.path)
    }

    static func containerName(ofDevice device: String) -> String? {
        guard device.hasPrefix("/dev/disk") else { return nil }
        let number = device.dropFirst("/dev/disk".count).prefix { $0.isASCII && $0.isNumber }
        return number.isEmpty ? nil : "disk" + number
    }

    private static func localSnapshotCount(at path: String) -> Int {
        guard !ScanAccess.isSandboxed else { return 0 }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        process.arguments = ["listlocalsnapshots", path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return 0 }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return 0 }
        return snapshotCount(in: String(decoding: data, as: UTF8.self))
    }

    static func snapshotCount(in output: String) -> Int {
        output.split(separator: "\n").count { $0.hasPrefix("com.apple.") }
    }
}
