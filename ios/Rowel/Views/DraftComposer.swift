import Combine
import DshClientCore
import SwiftUI

/// 输入区草稿状态：只在子视图内部订阅，不进入 DshConversationView.body 的依赖图。
final class DraftBox: ObservableObject {
    @Published var text = ""
    @Published var focused = false
    @Published var conflict: DraftSnapshot?
    @Published var consumed: DraftSnapshot?
    @Published var unsynced = false
    /// 本地落盘去抖任务：只在动作点读写，不进任何视图的依赖图。
    var saveTask: Task<Void, Never>?
}

enum DraftConflictAction {
    case loadRemote
    case overwrite
}

enum DraftConsumedChoice {
    case clear
    case keep
}

/// 会话页输入区：TextField、冲突/未同步提示与发送按钮。
/// 发送、附件、权限与模型菜单行为由闭包交回父页。
struct DraftComposer: View {
    @ObservedObject var box: DraftBox
    let planning: Bool
    let isBusy: Bool
    /// 这个后端是否支持轮次进行中排队/插话。不支持时忙态直接禁发。
    let canQueue: Bool
    let attachments: [PendingImage]
    let notice: String?
    let onCompose: (String) -> Void
    let onSend: () -> Void
    let onFocusChange: (Bool) -> Void
    let onResolveConflict: (DraftConflictAction) -> Void
    let onConsumedChoice: (DraftConsumedChoice) -> Void
    let onSaveAndSuspend: (String) -> Void

    @State private var showingDraftDiff = false
    @State private var draftDiffRemote = ""
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            statusBars

            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Metrics.gutter)
                    .padding(.bottom, 4)
            }

            Divider()

            HStack(spacing: 8) {
                TextField(planning ? "计划模式：先说怎么做…" : "发消息…", text: $box.text, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($composerFocused)
                    .textFieldStyle(.roundedBorder)
                Button(action: onSend) {
                    Text(isBusy ? (canQueue ? "排队" : "运行中") : "发送")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(sendTint, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSendDisabled)
            }
            .padding(12)
        }
        .onDisappear { onSaveAndSuspend(box.text) }
        .onChange(of: box.text) { _, text in
            box.focused = composerFocused
            onCompose(text)
        }
        .onChange(of: box.focused) { _, focused in
            if composerFocused != focused { composerFocused = focused }
        }
        .onChange(of: composerFocused) { _, focused in
            box.focused = focused
            onFocusChange(focused)
        }
        .sheet(isPresented: $showingDraftDiff) {
            DraftConflictSheet(
                remote: draftDiffRemote,
                local: box.text,
                onLoadRemote: {
                    onResolveConflict(.loadRemote)
                    showingDraftDiff = false
                },
                onClose: { showingDraftDiff = false }
            )
        }
    }

    private var isSendDisabled: Bool {
        let empty = box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        return empty || (isBusy && !canQueue)
    }

    /// 发送键的填充：有轮次在跑且能排队时是「排队」（琥珀）；不能排队时是禁用态，
    /// 不再用琥珀暗示可以排队。空输入置灰。
    private var sendTint: Color {
        let empty = box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        if isBusy {
            if canQueue { return empty ? Palette.warn.opacity(0.35) : Palette.warn }
            return Palette.accent.opacity(0.35)
        }
        return empty ? Palette.accent.opacity(0.35) : Palette.accent
    }

    @ViewBuilder
    private var statusBars: some View {
        // 两侧都空就没有可对照的内容：冲突条不占位置（冲突态本身由另一路清）。
        // 优先级：冲突条 > 已发送询问条 > 未同步条——同时出现会把输入区顶得太高，冲突也更要紧。
        if let conflict = box.conflict, !conflict.text.isEmpty || !box.text.isEmpty {
            conflictBar(conflict)
        } else if box.consumed != nil {
            consumedBar
        } else if box.unsynced, !box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            unsyncedBar
        }
    }

    /// 冲突提示条（§13.3）：远端版本时刻 + 前 40 字预览 +「查看」「用本机覆盖」。
    private func conflictBar(_ remote: DraftSnapshot) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("远端 · \(Self.draftStamp(remote.updatedAt))")
                    .font(.caption.weight(.medium))
                Text(Self.draftPreview(remote.text))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("查看") {
                draftDiffRemote = remote.text
                showingDraftDiff = true
            }
            .font(.caption)
            Button("用本机覆盖") { onResolveConflict(.overwrite) }
                .font(.caption)
        }
        .padding(.horizontal, Metrics.gutter)
        .padding(.vertical, 6)
        .background(Palette.line.opacity(0.12))
    }

    /// 「已发送」询问条（§13.2-2）：另一台已发送本会话草稿、本机还有草稿——问「清空」还是「保留」。
    private var consumedBar: some View {
        HStack(spacing: 8) {
            Text("这台设备还有草稿，另一台设备已经发送了这条会话的草稿")
                .font(.caption.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("清空") { onConsumedChoice(.clear) }
                .font(.caption)
            Button("保留") { onConsumedChoice(.keep) }
                .font(.caption)
        }
        .padding(.horizontal, Metrics.gutter)
        .padding(.vertical, 6)
        .background(Palette.line.opacity(0.12))
    }

    /// 未同步提示：一行 caption，不抢输入区的地方，也不带按钮——能做的只有等网络。
    private var unsyncedBar: some View {
        Text("草稿未同步，网络恢复后自动补传")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Metrics.gutter)
            .padding(.bottom, 4)
    }

    /// 远端时刻：`updatedAt` 是服务端毫秒（§11.1），0 表示该键无草稿。
    private static func draftStamp(_ updatedAt: Int) -> String {
        guard updatedAt > 0 else { return "未知时刻" }
        return draftStampFormatter.string(from: Date(timeIntervalSince1970: Double(updatedAt) / 1000))
    }

    private static let draftStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    /// 前 40 字预览：换行压成空格，免得提示条被撑成两行。
    private static func draftPreview(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count <= 40 ? flat : String(flat.prefix(40)) + "…"
    }
}

/// Slash 候选：只在草稿是裸 `/word`（还没打空格）时出现。
/// 单独抽成子视图，让候选列表随 draft 重算时不进入 DshConversationView.body。
struct SlashCommandHost: View {
    @ObservedObject var box: DraftBox
    let commands: [SlashCommand]
    let onRun: (SlashCommand) -> Void

    private var filter: String? {
        guard box.text.hasPrefix("/") else { return nil }
        let rest = String(box.text.dropFirst())
        guard !rest.contains(" ") else { return nil }
        return rest
    }

    var body: some View {
        Group {
            if let filter {
                CommandPicker(commands: commands, filter: filter) { picked in
                    onRun(picked)
                }
            }
        }
    }
}

/// 冲突的只读两栏对照（§13.3）：上＝远端全文、下＝本机当前，底部才是处置入口。
private struct DraftConflictSheet: View {
    let remote: String
    let local: String
    let onLoadRemote: () -> Void
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                pane("远端", remote)
                Divider()
                pane("本机", local)
                Divider()
                HStack(spacing: 12) {
                    Button("关闭", action: onClose)
                        .buttonStyle(.bordered)
                    Button("载入远端", action: onLoadRemote)
                        .buttonStyle(.borderedProminent)
                }
                .padding(12)
            }
            .navigationTitle("草稿对照")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func pane(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView {
                Text(text.isEmpty ? "（空）" : text)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, Metrics.gutter)
        .padding(.vertical, 8)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
