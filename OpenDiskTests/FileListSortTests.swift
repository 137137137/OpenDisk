import Foundation
import Testing
@testable import OpenDisk

@Suite("File list sorting")
@MainActor
struct FileListSortTests {
    private let small = FolderItem(name: "b.txt", path: "/t/b.txt", size: 10, isDirectory: false, itemCount: 0)
    private let large = FolderItem(name: "a.zip", path: "/t/a.zip", size: 900, isDirectory: false, itemCount: 0)
    private let medium = FolderItem(name: "c", path: "/t/c", size: 500, isDirectory: true, itemCount: 3)

    private func metadata(
        modified: [String: Date] = [:],
        owners: [String: String] = [:]
    ) -> (String) -> FileMetadata? {
        { path in
            FileMetadata(
                modificationDate: modified[path],
                creationDate: nil,
                lastOpenedDate: nil,
                posixPermissions: nil,
                ownerName: owners[path]
            )
        }
    }

    @Test("starts sorted by size, largest first")
    func defaultSort() throws {
        let sorted = try FileListSort().sorted([small, large, medium]) { _ in nil }
        #expect(sorted.map(\.name) == ["a.zip", "c", "b.txt"])
    }

    @Test("selecting a column picks its natural direction, selecting it again reverses")
    func selecting() {
        var sort = FileListSort()
        sort.select(.name)
        #expect(sort == FileListSort(field: .name, ascending: true))
        sort.select(.column(.modified))
        #expect(sort == FileListSort(field: .column(.modified), ascending: false))
        sort.select(.column(.modified))
        #expect(sort.ascending)
    }

    @Test("dates sort newest first and items without a date go last")
    func dates() throws {
        let modified = [
            small.path: Date(timeIntervalSince1970: 100),
            large.path: Date(timeIntervalSince1970: 300),
        ]
        var sort = FileListSort(field: .column(.modified), ascending: false)
        let newestFirst = try sort.sorted([medium, small, large], metadata: metadata(modified: modified))
        #expect(newestFirst.map(\.name) == ["a.zip", "b.txt", "c"])

        sort.ascending = true
        let oldestFirst = try sort.sorted([medium, small, large], metadata: metadata(modified: modified))
        #expect(oldestFirst.map(\.name) == ["b.txt", "a.zip", "c"])
    }

    @Test("owners sort A to Z and items without an owner go last")
    func owners() throws {
        let owners = [small.path: "root", large.path: "alice"]
        var sort = FileListSort()
        sort.select(.column(.owner))
        #expect(sort.ascending)
        let aToZ = try sort.sorted([medium, small, large], metadata: metadata(owners: owners))
        #expect(aToZ.map(\.name) == ["a.zip", "b.txt", "c"])

        sort.select(.column(.owner))
        let zToA = try sort.sorted([medium, small, large], metadata: metadata(owners: owners))
        #expect(zToA.map(\.name) == ["b.txt", "a.zip", "c"])
    }

    @Test("cancelling a metadata sort stops reading keys", arguments: [FileListColumn.owner, .modified])
    func cancelledMetadataSort(_ column: FileListColumn) async {
        let items = [small, medium, large]
        let task = Task {
            var reads = 0
            let sort = FileListSort(field: .column(column))
            #expect(throws: CancellationError.self) {
                try sort.sorted(items) { _ in
                    reads += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return nil
                }
            }
            #expect(reads == 1)
        }
        await task.value
    }

    @Test("sorting by a hidden column falls back to size")
    func hiddenColumn() {
        let sort = FileListSort(field: .column(.created), ascending: true)
        #expect(sort.resolved(visibleColumns: [.kind, .modified]) == FileListSort())
        #expect(sort.resolved(visibleColumns: [.created]) == sort)
        #expect(FileListSort(field: .name).resolved(visibleColumns: []).field == .name)
    }

    @Test("kind sorting matches comparing the kind labels directly", arguments: [true, false])
    func kindOrder(ascending: Bool) throws {
        let names = ["a.zip", "b.txt", "c.png", "d.zip", "e", "f.txt", "g.pdf", "h.PNG", "i.swift"]
        let items = names.enumerated().map { index, name in
            FolderItem(name: name, path: "/t/\(name)", size: Int64(index), isDirectory: name == "e", itemCount: 0)
        }
        var sort = FileListSort(field: .column(.kind), ascending: ascending)
        sort.ascending = ascending
        let sorted = try sort.sorted(items) { _ in nil }
        let labels = sorted.map { FileKind.description(for: $0) ?? "" }
        for (left, right) in zip(labels, labels.dropFirst()) {
            let order = left.localizedStandardCompare(right)
            #expect(order != (ascending ? .orderedDescending : .orderedAscending))
        }
        #expect(Set(sorted.map(\.path)) == Set(items.map(\.path)))
    }

    @Test("items of equal size are listed by name")
    func equalSizesByName() throws {
        var tree = FileTree(rootName: "/t")
        for name in ["file10", "File2", "file1", "b", "A"] {
            tree.addNode(name: name, parent: 0, size: 4096, isDirectory: false)
        }
        tree.addNode(name: "big", parent: 0, size: 8192, isDirectory: false)
        tree.addNode(name: "zero", parent: 0, size: 0, isDirectory: false)
        let sorted = try tree.sortedChildrenForDisplay(of: FileTree.rootID) { _ in true }
        #expect(sorted.map { tree.name(of: $0) } == ["big", "A", "b", "file1", "File2", "file10", "zero"])
    }

    @Test("changed folders are ordered parents first")
    func depthOrder() {
        let sorted = FSEventsChangeJournal.sortedByDepth(["/a/b/c", "/a", "/a/b", "/x/y/z/w", "/x"])
        #expect(sorted.map { $0.split(separator: "/").count } == [1, 1, 2, 3, 4])
    }
}
