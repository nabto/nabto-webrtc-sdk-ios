import Foundation
import Network
import Testing
@testable import NabtoWebRTC

/// A WebSocket server on a loopback port that yields each text frame it gets.
private final class LoopbackWebSocketServer: @unchecked Sendable {
    let frames: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackWebSocketServer")
    private var connection: NWConnection?

    init() throws {
        (frames, continuation) = AsyncStream.makeStream(of: String.self)
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Start listening and return the endpoint to connect to.
    func start() async throws -> String {
        listener.newConnectionHandler = { [self] connection in
            self.connection = connection
            connection.start(queue: queue)
            receive(connection)
        }
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        ready.resume()
                    case .failed(let error):
                        listener.stateUpdateHandler = nil
                        ready.resume(throwing: error)
                    default:
                        break
                }
            }
            listener.start(queue: queue)
        }
        return "ws://127.0.0.1:\(listener.port!.rawValue)"
    }

    func stop() {
        queue.sync {
            connection?.cancel()
            listener.cancel()
        }
        continuation.finish()
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [self] data, _, _, error in
            guard error == nil, let data = data else {
                continuation.finish()
                return
            }
            continuation.yield(String(decoding: data, as: UTF8.self))
            receive(connection)
        }
    }
}

private final class OpenObserver: WebSocketObserver {
    let opened: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (opened, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    func socketDidOpen(_ ws: WebSocketConnection) async {
        continuation.yield()
    }

    func socket(_ ws: WebSocketConnection, didCloseOrError channelId: String) async {
        continuation.finish()
    }

    func socket(_ ws: WebSocketConnection, didGetMessage channelId: String, message: ReliabilityData, authorized: Bool) async {}
    func socket(_ ws: WebSocketConnection, didPeerConnect channelId: String) async {}
    func socket(_ ws: WebSocketConnection, didPeerDisconnect channelId: String) async {}
    func socket(_ ws: WebSocketConnection, didConnectionError channelId: String, errorCode: String, errorMessage: String) async {}
}

struct WebSocketConnectionTests {
    /// A device drops an error in a MESSAGE frame, so it has to be an ERROR.
    @Test(.timeLimit(.minutes(1)))
    func errorIsSentAsAnErrorFrame() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let endpoint = try await server.start()
        let observer = OpenObserver()
        let webSocket = WebSocketConnection()
        defer { webSocket.close() }

        await webSocket.connect(endpoint, observer: observer)
        var opened = observer.opened.makeAsyncIterator()
        try #require(await opened.next() != nil)
        webSocket.sendError("channel-1", SignalingError(errorCode: .channelClosed, errorMessage: "closed"))

        var frames = server.frames.makeAsyncIterator()
        let frame = try #require(await frames.next())
        let sent = try JSONDecoder().decode(RoutingMessage.self, from: Data(frame.utf8))
        #expect(sent.type == .error)
        #expect(sent.channelId == "channel-1")
        #expect(sent.message == nil)
        #expect(sent.error?.code == "CHANNEL_CLOSED")
        #expect(sent.error?.message == "closed")
    }
}
