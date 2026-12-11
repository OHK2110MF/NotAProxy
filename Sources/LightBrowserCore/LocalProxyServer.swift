#if canImport(Network)
import Foundation
import Network

/// Thread-safe holder of the current settings, read by every new tunnel.
public final class ProxyRuntime: @unchecked Sendable {
    private let lock = NSLock()
    private var _settings: ProxySettings

    public init(settings: ProxySettings) {
        _settings = settings
    }

    public var settings: ProxySettings {
        get { lock.lock(); defer { lock.unlock() }; return _settings }
        set { lock.lock(); _settings = newValue; lock.unlock() }
    }

    public func resolve(host: String) -> RouteResolution {
        settings.resolve(host: host)
    }
}

/// Opens outbound TCP streams either directly or through an upstream SOCKS5 / HTTP CONNECT proxy.
public enum UpstreamConnector {
    public static let connectTimeout: TimeInterval = 20

    /// On success the returned reader's connection is a raw byte stream to `target`.
    /// Bytes the proxy sent after its handshake reply stay buffered in the reader.
    public static func open(to target: HostPort,
                            via upstream: UpstreamProxy?,
                            queue: DispatchQueue,
                            completion: @escaping (Result<ConnectionReader, Error>) -> Void) {
        let endpointHost: String
        let endpointPort: UInt16
        if let upstream {
            endpointHost = upstream.host
            endpointPort = upstream.port
        } else {
            endpointHost = target.host
            endpointPort = target.port
        }
        guard let port = NWEndpoint.Port(rawValue: endpointPort), endpointPort > 0 else {
            completion(.failure(TunnelError.invalidTarget("\(endpointHost):\(endpointPort)")))
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(endpointHost), port: port, using: .tcp)
        let reader = ConnectionReader(connection)
        let once = OnceFlag()

        func finish(_ result: Result<ConnectionReader, Error>) {
            guard once.claim() else { return }
            if case .failure = result { connection.cancel() }
            completion(result)
        }

        queue.asyncAfter(deadline: .now() + connectTimeout) {
            finish(.failure(TunnelError.timeout))
        }

        let started = OnceFlag()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard started.claim() else { return }
                guard let upstream else { finish(.success(reader)); return }
                handshake(reader: reader, upstream: upstream, target: target) { error in
                    if let error { finish(.failure(error)) } else { finish(.success(reader)) }
                }
            case .failed(let error), .waiting(let error):
                finish(.failure(TunnelError.network(error.localizedDescription)))
            case .cancelled:
                finish(.failure(TunnelError.connectionClosed))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    static func handshake(reader: ConnectionReader, upstream: UpstreamProxy, target: HostPort,
                          completion: @escaping (Error?) -> Void) {
        switch upstream.type {
        case .socks5: socks5Handshake(reader: reader, upstream: upstream, target: target, completion: completion)
        case .httpConnect: httpConnectHandshake(reader: reader, upstream: upstream, target: target, completion: completion)
        }
    }

    static func socks5Handshake(reader: ConnectionReader, upstream: UpstreamProxy, target: HostPort,
                                completion: @escaping (Error?) -> Void) {
        let conn = reader.connection
        let request: [UInt8]
        do { request = try SOCKS5.connectRequest(to: target) } catch { completion(error); return }

        func sendConnect() {
            conn.send(Data(request)) { error in
                if let error { completion(TunnelError.network(error.localizedDescription)); return }
                reader.read(exactly: 5) { result in
                    switch result {
                    case .failure(let error): completion(error)
                    case .success(let header):
                        let headerBytes = [UInt8](header)
                        let total: Int
                        do { total = try SOCKS5.replyLength(header: headerBytes) } catch { completion(error); return }
                        reader.read(exactly: total - 5) { rest in
                            switch rest {
                            case .failure(let error): completion(error)
                            case .success(let tail):
                                do {
                                    try SOCKS5.parseConnectReply(headerBytes + [UInt8](tail))
                                    completion(nil)
                                } catch { completion(error) }
                            }
                        }
                    }
                }
            }
        }

        conn.send(Data(SOCKS5.greeting(offerUserPass: upstream.hasCredentials))) { error in
            if let error { completion(TunnelError.network(error.localizedDescription)); return }
            reader.read(exactly: 2) { result in
                let method: UInt8
                do { method = try SOCKS5.parseMethodSelection([UInt8](result.get())) } catch { completion(error); return }
                guard method == SOCKS5.methodUserPass else { sendConnect(); return }
                guard upstream.hasCredentials else { completion(TunnelError.socksNoAcceptableMethod); return }
                let auth: [UInt8]
                do {
                    auth = try SOCKS5.userPassRequest(username: upstream.username, password: upstream.password)
                } catch { completion(error); return }
                conn.send(Data(auth)) { error in
                    if let error { completion(TunnelError.network(error.localizedDescription)); return }
                    reader.read(exactly: 2) { reply in
                        do {
                            try SOCKS5.parseUserPassReply([UInt8](reply.get()))
                            sendConnect()
                        } catch { completion(error) }
                    }
                }
            }
        }
    }

    static func httpConnectHandshake(reader: ConnectionReader, upstream: UpstreamProxy, target: HostPort,
                                     completion: @escaping (Error?) -> Void) {
        let request = HTTPConnect.request(to: target, username: upstream.username, password: upstream.password)
        reader.connection.send(request) { error in
            if let error { completion(TunnelError.network(error.localizedDescription)); return }
            reader.readHTTPHead { result in
                do {
                    let status = try HTTPConnect.parseStatus(head: result.get())
                    completion((200..<300).contains(status) ? nil : TunnelError.httpProxyRejected(status: status))
                } catch { completion(error) }
            }
        }
    }
}

/// The browser-facing side of the tunnelling engine: an HTTP proxy bound to 127.0.0.1.
///
/// WebKit is pointed at it via `ProxyConfiguration(httpCONNECTProxy:)`. For each request it
/// consults the `ProxyRuntime` rules and either connects straight to the destination or
/// opens a tunnel through the configured upstream SOCKS5 / HTTP CONNECT proxy.
public final class LocalProxyServer: @unchecked Sendable {
    public typealias Resolver = @Sendable (String) -> RouteResolution

    /// Called (on the server queue) for every tunnel opened: destination host and the route used.
    public var onTunnel: ((HostPort, RouteResolution) -> Void)?

    private let resolver: Resolver
    private let queue = DispatchQueue(label: "lightbrowser.local-proxy")
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: ProxySession] = [:]
    private let portLock = NSLock()
    private var _port: UInt16?

    public init(resolver: @escaping Resolver) {
        self.resolver = resolver
    }

    public convenience init(runtime: ProxyRuntime) {
        self.init(resolver: { host in runtime.resolve(host: host) })
    }

    /// The bound loopback port once started.
    public var port: UInt16? {
        portLock.lock(); defer { portLock.unlock() }
        return _port
    }

    public var activeSessionCount: Int {
        queue.sync { sessions.count }
    }

    /// Binds to `127.0.0.1:port` (0 = pick a free port).
    public func start(port requestedPort: UInt16 = 0, completion: @escaping (Result<UInt16, Error>) -> Void) {
        queue.async { [self] in
            guard listener == nil else {
                if let port { completion(.success(port)) } else { completion(.failure(TunnelError.network("starting"))) }
                return
            }
            let listener: NWListener
            do {
                listener = try LocalProxyServer.makeLoopbackListener(port: requestedPort)
            } catch {
                completion(.failure(TunnelError.network(error.localizedDescription)))
                return
            }
            self.listener = listener
            let once = OnceFlag()
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    let bound = listener?.port?.rawValue ?? requestedPort
                    self?.setPort(bound)
                    if once.claim() { completion(.success(bound)) }
                case .failed(let error):
                    self?.setPort(nil)
                    if once.claim() { completion(.failure(TunnelError.network(error.localizedDescription))) }
                    listener?.cancel()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    public func start(port: UInt16 = 0) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { cont in
            start(port: port) { cont.resume(with: $0) }
        }
    }

    public func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            setPort(nil)
            for session in sessions.values { session.close() }
            sessions.removeAll()
        }
    }

    /// A TCP listener restricted to the IPv4 loopback interface.
    public static func makeLoopbackListener(port: UInt16) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        return try NWListener(using: parameters)
    }

    private func setPort(_ value: UInt16?) {
        portLock.lock(); _port = value; portLock.unlock()
    }

    private func accept(_ connection: NWConnection) {
        // Defence in depth: only ever serve the local machine.
        if case let .hostPort(host, _) = connection.endpoint, !LocalProxyServer.isLoopback(host) {
            connection.cancel()
            return
        }
        let session = ProxySession(client: connection, queue: queue, resolver: resolver,
                                   ownPort: port) { [weak self] session in
            self?.sessions.removeValue(forKey: ObjectIdentifier(session))
        }
        session.onTunnel = onTunnel
        sessions[ObjectIdentifier(session)] = session
        session.start()
    }

    static func isLoopback(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || "\(address)".hasSuffix("127.0.0.1")
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }
}

/// One browser connection: parse the proxy request, route it, then splice bytes both ways.
final class ProxySession {
    private let client: NWConnection
    private let clientReader: ConnectionReader
    private let queue: DispatchQueue
    private let resolver: LocalProxyServer.Resolver
    private let ownPort: UInt16?
    private let onClose: (ProxySession) -> Void
    private var upstream: NWConnection?
    private var closed = false
    private var finishedDirections = 0
    var onTunnel: ((HostPort, RouteResolution) -> Void)?

    init(client: NWConnection, queue: DispatchQueue, resolver: @escaping LocalProxyServer.Resolver,
         ownPort: UInt16?, onClose: @escaping (ProxySession) -> Void) {
        self.client = client
        self.clientReader = ConnectionReader(client)
        self.queue = queue
        self.resolver = resolver
        self.ownPort = ownPort
        self.onClose = onClose
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        client.start(queue: queue)
        clientReader.readHTTPHead { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure: self.close()
            case .success(let head): self.handle(headData: head)
            }
        }
    }

    private func handle(headData: Data) {
        let head: HTTPRequestHead
        let destination: HostPort
        do {
            head = try HTTPRequestHead.parse(headData)
            destination = try head.destination()
        } catch {
            respondAndClose(ProxyResponse.error(status: 400, reason: "Bad Request", message: "\(error)"))
            return
        }

        if let ownPort, destination.port == ownPort,
           ["127.0.0.1", "localhost", "::1"].contains(destination.host.lowercased()) {
            respondAndClose(ProxyResponse.error(status: 508, reason: "Loop Detected", message: "refusing to proxy to itself"))
            return
        }

        let route = resolver(destination.host)
        onTunnel?(destination, route)
        let via: UpstreamProxy?
        switch route {
        case .blocked(let reason):
            respondAndClose(ProxyResponse.error(status: 403, reason: "Forbidden", message: reason))
            return
        case .direct:
            via = nil
        case .upstream(let proxy):
            via = proxy
        }

        UpstreamConnector.open(to: destination, via: via, queue: queue) { [weak self] result in
            guard let self, !self.closed else {
                if case .success(let reader) = result { reader.connection.cancel() }
                return
            }
            switch result {
            case .failure(let error):
                self.respondAndClose(ProxyResponse.error(status: 502, reason: "Bad Gateway",
                                                         message: "\(destination): \(error)"))
            case .success(let remoteReader):
                self.upstream = remoteReader.connection
                remoteReader.connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .failed, .cancelled: self?.close()
                    default: break
                    }
                }
                let firstToRemote: Data
                let firstToClient: Data
                if head.isConnect {
                    firstToRemote = self.clientReader.takeBuffered()
                    firstToClient = ProxyResponse.connectionEstablished + remoteReader.takeBuffered()
                } else {
                    do {
                        firstToRemote = try head.originFormHead() + self.clientReader.takeBuffered()
                    } catch {
                        self.respondAndClose(ProxyResponse.error(status: 400, reason: "Bad Request", message: "\(error)"))
                        return
                    }
                    firstToClient = remoteReader.takeBuffered()
                }
                self.pump(from: self.client, to: remoteReader.connection, initial: firstToRemote)
                self.pump(from: remoteReader.connection, to: self.client, initial: firstToClient)
            }
        }
    }

    private func pump(from source: NWConnection, to destination: NWConnection, initial: Data) {
        if initial.isEmpty {
            receive(from: source, to: destination)
            return
        }
        destination.send(content: initial, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { self.close() } else { self.receive(from: source, to: destination) }
        })
    }

    private func receive(from source: NWConnection, to destination: NWConnection) {
        guard !closed else { return }
        source.receive(minimumIncompleteLength: 1, maximumLength: ConnectionReader.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    if sendError != nil { self.close(); return }
                    if isComplete { self.finishDirection(destination) } else { self.receive(from: source, to: destination) }
                })
            } else if isComplete {
                self.finishDirection(destination)
            } else if error != nil {
                self.close()
            } else {
                self.receive(from: source, to: destination)
            }
        }
    }

    /// One side reached EOF: propagate the half-close; tear down when both are done.
    private func finishDirection(_ destination: NWConnection) {
        destination.sendEndOfStream()
        finishedDirections += 1
        if finishedDirections >= 2 {
            // Let the FIN flush before cancelling.
            queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.close() }
        }
    }

    private func respondAndClose(_ data: Data) {
        client.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.client.sendEndOfStream()
            self?.queue.asyncAfter(deadline: .now() + 0.2) { self?.close() }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        client.cancel()
        upstream?.cancel()
        onClose(self)
    }
}
#endif
