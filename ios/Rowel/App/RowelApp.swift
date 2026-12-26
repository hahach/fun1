/// The app's entry point.

import DshClientCore
import Foundation
import SwiftUI

@main
struct RowelApp: App {
    @State private var lock: AppLock
    @State private var health = Health()
    /// 本地通知的持有者：前台标志由 scenePhase 驱动，下游通过环境读同一个实例。
    @State private var notifier = Notifier()
    /// 场景相位代次：回前台的异步闸门检查据此确认自己仍属于当前这次 active。
    @State private var sceneEpoch = SceneEpoch()
    // The one thing SwiftUI cannot see: `didRegisterForRemoteNotifications` is
    // an UIApplicationDelegate callback with no SwiftUI equivalent, and it is
    // how iOS hands back the token that lets a machine reach this phone when
    // the app is not running.
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var pushDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 单元测试宿主也会跑这一层：锁开着会在启动时弹系统认证面板，
        // 模拟器里那块面板不会结束，测试进程就一直停在「认证中」。
        _lock = State(initialValue: AppLock(enabledByDefault: !RowelApp.isRunningTests))
        // Core 是平台中立层，不能引用这里的 Diagnostics：日志出口由 App 挂上去。
        // 降级（SSH 通、dsh 未就绪）、复用 SSH 重试、开 shell 三条都记进同一个日志环。
        CoreLog.shared.install { level, source, text in
            switch level {
            case .info: Diagnostics.shared.log(.info, source, text)
            case .warn: Diagnostics.shared.log(.warn, source, text)
            case .fail: Diagnostics.shared.log(.fail, source, text)
            }
        }
    }

    /// XCTest 在自己进程里会设这个环境变量；正常启动没有。
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(lock)
                .environment(health)
                .environment(\.notifier, notifier)
                .tint(Palette.accent)
                .task {
                    health.start()
                    // 权限设置失败也写进诊断日志，人能看见。
                    ProfileStore.permissionWarning = { message in
                        Diagnostics.shared.log(.warn, "存储", message)
                    }
                    // 报告列表在后台读：进页面时先空着，读完补上。
                    await health.load()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // 前台静默：其它状态（含未知态）都放开，Notifier 自己还会挡一层。
            notifier.foreground = (phase == .active)
            // 每次相位切换都作废此前排队的回前台检查。
            let epoch = sceneEpoch.transition(to: phase)
            switch phase {
            case .active:
                lock.didBecomeActive()
                // 只有锁屏此刻真的上锁（didBecomeActive 之后的 isLocked）才由它
                // 独占「回前台验证」；锁只是开着但延时未到不得跳过 SensitiveGate。
                // 先把判断值取成常量再进 Task，闭包不直接捕获 RowelApp。
                let lockLocked = lock.isLocked
                let scene = sceneEpoch
                Task { @MainActor in
                    // 任务执行前又切到 inactive/background：不弹后台认证，也不清掉
                    // 新的离开时刻。
                    guard scene.isActive(epoch) else {
                        Diagnostics.shared.log(.info, "认证", "回前台：场景已切换，跳过闸门检查")
                        return
                    }
                    await SensitiveGate.shared.becameActive(lockLocked: lockLocked)
                }
            case .background, .inactive:
                SensitiveGate.shared.resignedActive()
                // `.inactive` and not only `.background`: iOS photographs the
                // window for the app switcher while the scene is merely
                // inactive, so a cover raised on `.background` is raised after
                // the picture has already been taken.
                lock.willResignActive()
            @unknown default:
                break
            }
        }
    }
}

/// Notifier 不是 @Observable，走自定义环境键把同一个实例传下去。
private struct NotifierKey: EnvironmentKey {
    // nil 作默认值：Notifier 的初始化是 MainActor 隔离的，静态默认值不能构造它。
    static let defaultValue: Notifier? = nil
}

extension EnvironmentValues {
    var notifier: Notifier? {
        get { self[NotifierKey.self] }
        set { self[NotifierKey.self] = newValue }
    }
}

/// 场景相位代次。只在主线程读写；`Task` 里捕获并校验，过期的回前台检查直接放弃。
@MainActor
private final class SceneEpoch: @unchecked Sendable {
    private var value = 0
    private var active = false

    func transition(to phase: ScenePhase) -> Int {
        value += 1
        active = (phase == .active)
        return value
    }

    func isActive(_ epoch: Int) -> Bool { value == epoch && active }
}
