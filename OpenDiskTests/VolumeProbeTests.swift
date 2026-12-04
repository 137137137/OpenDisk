import Darwin
import Foundation
import Testing
@testable import OpenDisk

private final class StuckCall: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let entered = Mutex(false)

    var hasEntered: Bool { entered.withLock { $0 } }

    func block() {
        entered.withLock { $0 = true }
        semaphore.wait()
    }

    func waitUntilEntered() async {
        await waitUntil { hasEntered }
    }

    func release() {
        semaphore.signal()
    }
}

private final class SpawnCounter: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    var spawn: VolumeProbe.Spawn {
        { [self] body in
            count.withLock { $0 += 1 }
            VolumeProbe.spawnThread(body)
        }
    }
}

private func waitUntil(
    timeout: Duration = .seconds(5), _ condition: () -> Bool
) async {
    let deadline = ContinuousClock.now + timeout
    while !condition() && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("VolumeProbe")
struct VolumeProbeTests {
    @Test("returns the result of work that finishes in time")
    func returnsResult() async {
        let probe = VolumeProbe()
        let value = await probe.run("answer", timeout: .seconds(5)) { 42 }
        #expect(value == 42)
        await waitUntil { probe.pendingCallCount == 0 }
        #expect(probe.pendingCallCount == 0)
    }

    @Test("gives up on work that blocks and leaves the stuck thread behind")
    func timesOutOnBlockedWork() async {
        let probe = VolumeProbe()
        let stuck = StuckCall()
        let clock = ContinuousClock()
        let start = clock.now

        let value = await probe.run("stuck", timeout: .milliseconds(150)) { () -> Int in
            stuck.block()
            return 1
        }

        #expect(value == nil)
        #expect(clock.now - start < .seconds(3))
        #expect(probe.pendingCallCount == 1)

        stuck.release()
        await waitUntil { probe.pendingCallCount == 0 }
        #expect(probe.pendingCallCount == 0)
    }

    @Test("a timeout is told apart from work that returned nil")
    func optionalResultsKeepTimeoutsDistinct() async {
        let probe = VolumeProbe()
        let stuck = StuckCall()
        defer { stuck.release() }

        let finished: Int?? = await probe.run("nil-result", timeout: .seconds(5)) { nil as Int? }
        #expect(finished == .some(nil))

        let timedOut: Int?? = await probe.run("nil-timeout", timeout: .milliseconds(100)) { () -> Int? in
            stuck.block()
            return nil
        }
        #expect(timedOut == .none)
    }

    @Test("a key that is still stuck answers at once without starting another thread")
    func stuckKeyFailsFast() async {
        let counter = SpawnCounter()
        let probe = VolumeProbe(spawn: counter.spawn)
        let stuck = StuckCall()
        defer { stuck.release() }

        _ = await probe.run("volume:/Volumes/Tablet", timeout: .milliseconds(100)) { stuck.block() }

        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<20 {
            let value = await probe.run("volume:/Volumes/Tablet", timeout: .milliseconds(100)) { 7 }
            #expect(value == nil)
        }
        #expect(clock.now - start < .milliseconds(100))
        #expect(counter.value == 1)
    }

    @Test("a caller that joins a slow call gets its result")
    func joinsInFlightCall() async {
        let counter = SpawnCounter()
        let probe = VolumeProbe(spawn: counter.spawn)
        let stuck = StuckCall()

        async let first = probe.run("slow", timeout: .seconds(5)) { () -> String in
            stuck.block()
            return "done"
        }
        await stuck.waitUntilEntered()
        async let second = probe.run("slow", timeout: .seconds(5)) { "second copy" }
        try? await Task.sleep(for: .milliseconds(50))
        stuck.release()

        let results = await [first, second]
        #expect(results == ["done", "done"])
        #expect(counter.value == 1)
    }

    @Test("runs the work again once a stuck call finally returns")
    func recoversAfterStuckCallEnds() async {
        let counter = SpawnCounter()
        let probe = VolumeProbe(spawn: counter.spawn)
        let stuck = StuckCall()

        let first = await probe.run("share", timeout: .milliseconds(100)) { () -> Bool in
            stuck.block()
            return false
        }
        #expect(first == nil)

        stuck.release()
        await waitUntil { probe.pendingCallCount == 0 }

        let second = await probe.run("share", timeout: .seconds(5)) { true }
        #expect(second == true)
        #expect(counter.value == 2)
    }

    @Test("one stuck key doesn't hold up another")
    func keysAreIndependent() async {
        let probe = VolumeProbe()
        let stuck = StuckCall()
        defer { stuck.release() }

        async let blocked = probe.run("volume:/Volumes/Dead", timeout: .seconds(2)) { () -> Int in
            stuck.block()
            return 0
        }
        await stuck.waitUntilEntered()
        let clock = ContinuousClock()
        let start = clock.now
        let healthy = await probe.run("volume:/Volumes/Alive", timeout: .seconds(2)) { 5 }
        #expect(healthy == 5)
        #expect(clock.now - start < .seconds(1))
        stuck.release()
        _ = await blocked
    }

    @Test("cancelling the caller stops the wait right away")
    func cancellationStopsWaiting() async {
        let probe = VolumeProbe()
        let stuck = StuckCall()
        defer { stuck.release() }
        let clock = ContinuousClock()
        let start = clock.now

        let task = Task {
            await probe.run("cancel", timeout: .seconds(30)) { () -> Int in
                stuck.block()
                return 1
            }
        }
        await stuck.waitUntilEntered()
        task.cancel()
        let value = await task.value

        #expect(value == nil)
        #expect(clock.now - start < .seconds(5))
    }

    @Test("times out a real syscall that blocks in the kernel")
    func timesOutRealBlockingSyscall() async throws {
        // open() on a FIFO with no writer blocks in the kernel, like a read on a dead mount.
        let fifo = FileManager.default.temporaryDirectory
            .appendingPathComponent("VolumeProbeTests-\(UUID().uuidString).fifo").path
        try #require(mkfifo(fifo, 0o600) == 0)
        defer { unlink(fifo) }

        let probe = VolumeProbe()
        let clock = ContinuousClock()
        let start = clock.now
        let opened = await probe.run("fifo", timeout: .milliseconds(200)) { () -> Bool in
            let fd = open(fifo, O_RDONLY)
            if fd >= 0 { close(fd) }
            return fd >= 0
        }

        #expect(opened == nil)
        #expect(clock.now - start < .seconds(3))
        #expect(probe.pendingCallCount == 1)

        let writer = open(fifo, O_WRONLY | O_NONBLOCK)
        #expect(writer >= 0)
        await waitUntil { probe.pendingCallCount == 0 }
        if writer >= 0 { close(writer) }
        #expect(probe.pendingCallCount == 0)
    }
}

@Suite("Volume availability")
struct VolumeAvailabilityTests {
    @Test("a readable folder is available")
    func folderIsAvailable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VolumeAvailabilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(VolumeAvailability.check(path: root.path) == .available)
        try Data(count: 10).write(to: root.appendingPathComponent("a.bin"))
        #expect(VolumeAvailability.check(path: root.path) == .available)
        #expect(VolumeAvailability.check(path: "/") == .available)
    }

    @Test("a path that went away is unavailable")
    func missingPathIsUnavailable() {
        let path = "/Volumes/OpenDisk-missing-\(UUID().uuidString)"
        #expect(VolumeAvailability.check(path: path) == .unavailable(errno: ENOENT))
    }

    @Test("a file where a folder is expected is unavailable")
    func fileIsUnavailable() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("VolumeAvailabilityTests-\(UUID().uuidString).bin")
        try Data(count: 10).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(VolumeAvailability.check(path: file.path) == .unavailable(errno: ENOTDIR))
    }

    @Test("permission errors still count as an answer")
    func permissionErrorsAreAvailable() {
        #expect(VolumeAvailability.classify(EACCES) == .available)
        #expect(VolumeAvailability.classify(EPERM) == .available)
        #expect(VolumeAvailability.classify(ENOTCONN) == .unavailable(errno: ENOTCONN))
        #expect(VolumeAvailability.classify(ETIMEDOUT) == .unavailable(errno: ETIMEDOUT))
        #expect(VolumeAvailability.classify(EIO) == .unavailable(errno: EIO))
    }

    @Test("a check that hangs reports the location as not responding")
    func hangingCheckIsNotResponding() async {
        let probe = VolumeProbe()
        let stuck = StuckCall()
        defer { stuck.release() }
        let clock = ContinuousClock()
        let start = clock.now

        let availability = await probe.availability(
            ofPath: "/Volumes/Tablet", timeout: .milliseconds(150)
        ) { _ in
            stuck.block()
            return .available
        }

        #expect(availability == .notResponding)
        #expect(clock.now - start < .seconds(3))
    }

    @Test("the scan engine's check answers for a real folder")
    func scanEngineChecksRealFolder() async {
        let engine = ScanEngine()
        #expect(await engine.availability(of: NSTemporaryDirectory()) == .available)
        #expect(await engine.availability(of: "/Volumes/OpenDisk-missing-\(UUID().uuidString)")
            == .unavailable(errno: ENOENT))
    }

    @Test("the mount table lists the boot volume without waiting on any file system")
    func mountTableIncludesBootVolume() {
        #expect(VolumeAttributes.browsableMountPointsWithoutWaiting().contains("/"))
    }

    @Test("only locations on disk file systems are waited on without a time limit")
    func diskFileSystemsAreToldApartFromNetworkOnes() {
        let mounts = [
            VolumeAttributes.Mount(path: "/", fileSystem: "apfs", flags: 0),
            VolumeAttributes.Mount(path: "/Volumes/Backup", fileSystem: "exfat", flags: 0),
            VolumeAttributes.Mount(path: "/Volumes/Tablet", fileSystem: "macfuse", flags: UInt32(MNT_LOCAL)),
            VolumeAttributes.Mount(path: "/Volumes/Share", fileSystem: "smbfs", flags: 0),
        ]

        #expect(VolumeAttributes.isOnDiskFileSystem("/", mounts: mounts))
        #expect(VolumeAttributes.isOnDiskFileSystem("/Users/me/Documents", mounts: mounts))
        #expect(VolumeAttributes.isOnDiskFileSystem("/Volumes/Backup/Photos", mounts: mounts))
        #expect(!VolumeAttributes.isOnDiskFileSystem("/Volumes/Tablet", mounts: mounts))
        #expect(!VolumeAttributes.isOnDiskFileSystem("/Volumes/Share/Movies", mounts: mounts))
        #expect(!VolumeAttributes.isOnDiskFileSystem("/Volumes/Share", mounts: []))
        #expect(VolumeAttributes.isOnDiskFileSystemWithoutWaiting("/"))
    }

    @Test("a check with no time limit waits for a slow answer")
    func unlimitedCheckWaits() async {
        let probe = VolumeProbe()

        let availability = await probe.availability(ofPath: "/Users/me/Documents", timeout: nil) { _ in
            Thread.sleep(forTimeInterval: 0.3)
            return .available
        }

        #expect(availability == .available)
        #expect(probe.pendingCallCount == 0)
    }
}
