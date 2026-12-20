import Foundation
import Network

/// A TLS connection that reads lines and fixed-size chunks, for IMAP and SMTP.
/// Used by one task at a time (inside `GmailClient`), so it needs no locking of its own.
nonisolated final class MailSocket: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()
    private var isClosed = false

    init(host: String, port: UInt16) {
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tls
        )
    }

    deinit { connection.cancel() }

    private let queue = DispatchQueue(label: "toolkit.gmail.socket")
    /// Set when the watchdog closed the connection, so the error says it timed out.
    private var timedOut = false

    /// Closes the connection if nothing comes back within `seconds`, which ends a stuck wait.
    private func watchdog(_ seconds: Double) -> DispatchWorkItem {
        let item = DispatchWorkItem { [weak self] in
            self?.timedOut = true
            self?.connection.cancel()
        }
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

    private func failure(_ message: String) -> GmailError {
        timedOut ? .timedOut : .connection(message)
    }

    func open() async throws {
        let timer = watchdog(20)
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            connection.stateUpdateHandler = { [weak self] state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume()
                case .failed(let error), .waiting(let error):
                    resumed = true
                    self?.connection.cancel()
                    continuation.resume(throwing: self?.failure(error.localizedDescription) ?? .connection(""))
                case .cancelled:
                    resumed = true
                    continuation.resume(throwing: self?.failure("The connection was closed.") ?? .timedOut)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func close() {
        isClosed = true
        connection.cancel()
    }

    var isOpen: Bool { !isClosed && connection.state == .ready }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: GmailError.connection(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func send(_ text: String) async throws {
        try await send(Data(text.utf8))
    }

    /// The next line, without its CRLF.
    func readLine(timeout: Double = 30) async throws -> Data {
        while true {
            if let range = buffer.firstRange(of: Data([13, 10])) {
                let line = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                return line
            }
            try await receiveMore(timeout: timeout)
        }
    }

    func readBytes(_ count: Int) async throws -> Data {
        while buffer.count < count {
            try await receiveMore()
        }
        let chunk = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(chunk)
    }

    private func receiveMore(timeout: Double = 30) async throws {
        let timer = watchdog(timeout)
        defer { timer.cancel() }
        let chunk: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: self?.failure(error.localizedDescription) ?? .timedOut)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(throwing: GmailError.connection("Gmail closed the connection."))
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
        buffer.append(chunk)
    }
}

nonisolated enum GmailError: LocalizedError, Equatable {
    case notConfigured
    case authentication(String)
    case server(String)
    case connection(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Add your Gmail address and app password in Settings › Quick Search Issues."
        case .authentication(let detail):
            "Gmail didn't accept the address or app password. \(detail)"
        case .server(let detail):
            detail
        case .connection(let detail):
            "Couldn't reach Gmail. \(detail)"
        case .timedOut:
            "Gmail took too long to answer."
        }
    }

    /// Errors after which the connection can't be reused.
    var dropsConnection: Bool {
        switch self {
        case .connection, .timedOut: true
        default: false
        }
    }
}
