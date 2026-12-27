import Foundation
import Testing
@testable import OpenDisk

@Suite("FileTree serialization")
struct FileTreeSerializationTests {
    @Test("binary roundtrip preserves structure, sizes and names")
    func serializationRoundtrip() throws {
        var tree = FileTree(rootName: "/Volumes/T")
        let docs = tree.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "report — épreuve.pdf", parent: docs, size: 50_000, isDirectory: false)
        let nested = tree.addNode(name: "nested", parent: docs, size: 0, isDirectory: true)
        tree.addNode(name: "deep.bin", parent: nested, size: 123, isDirectory: false)
        tree.addNode(name: "movie.mov", parent: FileTree.rootID, size: 2_000_000, isDirectory: false)

        let decoded = try #require(FileTree(serializedData: tree.serializedData()))
        #expect(decoded.nodeCount == tree.nodeCount)

        var expected = tree
        var roundtripped = decoded
        expected.rollUpDirectorySizes()
        roundtripped.rollUpDirectorySizes()
        #expect(roundtripped.size(of: FileTree.rootID) == expected.size(of: FileTree.rootID))

        let decodedDocs = try #require(roundtripped.child(of: FileTree.rootID, named: "Documents"))
        #expect(roundtripped.isDirectory(decodedDocs))
        #expect(roundtripped.child(of: decodedDocs, named: "report — épreuve.pdf") != nil)
        #expect(roundtripped.nodeID(atComponents: "Documents/nested/deep.bin".split(separator: "/")) != nil)
        #expect(roundtripped.path(of: decodedDocs) == "/Volumes/T/Documents")
    }

    @Test("counts every file below a folder, through all subfolders")
    func descendantFileCountIsRecursive() {
        var tree = FileTree(rootName: "/Volumes/T")
        let docs = tree.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "a.pdf", parent: docs, size: 1, isDirectory: false)
        let nested = tree.addNode(name: "nested", parent: docs, size: 0, isDirectory: true)
        tree.addNode(name: "b.bin", parent: nested, size: 1, isDirectory: false)
        tree.addNode(name: "c.bin", parent: nested, size: 1, isDirectory: false)
        tree.addNode(name: "empty", parent: docs, size: 0, isDirectory: true)
        tree.addNode(name: "movie.mov", parent: FileTree.rootID, size: 1, isDirectory: false)

        #expect(tree.descendantFileCount(of: FileTree.rootID) == 4)
        #expect(tree.descendantFileCount(of: docs) == 3)
        #expect(tree.descendantFileCount(of: nested) == 2)
    }

    @Test("malformed blobs are rejected, not crashed on")
    func malformedDataRejected() {
        #expect(FileTree(serializedData: Data()) == nil)
        #expect(FileTree(serializedData: Data([1, 2, 3, 4, 5])) == nil)

        var tree = FileTree(rootName: "/")
        tree.addNode(name: "a", parent: FileTree.rootID, size: 1, isDirectory: false)
        var blob = tree.serializedData()
        blob.removeLast(8)
        #expect(FileTree(serializedData: blob) == nil)
    }

    @Test("cycles, inconsistent parents and children of files invalidate a cache")
    func invalidLinks() {
        var tree = FileTree(rootName: "/")
        let a = tree.addNode(name: "a", parent: 0, size: 0, isDirectory: true)
        let b = tree.addNode(name: "b", parent: 0, size: 1, isDirectory: false)
        var cycle = tree
        cycle.link(b, under: 0)
        #expect(FileTree(serializedData: cycle.serializedData()) == nil)
        var mismatched = tree
        mismatched.link(b, under: a)
        #expect(FileTree(serializedData: mismatched.serializedData()) == nil)
        tree.addNode(name: "child", parent: b, size: 1, isDirectory: false)
        #expect(FileTree(serializedData: tree.serializedData()) == nil)

        var detached = FileTree(rootName: "/")
        let x = detached.appendUnlinked(name: "x", size: 0, isDirectory: true)
        let y = detached.appendUnlinked(name: "y", size: 0, isDirectory: true)
        detached.link(x, under: y)
        #expect(FileTree(serializedData: detached.serializedData()) != nil)
        detached.link(y, under: x)
        #expect(FileTree(serializedData: detached.serializedData()) == nil)
    }

    @Test("each cached child name must be one valid path component", arguments: ["", ".", "..", "a/b", "a\0b"])
    func invalidNames(_ name: String) {
        var tree = FileTree(rootName: "/")
        tree.addNode(name: name, parent: 0, size: 1, isDirectory: false)
        #expect(FileTree(serializedData: tree.serializedData()) == nil)
    }

    @Test("damaged name data, trailing bytes and impossible sizes invalidate a cache")
    func invalidData() {
        var tree = FileTree(rootName: "/")
        tree.addNode(name: "test", parent: 0, size: 1, isDirectory: false)
        var data = tree.serializedData()
        #expect(FileTree(serializedData: data + Data([1])) == nil)
        if let range = data.range(of: Data("test".utf8)) {
            data[range.lowerBound] = 0xff
            #expect(FileTree(serializedData: data) == nil)
        }
        tree.addNode(name: "large", parent: 0, size: Int64.max, isDirectory: false)
        #expect(FileTree(serializedData: tree.serializedData()) == nil)
    }
}

@Suite("FileTree")
struct FileTreeTests {
    private func makeSampleTree() -> FileTree {
        var tree = FileTree(rootName: "/")
        let users = tree.addNode(name: "Users", parent: FileTree.rootID, size: 0, isDirectory: true)
        let alice = tree.addNode(name: "alice", parent: users, size: 0, isDirectory: true)
        tree.addNode(name: "big.bin", parent: alice, size: 4_096, isDirectory: false)
        tree.addNode(name: "b.txt", parent: users, size: 50, isDirectory: false)
        tree.addNode(name: "a.txt", parent: FileTree.rootID, size: 100, isDirectory: false)
        return tree
    }

    @Test("rolls file sizes up into every ancestor directory")
    func rollUpAggregatesSizes() {
        var tree = makeSampleTree()
        tree.rollUpDirectorySizes()

        #expect(tree.size(of: FileTree.rootID) == 4_246)
        let users = tree.child(of: FileTree.rootID, named: "Users")!
        #expect(tree.size(of: users) == 4_146)
        let alice = tree.child(of: users, named: "alice")!
        #expect(tree.size(of: alice) == 4_096)
    }

    @Test("resolves nodes by path components and rebuilds paths")
    func pathResolutionRoundTrips() throws {
        let tree = makeSampleTree()
        let path = "Users/alice/big.bin"
        let node = tree.nodeID(atComponents: path.split(separator: "/"))
        let big = try #require(node)
        #expect(tree.name(of: big) == "big.bin")
        #expect(tree.path(of: big) == "/Users/alice/big.bin")
        #expect(tree.nodeID(atComponents: "Users/nobody".split(separator: "/")) == nil)
    }

    @Test("childCount tracks direct children only")
    func childCounts() {
        let tree = makeSampleTree()
        #expect(tree.childCount(of: FileTree.rootID) == 2)
        let users = tree.child(of: FileTree.rootID, named: "Users")!
        #expect(tree.childCount(of: users) == 2)
    }

    @Test("removeChild detaches a subtree from totals")
    func removeChildExcludesSubtree() {
        var tree = makeSampleTree()
        tree.removeChild(named: "Users", of: FileTree.rootID)
        tree.rollUpDirectorySizes()

        #expect(tree.size(of: FileTree.rootID) == 100)
        #expect(tree.child(of: FileTree.rootID, named: "Users") == nil)
        #expect(tree.childCount(of: FileTree.rootID) == 1)
    }

    @Test("merge combines same-named directories recursively")
    func mergeCombinesFirmlinkStyleTrees() {
        var system = FileTree(rootName: "/")
        let sysUsr = system.addNode(name: "usr", parent: FileTree.rootID, size: 0, isDirectory: true)
        let sysBin = system.addNode(name: "bin", parent: sysUsr, size: 0, isDirectory: true)
        system.addNode(name: "ls", parent: sysBin, size: 200, isDirectory: false)

        var data = FileTree(rootName: "/")
        let dataUsr = data.addNode(name: "usr", parent: FileTree.rootID, size: 0, isDirectory: true)
        let local = data.addNode(name: "local", parent: dataUsr, size: 0, isDirectory: true)
        data.addNode(name: "tool", parent: local, size: 300, isDirectory: false)
        let users = data.addNode(name: "Users", parent: FileTree.rootID, size: 0, isDirectory: true)
        data.addNode(name: "file", parent: users, size: 700, isDirectory: false)

        system.merge(data)
        system.rollUpDirectorySizes()

        #expect(system.size(of: FileTree.rootID) == 1_200)
        #expect(system.children(of: FileTree.rootID).count == 2)
        let mergedUsr = system.child(of: FileTree.rootID, named: "usr")!
        #expect(system.size(of: mergedUsr) == 500)
        #expect(system.child(of: mergedUsr, named: "bin") != nil)
        #expect(system.child(of: mergedUsr, named: "local") != nil)
    }

    @Test("merge into a nested target grafts a volume in place")
    func mergeIntoNestedNode() {
        var base = FileTree(rootName: "/")
        let sys = base.addNode(name: "System", parent: FileTree.rootID, size: 0, isDirectory: true)
        let volumes = base.addNode(name: "Volumes", parent: sys, size: 0, isDirectory: true)
        let vm = base.addNode(name: "VM", parent: volumes, size: 0, isDirectory: true)

        var vmTree = FileTree(rootName: "/System/Volumes/VM")
        vmTree.addNode(name: "swapfile0", parent: FileTree.rootID, size: 1_024, isDirectory: false)

        base.merge(vmTree, into: vm)
        base.rollUpDirectorySizes()

        #expect(base.size(of: vm) == 1_024)
        #expect(base.size(of: FileTree.rootID) == 1_024)
    }

    @Test("rolling up a previously displayed tree does not double count files")
    func repeatedRollUp() {
        var tree = makeSampleTree()
        tree.rollUpDirectorySizes()
        let total = tree.size(of: FileTree.rootID)
        tree.rollUpDirectorySizes()
        #expect(total > 0)
        #expect(tree.size(of: FileTree.rootID) == total)
    }

    @Test("unlinked and mutually-cyclic nodes neither hang nor count")
    func malformedLinksDoNotLoop() {
        var tree = FileTree(rootName: "/")
        let a = tree.appendUnlinked(name: "a", size: 0, isDirectory: true)
        let b = tree.appendUnlinked(name: "b", size: 0, isDirectory: true)
        let file = tree.appendUnlinked(name: "f", size: 10, isDirectory: false)
        tree.link(file, under: FileTree.rootID)
        tree.link(a, under: b)
        tree.link(b, under: a)
        tree.rollUpDirectorySizes()
        #expect(tree.size(of: FileTree.rootID) == 10)
    }
}
