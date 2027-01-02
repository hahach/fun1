import SwiftUI
import DshClientCore

/// 新建会话：只从**已有工作区**里选，再挑预设。
///
/// 移动端不新建工作区、也不浏览目录：工作区顺序直接沿用桌面侧拖出来的顺序
/// （`workspace/follow` 的 baseline 数组顺序 + `order` 增量）。
struct DshNewSessionView: View {
    let transport: any RowelTransport
    @ObservedObject var board: DshBoard
    let onCreated: (String, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var presets: [AgentPreset] = []
    @State private var preset: String?
    @State private var busy = false
    /// 正在创建会话的 Task：取消或页面消失时要真的取消它，取消后不再 onCreated/dismiss。
    @State private var createTask: Task<Void, Never>?
    /// 新会话的模型：nil 表示沿用机器默认（＝主机保存的上一次主动切换）。
    @State private var catalog: ModelCatalog?
    @State private var machineDefault: ModelOption?
    @State private var chosen: ModelOption?
    /// 权限预设与机器的默认值：新建会话也要能选。nil 表示沿用机器默认。
    @State private var permissions: [PermissionChoice.Option] = []
    @State private var permissionDefault: PermissionChoice?
    @State private var permission: String?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                if let problem {
                    Section {
                        Text(problem)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }

                Section("工作区") {
                    if board.workspaces.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在读取工作区…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(board.workspaces) { workspace in
                        Button {
                            startCreate(cwd: workspace.path, workspaceId: workspace.id)
                        } label: {
                            row(workspace.displayTitle, workspace.path)
                        }
                        .disabled(busy)
                    }
                }

                Section("预设") {
                    if presets.isEmpty {
                        Text("用机器默认预设")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("预设", selection: $preset) {
                            Text("机器默认").tag(String?.none)
                            ForEach(presets) { item in
                                Text(item.name).tag(String?.some(item.id))
                            }
                        }
                    }
                }

                Section("模型") {
                    Menu {
                        Button {
                            chosen = nil
                        } label: {
                            if chosen == nil {
                                Label(defaultModelLabel, systemImage: "checkmark")
                            } else {
                                Text(defaultModelLabel)
                            }
                        }
                        ForEach(providerGroups, id: \.name) { group in
                            Section(group.name) {
                                ForEach(group.options) { option in
                                    Button {
                                        chosen = option
                                    } label: {
                                        if option.id == chosen?.id {
                                            Label(option.name, systemImage: "checkmark")
                                        } else {
                                            Text(option.name)
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Text("模型")
                            Spacer()
                            Text(chosen?.name ?? defaultModelLabel)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(busy || catalog == nil)
                }

                Section("权限") {
                    Picker("权限", selection: $permission) {
                        Text(permissionDefaultLabel).tag(String?.none)
                        ForEach(permissions) { option in
                            Text(option.name).tag(String?.some(option.value))
                        }
                    }
                    .disabled(busy || permissions.isEmpty)
                }
            }
            .navigationTitle("新建会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        createTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新") {
                        board.restartWorkspaces()
                        Task { await loadPresets() }
                    }
                }
            }
            .task {
                // 首次打开可能还没读到工作区：这里补一次，别让弹窗看起来是空白。
                board.restartWorkspaces()
                await loadPresets()
            }
            .onDisappear { createTask?.cancel() }
        }
    }

    private func row(_ title: String, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.body)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func loadPresets() async {
        let harness = Harness(transport: transport)
        do {
            let loaded = try await harness.presets()
            guard !Task.isCancelled else { return }
            presets = loaded
            // 机器删掉了之前选中的预设：同步清掉，免得隐式传一个界面里看不见的 id。
            if let selected = preset, !loaded.contains(where: { $0.id == selected }) {
                preset = nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            Diagnostics.shared.log(.warn, "新建会话", "读取预设失败：\(DshBoard.message(error))")
            // 刷新失败保留旧列表与旧选择；只有旧列表里确实没有当前选择时才清掉。
            if let selected = preset, !presets.contains(where: { $0.id == selected }) {
                preset = nil
            }
        }
        if permissions.isEmpty, let catalog = try? await harness.permissionPresets() {
            permissions = catalog.options
            permissionDefault = catalog.defaults
        }
        guard catalog == nil else { return }
        catalog = try? await harness.machineModels()
        // 主机保存的「新会话默认」：models/catalog 的 default 字段，
        // 与目录里的条目按 provider+model 对上，才拿得到可显示的名字。
        if let catalog, let def = catalog.defaultOption,
           let matched = catalog.options.first(where: { $0.provider == def.provider && $0.model == def.model }) {
            machineDefault = matched
        }
    }

    private var providerGroups: [(name: String, options: [ModelOption])] {
        guard let catalog else { return [] }
        var order: [String] = []
        var buckets: [String: [ModelOption]] = [:]
        for option in catalog.options {
            if buckets[option.providerName] == nil { order.append(option.providerName) }
            buckets[option.providerName, default: []].append(option)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    /// 新会话实际会用的模型。机器把「上一次主动切换」当成新会话的默认，而目录里的
    /// `default` 是后台异步保存的、常常还落后一拍——所以本机记住的那次优先。
    private var defaultModelLabel: String {
        if let remembered = ModelMemory.name { return "机器默认（\(remembered)）" }
        if let machineDefault { return "机器默认（\(machineDefault.name)）" }
        return "机器默认"
    }

    /// 权限的默认名字：机器默认预设叫什么就写什么，读不到才退回「机器默认」。
    private var permissionDefaultLabel: String {
        guard let preset = permissionDefault else { return "机器默认" }
        let name = preset.options.first(where: { $0.value == preset.current })?.name ?? preset.current
        return "机器默认（\(name)）"
    }

    private func startCreate(cwd: String?, workspaceId: String?) {
        guard !busy, createTask == nil else { return }
        problem = nil
        createTask = Task { await create(cwd: cwd, workspaceId: workspaceId) }
    }

    private func create(cwd: String?, workspaceId: String?) async {
        guard !busy else { return }
        busy = true
        defer {
            busy = false
            createTask = nil
        }
        guard !Task.isCancelled else { return }
        var retriedWithoutReusedSession = false
        do {
            // `workspaceId` 与 `cwd` 互斥（dsh 明文规定），二选一传。
            let harness = Harness(transport: transport)
            let reusableId = board.blankSession(inWorkspacePath: cwd)
            let id: String
            do {
                id = try await harness.createSession(
                    cwd: workspaceId == nil ? cwd : nil,
                    workspaceId: workspaceId,
                    agentPreset: preset,
                    sessionId: reusableId
                )
            } catch {
                // 复用的空白会话可能正被 subagent routing 持有；dsh 会以
                // session/agent-busy 拒绝。只在这一种错误上改为不指定 sessionId 重试。
                guard reusableId != nil,
                      let rpc = error as? RPCError,
                      case .remote("session/agent-busy", _) = rpc else { throw error }
                retriedWithoutReusedSession = true
                id = try await harness.createSession(
                    cwd: workspaceId == nil ? cwd : nil,
                    workspaceId: workspaceId,
                    agentPreset: preset
                )
            }
            guard !Task.isCancelled else {
                Diagnostics.shared.log(.warn, "新建会话", "已取消：会话 \(id) 已创建，未进入")
                return
            }
            var settingProblems: [String] = []
            if let chosen {
                // dsh 的 session/create 不带模型；建完立刻切一次，效果等同 PC 的选择。
                do {
                    try await harness.selectModel(sessionId: id, option: chosen)
                    guard !Task.isCancelled else {
                        Diagnostics.shared.log(.warn, "新建会话", "已取消：会话 \(id) 已创建，模型已切换")
                        return
                    }
                    ModelMemory.remember(chosen)
                } catch {
                    guard !Task.isCancelled else { return }
                    settingProblems.append("模型「\(chosen.name)」未切换：\(DshBoard.message(error))")
                }
            }
            if let permission {
                // 权限同理：建完用 /permission 切一次。
                do {
                    _ = try await harness.command(sessionId: id, line: "/permission " + permission)
                    guard !Task.isCancelled else { return }
                } catch {
                    guard !Task.isCancelled else { return }
                    settingProblems.append("权限「\(permission)」未生效：\(DshBoard.message(error))")
                }
            }
            // 记下这台机器实际给了什么模型：界面标签永远是推断，日志里的才是事实。
            if let actual = (try? await harness.models(sessionId: id))?.current {
                Diagnostics.shared.log(
                    .info, "新建会话",
                    "实际模型 \(actual.name)，界面 \(chosen?.name ?? defaultModelLabel)"
                )
            }
            guard !Task.isCancelled else { return }
            guard settingProblems.isEmpty else {
                let detail = settingProblems.joined(separator: "\n")
                problem = "会话已创建（\(id)），但设置未全部生效：\n\(detail)\n可在会话列表中找到它。"
                Diagnostics.shared.log(
                    .warn, "新建会话",
                    "会话 \(id) 已创建，设置未生效：\(settingProblems.joined(separator: "；"))"
                )
                return
            }
            onCreated(id, cwd)
            dismiss()
        } catch {
            guard !Task.isCancelled else { return }
            let detail = DshBoard.message(error)
            problem = retriedWithoutReusedSession
                ? "已改为新建会话，但创建仍失败：\(detail)"
                : detail
        }
    }
}
