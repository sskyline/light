import Foundation
import LightEvents
import Network

public final class LocalHTTPServer: @unchecked Sendable {
    public static let defaultPort = EventEndpoint.defaultPort
    public static let maxBodyBytes = EventEndpoint.maxBodyBytes

    public enum ListenerState: Sendable {
        case listening(port: UInt16)
        case failed(reason: String, isAddressInUse: Bool)
    }

    private let api: LocalEventAPI
    private let requestedPort: UInt16
    private let requestTimeout: TimeInterval
    private let prepareForRequests: (@Sendable () throws -> Void)?
    private let onState: (@Sendable (ListenerState) -> Void)?

    private let queue = DispatchQueue(label: "com.light.http-server")
    private lazy var deadlines = DeadlineScheduler<ObjectIdentifier>(queue: queue) { [weak self] in
        self?.closeExpiredConnections()
    }
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var _boundPort: UInt16 = 0
    private var _isListening = false

    public var boundPort: UInt16 {
        queue.sync { _boundPort }
    }

    public var isListening: Bool {
        queue.sync { _isListening }
    }

    public init(
        store: StateStore,
        port: UInt16 = LocalHTTPServer.defaultPort,
        requestTimeout: TimeInterval = 5,
        prepareForRequests: (@Sendable () throws -> Void)? = nil,
        onCodexHook: (@Sendable (String?, String?, EventType) -> Void)? = nil,
        onReceived: (@Sendable (AgentId) -> Void)? = nil,
        onState: (@Sendable (ListenerState) -> Void)? = nil
    ) {
        self.api = LocalEventAPI(store: store, onCodexHook: onCodexHook, onReceived: onReceived)
        self.requestedPort = port
        self.requestTimeout = requestTimeout.isFinite && requestTimeout > 0 ? requestTimeout : 5
        self.prepareForRequests = prepareForRequests
        self.onState = onState
    }

    public func start() {
        start(makeListener: { try NWListener(using: $0) })
    }

    func start(makeListener: @escaping @Sendable (NWParameters) throws -> NWListener) {
        queue.async { [weak self] in
            self?.startLocked(makeListener: makeListener)
        }
    }

    public func stop() {
        queue.sync { stopLocked() }
    }

    private func stopLocked() {
        _isListening = false
        _boundPort = 0
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        deadlines.clear()
    }

    private func closeExpiredConnections() {
        for id in deadlines.due(at: ProcessInfo.processInfo.systemUptime) {
            connections.removeValue(forKey: id)?.cancel()
        }
    }

    private func startLocked(makeListener: (NWParameters) throws -> NWListener) {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: requestedPort == 0 ? .any : NWEndpoint.Port(rawValue: requestedPort)!
        )

        let nwListener: NWListener
        do {
            nwListener = try makeListener(params)
        } catch {
            onState?(.failed(reason: error.localizedDescription, isAddressInUse: false))
            return
        }

        nwListener.stateUpdateHandler = { [weak self, weak nwListener] state in
            guard let self, let nwListener, self.listener === nwListener else { return }
            switch state {
            case .ready:
                guard !self._isListening else { return }
                do {
                    try self.prepareForRequests?()
                } catch {
                    self.stopLocked()
                    self.onState?(.failed(reason: error.localizedDescription, isAddressInUse: false))
                    return
                }
                let port = nwListener.port?.rawValue ?? self.requestedPort
                self._boundPort = port
                self._isListening = true
                self.onState?(.listening(port: port))
                for connection in self.connections.values { self.handleConnection(connection) }
            case .failed(let error):
                self.stopLocked()
                let inUse = error == .posix(.EADDRINUSE)
                let reason = inUse
                    ? "端口已被占用（请检查是否已有另一个 Light 正在运行）"
                    : error.localizedDescription
                self.onState?(.failed(reason: reason, isAddressInUse: inUse))
            default:
                break
            }
        }

        nwListener.newConnectionHandler = { [weak self, weak nwListener] connection in
            guard let self, let nwListener, self.listener === nwListener else {
                connection.cancel()
                return
            }
            self.connections[ObjectIdentifier(connection)] = connection
            if self._isListening { self.handleConnection(connection) }
        }

        self.listener = nwListener
        nwListener.start(queue: queue)
    }

    private func handleConnection(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        deadlines.set(ProcessInfo.processInfo.systemUptime + requestTimeout, for: id)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                if let self, let connection, self.connections[id] === connection {
                    self.deadlines.set(nil, for: id)
                    self.connections.removeValue(forKey: id)
                    connection.cancel()
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self._isListening, self.connections[ObjectIdentifier(connection)] != nil else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            switch Self.parseHTTPRequest(accumulated) {
            case .needMore:
                if isComplete {
                    self.send(.failure(.badRequest, "incomplete request"), on: connection)
                    return
                }
                self.receiveRequest(on: connection, buffer: accumulated)

            case .tooLarge:
                self.send(.failure(.tooLarge, "body too large"), on: connection)

            case .invalid:
                self.send(.failure(.badRequest, "malformed http"), on: connection)

            case .complete(let req):
                self.send(self.api.response(to: req), on: connection)
            }
        }
    }

    private func send(_ response: LocalEventAPI.Response, on connection: NWConnection) {
        let header = "HTTP/1.1 \(response.status.rawValue)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(response.body)
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }
}
