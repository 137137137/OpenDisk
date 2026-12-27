import Foundation

extension FileTree {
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
}
