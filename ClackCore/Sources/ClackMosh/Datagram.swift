// The datagram layer: one encrypted UDP datagram per packet.
//
// Protocol facts relied on:
// - Session key: 16 random octets, printed by the server as 22 characters of standard
//   base64 with the trailing "==" removed.
// - Wire datagram = 8-octet big-endian "nonce word" || OCB ciphertext || 16-octet tag.
// - The 12-octet OCB nonce is 4 zero octets followed by the 8-octet nonce word.
// - Nonce word: top bit = direction (0 = to server, 1 = to client); the low 63 bits are
//   the sender's packet sequence number, which starts at 0, increments per datagram and
//   never repeats for a key. The direction bit stops a datagram being reflected back at
//   its sender; receivers drop datagrams flagged with their own direction.
// - Plaintext = 2-octet big-endian timestamp || 2-octet big-endian timestamp reply ||
//   payload (one transport fragment).
// - Timestamps are the sender's millisecond clock mod 65536; 0xFFFF means "none" and is
//   never sent as a real timestamp (it is bumped to 0).
// - Timestamp reply: the last timestamp heard from the peer, advanced by how long it was
//   held, sent once and only if heard within the last second. The peer computes
//   RTT = now16 - reply (mod 65536), ignores samples >= 5000 ms, and keeps an RFC
//   6298-style SRTT/RTTVAR (alpha 1/8, beta 1/4; initial SRTT 1000, RTTVAR 500).
// - Only datagrams with a sequence number >= the next expected one update the
//   timestamp/RTT state (and, on the server, the client's roaming address). Older ones
//   are still delivered upward.

import Foundation

enum Direction: UInt64 {
    case toServer = 0
    case toClient = 1
}

struct MoshKey: Equatable, Sendable {
    let bytes: [UInt8]

    /// Accepts exactly the server's printable form: 22 base64 characters.
    init?(printable: String) {
        guard printable.count == 22,
              printable.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/") }),
              let data = Data(base64Encoded: printable + "==") , data.count == 16,
              // Reject keys with non-zero padding bits (not a canonical encoding of 16 octets).
              data.base64EncodedString().prefix(22) == printable[...]
        else { return nil }
        bytes = [UInt8](data)
    }

    init(bytes: [UInt8]) {
        precondition(bytes.count == 16)
        self.bytes = bytes
    }

    var printable: String { String(Data(bytes).base64EncodedString().prefix(22)) }
}

struct Packet: Equatable {
    var seq: UInt64
    var direction: Direction
    var timestamp: UInt16
    var timestampReply: UInt16
    var payload: Data

    static let noTimestamp: UInt16 = 0xFFFF
}

enum DatagramError: Error, Equatable {
    case tooShort
    case authenticationFailed
}

/// Seals and opens datagrams for one session key.
final class DatagramCodec: @unchecked Sendable {
    static let sequenceMask: UInt64 = ~(1 << 63)
    /// nonce word + tag + the two timestamps.
    static let overhead = 8 + AESOCB.tagLength + 4

    private let ocb: AESOCB

    init(key: MoshKey) throws {
        ocb = try AESOCB(key: key.bytes)
    }

    func seal(_ packet: Packet) -> Data {
        let word = (packet.direction.rawValue << 63) | (packet.seq & Self.sequenceMask)
        var plaintext = [UInt8]()
        plaintext.reserveCapacity(4 + packet.payload.count)
        plaintext.append(UInt8(packet.timestamp >> 8))
        plaintext.append(UInt8(packet.timestamp & 0xFF))
        plaintext.append(UInt8(packet.timestampReply >> 8))
        plaintext.append(UInt8(packet.timestampReply & 0xFF))
        plaintext += packet.payload
        let wordBytes = Self.bigEndian(word)
        // Cannot fail: the nonce length is fixed at 12.
        let sealed = try! ocb.seal(nonce: [0, 0, 0, 0] + wordBytes, plaintext: plaintext)
        var out = Data(wordBytes)
        out.append(contentsOf: sealed)
        return out
    }

    func open(_ datagram: Data) throws -> Packet {
        let bytes = [UInt8](datagram)
        guard bytes.count >= 8 + AESOCB.tagLength + 4 else { throw DatagramError.tooShort }
        let wordBytes = Array(bytes[0..<8])
        let plaintext: [UInt8]
        do {
            plaintext = try ocb.open(nonce: [0, 0, 0, 0] + wordBytes, ciphertext: Array(bytes[8...]))
        } catch {
            throw DatagramError.authenticationFailed
        }
        guard plaintext.count >= 4 else { throw DatagramError.tooShort }
        let word = wordBytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Packet(
            seq: word & Self.sequenceMask,
            direction: (word >> 63) == 1 ? .toClient : .toServer,
            timestamp: UInt16(plaintext[0]) << 8 | UInt16(plaintext[1]),
            timestampReply: UInt16(plaintext[2]) << 8 | UInt16(plaintext[3]),
            payload: Data(plaintext[4...])
        )
    }

    static func bigEndian(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * UInt64($0))) }
    }
}

/// Milliseconds mod 65536, never the "none" marker.
func timestamp16(_ nowMs: UInt64) -> UInt16 {
    let ts = UInt16(truncatingIfNeeded: nowMs)
    return ts == Packet.noTimestamp ? 0 : ts
}
