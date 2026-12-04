import AppKit
import Observation

@MainActor
@Observable
final class DeviceMonitor {
    private(set) var devices: [DeviceInfo] = []
    @ObservationIgnored private var volumeObservers: [NSObjectProtocol] = []

    private static let refreshInterval: Duration = .seconds(3)

    init() {
        Task { await refresh() }
        observeVolumeChanges()
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.refreshInterval)
                guard let self else { return }
                await self.refresh()
            }
        }
    }

    private func observeVolumeChanges() {
        let center = NSWorkspace.shared.notificationCenter
        let names = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
            NSWorkspace.didActivateApplicationNotification,
        ]
        volumeObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.refresh() }
                }
            }
        }
    }

    private(set) var missingFolders: Set<String> = []
    @ObservationIgnored private var watchedFolders: [String] = []

    func watchFolders(_ paths: [String]) {
        guard paths != watchedFolders else { return }
        watchedFolders = paths
        Task { await refresh() }
    }

    func refresh() async {
        let probe = VolumeProbe.shared
        let previous = devices
        let folders = watchedFolders
        async let current = Self.currentDevices(previous: previous, probe: probe)
        async let missing = Self.missingFolders(among: folders, probe: probe)
        let (newDevices, newMissing) = await (current, missing)
        if newDevices != devices { devices = newDevices }
        if newMissing != missingFolders { missingFolders = newMissing }
    }

    nonisolated static func currentDevices(
        previous: [DeviceInfo],
        probe: VolumeProbe,
        timeout: Duration = VolumeProbe.timeout,
        mountedVolumes: @escaping @Sendable () -> [URL] = { DeviceMonitor.mountedVolumes() },
        inspect: @escaping @Sendable (URL, dev_t?) -> DeviceInfo? = { DeviceMonitor.inspectVolume($0, bootDevice: $1) },
        browsableMountPoints: @Sendable () -> Set<String> = { VolumeAttributes.browsableMountPointsWithoutWaiting() }
    ) async -> [DeviceInfo] {
        var devices: [DeviceInfo] = []

        if let capacity = volumeCapacity(ofPath: "/") {
            devices.append(DeviceInfo(
                name: String(localized: "Computer"),
                icon: "desktopcomputer",
                path: "/",
                totalBytes: capacity.total,
                availableBytes: capacity.available
            ))
        }

        guard let volumeURLs = await probe.run(
            "mounted-volumes", timeout: timeout, mountedVolumes
        ) else {
            return previous.isEmpty ? devices : previous
        }

        let bootDevice = VolumeAttributes.deviceID(ofPath: "/")
        let results = await withTaskGroup(of: (Int, DeviceInfo??).self) { group in
            for (index, url) in volumeURLs.enumerated() {
                group.addTask {
                    let info = await probe.run("volume:" + url.path, timeout: timeout) {
                        inspect(url, bootDevice)
                    }
                    return (index, info)
                }
            }
            var results = [DeviceInfo??](repeating: nil, count: volumeURLs.count)
            for await (index, info) in group { results[index] = info }
            return results
        }

        var browsable: Set<String>?
        for (url, result) in zip(volumeURLs, results) {
            switch result {
            case .some(.some(let device)):
                devices.append(device)
            case .some(.none):
                continue
            case .none:
                let path = url.path
                if let known = previous.first(where: { $0.path == path }) {
                    devices.append(known.notResponding())
                } else {
                    if browsable == nil { browsable = browsableMountPoints() }
                    guard browsable?.contains(path) == true else { continue }
                    devices.append(DeviceInfo(
                        name: url.lastPathComponent, icon: "externaldrive", path: path,
                        totalBytes: 0, availableBytes: 0, isResponding: false
                    ))
                }
            }
        }

        return devices
    }

    nonisolated static func missingFolders(
        among paths: [String],
        probe: VolumeProbe,
        timeout: Duration = VolumeProbe.timeout,
        exists: @escaping @Sendable (String) -> Bool = { DeviceMonitor.folderExists($0) }
    ) async -> Set<String> {
        await withTaskGroup(of: String?.self) { group in
            for path in paths {
                group.addTask {
                    let found = await probe.run("folder:" + path, timeout: timeout) { exists(path) }
                    return found == false ? path : nil
                }
            }
            var missing = Set<String>()
            for await path in group { if let path { missing.insert(path) } }
            return missing
        }
    }

    private nonisolated static let volumeKeys: [URLResourceKey] = [
        .volumeIsBrowsableKey, .volumeIsLocalKey, .volumeNameKey,
        .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
    ]

    nonisolated static func mountedVolumes() -> [URL] {
        (FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: volumeKeys,
            options: [.skipHiddenVolumes]
        ) ?? []).sorted { $0.path < $1.path }
    }

    nonisolated static func inspectVolume(_ url: URL, bootDevice: dev_t?) -> DeviceInfo? {
        let path = url.path
        let values = try? url.resourceValues(forKeys: Set(volumeKeys))
        guard values?.volumeIsBrowsable == true,
              VolumeAttributes.deviceID(ofPath: path) != bootDevice,
              values?.volumeIsLocal == false || FileManager.default.isReadableFile(atPath: path),
              let capacity = volumeCapacity(ofPath: path) else {
            return nil
        }
        return DeviceInfo(
            name: values?.volumeName ?? url.lastPathComponent,
            icon: "externaldrive",
            path: path,
            totalBytes: capacity.total,
            availableBytes: capacity.available
        )
    }

    nonisolated static func folderExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    nonisolated static func volumeCapacity(ofPath path: String) -> VolumeCapacity? {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]), let total = values.volumeTotalCapacity {
            return VolumeCapacity(
                total: Int64(total),
                free: Int64(values.volumeAvailableCapacity ?? 0),
                availableForImportantUsage: values.volumeAvailableCapacityForImportantUsage
            )
        }

        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let total = attributes[.systemSize] as? Int64,
           let free = attributes[.systemFreeSize] as? Int64 {
            return VolumeCapacity(total: total, free: free)
        }
        return nil
    }
}
