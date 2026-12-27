import Foundation

/// Stores a filesystem snapshot in parallel arrays linked by integer node IDs.
///
/// Removing a subtree detaches it without moving other nodes. Compaction can renumber
/// survivors, so resolve paths again before reusing a selection in another snapshot.
struct FileTree: Sendable {
    typealias NodeID = Int32
    static let rootID: NodeID = 0
    static let noNode: NodeID = -1

    struct HardLinkKey: Hashable, Sendable {
        let device: UInt64
        let fileID: UInt64

        init(device: UInt64, fileID: UInt64) {
            self.device = device
            self.fileID = fileID
        }

        init(device: dev_t, fileID: UInt64) {
            self.init(device: UInt64(bitPattern: Int64(device)), fileID: fileID)
        }
    }

    struct HardLink: Sendable {
        let key: HardLinkKey
        let allocatedSize: Int64
    }

    struct Node: Sendable {
        var size: Int64
        var parent: NodeID
        var firstChild: NodeID
        var nextSibling: NodeID
        var isDirectory: Bool
    }

    struct DirectoryFileID: Sendable {
        let node: NodeID
        let fileID: UInt64
    }

    var cachedReachableNodeCount: Int?
    var nodes: [Node]
    var names: [String]
    var hardLinks: [NodeID: HardLink] = [:]
    var directoryFileIDs: [DirectoryFileID] = []
    var unreadable: Set<NodeID> = []

    init(rootName: String, rootFileID: UInt64 = 0) {
        nodes = [Node(
            size: 0, parent: Self.noNode, firstChild: Self.noNode,
            nextSibling: Self.noNode, isDirectory: true
        )]
        names = [rootName]
        if rootFileID != 0 {
            directoryFileIDs = [DirectoryFileID(node: Self.rootID, fileID: rootFileID)]
        }
    }

    mutating func reserveCapacity(_ count: Int) {
        nodes.reserveCapacity(count)
        names.reserveCapacity(count)
    }

    @discardableResult
    mutating func addNode(
        name: String, parent: NodeID, size: Int64, isDirectory: Bool, fileID: UInt64 = 0
    ) -> NodeID {
        let id = appendUnlinked(name: name, size: size, isDirectory: isDirectory, fileID: fileID)
        link(id, under: parent)
        return id
    }

    mutating func appendUnlinked(
        name: String, size: Int64, isDirectory: Bool, fileID: UInt64 = 0
    ) -> NodeID {
        let id = NodeID(nodes.count)
        nodes.append(Node(
            size: size, parent: Self.noNode, firstChild: Self.noNode,
            nextSibling: Self.noNode, isDirectory: isDirectory
        ))
        names.append(name)
        if isDirectory, fileID != 0 {
            directoryFileIDs.append(DirectoryFileID(node: id, fileID: fileID))
        }
        return id
    }

    func fileID(of directory: NodeID) -> UInt64 {
        var low = 0
        var high = directoryFileIDs.count
        while low < high {
            let middle = (low + high) / 2
            if directoryFileIDs[middle].node < directory {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low < directoryFileIDs.count, directoryFileIDs[low].node == directory else { return 0 }
        return directoryFileIDs[low].fileID
    }

    mutating func setUnreadable(_ id: NodeID, _ isUnreadable: Bool) {
        if isUnreadable {
            unreadable.insert(id)
        } else {
            unreadable.remove(id)
        }
    }

    func isUnreadable(_ id: NodeID) -> Bool { unreadable.contains(id) }

    mutating func link(_ id: NodeID, under parent: NodeID) {
        cachedReachableNodeCount = nil
        nodes[Int(id)].parent = parent
        nodes[Int(id)].nextSibling = nodes[Int(parent)].firstChild
        nodes[Int(parent)].firstChild = id
    }

    mutating func removeAllChildren(of parent: NodeID) {
        cachedReachableNodeCount = nil
        var current = nodes[Int(parent)].firstChild
        while current != Self.noNode {
            let next = nodes[Int(current)].nextSibling
            nodes[Int(current)].parent = Self.noNode
            nodes[Int(current)].nextSibling = Self.noNode
            current = next
        }
        nodes[Int(parent)].firstChild = Self.noNode
    }

    @discardableResult
    mutating func removeChild(named name: String, of parent: NodeID) -> NodeID? {
        var previous = Self.noNode
        var current = nodes[Int(parent)].firstChild
        while current != Self.noNode {
            if names[Int(current)] == name {
                if previous == Self.noNode {
                    nodes[Int(parent)].firstChild = nodes[Int(current)].nextSibling
                } else {
                    nodes[Int(previous)].nextSibling = nodes[Int(current)].nextSibling
                }
                nodes[Int(current)].parent = Self.noNode
                nodes[Int(current)].nextSibling = Self.noNode
                cachedReachableNodeCount = nil
                return current
            }
            previous = current
            current = nodes[Int(current)].nextSibling
        }
        return nil
    }

    /// The number of allocated slots, including the root and detached nodes.
    var nodeCount: Int { nodes.count }

    /// The number of nodes connected to the root, including the root itself.
    ///
    /// Rollup and compaction cache this value. Changes to child links invalidate it.
    /// - Complexity: O(1) with a cached count, otherwise O(n) in allocated slots.
    var reachableNodeCount: Int {
        cachedReachableNodeCount ?? reachabilityBitmap().count(where: { $0 })
    }

    /// The number of reachable files and folders below the root, used for completed scan totals.
    var itemCount: Int { reachableNodeCount - 1 }

    func name(of id: NodeID) -> String { names[Int(id)] }
    func size(of id: NodeID) -> Int64 { nodes[Int(id)].size }
    func isDirectory(_ id: NodeID) -> Bool { nodes[Int(id)].isDirectory }
    func parent(of id: NodeID) -> NodeID { nodes[Int(id)].parent }
}
