import SwiftUI

/// 列表尾部的翻页触发器：视图出现时拉一页，加载中展示进度，没有更多时不显示。
///
/// 本体常驻在列表里：`version` 只在内容真正增长（吸收了更早的一页）后变化，
/// 由它重启 `.task(id:)` 再拉下一页。`isLoading` 只切换内部进度展示并决定何时
/// 可以开拉，绝不进 `.task(id:)`；真正的加载跑在非结构化 Task 里，视图替换或
/// `.task` 被取消都不会取消在飞请求。请求返回 true 且版本没变才停下给出手动
/// 重试；父页因 loading/没有更多返回 false 时既不显示失败也不自动重试。
struct LoadOlderTrigger: View {
    /// 内容版本（例如会话最老 seq 或条目首 id）：吸收新页后才会变。
    let version: String
    /// 父视图的 loading（翻页请求在飞）。
    var isLoading: Bool = false
    /// 是否真的跑了一轮加载：true=发起了请求，false=父页因 loading/没有更多跳过。
    let load: () async -> Bool

    @State private var isRunning = false
    @State private var failed = false
    @State private var attemptedVersion: String?
    @State private var latestVersion: String?
    @State private var loadingNow = false

    var body: some View {
        HStack(spacing: 6) {
            Spacer()
            if isLoading || isRunning {
                ProgressView()
                    .controlSize(.small)
                Text("加载更早的消息…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if failed {
                Text("加载更早的消息失败")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("重试") {
                    failed = false
                    attemptedVersion = nil
                    loadingNow = isLoading
                    triggerIfReady()
                }
                .font(.caption)
            } else {
                Text("加载更早的消息…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .task(id: version) {
            latestVersion = version
            attemptedVersion = nil
            failed = false
            loadingNow = isLoading
            triggerIfReady()
        }
        .onChange(of: isLoading) { _, loading in
            loadingNow = loading
            if !loading { triggerIfReady() }
        }
    }

    private func triggerIfReady() {
        guard let target = latestVersion,
              !loadingNow, !isRunning, !failed,
              attemptedVersion != target else { return }
        startAttempt(target)
    }

    private func startAttempt(_ target: String) {
        attemptedVersion = target
        failed = false
        isRunning = true
        // 非结构化 Task：视图被替换或 .task(id:) 被取消都不会取消在飞请求。
        Task { @MainActor in
            let didRun = await load()
            guard didRun else {
                // 父页跳过了这一轮（loading/没有更多）：不判失败，等下一次触发。
                isRunning = false
                if attemptedVersion == target { attemptedVersion = nil }
                return
            }
            // 成功时父视图吸收新页，version 变化会经 .task(id:) 带来新版本；
            // 等一小段看版本是否变化，没变才说明这一轮没带来新内容（失败或空页）。
            try? await Task.sleep(nanoseconds: 100_000_000)
            isRunning = false
            if latestVersion == target {
                if attemptedVersion == target { failed = true }
            } else {
                triggerIfReady()
            }
        }
    }
}
