import Darwin
import Foundation
import Testing
@testable import OpenDisk

@Suite(.enabled(if: ProcessInfo.processInfo.environment["OPENDISK_SCAN_BENCHMARK"] != nil))
struct VolumeScanBenchmark {
    private struct Sample {
        let wall: Double
        let user: Double
        let kernel: Double
        let items: Int
        let bytes: Int64
    }

    private static func processTimes() throws -> (user: Double, kernel: Double) {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw POSIXError(.EIO) }
        return (
            Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6,
            Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        )
    }

    @Test
    func scan() async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = environment["OPENDISK_SCAN_BENCHMARK"] ?? "/"
        let runs = max(1, environment["OPENDISK_SCAN_RUNS"].flatMap(Int.init) ?? 2)
        let isVolume = VolumeAttributes.isVolumeRoot(path)
        let workers = environment["OPENDISK_SCAN_WORKERS"].flatMap(Int.init)
            ?? (isVolume ? TraversalScanner.volumeWorkerCount : TraversalScanner.subtreeWorkerCount)

        var devices: Set<dev_t> = []
        if let device = VolumeAttributes.deviceID(ofPath: path) { devices.insert(device) }
        if path == "/", let device = VolumeAttributes.deviceID(ofPath: DataVolume.mountPoint) {
            devices.insert(device)
        }

        var samples: [Sample] = []
        for _ in 0..<runs {
            let before = try Self.processTimes()
            let start = ContinuousClock.now
            var tree = await TraversalScanner.scan(
                path: path, rootName: path, allowedDevices: devices, workerCount: workers,
                metrics: ScanMetrics(), isCancelled: { false }
            )
            let elapsed = (ContinuousClock.now - start).components
            let after = try Self.processTimes()
            tree.rollUpDirectorySizes()
            samples.append(Sample(
                wall: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                user: after.user - before.user,
                kernel: after.kernel - before.kernel,
                items: tree.itemCount,
                bytes: tree.size(of: FileTree.rootID)
            ))
        }
        #expect(samples.allSatisfy { $0.items > 0 })

        var rows = [
            "## OpenDisk scan benchmark",
            "",
            "Path `\(path)`, \(workers) workers, \(ProcessInfo.processInfo.activeProcessorCount) cores.",
            "",
            "| Run | Wall (s) | Items | Items per second | µs per item | Kernel CPU (s) | App CPU (s) | Size (GB) |",
            "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
        ]
        for (index, sample) in samples.enumerated() {
            rows.append(String(
                format: "| %d | %.2f | %d | %.0f | %.2f | %.1f | %.1f | %.1f |",
                index + 1, sample.wall, sample.items, Double(sample.items) / sample.wall,
                sample.wall * 1e6 / Double(sample.items), sample.kernel, sample.user,
                Double(sample.bytes) / 1e9
            ))
        }
        let markdown = rows.joined(separator: "\n") + "\n"
        print(markdown)
        if let summary = environment["GITHUB_STEP_SUMMARY"] {
            try markdown.write(toFile: summary, atomically: false, encoding: .utf8)
        }
    }
}
