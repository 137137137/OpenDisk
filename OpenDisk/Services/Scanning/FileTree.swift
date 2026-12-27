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

    private struct HardLink: Sendable {
        let key: HardLinkKey
        let allocatedSize: Int64
    }

    private struct Node: Sendable {
        var size: Int64
        var parent: NodeID
        var firstChild: NodeID
        var nextSibling: NodeID
        var isDirectory: Bool
    }

    private struct DirectoryFileID: Sendable {
        let node: NodeID
        let fileID: UInt64
    }

    private var cachedReachableNodeCount: Int?
    private var nodes: [Node]
    private var names: [String]
    private var hardLinks: [NodeID: HardLink] = [:]
    private var directoryFileIDs: [DirectoryFileID] = []
    private var unreadable: Set<NodeID> = []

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

    mutating func recordHardLink(_ id: NodeID, key: HardLinkKey, allocatedSize: Int64) {
        hardLinks[id] = HardLink(key: key, allocatedSize: allocatedSize)
    }

    func hardLinkKey(of id: NodeID) -> HardLinkKey? {
        hardLinks[id]?.key
    }

    func allocatedSize(of id: NodeID) -> Int64 {
        hardLinks[id]?.allocatedSize ?? nodes[Int(id)].size
    }

    var hardLinkKeys: Set<HardLinkKey> {
        Set(hardLinks.values.map(\.key))
    }

    var hardLinkedNodes: [(id: NodeID, key: HardLinkKey)] {
        hardLinks.map { ($0.key, $0.value.key) }
    }

    mutating func setUnreadable(_ id: NodeID, _ isUnreadable: Bool) {
        if isUnreadable {
            unreadable.insert(id)
        } else {
            unreadable.remove(id)
        }
    }

    func isUnreadable(_ id: NodeID) -> Bool { unreadable.contains(id) }

    var unreadableDirectories: [NodeID] {
        guard !unreadable.isEmpty else { return [] }
        let reachable = reachabilityBitmap()
        return unreadable.filter { reachable[Int($0)] }.sorted()
    }

    func reachableFiles(allocatedAtLeast minimum: Int64) -> [NodeID] {
        let reachable = reachabilityBitmap()
        var result: [NodeID] = []
        for index in nodes.indices where reachable[index] && !nodes[index].isDirectory {
            let size = nodes[index].size
            let id = NodeID(index)
            if size >= minimum || (size == 0 && (hardLinks[id]?.allocatedSize ?? 0) >= minimum) {
                result.append(id)
            }
        }
        return result
    }

    mutating func updateAllocatedSize(of id: NodeID, to size: Int64) {
        if let link = hardLinks[id] {
            hardLinks[id] = HardLink(key: link.key, allocatedSize: size)
        } else {
            nodes[Int(id)].size = size
        }
    }

    mutating func normalizeHardLinks() {
        guard !hardLinks.isEmpty else { return }
        let reachable = reachabilityBitmap()
        var counted = Set<HardLinkKey>()
        for id in hardLinks.keys.sorted() {
            guard reachable[Int(id)], let link = hardLinks[id] else {
                hardLinks[id] = nil
                continue
            }
            nodes[Int(id)].size = counted.insert(link.key).inserted ? link.allocatedSize : 0
        }
    }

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

    func nodeID(forPath path: String, rootPath: String) -> NodeID? {
        if path == rootPath { return Self.rootID }
        let prefix = rootPath.directoryPrefix
        guard path.hasPrefix(prefix) else { return nil }
        return nodeID(atComponents: path.dropFirst(prefix.count).split(separator: "/"))
    }

    func sortedChildrenForDisplay(of id: NodeID, including matches: (NodeID) -> Bool) throws -> [NodeID] {
        var ids: [NodeID] = []
        var visited = 0
        try forEachChild(of: id) { child in
            if visited.isMultiple(of: 1024) { try Task.checkCancellation() }
            visited += 1
            if matches(child) { ids.append(child) }
        }
        return try ids.sortedCheckingCancellation {
            let (a, b) = (size(of: $0), size(of: $1))
            return a == b
                ? name(of: $0).localizedStandardCompare(name(of: $1)) == .orderedAscending
                : a > b
        }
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

    func descendantFileCount(of id: NodeID) -> Int {
        var count = 0
        var stack: [NodeID] = [id]
        var visited = 0
        while let node = stack.popLast(), visited <= nodes.count {
            visited += 1
            var child = nodes[Int(node)].firstChild
            while child != Self.noNode {
                if nodes[Int(child)].isDirectory {
                    stack.append(child)
                } else {
                    count += 1
                }
                child = nodes[Int(child)].nextSibling
            }
        }
        return count
    }

    func hasChildren(_ id: NodeID) -> Bool {
        nodes[Int(id)].firstChild != Self.noNode
    }

    private func forEachChild(of id: NodeID, _ visit: (NodeID) throws -> Void) rethrows {
        var remaining = nodes.count
        var current = nodes[Int(id)].firstChild
        while current != Self.noNode, remaining > 0 {
            try visit(current)
            remaining -= 1
            current = nodes[Int(current)].nextSibling
        }
    }

    func childCount(of id: NodeID) -> Int {
        var count = 0
        forEachChild(of: id) { _ in count += 1 }
        return count
    }

    func children(of id: NodeID) -> [NodeID] {
        var result: [NodeID] = []
        forEachChild(of: id) { result.append($0) }
        return result
    }

    func child(of id: NodeID, named name: String) -> NodeID? {
        var remaining = nodes.count
        var current = nodes[Int(id)].firstChild
        while current != Self.noNode, remaining > 0 {
            remaining -= 1
            if names[Int(current)] == name { return current }
            current = nodes[Int(current)].nextSibling
        }
        return nil
    }

    func nodeID<S: Sequence>(atComponents components: S) -> NodeID?
    where S.Element == Substring {
        var current = Self.rootID
        for component in components where !component.isEmpty {
            guard let next = child(of: current, named: String(component)) else {
                return nil
            }
            current = next
        }
        return current
    }

    func path(of id: NodeID) -> String {
        guard id != Self.rootID else { return names[0] }
        var components: [String] = []
        var remaining = nodes.count
        var current = id
        while current != Self.rootID && current != Self.noNode, remaining > 0 {
            remaining -= 1
            components.append(names[Int(current)])
            current = nodes[Int(current)].parent
        }
        return names[0].directoryPrefix + components.reversed().joined(separator: "/")
    }

    func sizeAndKindArrays() throws -> (sizes: [Int64], directoryFlags: [Bool]) {
        let count = nodes.count
        var sizes = [Int64](repeating: 0, count: count)
        var flags = [Bool](repeating: false, count: count)
        try nodes.withUnsafeBufferPointer { source in
            try sizes.withUnsafeMutableBufferPointer { sizesOut in
                try flags.withUnsafeMutableBufferPointer { flagsOut in
                    for index in 0..<count {
                        if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                        sizesOut[index] = source[index].size
                        flagsOut[index] = source[index].isDirectory
                    }
                }
            }
        }
        return (sizes, flags)
    }

    func reachabilityBitmap() -> [Bool] {
        reachabilityBitmap(checkCancellation: {})
    }

    func reachabilityBitmap(checkCancellation: () throws -> Void) rethrows -> [Bool] {
        var edges = 0
        var visited = [Bool](repeating: false, count: nodes.count)
        var stack: [NodeID] = [Self.rootID]
        visited[Int(Self.rootID)] = true
        while let current = stack.popLast() {
            var remaining = nodes.count
            var child = nodes[Int(current)].firstChild
            while child != Self.noNode, remaining > 0 {
                remaining -= 1
                edges += 1
                if edges.isMultiple(of: 4096) { try checkCancellation() }
                if !visited[Int(child)] {
                    visited[Int(child)] = true
                    stack.append(child)
                }
                child = nodes[Int(child)].nextSibling
            }
        }
        return visited
    }

    /// Reclaims detached nodes once their share of allocated slots reaches the threshold.
    ///
    /// - Returns: Whether the tree was compacted. If true, discard all previously held node IDs.
    @discardableResult
    mutating func compactIfFragmented(minimumFraction: Double = 0.25) -> Bool {
        let reachable = reachabilityBitmap()
        let live = reachable.count(where: { $0 })
        cachedReachableNodeCount = live
        let dead = nodes.count - live
        guard dead > 0, Double(dead) >= Double(nodes.count) * minimumFraction else {
            return false
        }
        compact(keeping: reachable, liveCount: live)
        return true
    }

    private mutating func compact(keeping reachable: [Bool], liveCount: Int) {
        let count = nodes.count
        var newIDs = [NodeID](repeating: Self.noNode, count: count)
        var next: NodeID = 0
        for index in 0..<count where reachable[index] {
            newIDs[index] = next
            next += 1
        }
        func remap(_ id: NodeID) -> NodeID {
            id == Self.noNode ? Self.noNode : newIDs[Int(id)]
        }

        var newNodes = [Node]()
        newNodes.reserveCapacity(liveCount)
        var newNames = [String]()
        newNames.reserveCapacity(liveCount)
        for index in 0..<count where reachable[index] {
            var node = nodes[index]
            node.parent = remap(node.parent)
            node.firstChild = remap(node.firstChild)
            node.nextSibling = remap(node.nextSibling)
            newNodes.append(node)
            newNames.append(names[index])
        }

        var newHardLinks = [NodeID: HardLink](minimumCapacity: hardLinks.count)
        for (id, link) in hardLinks where reachable[Int(id)] {
            newHardLinks[newIDs[Int(id)]] = link
        }

        directoryFileIDs = directoryFileIDs.compactMap { entry in
            guard reachable[Int(entry.node)] else { return nil }
            return DirectoryFileID(node: newIDs[Int(entry.node)], fileID: entry.fileID)
        }
        unreadable = Set(unreadable.lazy.filter { reachable[Int($0)] }.map { newIDs[Int($0)] })
        nodes = newNodes
        names = newNames
        hardLinks = newHardLinks
    }

    /// Recomputes directory sizes from reachable descendants, visiting children before parents.
    ///
    /// Normalize hard links first when a scan has changed which links are reachable.
    mutating func rollUpDirectorySizes() {
        let count = nodes.count
        var visited = [Bool](repeating: false, count: count)

        var order = [NodeID]()
        order.reserveCapacity(count)
        var stack: [NodeID] = [Self.rootID]
        visited[Int(Self.rootID)] = true
        while let current = stack.popLast() {
            order.append(current)
            guard nodes[Int(current)].isDirectory else { continue }
            nodes[Int(current)].size = 0
            var child = nodes[Int(current)].firstChild
            while child != Self.noNode, !visited[Int(child)] {
                visited[Int(child)] = true
                stack.append(child)
                child = nodes[Int(child)].nextSibling
            }
        }

        cachedReachableNodeCount = order.count
        for id in order.reversed() where id != Self.rootID {
            let parent = nodes[Int(id)].parent
            if parent != Self.noNode {
                nodes[Int(parent)].size += nodes[Int(id)].size
            }
        }
    }

    mutating func merge(_ other: FileTree, into directory: NodeID = FileTree.rootID) {
        mergeChildren(of: directory, from: other, otherDirectory: Self.rootID)
    }

    private mutating func mergeChildren(
        of directory: NodeID, from other: FileTree, otherDirectory: NodeID
    ) {
        if other.unreadable.contains(otherDirectory) { unreadable.insert(directory) }
        for otherChild in other.children(of: otherDirectory) {
            let childName = other.name(of: otherChild)
            if other.isDirectory(otherChild), let existing = child(of: directory, named: childName) {
                if isDirectory(existing) {
                    mergeChildren(of: existing, from: other, otherDirectory: otherChild)
                } else {
                    removeChild(named: childName, of: directory)
                    adoptSubtree(from: other, otherNode: otherChild, under: directory)
                }
            } else {
                if child(of: directory, named: childName) == nil {
                    adoptSubtree(from: other, otherNode: otherChild, under: directory)
                }
            }
        }
    }

    func serializedData() -> Data {
        let count = nodes.count

        var sizes = [Int64](repeating: 0, count: count)
        var parents = [NodeID](repeating: 0, count: count)
        var firstChildren = [NodeID](repeating: 0, count: count)
        var nextSiblings = [NodeID](repeating: 0, count: count)
        var directoryFlags = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            let node = nodes[index]
            sizes[index] = node.size
            parents[index] = node.parent
            firstChildren[index] = node.firstChild
            nextSiblings[index] = node.nextSibling
            directoryFlags[index] = node.isDirectory ? 1 : 0
        }

        var nameLengths = [UInt32](repeating: 0, count: count)
        var nameBlob = [UInt8]()
        nameBlob.reserveCapacity(count * 16)
        for index in 0..<count {
            var name = names[index]
            name.withUTF8 { bytes in
                nameLengths[index] = UInt32(bytes.count)
                nameBlob.append(contentsOf: bytes)
            }
        }
        let blobLength = nameBlob.count

        var data = Data(capacity: count * 29 + blobLength + directoryFileIDs.count * 12 + unreadable.count * 4 + 24)
        func append<T>(_ value: T) {
            withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
        }
        func appendArray<T>(_ values: [T]) {
            values.withUnsafeBufferPointer {
                data.append(UnsafeRawBufferPointer($0).bindMemory(to: UInt8.self))
            }
        }

        append(Self.serializationMagic)
        append(UInt32(count))
        appendArray(sizes)
        appendArray(parents)
        appendArray(firstChildren)
        appendArray(nextSiblings)
        appendArray(directoryFlags)
        appendArray(nameLengths)
        append(UInt32(blobLength))
        appendArray(nameBlob)

        let linkedIDs = hardLinks.keys.sorted()
        append(UInt32(linkedIDs.count))
        appendArray(linkedIDs)
        appendArray(linkedIDs.map { hardLinks[$0]!.key.device })
        appendArray(linkedIDs.map { hardLinks[$0]!.key.fileID })
        appendArray(linkedIDs.map { hardLinks[$0]!.allocatedSize })

        append(UInt32(unreadable.count))
        appendArray(unreadable.sorted())

        append(UInt32(directoryFileIDs.count))
        appendArray(directoryFileIDs.map(\.node))
        appendArray(directoryFileIDs.map(\.fileID))
        return data
    }

    init?(serializedData data: Data) {
        let result: (
            nodes: [Node], names: [String], hardLinks: [NodeID: HardLink],
            unreadable: Set<NodeID>, directoryFileIDs: [DirectoryFileID]
        )? = data.withUnsafeBytes { raw in
            var offset = 0
            func read<T>(_ type: T.Type) -> T? {
                let size = MemoryLayout<T>.size
                guard offset + size <= raw.count else { return nil }
                defer { offset += size }
                return raw.loadUnaligned(fromByteOffset: offset, as: T.self)
            }
            func readArray<T>(_ type: T.Type, count: Int) -> [T]? {
                let size = MemoryLayout<T>.stride * count
                guard offset + size <= raw.count else { return nil }
                defer { offset += size }
                return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
                    raw.copyBytes(
                        to: UnsafeMutableRawBufferPointer(buffer),
                        from: offset..<(offset + size)
                    )
                    initialized = count
                }
            }

            guard read(UInt32.self) == Self.serializationMagic,
                  let count32 = read(UInt32.self), count32 > 0, count32 <= NodeID.max else { return nil }
            let count = Int(count32)
            guard let sizes = readArray(Int64.self, count: count),
                  let parents = readArray(NodeID.self, count: count),
                  let firstChildren = readArray(NodeID.self, count: count),
                  let nextSiblings = readArray(NodeID.self, count: count),
                  let directoryFlags = readArray(UInt8.self, count: count),
                  let nameLengths = readArray(UInt32.self, count: count),
                  let blobLength = read(UInt32.self),
                  offset + Int(blobLength) <= raw.count else { return nil }

            var rebuiltNames = [String]()
            rebuiltNames.reserveCapacity(count)
            let blobEnd = offset + Int(blobLength)
            for (index, length) in nameLengths.enumerated() {
                let end = offset + Int(length)
                guard length > 0, end <= blobEnd else { return nil }
                let bytes = UnsafeRawBufferPointer(rebasing: raw[offset..<end])
                guard !bytes.contains(0), let name = String(bytes: bytes, encoding: .utf8),
                      index == 0 || (name != "." && name != ".." && !bytes.contains(UInt8(ascii: "/"))) else { return nil }
                rebuiltNames.append(name)
                offset = end
            }
            guard offset == blobEnd else { return nil }

            var rebuiltNodes = [Node]()
            rebuiltNodes.reserveCapacity(count)
            let bound = NodeID(count)
            var fileBytes: Int64 = 0
            for index in 0..<count {
                guard sizes[index] >= 0, directoryFlags[index] <= 1,
                      parents[index] >= Self.noNode, parents[index] < bound,
                      firstChildren[index] >= Self.noNode, firstChildren[index] < bound,
                      nextSiblings[index] >= Self.noNode, nextSiblings[index] < bound
                else { return nil }
                if directoryFlags[index] == 0 {
                    guard sizes[index] <= Int64.max - fileBytes else { return nil }
                    fileBytes += sizes[index]
                }
                rebuiltNodes.append(Node(
                    size: sizes[index],
                    parent: parents[index],
                    firstChild: firstChildren[index],
                    nextSibling: nextSiblings[index],
                    isDirectory: directoryFlags[index] != 0
                ))
            }
            guard Self.validLinks(in: rebuiltNodes), let linkCount32 = read(UInt32.self) else { return nil }
            let linkCount = Int(linkCount32)
            guard linkCount <= count,
                  let linkedIDs = readArray(NodeID.self, count: linkCount),
                  let devices = readArray(UInt64.self, count: linkCount),
                  let fileIDs = readArray(UInt64.self, count: linkCount),
                  let allocatedSizes = readArray(Int64.self, count: linkCount) else { return nil }
            var rebuiltHardLinks = [NodeID: HardLink](minimumCapacity: linkCount)
            for index in 0..<linkCount {
                let id = linkedIDs[index]
                guard id > Self.rootID, id < bound, !rebuiltNodes[Int(id)].isDirectory,
                      index == 0 || linkedIDs[index - 1] < id, allocatedSizes[index] >= 0 else { return nil }
                let extra = max(allocatedSizes[index] - sizes[Int(id)], 0)
                guard extra <= Int64.max - fileBytes else { return nil }
                fileBytes += extra
                rebuiltHardLinks[id] = HardLink(
                    key: HardLinkKey(device: devices[index], fileID: fileIDs[index]),
                    allocatedSize: allocatedSizes[index]
                )
            }
            guard let unreadableCount = read(UInt32.self), unreadableCount <= count32,
                  let unreadableIDs = readArray(NodeID.self, count: Int(unreadableCount)),
                  unreadableIDs.allSatisfy({ $0 >= Self.rootID && $0 < bound && rebuiltNodes[Int($0)].isDirectory })
            else { return nil }
            guard let directoryCount = read(UInt32.self), directoryCount <= count32,
                  let directories = readArray(NodeID.self, count: Int(directoryCount)),
                  let directoryIDs = readArray(UInt64.self, count: Int(directoryCount)),
                  offset == raw.count else { return nil }
            var rebuiltFileIDs = [DirectoryFileID]()
            rebuiltFileIDs.reserveCapacity(directories.count)
            var previous = Self.noNode
            for (node, fileID) in zip(directories, directoryIDs) {
                guard node > previous, node < bound, rebuiltNodes[Int(node)].isDirectory else { return nil }
                rebuiltFileIDs.append(DirectoryFileID(node: node, fileID: fileID))
                previous = node
            }
            return (rebuiltNodes, rebuiltNames, rebuiltHardLinks, Set(unreadableIDs), rebuiltFileIDs)
        }
        guard let result else { return nil }
        nodes = result.nodes
        names = result.names
        hardLinks = result.hardLinks
        unreadable = result.unreadable
        directoryFileIDs = result.directoryFileIDs
    }

    private static func validLinks(in nodes: [Node]) -> Bool {
        guard nodes[0].parent == noNode, nodes[0].isDirectory else { return false }
        var remaining = nodes.count
        var pending: [NodeID] = []
        for root in nodes.indices where nodes[root].parent == noNode {
            guard nodes[root].nextSibling == noNode else { return false }
            pending.append(NodeID(root))
            remaining -= 1
            while let parent = pending.popLast() {
                var child = nodes[Int(parent)].firstChild
                guard child == noNode || nodes[Int(parent)].isDirectory else { return false }
                while child != noNode {
                    let node = nodes[Int(child)]
                    guard remaining > 0, node.parent == parent else { return false }
                    remaining -= 1
                    if node.firstChild != noNode { pending.append(child) }
                    child = node.nextSibling
                }
            }
        }
        return remaining == 0
    }

    private static let serializationMagic: UInt32 = 0x444D_5434

    mutating func adoptSubtree(
        from other: FileTree, otherNode: FileTree.NodeID, under parent: NodeID
    ) {
        var stack: [(source: FileTree.NodeID, newParent: NodeID)] = [(otherNode, parent)]
        while let (source, newParent) = stack.popLast() {
            let copy = addNode(
                name: other.name(of: source),
                parent: newParent,
                size: other.isDirectory(source) ? 0 : other.size(of: source),
                isDirectory: other.isDirectory(source),
                fileID: other.isDirectory(source) ? other.fileID(of: source) : 0
            )
            if let link = other.hardLinks[source] {
                hardLinks[copy] = link
            }
            if other.unreadable.contains(source) { unreadable.insert(copy) }
            var child = other.nodes[Int(source)].firstChild
            while child != Self.noNode {
                stack.append((child, copy))
                child = other.nodes[Int(child)].nextSibling
            }
        }
    }
}
