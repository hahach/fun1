import SwiftUI

/// 轨迹：一行一个事件。
///
/// 转录是拿来「读」的，这张表是拿来「找」的：它刚才在干什么、哪一步出错了、
/// 那条命令在哪。信息密度大，所以默认全部、可切「只看工具 / 只看错误」，
/// 每行只留时间、类型和一句摘要；点一行展开完整内容，展开区里可跳回会话对应位置。
struct DshTraceView: View {
    let conversation: Conversation
    let onJump: (String) -> Void
    /// 滑到底时拉一页更早的消息；由会话页传入，避开会话页自己的滚动持锁。
    /// 返回是否真的发起了一轮加载（父页因 loading/没有更多跳过时为 false）。
    var loadOlder: (() async -> Bool)?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case tools = "只看工具"
        case failures = "只看错误"

        var id: String { rawValue }
    }

    private struct Row: Identifiable {
        enum Detail {
            case text(String)
            case tool(name: String, state: String, headline: String, arguments: String, result: String?)
        }

        let id: String
        let at: Date
        let kind: String
        let text: String
        let detail: Detail
        let failed: Bool

        /// 展开时才拼完整正文：轨迹每次重绘不必为未展开的行重建长串。
        var fullText: String {
            switch detail {
            case .text(let body):
                return body
            case .tool(let name, let state, let headline, let arguments, let result):
                var full = "工具 \(name) · \(state)\n\n" + headline
                if !arguments.isEmpty { full += "\n\n参数\n" + arguments }
                if let result, !result.isEmpty { full += "\n\n结果\n" + result }
                return full
            }
        }
    }

    /// 行表按 `conversation.revision` + 筛选 + 会话对象缓存；展开/切筛选/流式重绘
    /// 只有输入真变了才重建。
    private final class RowCache {
        var conversationId: ObjectIdentifier?
        var revision = -1
        var filter: Filter?
        var rows: [Row] = []
    }

    @Environment(\.dismiss) private var dismiss
    @State private var filter: Filter = .all
    @State private var expandedId: String?
    @State private var rowCache = RowCache()

    var body: some View {
        let list = cachedRows()
        NavigationStack {
            List {
                ForEach(list) { row in
                    Section {
                        // 点行只展开／收起；跳回会话由展开区里的按钮负责。
                        Button {
                            withAnimation { expandedId = (expandedId == row.id ? nil : row.id) }
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(DshTraceView.stamp.string(from: row.at))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(row.kind)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 48, alignment: .leading)
                                Text(row.text)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(row.failed ? Color.red : Color.primary)
                            }
                        }
                        if expandedId == row.id {
                            // 限高滚动，完整正文可选中／复制；再点行仍可收起。
                            ScrollView {
                                Text(row.fullText)
                                    .font(.system(size: 14))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 260)
                            Button("在会话中定位") {
                                dismiss()
                                onJump(row.id)
                            }
                        }
                    }
                }
                if conversation.hasMore, let loadOlder {
                    Section {
                        // 触发器常驻，不因 loading 切换被替换（否则会取消在飞请求）；
                        // 最老 seq 变化（吸收更早的一页）才重启 .task 拉下一页。
                        LoadOlderTrigger(
                            version: String(conversation.oldestSeq ?? -1),
                            isLoading: conversation.loading
                        ) {
                            await loadOlder()
                        }
                    }
                }
            }
            .navigationTitle("轨迹（\(list.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        ForEach(Filter.allCases) { option in
                            Button {
                                filter = option
                            } label: {
                                if filter == option {
                                    Label(option.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(option.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(filter.rawValue)
                            Image(systemName: "chevron.down")
                                .font(.caption2)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func cachedRows() -> [Row] {
        let conversationId = ObjectIdentifier(conversation)
        if rowCache.conversationId == conversationId,
           rowCache.revision == conversation.revision,
           rowCache.filter == filter {
            return rowCache.rows
        }
        let built = buildRows()
        rowCache.conversationId = conversationId
        rowCache.revision = conversation.revision
        rowCache.filter = filter
        rowCache.rows = built
        return built
    }

    private func buildRows() -> [Row] {
        conversation.items.compactMap { item in
            switch item {
            case .user(let turn):
                guard filter == .all else { return nil }
                return Row(id: turn.id, at: turn.at, kind: "你", text: oneLine(turn.text), detail: .text(turn.text), failed: false)
            case .assistant(let turn):
                guard filter == .all else { return nil }
                let body = turn.text.isEmpty ? turn.reasoning : turn.text
                return Row(id: turn.id, at: turn.at, kind: "答 \(turn.turn).\(turn.step)", text: oneLine(body), detail: .text(body), failed: false)
            case .tool(let card):
                if filter == .failures && !card.failed { return nil }
                let state = card.failed ? "失败" : (card.running ? "运行中" : "完成")
                // 展开区头尾都在：概览、原始参数与结果文本，展开时才拼。
                return Row(
                    id: card.id,
                    at: card.at,
                    kind: "工具",
                    text: oneLine(card.headline) + " · " + state,
                    detail: .tool(name: card.name, state: state, headline: card.headline, arguments: card.arguments, result: card.resultText),
                    failed: card.failed
                )
            case .notice(let notice):
                // 只看错误时保留 kind == .failure 的失败提示（同一行已按它标红）。
                if filter == .tools { return nil }
                if filter == .failures && notice.kind != .failure { return nil }
                return Row(id: notice.id, at: notice.at, kind: "提示", text: oneLine(notice.text), detail: .text(notice.text), failed: notice.kind == .failure)
            }
        }
    }

    private func oneLine(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 90 ? String(flat.prefix(90)) + "…" : flat
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
