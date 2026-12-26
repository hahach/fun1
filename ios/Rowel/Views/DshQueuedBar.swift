import SwiftUI

/// 待发区：轮次进行中发出的消息先排在这里，轮次结束自动发出。
///
/// 每条右侧三个动作与桌面一致：编辑、删除、发送（＝立刻插进当前轮次）。
/// 「发送」只对还没进入当前轮次（`placement == "queued"`）且当前轮还在跑的条目出现——
/// 轮次已结束时服务端会回 `session/steer-unavailable`，按钮先不出现。
struct DshQueuedBar: View {
    let items: [QueuedMessage]
    /// 当前轮是否还在跑：不在跑时「发送」没有意义，留着只会点出一个错误。
    var canSteer: Bool = true
    /// 子代理只有 continuable 能改 `session/updateQueue`；其余只读展示。
    var canModify: Bool = true
    /// 这条是否已被机器列进 inbox。没列进之前它只有本机 requestId，
    /// 插话与删除都会被回 `session/queue-item-not-found`。
    var isListed: (QueuedMessage) -> Bool = { _ in true }
    let onEdit: (QueuedMessage) -> Void
    let onRemove: (QueuedMessage) -> Void
    let onSteer: (QueuedMessage) -> Void

    /// 正按下的动作：落地（或超时）前同一行的按钮禁用，连点不会重复发。
    /// 值是该次点击的令牌：旧定时器只有令牌还对得上才允许清占位。
    @State private var pending: [String: UUID] = [:]
    /// 6 秒兜底定时器，按动作槽位持有；同一槽位再点先取消旧任务。
    @State private var timers: [String: Task<Void, Never>] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("待发 \(items.count)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            ForEach(items) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: item.placement == "steering" ? "arrow.turn.up.right" : "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(item.text.isEmpty ? "（图片）" : item.text)
                        .font(.footnote)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isListed(item) {
                        if canModify {
                            CapsuleAction(title: "编辑", tint: .secondary) { onEdit(item) }
                            CapsuleAction(title: "删除", tint: .red, busy: pending[key(item, "remove")] != nil) {
                                tap(item, "remove", onRemove)
                            }
                            if item.placement == "queued", canSteer {
                                CapsuleAction(title: "发送", tint: .accentColor, busy: pending[key(item, "steer")] != nil) {
                                    tap(item, "steer", onSteer)
                                }
                            }
                        }
                    } else {
                        // 机器还没列出它：这会儿只有本机 id，动作一律不做，等投影回来。
                        Text("排队中…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, Metrics.gutter)
        .padding(.bottom, 6)
        .onChange(of: items) { _, _ in
            // 只放开已经落地的占位：条目不在投影里 → remove/steer 都放开；
            // 条目还在但不是 queued → 放开 steer，remove 留到 6 秒兜底；其余保持。
            var live: Set<String> = []
            for item in items {
                live.insert(key(item, "remove"))
                if item.placement == "queued" { live.insert(key(item, "steer")) }
            }
            let stale = pending.keys.filter { !live.contains($0) }
            for slot in stale { clear(slot) }
        }
    }

    private func key(_ item: QueuedMessage, _ action: String) -> String { "\(item.id).\(action)" }

    private func clear(_ slot: String) {
        pending[slot] = nil
        timers[slot]?.cancel()
        timers[slot] = nil
    }

    /// 一次点按只发一次：重复点按记一条日志后丢弃，服务端不回执时 6 秒后自己放开。
    private func tap(_ item: QueuedMessage, _ action: String, _ run: @escaping (QueuedMessage) -> Void) {
        let slot = key(item, action)
        guard pending[slot] == nil else {
            Diagnostics.shared.log(.info, "待发区", "\(action) 在处理中，忽略重复点按 item=\(item.id)")
            return
        }
        Diagnostics.shared.log(.info, "待发区", "\(action) 按下 item=\(item.id) placement=\(item.placement)")
        let token = UUID()
        pending[slot] = token
        timers[slot]?.cancel()
        timers[slot] = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, pending[slot] == token else { return }
            pending[slot] = nil
            timers[slot] = nil
        }
        run(item)
    }
}

/// 待发区动作按钮：胶囊底＋同色文字，与输入框工具栏的胶囊一致。
private struct CapsuleAction: View {
    let title: String
    let tint: Color
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(tint.opacity(busy ? 0.06 : 0.14)))
                .foregroundStyle(tint.opacity(busy ? 0.4 : 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}
