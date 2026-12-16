import ClackTransport
import Foundation
import GhosttyVt

/// A data message can stop anywhere in GHOSTSNP, or already contain live VT
/// after its last record. Only parse framing here. libghostty-vt validates and
/// decodes the actual records, including CRCs and the in-flight parser state.
struct RexSnapshot {
    private static let header = Data("GHOSTSNP".utf8) + [1, 0]
    private static let limit = 32 * 1024 * 1024
    private static let invalid = TransportError.connectFailed("Invalid, oversized or incompatible Rex terminal snapshot.")
    private var bytes = Data()
    private var offset = 0

    mutating func append(_ data: Data) throws -> (screen: Data, live: Data)? {
        bytes.append(data)
        if offset == 0 {
            guard bytes.count >= 10 else { return nil }
            guard bytes.starts(with: Self.header) else { throw Self.invalid }
            offset = 10
        }
        while bytes.count >= offset + 10 {
            let tag = UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
            let length = bytes[(offset + 2)..<(offset + 6)].reversed().reduce(0) { $0 * 256 + Int($1) }
            let end = offset + 10 + length
            guard end <= Self.limit else { throw Self.invalid }
            guard bytes.count >= end else { return nil }
            offset = end
            if tag == 6 {
                let screen = try Self.decode(bytes.prefix(end))
                return (screen, Data(bytes.dropFirst(end)))
            }
        }
        return nil
    }

    private static func check(_ code: GhosttyResult) throws {
        guard code == GHOSTTY_SUCCESS else { throw invalid }
    }

    private static func decode(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { raw in
            var decoder: GhosttySnapshotDecoder?
            try check(ghostty_snapshot_decoder_new_buf(nil, &decoder, raw.bindMemory(to: UInt8.self).baseAddress, raw.count))
            defer { ghostty_snapshot_decoder_free(decoder) }
            var maximum = 65536
            var retain = true
            var images: UInt64 = 0
            try check(ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES, &maximum))
            try check(ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_RETAIN_CONTINUATION, &retain))
            try check(ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_KITTY_IMAGE_STORAGE_LIMIT, &images))
            var terminal: GhosttyTerminal?
            try check(ghostty_snapshot_decoder_decode(decoder, &terminal))
            guard let terminal else { throw invalid }
            defer { ghostty_terminal_free(terminal) }
            var consumed = 0
            try check(ghostty_snapshot_decoder_get(decoder, GHOSTTY_SNAPSHOT_DECODER_DATA_SOURCE_OFFSET, &consumed))
            guard consumed == raw.count else { throw invalid }

            var pending = [UInt8](repeating: 0, count: maximum)
            var count = 0
            try check(ghostty_terminal_continuation_buf(terminal, &pending, maximum, &count))
            var active = GHOSTTY_TERMINAL_SCREEN_PRIMARY
            try check(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &active))
            var screen = try redraw(terminal)
            var result = Data()
            if active == GHOSTTY_TERMINAL_SCREEN_ALTERNATE {
                // SwiftTerm copies the shell's cursor into the new buffer.
                // The formatter draws the alternate screen relative to (1, 1).
                // Home only AFTER DECSET saves the shell's return position.
                let switches = [1049, 1047, 47].compactMap { mode in
                    screen.range(of: Data("\u{1b}[?\(mode)h".utf8))?.upperBound
                }
                if let start = switches.min() {
                    screen.insert(contentsOf: "\u{1b}[H\u{1b}[0m".utf8, at: start)
                }
                // SwiftTerm makes the cursor visible on a buffer switch, after
                // the formatter has already emitted the cursor mode.
                var cursorVisible = true
                try check(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &cursorVisible))
                if !cursorVisible { screen.append(Data("\u{1b}[?25l".utf8)) }
                // Preserve the shell underneath e.g. vim so returning to it works.
                Data("\u{1b}[?1049l".utf8).withUnsafeBytes {
                    ghostty_terminal_vt_write(terminal, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
                }
                result.append(try redraw(terminal))
            }
            guard result.count + screen.count + count <= limit else { throw invalid }
            result.append(screen)
            result.append(contentsOf: pending.prefix(count))
            return result
        }
    }

    private static func redraw(_ terminal: GhosttyTerminal) throws -> Data {
        var formatter: GhosttyFormatter?
        try check(ghostty_formatter_terminal_new(nil, &formatter, terminal))
        defer { ghostty_formatter_free(formatter) }
        var vt = GHOSTTY_FORMATTER_FORMAT_VT
        try check(ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &vt))
        var extras = UInt32(GHOSTTY_FORMATTER_EXTRA_CURSOR | GHOSTTY_FORMATTER_EXTRA_STYLE |
                            GHOSTTY_FORMATTER_EXTRA_MODES | GHOSTTY_FORMATTER_EXTRA_SCROLLING_REGION)
        try check(ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EXTRAS, &extras))
        var pointer: UnsafeMutablePointer<UInt8>?
        var length = 0
        try check(ghostty_formatter_format_alloc(formatter, nil, &pointer, &length))
        defer { ghostty_free(nil, pointer, length) }
        guard let pointer, length <= limit else { throw invalid }
        return Data(bytes: pointer, count: length)
    }
}

/// Rex places resize notifications inside the VT stream. Only consume APCs
/// bearing this connection's nonce, even if split over several messages.
struct RexOutput {
    private let marker: Data
    private let terminator = Data([0x1b, 0x5c])
    private var pending = Data()

    init(nonce: UInt64) { marker = Data("\u{1b}_rex1;\(nonce);".utf8) }

    mutating func filter(_ data: Data) throws -> Data {
        pending.append(data)
        var result = Data()
        while let start = pending.range(of: marker) {
            result.append(pending[..<start.lowerBound])
            pending.removeSubrange(..<start.lowerBound)
            let end = pending.range(of: terminator)?.upperBound
            guard (end ?? pending.endIndex) - pending.startIndex <= 65536 else {
                throw TransportError.connectionLost("Oversized Rex control message.")
            }
            guard let end else { return result }
            pending.removeSubrange(..<end)
        }
        if let esc = pending.suffix(marker.count - 1).lastIndex(of: 0x1b),
           marker.starts(with: pending[esc...]) {
            result.append(pending[..<esc])
            pending.removeSubrange(..<esc)
        } else {
            result.append(pending)
            pending = Data()
        }
        return result
    }
}
