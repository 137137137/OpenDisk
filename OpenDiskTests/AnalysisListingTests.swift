import Foundation
import Testing
@testable import OpenDisk

@Suite("Analysis presentation")
struct AnalysisListingTests {
    private let first = FolderItem(name: "b", path: "/test/b", size: 2048, isDirectory: false, itemCount: 0)
    private let last = FolderItem(name: "a", path: "/test/a", size: 1024, isDirectory: false, itemCount: 0)
    private let virtual = FolderItem(
        name: "Espace purgeable", path: StorageLocation.purgeableSpace.id, size: 1500, isDirectory: true, itemCount: 1
    )

    private func listing(
        sort: FileListSort = FileListSort(), collected: Set<String> = []
    ) throws -> AnalysisListing {
        let request = AnalysisListing.Request(
            path: "/test", mode: .directory, version: 1, sort: sort, collected: collected,
            metadataVersion: 0, showsKind: false
        )
        let cache = CollectedFile(path: "/test/cache", name: "Cache", size: 1500, isDirectory: true)
        return try AnalysisListing.prepare(
            request: request, items: [first, virtual, last], groups: [], caches: [cache], metadata: [:]
        )
    }

    @Test("virtual locations have stable identities independent of display language and never become file URLs")
    func typedLocations() throws {
        let list = try listing()
        #expect(virtual.location == .purgeableSpace)
        #expect(virtual.location.filePath == nil)
        #expect(StorageLocation.freeSpace.filePath == nil)
        #expect(CollectedFile(virtual).location == .purgeableSpace)
        #expect(list.urls.map(\.path) == [first.path, last.path])
        #expect(StorageLocation(id: "/test/::file").filePath == "/test/::file")
        #expect(StorageLocation(id: "relative").filePath == nil)
    }

    @Test("custom ordering and collection filtering update the displayed indices")
    func orderingAndFiltering() throws {
        let list = try listing(sort: FileListSort(field: .size, ascending: true))
        #expect(list.matches(path: "/test", mode: .directory, version: 1))
        #expect(!list.matches(path: "/test", mode: .directory, version: 2))
        #expect(list.items == [last, virtual, first])
        #expect(list.indices[first.path] == 2)
        let filtered = try listing(collected: [first.path, "/test/cache"])
        #expect(filtered.items == [last])
        #expect(filtered.maximumSize == last.size)
        #expect(filtered.indices[last.path] == 0)
    }

    @Test("selection skips virtual files but still permits keyboard focus")
    func selection() throws {
        let list = try listing()
        var selection = AnalysisSelection()
        selection.reset(focusing: first.path)
        selection.select(last, in: list, extending: true, toggling: false)
        #expect(selection.files(in: list).map(\.path) == [first.path, last.path])
        selection.select(first, in: list, extending: false, toggling: true)
        #expect(selection.paths == [last.path])
        #expect(selection.move(by: 1, extending: false, in: list) == virtual)
        #expect(selection.paths.isEmpty)
        #expect(selection.focused(in: list) == virtual)
        selection.selectAll(in: list)
        #expect(selection.paths == [first.path, last.path])
    }

    @Test("reversing Shift selection contracts the range and can cross its origin")
    func reverseSelection() throws {
        let middle = FolderItem(name: "c", path: "/test/c", size: 1536, isDirectory: false, itemCount: 0)
        let list = try AnalysisListing.prepare(
            request: #require(try listing().request), items: [first, middle, last], groups: [], caches: [], metadata: [:]
        )
        var selection = AnalysisSelection()
        selection.reset(focusing: middle.path)
        #expect(selection.move(by: 1, extending: true, in: list) == last)
        #expect(selection.paths == [middle.path, last.path])
        #expect(selection.move(by: -1, extending: true, in: list) == middle)
        #expect(selection.paths == [middle.path])
        #expect(selection.move(by: -1, extending: true, in: list) == first)
        #expect(selection.paths == [first.path, middle.path])
        #expect(selection.move(by: 1, extending: false, in: list) == middle)
        #expect(selection.paths == [middle.path])
    }

    @Test("extending across a virtual row keeps the original file selected")
    func extendAcrossVirtualEntry() throws {
        let list = try listing()
        var selection = AnalysisSelection()
        selection.reset(focusing: first.path)
        #expect(selection.move(by: 1, extending: true, in: list) == last)
        #expect(selection.paths == [first.path, last.path])
        #expect(selection.move(by: -1, extending: true, in: list) == first)
        #expect(selection.paths == [first.path])
    }

    @Test("background sorting checks the cancellation flag during comparisons")
    func cancelledBackgroundSort() {
        let cancellation = CancellationFlag()
        var comparisons = 0
        #expect(throws: CancellationError.self) {
            try Array(0..<10_000).sortedCheckingCancellation(check: cancellation.checkCancellation) { left, right in
                comparisons += 1
                cancellation.cancel()
                return left < right
            }
        }
        #expect(comparisons > 0 && comparisons < 10_000)
    }

    @Test("cancelled computations abandon indexing, chart construction and list sorting")
    func cancelledPreparation() async {
        let tree = FileTree(rootName: "/test")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) { try SearchIndex(tree: tree) }
            #expect(throws: CancellationError.self) {
                try ChartItem.build(from: tree, at: FileTree.rootID, name: "test", path: "/test")
            }
            #expect(throws: CancellationError.self) {
                try listing(sort: FileListSort(field: .name, ascending: true))
            }
        }
        await task.value
    }

    @Test("deselected and removed files cannot receive keyboard actions")
    func deselect() throws {
        let list = try listing()
        var selection = AnalysisSelection()
        selection.reset(focusing: first.path)
        selection.select(first, in: list, extending: false, toggling: true)
        #expect(selection.focused(in: list) == nil)
        selection.reset(focusing: virtual.path)
        selection.selectAll(in: list)
        #expect(selection.focused(in: list) == first)
        selection.select(first, in: list, extending: false, toggling: true)
        #expect(selection.focused(in: list) == last)
        selection.remove([CollectedFile(last)])
        #expect(selection.focused(in: list) == nil)
    }
}
