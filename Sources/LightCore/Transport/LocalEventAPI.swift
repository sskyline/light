import Foundation

/// Routes complete local requests. No dependency on a live listener or a network connection.
struct LocalEventAPI: Sendable {
    let store: StateStore
    let onCodexHook: (@Sendable (String?, String?, EventType) -> Void)?
    let onReceived: (@Sendable (AgentId) -> Void)?

    private static let allowedHost = try! NSRegularExpression(
        pattern: #"^(localhost|127\.0\.0\.1)(:\d+)?$"#, options: [.caseInsensitive]
    )

    enum Status: String {
        case ok = "200 OK"
        case badRequest = "400 Bad Request"
        case forbidden = "403 Forbidden"
        case notFound = "404 Not Found"
        case tooLarge = "413 Payload Too Large"
        case unsupportedMedia = "415 Unsupported Media Type"
        case internalError = "500 Internal Server Error"
    }

    struct Response {
        let status: Status
        let body: Data

        static func json(_ value: some Encodable, status: Status = .ok) -> Self {
            guard let body = try? JSONEncoder().encode(value) else {
                return Self(status: .internalError, body: Data(#"{"ok":false}"#.utf8))
            }
            return Self(status: status, body: body)
        }

        static func failure(_ status: Status, _ message: String? = nil) -> Self {
            struct Failure: Encodable { let ok = false; let error: String? }
            return json(Failure(error: message), status: status)
        }
    }

    func response(to request: LocalHTTPServer.ParsedRequest) -> Response {
        let host = request.headers["host"] ?? ""
        let range = NSRange(host.startIndex..<host.endIndex, in: host)
        guard Self.allowedHost.firstMatch(in: host, range: range)?.range == range,
              request.headers["origin"] == nil else { return .failure(.forbidden) }

        switch (request.method, request.path) {
        case ("GET", "/health"):
            struct Health: Encodable { let ok = true; let version = 1 }
            return .json(Health())
        case ("GET", "/state"):
            struct StateReply: Encodable { let ok = true; let state: AppStateSnapshot }
            return .json(StateReply(state: store.getState()))
        case ("POST", "/event"):
            let contentType = request.headers["content-type"]?.split(separator: ";", maxSplits: 1)
                .first?.trimmingCharacters(in: .whitespaces).lowercased()
            guard contentType == "application/json" else { return .failure(.unsupportedMedia) }
            return eventResponse(request.body)
        default:
            return .failure(.notFound, "not found")
        }
    }

    private func eventResponse(_ body: Data) -> Response {
        let event: RawIncomingEvent
        do {
            event = try JSONDecoder().decode(RawIncomingEvent.self, from: body)
        } catch let error as DecodingError {
            // Keep errors stable and do not echo message content or local paths back to clients.
            let key: String?
            switch error {
            case let .keyNotFound(missing, context): key = context.codingPath.first?.stringValue ?? missing.stringValue
            case let .typeMismatch(_, context), let .valueNotFound(_, context), let .dataCorrupted(context):
                key = context.codingPath.first?.stringValue
            @unknown default: key = nil
            }
            return .failure(.badRequest, key.map { "invalid \($0)" } ?? "bad json")
        } catch {
            return .failure(.badRequest, "bad json")
        }

        let result = store.receive(event)
        onReceived?(event.agent)
        if event.agent == .codex, result.accepted {
            onCodexHook?(event.sessionId, event.turnId, event.type)
        }
        struct EventReply: Encodable { let ok = true; let event: LightEvent }
        return .json(EventReply(event: result.event))
    }
}
