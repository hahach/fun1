import SwiftUI

/// 列表尾部的翻页触发器：视图出现时拉一页，加载中展示进度，没有更多时不显示。
/// 同一实例只拉一页；加载态会换掉本视图，下一页回来时是新实例、可再拉下一页。
struct LoadOlderTrigger: View {
    let load: () async -> Void
    @State private var didFire = false

    var body: some View {
        HStack {
            Spacer()
            ProgressView()
                .controlSize(.small)
            Text("加载更早的消息…")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .task {
            guard !didFire else { return }
            didFire = true
            await load()
        }
    }
}
