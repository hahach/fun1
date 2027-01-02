import Foundation
import NIOCore
import Crypto
import Citadel

/// 一次 SSH 会话：连接、执行只读命令、关闭。端口转发与传输层在此之上叠加。
public final class SSHClientConnection: @unchecked Sendable {
    public enum ConnectionError: Error, Equatable, LocalizedError {
        case notConnected
        case unreachable(host: String, port: Int)
        case refused(host: String, port: Int)
        case timedOut(host: String, port: Int)
        case ssh(String)
        case hostKeyMismatch(known: String, presented: String)

        public var errorDescription: String? {
            switch self {
            case .notConnected:
                return "SSH 尚未连接"
            case .unreachable(let host, let port):
                return "网络到不了 \(host):\(port)：确认手机与主机在同一网络（或已开 VPN），并且主机防火墙放行该端口"
            case .refused(let host, let port):
                return "主机拒绝连接 \(host):\(port)：sshd 未运行或未监听该端口"
            case .timedOut(let host, let port):
                return "连接 \(host):\(port) 超时：检查网络与防火墙"
            case .ssh(let detail):
                return "SSH 失败：\(detail)"
            case .hostKeyMismatch(let known, let presented):
                return "主机密钥已变更：档案记录 \(known)，本次连接出示 \(presented)。若不是你重装过主机或换过 sshd，请中止连接并检查网络。"
            }
        }
    }

    private let endpoint: Endpoint
    private let key: Curve25519.Signing.PrivateKey
    private let delegate: TOFUHostKeyDelegate

    /// `client` 与连接单飞状态都由这把锁保护；锁不跨 await 持有。
    private let stateLock = NSLock()
    private var client: SSHClient?
    /// close() 递增该代次：在途 connect 完成时代次已变则关闭新客户端并放弃发布。
    private var stateEpoch: UInt64 = 0
    private var nextConnectToken: UInt64 = 0
    private var connectFlight: (token: UInt64, task: Task<Void, Error>)?

    /// 单条 SSH 命令的等待上限（秒）。
    private static let commandTimeout: TimeInterval = 10

    public init(endpoint: Endpoint, key: Curve25519.Signing.PrivateKey, knownHosts: KnownHosts,
                onHostKey: @escaping @Sendable (TOFUHostKeyDelegate.Decision) -> Void) {
        self.endpoint = endpoint
        self.key = key
        self.delegate = TOFUHostKeyDelegate(known: knownHosts, host: endpoint.host, port: endpoint.port, onDecision: onHostKey)
    }

    /// 连接后返回本次已知主机表（首次连接会多一条）。
    @discardableResult
    public func connect() async throws -> KnownHosts {
        let flight: (token: UInt64, task: Task<Void, Error>)
        stateLock.lock()
        if client != nil {
            stateLock.unlock()
            return delegate.snapshot
        }
        if let running = connectFlight {
            flight = running
            stateLock.unlock()
        } else {
            let token = nextConnectToken
            nextConnectToken &+= 1
            let epoch = stateEpoch
            let host = endpoint.host
            let port = endpoint.port
            let settings = makeSettings()
            let task = Task { [weak self] in
                defer { self?.clearConnectFlight(token: token) }
                let fresh: SSHClient
                do {
                    fresh = try await SSHClient.connect(to: settings)
                } catch {
                    if OperationCancellation.isCancellation(error) {
                        throw CancellationError()
                    }
                    throw Self.classify(error, host: host, port: port)
                }
                guard let self else {
                    try? await fresh.close()
                    throw ConnectionError.notConnected
                }
                try await self.publish(fresh, epoch: epoch)
            }
            connectFlight = (token: token, task: task)
            flight = (token: token, task: task)
            stateLock.unlock()
        }
        do {
            try await flight.task.value
        } catch {
            clearConnectFlight(token: flight.token)
            throw error
        }
        clearConnectFlight(token: flight.token)
        return delegate.snapshot
    }

    private func makeSettings() -> SSHClientSettings {
        let user = endpoint.user
        let key = self.key
        return SSHClientSettings(
            host: endpoint.host,
            port: endpoint.port,
            authenticationMethod: { .ed25519(username: user, privateKey: key) },
            hostKeyValidator: .custom(delegate)
        )
    }

    private func publish(_ fresh: SSHClient, epoch expected: UInt64) async throws {
        stateLock.lock()
        let current = stateEpoch == expected
        if current { client = fresh }
        stateLock.unlock()
        guard current else {
            // close() 已先生效：这条新连接没人认领，关掉并让 connect 调用方看到取消。
            try? await fresh.close()
            throw CancellationError()
        }
    }

    private func clearConnectFlight(token: UInt64) {
        stateLock.lock()
        if connectFlight?.token == token { connectFlight = nil }
        stateLock.unlock()
    }

    /// 供转发层取底层客户端。
    func sshClient() throws -> SSHClient {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let client else { throw ConnectionError.notConnected }
        return client
    }

    /// 起一条本地转发（探针用：绕开 DshSession 的凭据编排，单独压转发器）。
    public func startForwarder(
        targetHost: String = "127.0.0.1",
        targetPort: Int = 3080
    ) async throws -> (forwarder: LocalForwarder, localPort: Int) {
        let forwarder = LocalForwarder()
        let port = try await forwarder.start(client: try sshClient(), targetHost: targetHost, targetPort: targetPort)
        return (forwarder, port)
    }

    /// 执行命令并取 stdout（命令由调用方给定，本层不拼接 shell 引号）。
    public func run(_ command: String) async throws -> String {
        let client = try sshClient()
        return try await run(command, on: client, timeout: Self.commandTimeout)
    }

    /// 带显式超时的 exec（测试与特殊调用方用）。超时/取消都不当成隧道故障。
    func run(_ command: String, timeout: TimeInterval) async throws -> String {
        let client = try sshClient()
        return try await run(command, on: client, timeout: timeout)
    }

    private func run(_ command: String, on client: SSHClient, timeout: TimeInterval) async throws -> String {
        try await TimeoutRace.run(operation: "SSH 命令", timeout: timeout) {
            let buffer = try await client.executeCommand(command)
            return buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes) ?? ""
        }
    }

    public func close() async {
        stateLock.lock()
        stateEpoch &+= 1
        let existing = client
        client = nil
        let flight = connectFlight
        connectFlight = nil
        stateLock.unlock()
        flight?.task.cancel()
        if let existing { try? await existing.close() }
    }
}


extension SSHClientConnection: CommandRunner {}


extension SSHClientConnection {
    /// 把 NIO/系统错误折成可操作的中文提示。
    static func classify(_ error: Error, host: String, port: Int) -> ConnectionError {
        if let rejected = error as? HostKeyRejected {
            return .hostKeyMismatch(known: rejected.known, presented: rejected.presented)
        }
        let text = String(describing: error).lowercased()
        if text.contains("no route to host") { return .unreachable(host: host, port: port) }
        if text.contains("connection refused") { return .refused(host: host, port: port) }
        if text.contains("timed out") || text.contains("timeout") { return .timedOut(host: host, port: port) }
        return .ssh(String(describing: error))
    }
}
