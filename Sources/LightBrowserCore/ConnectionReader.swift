#if canImport(Network)
import Foundation
import Network

/// Buffered reads on top of an `NWConnection`, used for protocol handshakes.
/// Not thread-safe: use it only from the connection's queue.
public final class ConnectionReader {
    public let connection: NWConnection
    private var buffer = Data()
    public static let chunkSize = 64 * 1024

    public init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// Bytes received but not yet consumed by a read.
    public var bufferedCount: Int { buffer.count }

    /// Returns and clears everything buffered so far.
    public func takeBuffered() -> Data {
        let out = buffer
        buffer = Data()
        return out
    }

    public func read(exactly count: Int, completion: @escaping (Result<Data, Error>) -> Void) {
        if buffer.count >= count {
            let out = Data(buffer.prefix(count))
            buffer = Data(buffer.dropFirst(count))
            completion(.success(out))
            return
        }
        fill { [self] error in
            if let error { completion(.failure(error)); return }
            read(exactly: count, completion: completion)
        }
    }

    /// Reads through the first `\r\n\r\n` and returns the head (terminator included).
    public func readHTTPHead(maxLength: Int = 64 * 1024, completion: @escaping (Result<Data, Error>) -> Void) {
        if let length = HTTPRequestHead.headLength(in: buffer) {
            let out = Data(buffer.prefix(length))
            buffer = Data(buffer.dropFirst(length))
            completion(.success(out))
            return
        }
        if buffer.count > maxLength {
            completion(.failure(TunnelError.headerTooLarge))
            return
        }
        fill { [self] error in
            if let error { completion(.failure(error)); return }
            readHTTPHead(maxLength: maxLength, completion: completion)
        }
    }

    private func fill(_ done: @escaping (Error?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                buffer.append(data)
                done(nil)
            } else if let error {
                done(TunnelError.network(error.localizedDescription))
            } else if isComplete {
                done(TunnelError.connectionClosed)
            } else {
                done(nil)
            }
        }
    }

    // MARK: async conveniences

    private func onQueue(_ work: @escaping () -> Void) {
        if let queue = connection.queue { queue.async(execute: work) } else { work() }
    }

    public func read(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            onQueue { self.read(exactly: count) { cont.resume(with: $0) } }
        }
    }

    public func readHTTPHead() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            onQueue { self.readHTTPHead { cont.resume(with: $0) } }
        }
    }

    /// Reads until the peer closes its sending side.
    public func readToEnd(limit: Int = 16 * 1024 * 1024) async throws -> Data {
        var collected = Data()
        while true {
            let chunk: Data? = try await withCheckedThrowingContinuation { cont in
                let work = {
                    if !self.buffer.isEmpty {
                        cont.resume(returning: self.takeBuffered())
                        return
                    }
                    self.fill { error in
                        if let closed = error as? TunnelError, closed == .connectionClosed {
                            cont.resume(returning: nil)
                        } else if let error {
                            cont.resume(throwing: error)
                        } else {
                            cont.resume(returning: self.takeBuffered())
                        }
                    }
                }
                self.onQueue(work)
            }
            guard let chunk else { return collected }
            collected.append(chunk)
            if collected.count > limit { throw TunnelError.headerTooLarge }
        }
    }
}

public extension NWConnection {
    /// Sends `data`, completing once the stack has processed it.
    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        send(content: data, completion: .contentProcessed { error in completion(error) })
    }

    func sendAsync(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Half-closes the sending side (TCP FIN).
    func sendEndOfStream() {
        send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
    }

    /// Starts the connection and waits until it is ready (or fails / times out).
    func startAndWait(queue: DispatchQueue, timeout: TimeInterval = 15) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { cont.resume() }
                case .failed(let error), .waiting(let error):
                    if once.claim() { cont.resume(throwing: TunnelError.network(error.localizedDescription)) }
                case .cancelled:
                    if once.claim() { cont.resume(throwing: TunnelError.connectionClosed) }
                default:
                    break
                }
            }
            start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if once.claim() {
                    self.cancel()
                    cont.resume(throwing: TunnelError.timeout)
                }
            }
        }
    }
}

/// A thread-safe "first caller wins" flag.
public final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    public init() {}

    /// Returns `true` exactly once.
    public func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
#endif
