import Foundation
import XCTest
import NIOCore
import NIOPosix
import Crypto
@testable import DshClientCore

/// DshMux 状态机回归：握手超时/关闭、重连换代与刷新凭据。
final class DshMuxTests: XCTestCase {
    func testHandshakeTimeoutFailsConnect() async throws {
        try await withServer { server in
            server.state.hangHandshake = true
            let mux = DshMux(
                host: "127.0.0.1",
                port: server.port,
                credentials: DshCredentials(cookieName: "dsh-auth-test", cookieValue: "token"),
                group: server.group
            )
            mux.handshakeTimeout = 0.2
            let started = Date()
            do {
                try await mux.connect()
                XCTFail("connect should fail with handshake timeout")
            } catch {
                XCTAssertEqual(error as? WebSocketClient.WSError, WebSocketClient.WSError.handshakeTimeout)
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 3.0)
            await mux.close()
        }
    }

    func testCloseDuringHandshakeFailsConnect() async throws {
        try await withServer { server in
            server.state.hangHandshake = true
            let mux = DshMux(
                host: "127.0.0.1",
                port: server.port,
                credentials: DshCredentials(cookieName: "dsh-auth-test", cookieValue: "token"),
                group: server.group
            )
            mux.handshakeTimeout = 5
            let connectTask = Task { () -> Error? in
                do {
                    try await mux.connect()
                    return nil
                } catch {
                    return error
                }
            }
            for _ in 0..<100 {
                if server.state.connections > 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertGreaterThan(server.state.connections, 0)
            await mux.close()
            let error = await connectTask.value
            XCTAssertEqual(error as? DshMux.MuxError, DshMux.MuxError.closed)
        }
    }

    func testReconnectUsesUpdatedCredentials() async throws {
        try await withServer { server in
            server.state.expectedCookie = "dsh-auth-test=old"
            let mux = DshMux(
                host: "127.0.0.1",
                port: server.port,
                credentials: DshCredentials(cookieName: "dsh-auth-test", cookieValue: "old"),
                group: server.group
            )
            mux.handshakeTimeout = 2
            do {
                try await mux.connect()

                server.state.expectedCookie = "dsh-auth-test=fresh"
                do {
                    try await mux.reconnect()
                    XCTFail("reconnect with old credentials should be rejected")
                } catch {
                    // 旧 cookie 会被 401 拒绝；不能静默继续用旧凭据。
                }

                try await mux.reconnect(credentials: DshCredentials(cookieName: "dsh-auth-test", cookieValue: "fresh"))
                var items = 0
                for try await _ in try mux.open(endpoint: "session/follow") {
                    items += 1
                }
                XCTAssertEqual(items, 1)
                await mux.close()
            } catch {
                await mux.close()
                throw error
            }
        }
    }
}

private enum TestServerError: Error {
    case noPort
}

private func withServer(_ body: (TestServer) async throws -> Void) async throws {
    let server = try await TestServer.start()
    do {
        try await body(server)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

private final class TestServerState: @unchecked Sendable {
    private let lock = NSLock()
    private var _expectedCookie: String?
    private var _hangHandshake = false
    private var _connections = 0

    var expectedCookie: String? {
        get { lock.lock(); defer { lock.unlock() }; return _expectedCookie }
        set { lock.lock(); _expectedCookie = newValue; lock.unlock() }
    }

    var hangHandshake: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _hangHandshake }
        set { lock.lock(); _hangHandshake = newValue; lock.unlock() }
    }

    var connections: Int {
        get { lock.lock(); defer { lock.unlock() }; return _connections }
    }

    func connectionOpened() {
        lock.lock()
        _connections += 1
        lock.unlock()
    }
}

private final class TestServer {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let state: TestServerState
    let port: Int

    private init(group: MultiThreadedEventLoopGroup, channel: Channel, state: TestServerState, port: Int) {
        self.group = group
        self.channel = channel
        self.state = state
        self.port = port
    }

    static func start() async throws -> TestServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let state = TestServerState()
        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(TestWebSocketServerHandler(state: state))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = channel.localAddress?.port else {
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            throw TestServerError.noPort
        }
        return TestServer(group: group, channel: channel, state: state, port: port)
    }

    func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
}

/// 最小测试 WebSocket 服务端：校验 Cookie、完成 101 握手，并对 open 回 item + end。
private final class TestWebSocketServerHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let state: TestServerState
    private var buffer = ByteBuffer()
    private var didHandshake = false

    init(state: TestServerState) {
        self.state = state
    }

    func channelActive(context: ChannelHandlerContext) {
        state.connectionOpened()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = self.unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        if !didHandshake {
            let bytes = Array(buffer.readableBytesView)
            guard let end = Self.headerEnd(in: bytes) else { return }
            if state.hangHandshake { return }
            let head = String(decoding: bytes[0..<end], as: UTF8.self)
            if let expected = state.expectedCookie, Self.headerValue("cookie", in: head) != expected {
                var out = context.channel.allocator.buffer(capacity: 64)
                out.writeString("HTTP/1.1 401 Unauthorized\r\n\r\n")
                context.writeAndFlush(NIOAny(out), promise: nil)
                context.close(promise: nil)
                return
            }
            guard let key = Self.headerValue("sec-websocket-key", in: head) else {
                context.close(promise: nil)
                return
            }
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let accept = Data(digest).base64EncodedString()
            let response = "HTTP/1.1 101 Switching Protocols\r\n"
                + "Upgrade: websocket\r\n"
                + "Connection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
            var out = context.channel.allocator.buffer(capacity: response.utf8.count)
            out.writeString(response)
            context.writeAndFlush(NIOAny(out), promise: nil)
            didHandshake = true
            buffer.moveReaderIndex(forwardBy: end)
        }
        guard didHandshake else { return }
        while let frame = WebSocketFrame.decode(&buffer) {
            switch frame.opcode {
            case 0x1:
                guard let text = frame.payload.getString(at: frame.payload.readerIndex, length: frame.payload.readableBytes),
                      let data = text.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = object["type"] as? String,
                      type == "open",
                      let streamId = object["streamId"] as? String else { continue }
                let endpoint = object["endpoint"] as? String ?? ""
                send(context: context, object: [
                    "type": "item",
                    "streamId": streamId,
                    "value": ["baseline": true, "endpoint": endpoint],
                ])
                send(context: context, object: ["type": "end", "streamId": streamId])
            case 0x8:
                context.close(promise: nil)
            default:
                break
            }
        }
    }

    private func send(context: ChannelHandlerContext, object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        let payload = Array(text.utf8)
        var out = context.channel.allocator.buffer(capacity: payload.count + 10)
        out.writeInteger(UInt8(0x81))
        if payload.count < 126 {
            out.writeInteger(UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            out.writeInteger(UInt8(126))
            out.writeInteger(UInt16(payload.count))
        } else {
            out.writeInteger(UInt8(127))
            out.writeInteger(UInt64(payload.count))
        }
        out.writeBytes(payload)
        context.writeAndFlush(NIOAny(out), promise: nil)
    }

    private static func headerEnd(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for index in 0...(bytes.count - 4) where bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10 {
            return index + 4
        }
        return nil
    }

    private static func headerValue(_ name: String, in head: String) -> String? {
        for line in head.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            guard line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == name else { continue }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}
