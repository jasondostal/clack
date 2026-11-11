// Minimal protobuf (proto2 wire format) for exactly the three message families mosh
// puts on the wire. Hand-written so the package needs no protobuf dependency.
//
// Protocol facts (field numbers and types, from mosh's .proto definitions):
//
// Transport instruction (the outer message of every reassembled datagram payload):
//   1 protocol_version uint32 (currently 2)   2 old_num uint64   3 new_num uint64
//   4 ack_num uint64   5 throwaway_num uint64   6 diff bytes   7 chaff bytes
//   A state number of 2^64-1 means "shutdown".
//
// User stream (client -> server), carried in `diff`:
//   UserMessage { repeated Instruction instruction = 1 }
//   Instruction extensions: 2 = Keystroke { bytes keys = 4 },
//                           3 = Resize { int32 width = 5, int32 height = 6 }
//
// Host stream (server -> client), carried in `diff`:
//   HostMessage { repeated Instruction instruction = 1 }
//   Instruction extensions: 2 = HostBytes { bytes hoststring = 4 },
//                           3 = Resize { int32 width = 5, int32 height = 6 },
//                           7 = EchoAck { uint64 echo_ack_num = 8 }
//
// proto2 extensions are encoded exactly like ordinary fields with those numbers.
// Unknown fields are skipped, so a newer server adding fields does not break us.

import Foundation

enum ProtobufError: Error, Equatable {
    case truncated
    case badVarint
    case unsupportedWireType(Int)
}

// MARK: - Wire primitives

struct ProtoWriter {
    private(set) var data = Data()

    mutating func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private mutating func key(_ field: Int, _ wireType: Int) {
        varint(UInt64(field << 3 | wireType))
    }

    mutating func uint(_ field: Int, _ value: UInt64) {
        key(field, 0)
        varint(value)
    }

    /// int32 uses plain (not zigzag) varints; negatives sign-extend to 10 bytes.
    mutating func int32(_ field: Int, _ value: Int32) {
        key(field, 0)
        varint(UInt64(bitPattern: Int64(value)))
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        key(field, 2)
        varint(UInt64(value.count))
        data.append(value)
    }
}

enum ProtoValue {
    case varint(UInt64)
    case bytes(Data)
    case fixed64(UInt64)
    case fixed32(UInt32)
}

struct ProtoReader {
    private let data: Data
    private var index: Data.Index

    init(_ data: Data) {
        self.data = data
        self.index = data.startIndex
    }

    private mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < data.endIndex else { throw ProtobufError.truncated }
            let byte = data[index]
            index += 1
            if shift == 63 && byte > 1 { throw ProtobufError.badVarint }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { throw ProtobufError.badVarint }
        }
    }

    private mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, data.endIndex - index >= count else { throw ProtobufError.truncated }
        let slice = data[index..<(index + count)]
        index += count
        return Data(slice)
    }

    /// Next (field number, value), or nil at the end of the message.
    mutating func next() throws -> (field: Int, value: ProtoValue)? {
        guard index < data.endIndex else { return nil }
        let key = try readVarint()
        let field = Int(truncatingIfNeeded: key >> 3)
        switch Int(key & 7) {
        case 0:
            return (field, .varint(try readVarint()))
        case 1:
            let raw = try take(8)
            return (field, .fixed64(raw.reduce(0) { $0 << 8 | UInt64($1) }.byteSwapped))
        case 2:
            let length = try readVarint()
            guard length <= UInt64(Int.max) else { throw ProtobufError.truncated }
            return (field, .bytes(try take(Int(length))))
        case 5:
            let raw = try take(4)
            return (field, .fixed32(raw.reduce(0) { $0 << 8 | UInt32($1) }.byteSwapped))
        case let other:
            throw ProtobufError.unsupportedWireType(other)
        }
    }
}

// MARK: - Transport instruction

struct TransportInstruction: Equatable {
    var protocolVersion: UInt32 = 0
    var oldNum: UInt64 = 0
    var newNum: UInt64 = 0
    var ackNum: UInt64 = 0
    var throwawayNum: UInt64 = 0
    var diff = Data()
    var chaff = Data()

    func encoded() -> Data {
        var w = ProtoWriter()
        w.uint(1, UInt64(protocolVersion))
        w.uint(2, oldNum)
        w.uint(3, newNum)
        w.uint(4, ackNum)
        w.uint(5, throwawayNum)
        w.bytes(6, diff)
        w.bytes(7, chaff)
        return w.data
    }

    init(protocolVersion: UInt32 = 0, oldNum: UInt64 = 0, newNum: UInt64 = 0, ackNum: UInt64 = 0,
         throwawayNum: UInt64 = 0, diff: Data = Data(), chaff: Data = Data()) {
        self.protocolVersion = protocolVersion
        self.oldNum = oldNum
        self.newNum = newNum
        self.ackNum = ackNum
        self.throwawayNum = throwawayNum
        self.diff = diff
        self.chaff = chaff
    }

    init(decoding data: Data) throws {
        var r = ProtoReader(data)
        while let (field, value) = try r.next() {
            switch (field, value) {
            case (1, .varint(let v)): protocolVersion = UInt32(truncatingIfNeeded: v)
            case (2, .varint(let v)): oldNum = v
            case (3, .varint(let v)): newNum = v
            case (4, .varint(let v)): ackNum = v
            case (5, .varint(let v)): throwawayNum = v
            case (6, .bytes(let b)): diff = b
            case (7, .bytes(let b)): chaff = b
            default: break
            }
        }
    }
}

// MARK: - User stream (client -> server)

enum UserInstruction: Equatable {
    case keystroke(Data)
    case resize(width: Int32, height: Int32)
}

enum UserMessage {
    static func encode(_ instructions: [UserInstruction]) -> Data {
        var outer = ProtoWriter()
        for instruction in instructions {
            var inner = ProtoWriter()
            switch instruction {
            case .keystroke(let keys):
                var ks = ProtoWriter()
                ks.bytes(4, keys)
                inner.bytes(2, ks.data)
            case .resize(let width, let height):
                var rs = ProtoWriter()
                rs.int32(5, width)
                rs.int32(6, height)
                inner.bytes(3, rs.data)
            }
            outer.bytes(1, inner.data)
        }
        return outer.data
    }

    static func decode(_ data: Data) throws -> [UserInstruction] {
        var result: [UserInstruction] = []
        var outer = ProtoReader(data)
        while let (field, value) = try outer.next() {
            guard field == 1, case .bytes(let instruction) = value else { continue }
            var inner = ProtoReader(instruction)
            while let (ext, payload) = try inner.next() {
                guard case .bytes(let body) = payload else { continue }
                if ext == 2 {
                    var keys = Data()
                    var r = ProtoReader(body)
                    while let (f, v) = try r.next() { if f == 4, case .bytes(let b) = v { keys = b } }
                    result.append(.keystroke(keys))
                } else if ext == 3 {
                    let (w, h) = try decodeResize(body)
                    result.append(.resize(width: w, height: h))
                }
            }
        }
        return result
    }
}

// MARK: - Host stream (server -> client)

enum HostInstruction: Equatable {
    /// Terminal bytes that take the client's screen from the old state to the new one.
    case hostBytes(Data)
    case resize(width: Int32, height: Int32)
    /// For predictive echo (not used here).
    case echoAck(UInt64)
}

enum HostMessage {
    static func encode(_ instructions: [HostInstruction]) -> Data {
        var outer = ProtoWriter()
        for instruction in instructions {
            var inner = ProtoWriter()
            switch instruction {
            case .hostBytes(let bytes):
                var hb = ProtoWriter()
                hb.bytes(4, bytes)
                inner.bytes(2, hb.data)
            case .resize(let width, let height):
                var rs = ProtoWriter()
                rs.int32(5, width)
                rs.int32(6, height)
                inner.bytes(3, rs.data)
            case .echoAck(let num):
                var ea = ProtoWriter()
                ea.uint(8, num)
                inner.bytes(7, ea.data)
            }
            outer.bytes(1, inner.data)
        }
        return outer.data
    }

    static func decode(_ data: Data) throws -> [HostInstruction] {
        var result: [HostInstruction] = []
        var outer = ProtoReader(data)
        while let (field, value) = try outer.next() {
            guard field == 1, case .bytes(let instruction) = value else { continue }
            var inner = ProtoReader(instruction)
            while let (ext, payload) = try inner.next() {
                guard case .bytes(let body) = payload else { continue }
                switch ext {
                case 2:
                    var bytes = Data()
                    var r = ProtoReader(body)
                    while let (f, v) = try r.next() { if f == 4, case .bytes(let b) = v { bytes = b } }
                    result.append(.hostBytes(bytes))
                case 3:
                    let (w, h) = try decodeResize(body)
                    result.append(.resize(width: w, height: h))
                case 7:
                    var num: UInt64 = 0
                    var r = ProtoReader(body)
                    while let (f, v) = try r.next() { if f == 8, case .varint(let n) = v { num = n } }
                    result.append(.echoAck(num))
                default:
                    break
                }
            }
        }
        return result
    }
}

private func decodeResize(_ body: Data) throws -> (Int32, Int32) {
    var width: Int32 = 0
    var height: Int32 = 0
    var r = ProtoReader(body)
    while let (f, v) = try r.next() {
        guard case .varint(let n) = v else { continue }
        if f == 5 { width = Int32(truncatingIfNeeded: n) }
        if f == 6 { height = Int32(truncatingIfNeeded: n) }
    }
    return (width, height)
}
