import Foundation
import Testing
@testable import OpenDisk

private final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}

@Suite("DeviceMonitor with unresponsive volumes")
struct DeviceMonitorTests {
    private static let tablet = URL(fileURLWithPath: "/Volumes/Tablet")
    private static let backup = URL(fileURLWithPath: "/Volumes/Backup")

    private static func device(_ url: URL, name: String, total: Int64 = 1_000) -> DeviceInfo {
        DeviceInfo(
            name: name, icon: "externaldrive", path: url.path,
            totalBytes: total, availableBytes: total / 2
        )
    }

    private static func volumes(_ devices: [DeviceInfo]) -> [DeviceInfo] {
        devices.filter { $0.path != "/" }
    }

    @Test("a volume that stops answering stays listed as not responding and doesn't hold up the others")
    func hungVolumeIsMarked() async {
        let gate = Gate()
        defer { gate.open() }
        let previous = [Self.device(Self.tablet, name: "Galaxy Tab")]
        let clock = ContinuousClock()
        let start = clock.now

        let devices = await DeviceMonitor.currentDevices(
            previous: previous,
            probe: VolumeProbe(),
            timeout: .milliseconds(150),
            mountedVolumes: { [Self.backup, Self.tablet] },
            inspect: { url, _ in
                if url == Self.tablet { gate.wait() }
                return Self.device(url, name: url.lastPathComponent)
            },
            browsableMountPoints: { [] }
        )

        #expect(clock.now - start < .seconds(3))
        let volumes = Self.volumes(devices)
        #expect(volumes.map(\.path) == ["/Volumes/Backup", "/Volumes/Tablet"])
        #expect(volumes.map(\.isResponding) == [true, false])
        #expect(volumes.last?.name == "Galaxy Tab")
    }

    @Test("a hung volume seen for the first time is listed only if Finder would show it")
    func unknownHungVolumeUsesMountTable() async {
        let gate = Gate()
        defer { gate.open(); gate.open() }
        let hidden = URL(fileURLWithPath: "/Volumes/Hidden")

        let devices = await DeviceMonitor.currentDevices(
            previous: [],
            probe: VolumeProbe(),
            timeout: .milliseconds(150),
            mountedVolumes: { [hidden, Self.tablet] },
            inspect: { url, _ in
                gate.wait()
                return Self.device(url, name: url.lastPathComponent)
            },
            browsableMountPoints: { [Self.tablet.path] }
        )

        let volumes = Self.volumes(devices)
        #expect(volumes.map(\.path) == ["/Volumes/Tablet"])
        #expect(volumes.first?.name == "Tablet")
        #expect(volumes.first?.isResponding == false)
        #expect(volumes.first?.totalBytes == 0)
    }

    @Test("volumes that answer but aren't browsable are still skipped")
    func skipsVolumesInspectRejects() async {
        let devices = await DeviceMonitor.currentDevices(
            previous: [],
            probe: VolumeProbe(),
            timeout: .seconds(2),
            mountedVolumes: { [Self.backup, Self.tablet] },
            inspect: { url, _ in
                url == Self.backup ? nil : Self.device(url, name: "Tablet")
            },
            browsableMountPoints: { [Self.backup.path, Self.tablet.path] }
        )

        #expect(Self.volumes(devices).map(\.path) == ["/Volumes/Tablet"])
        #expect(Self.volumes(devices).map(\.isResponding) == [true])
    }

    @Test("keeps the last list when listing mounted volumes itself hangs")
    func hungMountListKeepsPreviousDevices() async {
        let gate = Gate()
        defer { gate.open() }
        let previous = [
            DeviceInfo(name: "Computer", icon: "desktopcomputer", path: "/", totalBytes: 10, availableBytes: 5),
            Self.device(Self.backup, name: "Backup"),
        ]

        let devices = await DeviceMonitor.currentDevices(
            previous: previous,
            probe: VolumeProbe(),
            timeout: .milliseconds(150),
            mountedVolumes: {
                gate.wait()
                return []
            },
            inspect: { url, _ in Self.device(url, name: "unused") },
            browsableMountPoints: { [] }
        )

        #expect(devices == previous)
    }

    @Test("a saved folder on a hung volume is kept, a deleted one is reported missing")
    func missingFoldersSkipsHungPaths() async {
        let gate = Gate()
        defer { gate.open() }
        let clock = ContinuousClock()
        let start = clock.now

        let missing = await DeviceMonitor.missingFolders(
            among: ["/Volumes/Tablet/DCIM", "/Users/me/Gone", "/Users/me/Projects"],
            probe: VolumeProbe(),
            timeout: .milliseconds(150),
            exists: { path in
                if path.hasPrefix("/Volumes/Tablet") { gate.wait() }
                return path != "/Users/me/Gone"
            }
        )

        #expect(missing == ["/Users/me/Gone"])
        #expect(clock.now - start < .seconds(3))
    }

    @Test("the real folder check finds existing folders and misses deleted ones")
    func realFolderCheck() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeviceMonitorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = root.appendingPathComponent("gone").path

        let missing = await DeviceMonitor.missingFolders(
            among: [root.path, gone], probe: VolumeProbe()
        )

        #expect(missing == [gone])
    }
}
