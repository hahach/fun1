import Foundation
import NIOCore
import NIOPosix
import Citadel
import NIOSSH

/// 本地端口转发：监听 127.0.0.1:<本地端口（优先上次端口，失败随机）>，每条连接经 SSH 开一条 direct-tcpip 到目标地址。
public final class LocalForwarder: @unchecked Sendable {
    public enum ForwardError: Error, Equatable {
        case noLocalPort
    }

    private let group: EventLoopGroup
    private let lock = NSLock()
    private var server: Channel?
    /// 已接受的本地子连接：stop() 时一并关掉，不能只关监听不问在途连接。
    private var children: [ObjectIdentifier: Channel] = [:]

    public init(group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.group = group
    }

    /// 返回实际监听的本地端口。`preferredPort` 非空时先尝试绑定它（dsh cookie
    /// 绑定 Host authority，端口稳定才能复用）；绑定失败再退回系统分配的临时端口。
    public func start(
        client: SSHClient,
        targetHost: String = "127.0.0.1",
        targetPort: Int = 3080,
        preferredPort: Int? = nil
    ) async throws -> Int {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            // 本地客户端发 FIN 时保留半关闭，由 Relay 把 EOF 转成对远端通道的输出关闭。
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { local in
                self.trackChild(local)
                return self.bridge(local: local, client: client, host: targetHost, port: targetPort)
            }
        if let preferredPort, (1...65535).contains(preferredPort) {
            do {
                let channel = try await bootstrap.bind(host: "127.0.0.1", port: preferredPort).get()
                return try await adopt(channel)
            } catch {
                if Task.isCancelled || OperationCancellation.isCancellation(error) {
                    throw CancellationError()
                }
                // 端口被占用或不可用：退回系统分配的临时端口，下一次连接会再试新端口。
            }
        }
        let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        return try await adopt(channel)
    }

    /// 收下新监听 channel，返回实际端口；旧监听在发布新 channel 后再关。
    private func adopt(_ channel: Channel) async throws -> Int {
        guard let port = channel.localAddress?.port else {
            // 拿不到端口也要先关掉监听 channel，否则泄漏一条没人持有的 listener。
            try? await channel.close().get()
            throw ForwardError.noLocalPort
        }
        lock.lock()
        let previous = server
        server = channel
        lock.unlock()
        if let previous { try? await previous.close().get() }
        return port
    }

    public func stop() async {
        lock.lock()
        let channel = server
        server = nil
        lock.unlock()
        try? await channel?.close().get()
        // 先停监听再摘子连接：停止期间不会再接受新的连接。
        lock.lock()
        let active = Array(children.values)
        children.removeAll()
        lock.unlock()
        for child in active {
            try? await child.close().get()
        }
    }

    private func trackChild(_ local: Channel) {
        lock.lock()
        children[ObjectIdentifier(local)] = local
        lock.unlock()
        local.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.children.removeValue(forKey: ObjectIdentifier(local))
            self.lock.unlock()
        }
    }

    private func bridge(local: Channel, client: SSHClient, host: String, port: Int) -> EventLoopFuture<Void> {
        let promise = local.eventLoop.makePromise(of: Void.self)
        Task {
            var remote: Channel?
            do {
                let settings = try SSHChannelType.DirectTCPIP(
                    targetHost: host,
                    targetPort: port,
                    originatorAddress: SocketAddress(ipAddress: "127.0.0.1", port: 0)
                )
                let opened = try await client.createDirectTCPIPChannel(using: settings) { _ in
                    local.eventLoop.makeSucceededFuture(())
                }
                remote = opened
                try await local.pipeline.addHandler(Relay(peer: opened)).get()
                try await opened.pipeline.addHandler(Relay(peer: local)).get()
                promise.succeed(())
            } catch {
                // 远端通道建好之后任一环装 handler 失败，也要关掉它，不能只剩本地被关。
                remote?.close(promise: nil)
                local.close(promise: nil)
                promise.fail(error)
            }
        }
        return promise.futureResult
    }
}

/// 把一侧的字节原样写给另一侧；任一侧关闭即关另一侧。
private final class Relay: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let peer: Channel

    init(peer: Channel) {
        self.peer = peer
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        peer.writeAndFlush(data, promise: nil)
        // 方向：本 handler 读本通道、写 peer。peer 的写缓冲堆积说明它灌不动，
        // 于是暂停读本通道——字节留在上游，而不是继续堆进 peer 的 outbound。
        if !peer.isWritable {
            _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
        }
    }

    /// 方向：本通道的写缓冲变忙，说明 bytes 是从 peer 那边流过来的（对侧 Relay 正把
    /// 它读到的字节写给本通道）。此时暂停读 peer，恢复可写后继续读。
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        _ = peer.setOption(ChannelOptions.autoRead, value: context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }

    /// 对端关闭输入（FIN / SSH channel EOF）：把半关闭传给另一侧的输出，而不是让
    /// 连接悬在那里等读超时。EOF 定界的 HTTP 响应靠这一步把 FIN 送回去。
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, channelEvent == .inputClosed {
            peer.close(mode: .output, promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        peer.close(promise: nil)
        context.close(promise: nil)
    }
}
