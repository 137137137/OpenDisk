import Foundation

extension FileTree {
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
                var isASCII = true
                var hasSlash = false
                for byte in bytes {
                    guard byte != 0 else { return nil }
                    if byte >= 0x80 { isASCII = false } else if byte == UInt8(ascii: "/") { hasSlash = true }
                }
                guard let name = isASCII ? String(decoding: bytes, as: UTF8.self) : String(bytes: bytes, encoding: .utf8),
                      index == 0 || (name != "." && name != ".." && !hasSlash) else { return nil }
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
}
