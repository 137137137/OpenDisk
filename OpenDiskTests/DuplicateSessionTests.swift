import Foundation
import Testing
@testable import OpenDisk

@MainActor
@Suite("Duplicate session", .serialized)
struct DuplicateSessionTests {
    private func withScannedCopies(_ body: (FileTree, String) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DuplicateSessionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 2 << 20)
        try bytes.write(to: root.appendingPathComponent("one.bin"))
        try bytes.write(to: root.appendingPathComponent("two.bin"))
        let tree = await TraversalScanner.scan(
            path: root.path, rootName: root.path, metrics: ScanMetrics(), isCancelled: { false }
        )
        try await body(tree, root.path)
    }

    private func finish(_ session: DuplicateSession) async throws {
        for _ in 0..<400 where session.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!session.isRunning)
    }

    @Test("hidden results come back at once for the same folder and are forgotten when cleared")
    func hiddenResultsAreReused() async throws {
        try await withScannedCopies { tree, path in
            let session = DuplicateSession()
            session.start(tree: tree, node: FileTree.rootID, path: path)
            try await finish(session)
            let found = session.groups
            #expect(found.count == 1)

            session.hide()
            #expect(session.path == nil)
            session.start(tree: tree, node: FileTree.rootID, path: path)
            #expect(!session.isRunning)
            #expect(session.groups == found)

            session.hide()
            session.clear()
            session.start(tree: tree, node: FileTree.rootID, path: path)
            #expect(session.isRunning)
            session.clear()
        }
    }

    @Test("waiting keeps the view open without results")
    func waitingShowsProgress() {
        let session = DuplicateSession()
        session.wait(for: "/tmp/example")
        #expect(session.path == "/tmp/example")
        #expect(session.isRunning)
        #expect(session.groups.isEmpty)
    }
}
