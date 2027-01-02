import Foundation
import DshClientCore

/// 连接类型：同一 App 里的两条后端通路。
public enum ConnectionKind: String, Sendable, Equatable {
    case dsh
    case myAILab

    public var displayName: String {
        switch self {
        case .dsh: return "dsh 主机"
        case .myAILab: return "myAILab 服务"
        }
    }
}

/// 后端能力开关。界面只按这里的声明隐藏入口，不靠探测失败来猜。
public struct TransportCapabilities: Sendable, Equatable {
    public var terminal: Bool
    public var filePreview: Bool
    public var workspaces: Bool
    public var pin: Bool
    public var queue: Bool
    public var commands: Bool
    public var skills: Bool
    public var permissions: Bool
    public var subagents: Bool
    public var draftSync: Bool
    public var modelEffort: Bool
    public var contextPressure: Bool
    public var remoteLog: Bool
    public var approvals: Bool
    public var questions: Bool
    public var reanswer: Bool

    public init(terminal: Bool, filePreview: Bool, workspaces: Bool, pin: Bool, queue: Bool,
                commands: Bool, skills: Bool, permissions: Bool, subagents: Bool, draftSync: Bool,
                modelEffort: Bool, contextPressure: Bool, remoteLog: Bool, approvals: Bool,
                questions: Bool, reanswer: Bool) {
        self.terminal = terminal
        self.filePreview = filePreview
        self.workspaces = workspaces
        self.pin = pin
        self.queue = queue
        self.commands = commands
        self.skills = skills
        self.permissions = permissions
        self.subagents = subagents
        self.draftSync = draftSync
        self.modelEffort = modelEffort
        self.contextPressure = contextPressure
        self.remoteLog = remoteLog
        self.approvals = approvals
        self.questions = questions
        self.reanswer = reanswer
    }

    public static let dsh = TransportCapabilities(
        terminal: true, filePreview: true, workspaces: true, pin: true, queue: true,
        commands: true, skills: true, permissions: true, subagents: true, draftSync: true,
        modelEffort: true, contextPressure: true, remoteLog: true, approvals: true,
        questions: true, reanswer: true
    )

    /// myAILab 的能力三态：支持项接入；不提供项隐藏（D4 v1.3）。
    public static let myAILab = TransportCapabilities(
        terminal: false, filePreview: false, workspaces: false, pin: false, queue: false,
        commands: false, skills: false, permissions: false, subagents: false, draftSync: false,
        modelEffort: false, contextPressure: false, remoteLog: false, approvals: false,
        questions: true, reanswer: false
    )
}

/// 视图层实际依赖的传输面：`DshBoardTransport`（列表/事件泵/重连）＋界面用到的连接事实。
/// `DshTransport` 与 `MyAILabTransport` 都实现它；Store 只认 dsh 形状的 JSON。
protocol RowelTransport: DshBoardTransport {
    var isNetworkSatisfied: Bool { get }
    /// 仅 dsh 有 SSH 会话；myAILab 为 nil。终端、文件预览等入口据此隐藏。
    var sshSession: DshSession? { get }
    var degraded: Degraded? { get }
    var connectionKind: ConnectionKind { get }
    var capabilities: TransportCapabilities { get }
    func close() async
    func runRemote(_ command: String) async throws -> String
    /// 发送失败后确认服务端是否已经持久化这条 user 消息；默认不支持。
    func promptAccepted(sessionId: String, requestId: String, text: String) async -> Bool
}

extension RowelTransport {
    func promptAccepted(sessionId: String, requestId: String, text: String) async -> Bool {
        false
    }
}
