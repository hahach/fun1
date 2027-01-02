import SwiftUI
#if canImport(UIKit)
import UIKit

/// 逐条文本页：先列出每条消息（一行预览），点进去再选。
///
/// 内联的长按选择拿不到跨段选区，而整篇会话又太长、找不到要复制的那一段，
/// 所以按「消息」切开：定位靠列表，选中靠原生文本视图。
struct DshCopyTextSheet: View {
    struct Piece: Identifiable {
        enum Kind { case user, assistant, tool, notice }
        let id: String
        let kind: Kind
        let title: String
        let text: String
    }

    let pieces: [Piece]
    /// 滑到底时拉一页更早的消息；由会话页传入，与会话页共用同一批翻页 API。
    /// 返回是否真的发起了一轮加载（父页因 loading/没有更多跳过时为 false）。
    var loadOlder: (() async -> Bool)?
    var hasMore: Bool = false
    var isLoading: Bool = false
    /// 调用方给的翻页内容版本；为空时退回本页条目首 id。
    var loadVersion: String = ""

    /// 筛选：全部 / 只看人话 / 只看工具。
    enum FilterMode: String, CaseIterable, Identifiable {
        case all = "全部"
        case talk = "只看人话"
        case tools = "只看工具"

        var id: String { rawValue }
    }

    @AppStorage("copyText.filter") private var filterMode: String = "all"
    @Environment(\.dismiss) private var dismiss

    private var shown: [Piece] {
        switch FilterMode(rawValue: filterMode) ?? .all {
        case .all:
            return pieces
        case .talk:
            return pieces.filter { $0.kind == .user || $0.kind == .assistant }
        case .tools:
            return pieces.filter { $0.kind == .tool }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(shown) { piece in
                    NavigationLink {
                        FullTextPage(title: piece.title, text: piece.text)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(piece.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(piece.text)
                                .font(.system(size: 15))
                                .lineLimit(2)
                        }
                    }
                }
                if hasMore, let loadOlder {
                    Section {
                        // 触发器常驻，不因 loading 切换被替换（否则会取消在飞请求）；
                        // 调用方 loadVersion 或首条位置变化才重启 .task 拉下一页。
                        LoadOlderTrigger(
                            version: loadVersion.isEmpty ? (pieces.first?.id ?? "") : loadVersion,
                            isLoading: isLoading
                        ) {
                            await loadOlder()
                        }
                    }
                }
            }
            .navigationTitle("选择文本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        ForEach(FilterMode.allCases) { option in
                            Button {
                                filterMode = option.rawValue
                            } label: {
                                if FilterMode(rawValue: filterMode) == option {
                                    Label(option.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(option.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(FilterMode(rawValue: filterMode)?.rawValue ?? "全部")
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
}


private struct FullTextPage: View {
    let title: String
    let text: String
    @State private var copied = false

    var body: some View {
        FullTextSelectable(text: text)
            .background(Palette.paper)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(copied ? "已复制" : "复制全部") {
                        DshClipboard.copy(text)
                        copied = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copied = false
                        }
                    }
                    .disabled(text.isEmpty)
                }
            }
    }
}

private struct FullTextSelectable: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 24, right: 12)
        view.font = .systemFont(ofSize: 15)
        view.dataDetectorTypes = []
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}

extension Conversation {
    /// 每条消息一段纯文本：给「选择文本」页做定位用。
    var pieces: [DshCopyTextSheet.Piece] {
        items.compactMap { item -> DshCopyTextSheet.Piece? in
            switch item {
            case .user(let turn):
                guard !turn.synthetic, !turn.text.isEmpty else { return nil }
                return .init(id: item.id, kind: .user, title: "我", text: turn.text)
            case .assistant(let turn):
                guard !turn.text.isEmpty else { return nil }
                return .init(id: item.id, kind: .assistant, title: "助手", text: turn.text)
            case .tool(let card):
                return .init(id: item.id, kind: .tool, title: "工具 · " + card.name, text: card.arguments)
            case .notice(let notice):
                return .init(id: item.id, kind: .notice, title: "提示", text: notice.text)
            }
        }
    }
}
#endif
