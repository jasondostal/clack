import Foundation
import XCTest

/// Plain blocking sockets on 127.0.0.1 for forwarding tests: an echo server the test
/// starts, and a client that writes and reads at the same time (so a big transfer
/// through an echo can't deadlock on full buffers).
enum LoopbackSocket {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static func connect(port: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(description: "socket: \(errno)") }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw Failure(description: "connect to \(port): \(String(cString: strerror(code)))")
        }
        return fd
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw Failure(description: "write: \(String(cString: strerror(errno)))")
                }
                offset += n
            }
        }
    }

    /// Reads until EOF (or until `limit` bytes).
    static func readAll(_ fd: Int32, limit: Int = .max) -> Data {
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while out.count < limit {
            let n = read(fd, &buffer, min(buffer.count, limit - out.count))
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            out.append(buffer, count: n)
        }
        return out
    }

    static func readExactly(_ fd: Int32, _ count: Int) -> Data {
        readAll(fd, limit: count)
    }

    /// Connects, sends `data` while reading, half-closes after sending, and returns
    /// everything read until the other side closes.
    static func exchange(port: Int, data: Data, timeout: Double = 60) async throws -> Data {
        let fd = try connect(port: port)
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        defer { close(fd) }
        let writer = Task.detached {
            try writeAll(fd, data)
            shutdown(fd, SHUT_WR)
        }
        let received = await Task.detached { readAll(fd) }.value
        try await writer.value
        return received
    }
}

/// An echo server on 127.0.0.1 (random port): writes back what it reads; on EOF from
/// the client, finishes writing and half-closes too (so half-close is observable).
final class EchoServer: @unchecked Sendable {
    let port: Int
    private let fd: Int32
    private let lock = NSLock()
    private var accepted = 0
    private var stopped = false

    var connectionsAccepted: Int { lock.withLock { accepted } }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
                Darwin.bind(fd, pointer, length) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard ok, listen(fd, 128) == 0 else {
            close(fd)
            throw LoopbackSocket.Failure(description: "echo server bind/listen: \(errno)")
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    func stop() {
        lock.withLock { stopped = true }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    private func acceptLoop() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if lock.withLock({ stopped }) { return }
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            lock.withLock { accepted += 1 }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            Thread {
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = read(client, &buffer, buffer.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    var offset = 0
                    while offset < n {
                        let w = buffer.withUnsafeBytes { Darwin.write(client, $0.baseAddress! + offset, n - offset) }
                        if w <= 0 { break }
                        offset += w
                    }
                }
                shutdown(client, SHUT_WR)
                close(client)
            }.start()
        }
    }
}

/// A listener that accepts nothing in particular: holds a port so binding it fails.
final class PortHolder {
    let port: Int
    private let fd: Int32

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
                Darwin.bind(fd, pointer, length) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard ok, listen(fd, 1) == 0 else { throw LoopbackSocket.Failure(description: "holder bind: \(errno)") }
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func release() { close(fd) }
}
