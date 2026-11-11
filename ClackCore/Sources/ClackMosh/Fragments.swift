// Transport fragments: one compressed transport instruction split across datagrams.
//
// Protocol facts relied on:
// - Fragment = 8-octet big-endian instruction id || 2-octet big-endian word || contents.
//   The word's top bit marks the final fragment; the low 15 bits are the fragment index,
//   starting at 0. Header length is therefore 10 octets.
// - The sender gives a new id whenever the instruction it is sending differs from the
//   previous one; resending an identical instruction may reuse the id, and fragments
//   that share an id must have identical contents. (We simply use a fresh id for every
//   instruction we send, which satisfies that rule.)
// - The payload being fragmented is the zlib-compressed serialized instruction.
// - The reference client sizes datagrams for a 1280-octet IPv4 path: 1280 minus 28
//   (IP + UDP headers) for the whole datagram, minus the datagram overhead (8 nonce +
//   16 tag + 4 timestamps), minus the 10-octet fragment header for the contents.
//
// Reassembly here is our own design: partial instructions are kept per id (a few at a
// time), duplicates are ignored, fragments may arrive in any order, and anything at or
// below the newest completed id is stale and dropped.

import Foundation

struct Fragment: Equatable {
    static let headerLength = 10

    var id: UInt64
    var index: UInt16
    var isFinal: Bool
    var contents: Data

    var encoded: Data {
        var out = Data(DatagramCodec.bigEndian(id))
        let word = (isFinal ? UInt16(0x8000) : 0) | (index & 0x7FFF)
        out.append(UInt8(word >> 8))
        out.append(UInt8(word & 0xFF))
        out.append(contents)
        return out
    }

    init(id: UInt64, index: UInt16, isFinal: Bool, contents: Data) {
        precondition(index < 0x8000)
        self.id = id
        self.index = index
        self.isFinal = isFinal
        self.contents = contents
    }

    init?(decoding data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.headerLength else { return nil }
        id = bytes[0..<8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let word = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        isFinal = word & 0x8000 != 0
        index = word & 0x7FFF
        contents = Data(bytes[Self.headerLength...])
    }

    /// Splits `payload` into fragments carrying at most `maxContents` octets each.
    /// An empty payload still yields one (final, empty) fragment.
    static func split(_ payload: Data, id: UInt64, maxContents: Int) -> [Fragment] {
        precondition(maxContents > 0)
        var result: [Fragment] = []
        var start = payload.startIndex
        repeat {
            let end = min(start + maxContents, payload.endIndex)
            result.append(Fragment(id: id, index: UInt16(result.count), isFinal: end == payload.endIndex,
                                   contents: Data(payload[start..<end])))
            start = end
        } while start < payload.endIndex
        return result
    }
}

struct FragmentAssembler {
    private struct Partial {
        var pieces: [UInt16: Data] = [:]
        var total: Int?
    }

    /// How many incomplete instructions to hold at once.
    var maxPartials = 8
    private var partials: [UInt64: Partial] = [:]
    private var newestCompleted: UInt64?

    /// Adds one fragment; returns the reassembled payload when its instruction completes.
    mutating func add(_ fragment: Fragment) -> Data? {
        if let newestCompleted, fragment.id <= newestCompleted { return nil }
        var partial = partials[fragment.id] ?? Partial()
        if partial.pieces[fragment.index] == nil {
            partial.pieces[fragment.index] = fragment.contents
        }
        if fragment.isFinal {
            partial.total = Int(fragment.index) + 1
        }
        if let total = partial.total, partial.pieces.count >= total,
           (0..<total).allSatisfy({ partial.pieces[UInt16($0)] != nil }) {
            var payload = Data()
            for i in 0..<total { payload.append(partial.pieces[UInt16(i)]!) }
            newestCompleted = fragment.id
            partials = partials.filter { $0.key > fragment.id }
            return payload
        }
        partials[fragment.id] = partial
        if partials.count > maxPartials, let oldest = partials.keys.min() {
            partials.removeValue(forKey: oldest)
        }
        return nil
    }

    var pendingCount: Int { partials.count }
}
