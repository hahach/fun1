import SwiftUI

/// 归档会话：机器只把它们从分组面上藏起来，日志还在，所以单独一页列出来看，
/// 并且能放回去（`workspace/unarchiveSession`）。
struct DshArchiveListView: View {
    @ObservedObject var board: DshBoard
    /// 正在恢复中的会话：禁掉连点，避免重复 RPC。
    @State private var restoring: Set<String> = []

    var body: some View {
        List {
            if let errorText = board.errorText {
                Section {
                    Text(errorText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            ForEach(board.archivedSessions) { session in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.displayTitle)
                        Text(session.updatedAt, style: .date)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(restoring.contains(session.id) ? "恢复中…" : "恢复") {
                        Task { await restore(session.id) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(restoring.contains(session.id))
                }
            }
        }
        .navigationTitle("归档")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if board.archivedSessions.isEmpty {
                ContentUnavailableView("没有归档会话", systemImage: "archivebox")
            }
        }
    }

    private func restore(_ sessionId: String) async {
        guard !restoring.contains(sessionId) else { return }
        restoring.insert(sessionId)
        defer { restoring.remove(sessionId) }
        await board.unarchive(sessionId)
    }
}
