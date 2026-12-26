import SwiftUI
import DshClientCore

/// 设置：连接的实体信息、安全闸门的空闲阈值、诊断入口，以及本构建的编号。
///
/// 入口在连接页左上角的齿轮；未连接时也进得来，此时 `transport` 为 `nil`，
/// 「连接」节随之缺席，其余设置照常可用。
struct DshSettingsView: View {
    let transport: (any RowelTransport)?
    @AppStorage("security.idleSeconds") private var idleSeconds: Double = 60
    @AppStorage("debug.remoteLog") private var remoteLog = false
    /// 跨端草稿同步：关掉后会话页连控制器都不建，一条 draft/* 都不发。
    @AppStorage("draft.syncEnabled") private var draftSyncEnabled = true
    /// 启动／离开后的锁。它自己写 UserDefaults，这里只提供入口。
    @Environment(AppLock.self) private var appLock
    /// 安全设置正在走认证：挡并发认证弹窗，未通过前控件读回旧值。
    @State private var securityBusy = false

    var body: some View {
        Form {
            if let transport = transport {
                Section("连接") {
                    LabeledContent("连接类型", value: transport.connectionKind.displayName)
                    if let session = transport.sshSession {
                        let endpoint = session.endpoint
                        LabeledContent("主机", value: "\(endpoint.user)@\(endpoint.host):\(endpoint.port)")
                        LabeledContent("本地转发端口", value: String(session.localPort))
                    } else {
                        LabeledContent("服务地址", value: transport.host)
                    }
                }
            }

            if showsDraftSync {
                Section {
                    Toggle("跨端草稿同步", isOn: $draftSyncEnabled)
                } header: {
                    Text("草稿")
                } footer: {
                    Text("草稿在会话页自动与主机同步，换设备接着写。关掉即回到纯本地：草稿只存在这台手机上，不再与服务端同步。")
                }
            }

            Section {
                // 离散菜单：改一次值只认证一次；Stepper 每点一格都要重新过面容。
                Picker("回前台需验证", selection: Binding(get: { idleSeconds }, set: { changeIdleSeconds($0) })) {
                    ForEach(Array(stride(from: 0, through: 600, by: 30)), id: \.self) { seconds in
                        Text(seconds < 1 ? "每次" : "\(seconds) 秒后").tag(Double(seconds))
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("安全")
            } footer: {
                Text("会话在后台超过这个时长，回到前台要先过系统认证；0 表示每次都验。")
            }

            Section {
                Toggle("启动与离开后锁定", isOn: Binding(get: { appLock.isEnabled }, set: { changeLockEnabled($0) }))
                Picker("离开多久后锁定", selection: Binding(get: { appLock.delay }, set: { changeLockDelay($0) })) {
                    ForEach(LockDelay.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.menu)
            } footer: {
                Text("开启后，App 冷启动与离开超过所选时长都要求面容／密码。连接主机、替换密钥的验证与此独立。")
            }

            if showsDshOnly {
                Section {
                    Text("SSH 私钥明文存于 App 沙盒，界面只显示指纹；替换或清除需要认证。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                NavigationLink {
                    DshDiagnosticsView()
                } label: {
                    Label("诊断与日志（可复制）", systemImage: "doc.text.magnifyingglass")
                }
                NavigationLink {
                    DshSelectionProbeView()
                } label: {
                    Label("选区自检", systemImage: "selection.pin.in.out")
                }
                if showsRemoteLog {
                    Toggle("调试日志写到主机（.tmp/ios-app/logs）", isOn: $remoteLog)
                        .font(.callout)
                        .onChange(of: remoteLog) { _, enabled in
                            guard enabled else {
                                RemoteLog.shared.detach()
                                return
                            }
                            // 未连接时只留开关本身（`@AppStorage` 已落盘），不 attach；连接后由连接页按开关接上。
                            guard let transport = transport else { return }
                            RemoteLog.shared.attach { command in
                                _ = try? await transport.runRemote(command)
                            }
                            Diagnostics.shared.log(.info, "调试", "远程日志已开启")
                            Task { await RemoteLog.shared.flush() }
                        }
                }
            } header: {
                Text("诊断")
            } footer: {
                if transport == nil {
                    Text("未连接时开启，连接后生效")
                }
            }

            Section {
                LabeledContent("客户端", value: ClientIdentity.buildStamp)
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 未连接时保留现有设置项；连上 myAILab 后隐藏 dsh 专属的 SSH 说明。
    private var showsDshOnly: Bool {
        guard let transport else { return true }
        return transport.connectionKind == .dsh
    }
    /// 草稿同步由 dsh 提供；未连接时仍显示开关（现有行为）。
    private var showsDraftSync: Bool { transport?.capabilities.draftSync ?? true }
    /// 远程日志仅 dsh 支持；未连接时仍显示开关（现有行为）。
    private var showsRemoteLog: Bool { transport?.capabilities.remoteLog ?? true }

    /// 关闭锁屏门、改锁延时或回前台阈值前都先认证；失败不改值，Binding 读回旧值即还原。
    private func changeLockEnabled(_ enabled: Bool) {
        guard enabled != appLock.isEnabled, !securityBusy else { return }
        if enabled {
            appLock.isEnabled = true
            return
        }
        performSecurityChange {
            guard await appLock.confirm("关闭启动与离开后锁定") else { return }
            appLock.isEnabled = false
        }
    }

    private func changeLockDelay(_ delay: LockDelay) {
        guard delay != appLock.delay, !securityBusy else { return }
        performSecurityChange {
            guard await appLock.confirm("修改离开后锁定延时") else { return }
            appLock.delay = delay
        }
    }

    private func changeIdleSeconds(_ seconds: Double) {
        guard seconds != idleSeconds, !securityBusy else { return }
        performSecurityChange {
            guard await SensitiveGate.shared.authenticate(reason: "修改回前台需验证时长") else { return }
            idleSeconds = seconds
        }
    }

    private func performSecurityChange(_ action: @escaping @MainActor () async -> Void) {
        securityBusy = true
        Task { @MainActor in
            defer { securityBusy = false }
            await action()
        }
    }
}
