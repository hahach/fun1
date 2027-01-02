import SwiftUI
import DshClientCore

/// myAILab 第二连接入口：服务地址 + 口令换会话 Cookie。
///
/// 口令只用来换取服务端会话 Cookie，不落盘；地址与 Cookie 存在
/// `Application Support/dafeiyu-dsh-client/myailab.json`（见 `MyAILabProfileStore`）。
/// 已保存的地址会预填；Cookie 仍有效时不必再输口令——是否有效由 `MyAILabTransport.connect()`
/// 判断，这里只把「有保存的登录」这一事实反映到按钮上。
/// 连接成功后推入会话列表；断开或关闭连接页时关闭传输层。
struct MyAILabConnectView: View {
    @Environment(\.notifier) private var notifier: Notifier?

    @State private var baseURL = ""
    @State private var password = ""
    @State private var status = "未连接"
    @State private var errorText: String?
    @State private var busy = false
    @State private var savedProfile: MyAILabProfile?
    @State private var transport: MyAILabTransport?
    @State private var showSessions = false
    /// 推入设置/诊断时本页也会 onDisappear，但不能因此关掉连接与日志通道。
    @State private var showSettings = false
    @State private var showDiagnostics = false
    /// 进行中的连接任务：关闭连接页时取消并等它收尾，免得离开后还留下一条连接。
    @State private var connectTask: Task<Void, Never>?

    var body: some View {
            Form {
                Section {
                    TextField("http://<LAN-IP>:<PORT>", text: $baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(busy)
                    SecureField("口令", text: $password)
                        .disabled(busy)
                        .onSubmit { startConnect() }
                } header: {
                    Text("myAILab 服务")
                } footer: {
                    Text("填服务的局域网地址与口令。口令只用来换取会话 Cookie，不会保存；地址与 Cookie 存在本机。服务未设口令时可不填口令。")
                }

                Section("状态") {
                    Text(status)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                    if let savedProfile, !savedProfile.cookie.isEmpty {
                        Text("已保存 \(savedProfile.baseURL) 的登录 Cookie；有效时可直接进入，过期后重新输入口令。")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if let errorText {
                        Text(errorText)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    if let transport {
                        Text("已连到 \(transport.host)，可以直接进入会话。")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 12) {
                        if transport == nil {
                            Button {
                                startConnect()
                            } label: {
                                Text(connectLabel)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(busy || !canConnect)
                        } else {
                            Button {
                                showSessions = true
                            } label: {
                                Text("进入会话")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)

                            Button {
                                startConnect()
                            } label: {
                                Text("重新连接")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        }
                    }

                    if transport != nil {
                        Button("断开连接", role: .destructive) {
                            Task { await disconnect() }
                        }
                        .disabled(busy)
                    }
                }
            }
            .navigationTitle("连接 myAILab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    Button {
                        showDiagnostics = true
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                    }
                }
            }
            .navigationDestination(isPresented: $showSessions) {
                if let transport {
                    DshSessionListView(transport: transport)
                }
            }
            .navigationDestination(isPresented: $showSettings) {
                DshSettingsView(transport: settingsTransport)
            }
            .navigationDestination(isPresented: $showDiagnostics) {
                DshDiagnosticsView()
            }
            .task { loadProfile() }
            // 收起连接页时兜底关掉仍活着的连接。推入会话列表/设置/诊断时若也收到回调，
            // 对应标志为 true，不能把正在用的连接与日志通道关掉。
            .onDisappear {
                guard !showSessions, !showSettings, !showDiagnostics else { return }
                closeIfNeeded()
            }
    }

    private var connectLabel: String {
        if busy { return "连接中…" }
        if password.isEmpty, hasSavedLogin { return "直接进入" }
        return "连接并进入"
    }

    /// 已保存的 Cookie 属于当前填写的这个地址。
    private var hasSavedLogin: Bool {
        guard let savedProfile, !savedProfile.cookie.isEmpty else { return false }
        return normalized(savedProfile.baseURL) == normalized(baseURL)
    }

    /// 地址填了就允许连：Cookie 是否仍有效、服务是否免口令都交给 `MyAILabTransport.connect()` 判断。
    private var canConnect: Bool {
        !normalized(baseURL).isEmpty
    }

    /// 设置页要的是 `any RowelTransport`；这里显式擦除，连接与否都传得进。
    private var settingsTransport: (any RowelTransport)? {
        guard let transport else { return nil }
        let erased: any RowelTransport = transport
        return erased
    }

    private var store: MyAILabProfileStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return MyAILabProfileStore(directory: base.appendingPathComponent("dafeiyu-dsh-client", isDirectory: true))
    }

    /// 与传输层同一套地址规范化：去首尾空白、缺 scheme 补 `http://`、去尾部斜杠。
    private func normalized(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    @MainActor
    private func loadProfile() {
        guard baseURL.isEmpty, password.isEmpty else { return }
        do {
            guard let saved = try store.load() else { return }
            savedProfile = saved
            baseURL = saved.baseURL
            status = saved.cookie.isEmpty ? "已载入保存的服务地址" : "已载入保存的服务地址与登录"
        } catch {
            errorText = DshBoard.message(error)
        }
    }

    @MainActor
    private func startConnect() {
        guard !busy else { return }
        connectTask = Task { await connect() }
    }

    /// 断开/关闭/切换时停掉日志专用 SSH；未发完的内存行留给下一个 sink，不落盘。
    @MainActor
    private func stopLogUplink() {
        LogUplink.shared.stop()
        RemoteLog.shared.setRoute(.app)
        RemoteLog.shared.detach(owner: .myAILab)
    }

    @MainActor
    private func connect() async {
        guard !busy else { return }
        let address = normalized(baseURL)
        guard !address.isEmpty else { return }
        let secret = password
        busy = true
        defer {
            busy = false
            // 连接尝试结束且没有活着的 myAILab 连接时，把新日志路线切回 app；
            // 成功或旧连接仍在时保持 myAILab。
            if transport == nil { RemoteLog.shared.setRoute(.app) }
        }
        // 认证与连接尝试的日志也进 myailab-*.log（失败且无连接时由 defer 切回 app）。
        RemoteLog.shared.setRoute(.myAILab)
        // 连接是受验证闸门保护的动作（与 SSH 连接一致）；设备不支持认证时闸门直接放行。
        // debug.remoteLog 开着且有可用日志主机时，同一次验证也授权随后启动的日志专用 SSH，
        // 不再二次弹面容；myAILab 连接失败则不会启动它。
        let logHost = RemoteLog.shared.isEnabled ? LogHostSelection.usable() : nil
        let reason = logHost == nil ? "连接 myAILab 服务" : "连接 myAILab 服务并回传调试日志"
        guard await SensitiveGate.shared.authenticate(reason: reason) else { return }
        guard !Task.isCancelled else { return }
        errorText = nil
        status = "正在连接…"

        // 重连就是换一条新连接：先把旧的关掉，免得同时悬着两条。
        if let live = transport {
            transport = nil
            showSessions = false
            SensitiveGate.shared.sessionEnded()
            stopLogUplink()
            // 关闭旧连接期间的日志也属于这次 myAILab 连接尝试。
            RemoteLog.shared.setRoute(.myAILab)
            await live.close()
        }
        guard !Task.isCancelled else {
            status = "未连接"
            return
        }

        // 旧连接关闭时 stopLogUplink 会把路线切回 app；这次连接尝试仍属 myAILab 期间。
        RemoteLog.shared.setRoute(.myAILab)
        let store = self.store
        let candidate = MyAILabTransport(
            baseURL: address,
            password: secret.isEmpty ? nil : secret,
            profileStore: store
        )
        do {
            try await candidate.connect()
        } catch {
            await candidate.close()
            stopLogUplink()
            guard !Task.isCancelled else {
                status = "未连接"
                return
            }
            errorText = DshBoard.message(error)
            status = "连接失败"
            return
        }
        // 连接页已被关闭：这条连接没人接手，关掉它。
        guard !Task.isCancelled else {
            await candidate.close()
            stopLogUplink()
            status = "未连接"
            return
        }
        transport = candidate
        password = ""
        SensitiveGate.shared.sessionStarted()
        RemoteLog.shared.setRoute(.myAILab)
        if RemoteLog.shared.isEnabled {
            RemoteLog.shared.append("---- myAILab 会话开始 服务=\(candidate.host) 构建=\(ClientIdentity.buildStamp) ----")
        }
        // 连接成功后才启动日志专用 SSH；没有可用日志主机时只更新状态，不阻断进入会话。
        LogUplink.shared.refresh()
        if let saved = try? store.load() {
            savedProfile = saved
            if !saved.baseURL.isEmpty { baseURL = saved.baseURL }
        } else {
            baseURL = address
        }
        status = "已连接 \(candidate.host)"
        await askNotificationPermissionOnce()
        guard !Task.isCancelled else { return }
        showSessions = true
    }

    @MainActor
    private func disconnect() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        errorText = nil
        showSessions = false
        stopLogUplink()
        guard let live = transport else {
            status = "未连接"
            return
        }
        transport = nil
        SensitiveGate.shared.sessionEnded()
        await live.close()
        status = "已断开（可重新连接）"
    }

    /// 连接页被收起时的兜底：不再持有传输层，关闭在后台收尾。
    @MainActor
    private func closeIfNeeded() {
        connectTask?.cancel()
        connectTask = nil
        stopLogUplink()
        guard let live = transport else { return }
        transport = nil
        showSessions = false
        SensitiveGate.shared.sessionEnded()
        Task { await live.close() }
    }

    /// 第一次真连上时问一次本地通知权限（与 SSH 连接共用同一个「问过」标记）。
    @MainActor
    private func askNotificationPermissionOnce() async {
        let key = "localNotification.permissionAsked"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        _ = await notifier?.requestPermission()
    }
}
