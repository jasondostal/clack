import Foundation

/// What went wrong with an SFTP operation. Server statuses map to the first cases;
/// the description is a sentence the UI can show as is.
///
/// Connecting can also throw `ClackTransport.TransportError` (connect, auth, host key).
public enum SFTPError: Error, Equatable, Sendable {
    /// SSH_FX_NO_SUCH_FILE. `path` is what the request named (if it named one).
    case noSuchFile(path: String?, message: String)
    /// SSH_FX_PERMISSION_DENIED.
    case permissionDenied(path: String?, message: String)
    /// SSH_FX_FAILURE: the server's catch-all (e.g. directory not empty, file exists).
    case failure(path: String?, message: String)
    /// SSH_FX_OP_UNSUPPORTED.
    case unsupported(String)
    /// SSH_FX_BAD_MESSAGE or any other code.
    case server(code: UInt32, message: String)
    /// The connection or channel went away; every request still waiting gets this.
    case connectionLost(String)
    /// The client was closed before or while the request ran.
    case closed
    /// The server sent something that isn't SFTP v3.
    case protocolViolation(String)
    /// A local file couldn't be read or written.
    case localFile(String)

    static func fromStatus(code: UInt32, message: String, path: String?) -> SFTPError {
        let text = message.isEmpty ? defaultMessage(code) : message
        switch SFTPStatusCode(rawValue: code) {
        case .noSuchFile: return .noSuchFile(path: path, message: text)
        case .permissionDenied: return .permissionDenied(path: path, message: text)
        case .failure: return .failure(path: path, message: text)
        case .opUnsupported: return .unsupported(text)
        case .noConnection, .connectionLost: return .connectionLost(text)
        default: return .server(code: code, message: text)
        }
    }

    private static func defaultMessage(_ code: UInt32) -> String {
        switch SFTPStatusCode(rawValue: code) {
        case .eof: return "End of file"
        case .noSuchFile: return "No such file"
        case .permissionDenied: return "Permission denied"
        case .failure: return "Failure"
        case .badMessage: return "Bad message"
        case .noConnection: return "No connection"
        case .connectionLost: return "Connection lost"
        case .opUnsupported: return "Operation unsupported"
        default: return "Error \(code)"
        }
    }
}

extension SFTPError: CustomStringConvertible, LocalizedError {
    public var description: String {
        func named(_ path: String?, _ text: String) -> String {
            guard let path, !path.isEmpty else { return text }
            return "\(text): \(path)"
        }
        switch self {
        case .noSuchFile(let path, let message): return named(path, message)
        case .permissionDenied(let path, let message): return named(path, message)
        case .failure(let path, let message): return named(path, message)
        case .unsupported(let message): return "The server doesn't support that (\(message))."
        case .server(let code, let message): return "Server error \(code): \(message)"
        case .connectionLost(let message): return "Connection lost: \(message)"
        case .closed: return "The file connection is closed."
        case .protocolViolation(let message): return "The server sent something unexpected (\(message))."
        case .localFile(let message): return message
        }
    }

    public var errorDescription: String? { description }
}
