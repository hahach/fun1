import Foundation

/// 列表页首屏的本地副本：`session/list` 与 `workspace/follow` 的 baseline。
///
/// 进 App 时先画上次的结果，「归档（0）→ 工作区」那半秒空窗就没了；网络回来整体替换。
/// 只存服务端原样返回的 JSON，不存任何派生态。
/// 按主机分目录（`host:port`，见 `DraftStore.hostKey(for:)`）：不同机器的列表、
/// 归档/置顶/工作区互不影响，也不会把上一台的会话展示到当前主机上。
enum BoardCache {
    private static let sessionsName = "sessions.json"
    private static let workspacesName = "workspaces.json"

    private static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("board", isDirectory: true)
    }

    private static func directory(host: String) -> URL {
        root.appendingPathComponent(encoded(host, fallback: "host"), isDirectory: true)
    }

    private static func encoded(_ value: String, fallback: String) -> String {
        guard !value.isEmpty else { return fallback }
        return value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? fallback
    }

    static func saveSessions(_ value: JSONValue, host: String) {
        write(value, name: sessionsName, directory: directory(host: host))
    }

    static func saveWorkspaces(_ value: JSONValue, host: String) {
        write(value, name: workspacesName, directory: directory(host: host))
    }

    static func loadSessions(host: String) -> JSONValue? {
        read(name: sessionsName, directory: directory(host: host))
    }

    static func loadWorkspaces(host: String) -> JSONValue? {
        read(name: workspacesName, directory: directory(host: host))
    }

    /// 清掉所有主机的缓存（设置页「清理缓存」）。
    static func clear() {
        queue.sync {
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// 只给测试用：等已排队的写盘完成。生产不调用。
    static func flush() {
        queue.sync {}
    }

    /// 写盘串行队列：列表快照动辄几百 KB，序列化与写文件都不该占主线程；
    /// 串行保证同一文件的多次保存按调用顺序落盘。
    private static let queue = DispatchQueue(label: "dsh.board.cache", qos: .utility)

    private static func write(_ value: JSONValue, name: String, directory: URL) {
        queue.async {
            guard let data = try? JSONSerialization.data(withJSONObject: value.toAny()) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }

    private static func read(name: String, directory: URL) -> JSONValue? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return JSONValue(any: object)
    }
}
