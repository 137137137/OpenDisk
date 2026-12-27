import Foundation

extension FileTree {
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
}
