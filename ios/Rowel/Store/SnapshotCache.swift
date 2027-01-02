import Foundation

/// 每个会话最近一次 follow 快照的本地副本。
///
/// 只解决一件事：进会话时先画上一次的内容，网络回来再整体替换。
/// 存的是快照的原始 JSON（不是渲染后的条目），因此不需要模型层实现 Codable，
/// 也不会把任何派生状态固化下来。落盘前先 zlib 压一遍：快照里大段重复的字段名，
/// 压完通常只剩十分之一，所以上限按**压缩后**的体积算（单会话 1 MB / 保留 12 个 / 合计 6 MB）。
/// 按主机分目录（`host:port`，见 `DraftStore.hostKey(for:)`）：同一 sessionId 在
/// 两台主机上是两份快照，切换主机不会串内容。
enum SnapshotCache {
    /// `save` 的结局。调用方必须按它打日志：否则超限会被当成成功，
    /// 调用方照样报「已刷新为最新」，缓存就停在很早的一版上。
    enum SaveResult: Equatable, Sendable {
        /// 已落盘。`bytes` 是压缩后的体积，`items` 是快照里的条目条数。
        case saved(bytes: Int, items: Int)
        /// 压缩后仍然超限，没写。
        case tooLarge(bytes: Int)
        /// 序列化、压缩或写盘失败。
        case failed(String)
    }

    private static let keep = 12
    private static let maxTotal = 6 * 1024 * 1024
    /// 压缩后的单会话上限。
    private static let maxOne = 1024 * 1024

    private static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("snapshots", isDirectory: true)
    }

    private static func directory(host: String) -> URL {
        root.appendingPathComponent(encoded(host, fallback: "host"), isDirectory: true)
    }

    private static func encoded(_ value: String, fallback: String) -> String {
        guard !value.isEmpty else { return fallback }
        return value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? fallback
    }

    /// 压缩后落盘。日志由调用方按返回的结果打，这里不写。
    ///
    /// 序列化、压缩与写盘都在后台线程：快照动辄几百 KB，压一遍再落盘不该占主线程。
    /// JSONValue 是 Sendable，可以直接跨过去。
    @discardableResult
    static func save(_ snapshot: JSONValue, sessionId: String, host: String) async -> SaveResult {
        await Task.detached(priority: .utility) { saveNow(snapshot, sessionId: sessionId, host: host) }.value
    }

    /// save 的实体：读-压-写，不碰任何隔离状态，整段在后台线程上跑。
    private nonisolated static func saveNow(_ snapshot: JSONValue, sessionId: String, host: String) -> SaveResult {
        guard let data = try? JSONSerialization.data(withJSONObject: snapshot.toAny()) else {
            return .failed("快照序列化失败")
        }
        guard let packed = compress(data) else {
            return .failed("快照压缩失败")
        }
        guard packed.count <= maxOne else { return .tooLarge(bytes: packed.count) }
        do {
            let folder = directory(host: host)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try packed.write(to: file(sessionId: sessionId, host: host), options: .atomic)
        } catch {
            return .failed(error.localizedDescription)
        }
        prune()
        return .saved(bytes: packed.count, items: itemCount(of: snapshot))
    }

    /// 读缓存。保持同步：进场首帧要先把上一次的内容画出来，
    /// 异步读意味着首帧仍是空的，缓存就失去了意义——这条取舍是有意的。
    static func load(sessionId: String, host: String) -> JSONValue? {
        guard let data = try? Data(contentsOf: file(sessionId: sessionId, host: host)) else { return nil }
        // 新文件是 zlib 压缩件；解不开就按旧的未压缩 JSON 读——旧缓存文件必须还能读。
        let plain = decompress(data) ?? data
        guard let object = try? JSONSerialization.jsonObject(with: plain) else { return nil }
        return JSONValue(any: object)
    }

    /// 已落盘快照的压缩字节数；没有缓存时 nil。只用于大会话判据的兜底，不做解压。
    static func byteSize(sessionId: String, host: String) -> Int? {
        let values = try? file(sessionId: sessionId, host: host).resourceValues(forKeys: [.fileSizeKey])
        return values?.fileSize
    }

    /// 设置页的「清理会话缓存」。
    static func clear() {
        try? FileManager.default.removeItem(at: root)
    }

    static var sizeInBytes: Int {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += values.fileSize ?? 0
        }
        return total
    }

    private static func compress(_ data: Data) -> Data? {
        guard let packed = try? (data as NSData).compressed(using: .zlib) else { return nil }
        return packed as Data
    }

    private static func decompress(_ data: Data) -> Data? {
        guard let unpacked = try? (data as NSData).decompressed(using: .zlib) else { return nil }
        return unpacked as Data
    }

    /// 快照里的条目条数，只用于日志；取不到就是 0。
    /// 条目在快照的 `records` 里，老写法把同一批叫 `items`，两个都认。
    private static func itemCount(of snapshot: JSONValue) -> Int {
        snapshot["records"]?.arrayValue?.count ?? snapshot["items"]?.arrayValue?.count ?? 0
    }

    private static func file(sessionId: String, host: String) -> URL {
        directory(host: host).appendingPathComponent(encoded(sessionId, fallback: "session"))
    }

    /// 按修改时间从新到旧，保留 `keep` 个且总量不超过 `maxTotal`。
    /// 压缩件与旧的未压缩件一视同仁：都按落盘大小与个数治理；按主机分目录后仍按全局额度淘汰。
    private static func prune() {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return }
        var sorted: [(URL, Date, Int)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            sorted.append((url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0))
        }
        sorted.sort { $0.1 > $1.1 }

        var total = 0
        for (index, entry) in sorted.enumerated() {
            total += entry.2
            if index >= keep || total > maxTotal {
                try? FileManager.default.removeItem(at: entry.0)
            }
        }
    }
}
