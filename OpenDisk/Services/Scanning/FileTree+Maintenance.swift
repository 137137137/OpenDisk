import Foundation

extension FileTree {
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
