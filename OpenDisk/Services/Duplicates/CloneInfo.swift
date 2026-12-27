import Darwin
import Foundation

struct CloneInfo: Hashable, Sendable {
    let cloneID: UInt64
    let privateSize: Int64

    init(cloneID: UInt64, privateSize: Int64) {
        self.cloneID = cloneID
        self.privateSize = privateSize
    }

    init?(path: String) {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        let wanted = UInt32(ATTR_CMNEXT_PRIVATESIZE) | UInt32(ATTR_CMNEXT_CLONEID) | UInt32(ATTR_CMNEXT_EXT_FLAGS)
        request.forkattr = attrgroup_t(wanted)

        let bufferSize = 64
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        let options = UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)
        guard getattrlist(path, &request, buffer, bufferSize, options) == 0 else { return nil }

        let length = Int(buffer.loadUnaligned(as: UInt32.self))
        let returnedFork = buffer.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
        guard returnedFork & wanted == wanted, length >= 48 else { return nil }
        let flags = buffer.loadUnaligned(fromByteOffset: 40, as: UInt64.self)
        guard flags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 else { return nil }
        self.init(
            cloneID: buffer.loadUnaligned(fromByteOffset: 32, as: UInt64.self),
            privateSize: max(0, buffer.loadUnaligned(fromByteOffset: 24, as: Int64.self))
        )
    }
}
