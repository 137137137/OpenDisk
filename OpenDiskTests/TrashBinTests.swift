import Foundation
import Testing
@testable import OpenDisk

@Suite("Trash")
struct TrashBinTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TrashBinTests-" + UUID().uuidString)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Trash"), withIntermediateDirectories: true)
        return root
    }

    private func write(_ name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 1, count: 8192).write(to: url)
        return url
    }

    @Test("emptying removes files, folders and links but never a link's target")
    func emptiesItems() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appendingPathComponent("Trash")
        let outside = try write("outside", in: root)
        _ = try write("a", in: trash)
        _ = try write(".DS_Store", in: trash)
        let folder = trash.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try write("nested", in: folder)
        try FileManager.default.createSymbolicLink(at: trash.appendingPathComponent("link"), withDestinationURL: outside)

        let bin = TrashBin(directories: [trash.path])
        let contents = try #require(await bin.contents())
        #expect(contents.paths.count == 3)
        #expect(contents.bytes >= 16_384)
        let outcome = await bin.empty(contents)
        #expect(outcome.removedCount == 3)
        #expect(outcome.failures.isEmpty)
        #expect(FileManager.default.fileExists(atPath: outside.path))
        #expect(await bin.contents() == nil)
        #expect(await !bin.hasReadableItems())
    }

    @Test("items added after the confirmation stay in the Trash")
    func laterItemsSurvive() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appendingPathComponent("Trash")
        _ = try write("a", in: trash)
        let bin = TrashBin(directories: [trash.path])
        let contents = try #require(await bin.contents())
        let later = try write("b", in: trash)
        _ = await bin.empty(contents)
        #expect(FileManager.default.fileExists(atPath: later.path))
    }

    @Test("the external volume's Trash is found from the path alone")
    func trashLocations() {
        let home = TrashBin.homeDirectory
        #expect(TrashBin.forScan(of: "/").directories == [home])
        #expect(TrashBin.forScan(of: "/Users/me/Volumes").directories == [home])
        #expect(TrashBin.forScan(of: "/Volumes/USB/Work").directories == [home, "/Volumes/USB/.Trashes/\(getuid())"])
    }

    @Test("a path outside the Trash is refused")
    func refusesOutsidePaths() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try write("outside", in: root)
        let trash = root.appendingPathComponent("Trash").path
        let outcome = await TrashBin(directories: [trash]).empty(
            .init(paths: [outside.path, trash + "/../outside", trash], bytes: 0)
        )
        #expect(outcome.removedCount == 0)
        #expect(outcome.failures.count == 3)
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    @Test("a Trash folder that is a link is ignored")
    func refusesLinkedTrash() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let file = try write("a", in: target)
        let link = root.appendingPathComponent("Linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let bin = TrashBin(directories: [link.path])
        #expect(await bin.contents() == nil)
        let outcome = await bin.empty(.init(paths: [link.path + "/a"], bytes: 0))
        #expect(outcome.failures.count == 1)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("items that can't be removed are reported and the rest are still removed")
    func reportsFailures() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appendingPathComponent("Trash")
        let locked = try write("locked", in: trash)
        _ = try write("open", in: trash)
        var bin = TrashBin(directories: [trash.path])
        bin.remove = { url in
            if url.lastPathComponent == "locked" { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }
        let outcome = await bin.empty(try #require(await bin.contents()))
        #expect(outcome.removedCount == 1)
        #expect(outcome.failures.map(\.path) == [locked.path])
    }
}
