import SwiftUI

/// 一条会话的直接子代理：单独一页，点进去看它自己的对话。
///
/// 子代理是真实会话，但按 sessionId 直接读会被 `session/agent-busy` 拒；必须带父会话寻址，
/// 所以这里把父会话的 `SubagentParent` 一起传下去。
struct DshSubagentListView: View {
    let transport: any RowelTransport
    @ObservedObject var board: DshBoard
    let parent: SessionSummary

    /// 父会话的 `subagentCatalog`；nil＝还没取到或取失败，退回 board 会话行的模式文案。
    @State private var catalog: [SubagentChild]?

    private var rows: [DshSubagentRow] {
        board.subagentRows(catalog: catalog, parentId: parent.id)
    }

    var body: some View {
        List(rows) { row in
            if let session = row.session {
                NavigationLink {
                    DshConversationView(
                        transport: transport,
                        summary: session,
                        board: board,
                        parent: SubagentParent(id: parent.id, mode: row.mode?.rawValue ?? "unknown"),
                        subagentLabel: row.displayName
                    )
                } label: {
                    rowLabel(row)
                }
            } else {
                // catalog 有而 session/list 还没给出会话行：名称照常显示，只是不可导航。
                rowLabel(row)
            }
        }
        .navigationTitle("子代理")
        .navigationBarTitleDisplayMode(.inline)
        // 进场先取父会话的 subagentCatalog：子代理名称与模式以目录为准，
        // session/list 只按 id 对接导航目标、running 与 updatedAt。
        // 再重读一次 session/list：board.sessions 只在 load 成功时整体替换，
        // 不主动刷新会先画旧快照，depth≥2 的下级漏显、只剩已完结的那条。
        // 用 .task 而非 body：board.load() 内部有 loadTask 单飞，并发调用会合并。
        .task {
            if transport.capabilities.subagents,
               let result = try? await Harness(transport: transport).subagents(parentSessionId: parent.id) {
                catalog = result.children
            }
            await board.load()
            if DshLog.perf {
                let items = rows
                Diagnostics.shared.log(
                    .info, "子代理",
                    "子代理列表 父=\(parent.id) 条数=\(items.count) 运行中=\(items.filter(\.running).count)"
                    + " 目录=\(catalog == nil ? "未取到" : "已取到")"
                )
            }
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView("没有子代理", systemImage: "person.2")
            }
        }
    }

    @ViewBuilder
    private func rowLabel(_ row: DshSubagentRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.displayName)
                .font(.body)
            HStack(spacing: 8) {
                if row.running {
                    Text("运行中").font(.caption2).foregroundStyle(.green)
                }
                if let updatedAt = row.updatedAt {
                    Text(updatedAt, style: .date)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("会话未列出")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
