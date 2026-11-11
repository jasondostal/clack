// zlib-format (RFC 1950: 2-byte header, deflate, Adler-32 trailer) compression of the
// serialized transport instruction, using the system libz.
//
// Protocol facts: mosh compresses each whole serialized transport instruction with
// zlib's one-shot compress()/uncompress() (so zlib format, not raw deflate and not
// gzip) BEFORE fragmenting it; the receiver reassembles all fragments, then
// decompresses. mosh caps the decompressed size at 2048*2048 bytes.
//
// Apple's Compression framework only speaks raw deflate, so libz is used directly.

import Foundation
import zlib

enum ZlibError: Error, Equatable {
    case compressFailed(Int32)
    case decompressFailed(Int32)
    case tooLarge
}

enum Zlib {
    /// Same limit the reference server uses for one decompressed instruction.
    static let maxDecompressedSize = 2048 * 2048

    static func compress(_ input: Data) throws -> Data {
        var bound = compressBound(uLong(input.count))
        var output = Data(count: Int(bound))
        let status: Int32 = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inp in
                zlib.compress2(
                    out.bindMemory(to: Bytef.self).baseAddress, &bound,
                    inp.bindMemory(to: Bytef.self).baseAddress, uLong(input.count), Z_DEFAULT_COMPRESSION
                )
            }
        }
        guard status == Z_OK else { throw ZlibError.compressFailed(status) }
        output.count = Int(bound)
        return output
    }

    static func decompress(_ input: Data, limit: Int = maxDecompressedSize) throws -> Data {
        var stream = z_stream()
        var status = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw ZlibError.decompressFailed(status) }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunk = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        let source = [UInt8](input)
        return try source.withUnsafeBufferPointer { src -> Data in
            stream.next_in = UnsafeMutablePointer(mutating: src.baseAddress)
            stream.avail_in = uInt(src.count)
            repeat {
                status = buffer.withUnsafeMutableBufferPointer { buf -> Int32 in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(chunk)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw ZlibError.decompressFailed(status) }
                let produced = chunk - Int(stream.avail_out)
                output.append(contentsOf: buffer[0..<produced])
                if output.count > limit { throw ZlibError.tooLarge }
                if status == Z_OK && produced == 0 && stream.avail_in == 0 {
                    // Input ended before the stream did.
                    throw ZlibError.decompressFailed(Z_BUF_ERROR)
                }
            } while status != Z_STREAM_END
            return output
        }
    }
}
