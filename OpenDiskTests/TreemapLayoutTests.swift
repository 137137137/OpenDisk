import Foundation
import Testing
@testable import OpenDisk

@Suite("Treemap")
struct TreemapLayoutTests {
    private let size = CGSize(width: 400, height: 500)

    private func chart(_ sizes: [Int64], nested: Bool = false) throws -> ChartItem {
        var tree = FileTree(rootName: "/disk")
        for (index, bytes) in sizes.enumerated() {
            let name = "item\(index)"
            if nested {
                let folder = tree.addNode(name: name, parent: FileTree.rootID, size: 0, isDirectory: true)
                tree.addNode(name: "data", parent: folder, size: bytes, isDirectory: false)
            } else {
                tree.addNode(name: name, parent: FileTree.rootID, size: bytes, isDirectory: false)
            }
        }
        tree.rollUpDirectorySizes()
        return try ChartItem.build(from: tree, at: FileTree.rootID, name: "disk", path: "/disk")
    }

    @Test("Top-level tiles fill the available area in proportion to bytes", arguments: [
        CGSize(width: 264, height: 376), CGSize(width: 640, height: 300), CGSize(width: 400, height: 400)
    ])
    func proportions(_ bounds: CGSize) throws {
        let root = try chart([389, 234, 198, 120, 57, 2])
        for free: Int64? in [nil, 0, -5, 500] {
            let layout = TreemapLayout(root: root, in: bounds, freeBytes: free)
            let freeCount = (free ?? 0) > 0 ? 1 : 0
            #expect(layout.tiles.count == 6 + freeCount)
            #expect(layout.tiles.filter { $0.id == .freeSpace }.count == freeCount)
            for (i, tile) in layout.tiles.enumerated() {
                let ratio = tile.frame.width * tile.frame.height / (bounds.width * bounds.height)
                #expect(abs(ratio - Double(tile.bytes) / layout.total) < 1e-9)
                for other in layout.tiles.dropFirst(i + 1) {
                    let overlap = tile.frame.intersection(other.frame)
                    #expect(overlap.width * overlap.height < 1e-6)
                }
            }
        }
    }

    @Test("The header opens its folder and nested tiles target the deepest visible path")
    func nestedHits() throws {
        let layout = TreemapLayout(root: try chart([400, 300], nested: true), in: size)
        let folder = try #require(layout.tile(at: CGPoint(x: 40, y: 12)))
        #expect(folder.expanded)
        #expect(folder.file?.path == "/disk/item0")
        #expect(folder.file?.isDirectory == true)
        let file = try #require(layout.tile(at: CGPoint(x: 40, y: 40)))
        #expect(file.file?.path == "/disk/item0/data")
        #expect(file.file?.isDirectory == false)
        #expect(file.frame.minY >= TreemapLayout.header)
        #expect(folder.frame.contains(file.frame))
        #expect(file.branch == folder.branch)
        #expect(layout.tile(at: CGPoint(x: -1, y: 0)) == nil)
        #expect(layout.tiles.last?.file?.path == "/disk/item1/data")
    }

    @Test("Filtered bytes and free space never become drag targets")
    func virtualTiles() throws {
        let root = try chart([1_000_000] + Array(repeating: 1_000, count: 100))
        let layout = TreemapLayout(root: root, in: size, freeBytes: 100_000)
        let rest = try #require(layout.tiles.first { $0.id == .remainder("/disk") })
        #expect(rest.bytes == 100_000)
        #expect(rest.file == nil)
        #expect(layout.tiles.filter { $0.file != nil }.count == 1)
        let free = try #require(layout.tile(at: CGPoint(x: 50, y: 499)))
        #expect(free.id == .freeSpace)
        #expect(free.file == nil)
    }

    @Test("Empty scans, extreme sizes and collapsed bounds stay safe")
    func edgeCases() throws {
        let empty = try chart([])
        #expect(TreemapLayout(root: empty, in: size).tiles.isEmpty)
        let free = TreemapLayout(root: empty, in: size, freeBytes: 100)
        #expect(free.tiles.map(\.id) == [.freeSpace])
        let full = try chart([Int64.max])
        let halves = TreemapLayout(root: full, in: size, freeBytes: Int64.max)
        #expect(halves.tiles.first?.frame.height == 250)
        for width: CGFloat in [0, -1, .nan, .infinity] {
            #expect(TreemapLayout(root: full, in: CGSize(width: width, height: 60)).tiles.isEmpty)
        }
        let tiny = TreemapLayout(root: full, in: CGSize(width: 2, height: 60))
        #expect(tiny.tile(at: CGPoint(x: 1, y: 20)) == nil)
    }

    @Test("A dense scan preserves every byte even when all files fall below the display threshold")
    func denseScan() throws {
        let root = try chart(Array(repeating: 1024, count: 1_000))
        let layout = TreemapLayout(root: root, in: size)
        #expect(layout.tiles.map(\.id) == [.remainder("/disk")])
        #expect(layout.tiles.first?.bytes == 1_024_000)
        #expect(layout.tiles.first?.file == nil)
    }

    @Test("In-flight updates retarget from the current frame and hit testing follows the moving edge")
    func updates() throws {
        let first = TreemapLayout(root: try chart([600, 400]), in: size)
        let next = TreemapLayout(root: try chart([800, 200]), in: size, previous: first)
        #expect(next.transition(from: first, reduceMotion: false) == .resize)
        #expect(next.transition(from: first, reduceMotion: true) == .immediate)
        #expect(next.transition(from: next, reduceMotion: false) == .immediate)
        let mid = next.interpolated(from: first, progress: 0.5)
        #expect(mid.tiles[0].frame.maxY == 350)
        #expect(mid.tiles[0].frame.maxY == mid.tiles[1].frame.minY)
        let point = CGPoint(x: 40, y: 325)
        #expect(first.tile(at: point)?.id == .entry("/disk/item1"))
        #expect(mid.tile(at: point)?.id == .entry("/disk/item0"))
        let latest = TreemapLayout(root: try chart([900, 100]), in: size, previous: mid)
        #expect(latest.interpolated(from: mid, progress: 0).tiles.map(\.frame) == mid.tiles.map(\.frame))
        #expect(latest.interpolated(from: mid, progress: 1) == latest)
    }

    @Test("Reordering preserves folder colors and changing split directions never morphs unrelated tiles")
    func regrouping() throws {
        let first = TreemapLayout(root: try chart([600, 400]), in: size)
        let next = TreemapLayout(root: try chart([600, 900, 150]), in: size, previous: first)
        #expect(next.transition(from: first, reduceMotion: false) == .dissolve)
        #expect(next.transition(from: first, reduceMotion: true) == .immediate)
        #expect(next.interpolated(from: first, progress: 0.2) == next)
        #expect(next.tiles.map(\.branch) == [1, 0, 2])
        let rotated = TreemapLayout(root: try chart([600, 400]), in: CGSize(width: 600, height: 300))
        #expect(rotated.transition(from: first, reduceMotion: false) == .dissolve)
    }

    @Test("Capacity noise skips animation and dense maps avoid per-frame redraws")
    func animationBudget() throws {
        let root = try chart([3_000_000, 1_000_000])
        let first = TreemapLayout(root: root, in: size, freeBytes: 1_000_000)
        let next = TreemapLayout(root: root, in: size, freeBytes: 1_001_000)
        #expect(next.transition(from: first, reduceMotion: false) == .immediate)
        let dense = try chart(Array(repeating: 100, count: 500))
        let initial = TreemapLayout(root: dense, in: size, freeBytes: 10_000)
        let updated = TreemapLayout(root: dense, in: size, freeBytes: 11_000)
        #expect(updated.transition(from: initial, reduceMotion: false) == .dissolve)
    }
}
