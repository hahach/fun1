import DshClientCore
import Foundation

/// 会话页的位置记忆：上次离开时停在哪儿。
///
/// 进场优先回到行锚：`rowId` 记离开时顶部可见行，`rowOffsetY` 记视口顶到该行顶的距离；
/// 该行不在快照窗口内时按 `loadOlder` 补页把它找回来。行锚不可用或找不到才退回像素偏移
/// `offsetY`（有效判据是有限值；贴顶是 `-adjustedContentInset.top`，常为负数，恢复时由滚动容器夹取）。
/// `atBottom` 决定进场是落底还是按行锚/偏移恢复；`topId` 只为兼容旧记录保留。
/// 按主机分会话：同一个 sessionId 在两台主机上是两个位置。
struct ConversationPosition: Codable, Equatable {
    /// 顶部可见行的 id：只为读旧记录保留，新写入一律为空串。
    var topId: String
    /// 顶部可见行的行 id：进场补页找行与活快照换内容时的锚点；旧记录可能没有。
    var rowId: String? = nil
    /// 视口顶到 `rowId` 行顶的距离（`offsetY − 行顶`）；没有它时按行顶或像素偏移落位。
    var rowOffsetY: Double? = nil
    /// 视口顶部的像素偏移：行锚不可用或找不到时的退回位置。旧记录没有这一项，解出来是 nil。
    var offsetY: Double?
    /// 上次离开时是否在底部：进场据此决定落底，而不是按行锚/像素偏移恢复。
    var atBottom: Bool
    /// 记下的时刻：只用于淘汰，不参与判定。
    var savedAt: Date

    /// 读到了一个可直接落位的像素偏移：贴顶的负偏移与 0 同样有效。
    var hasValidOffset: Bool {
        guard let offsetY else { return false }
        return offsetY.isFinite
    }

    /// 顶部可见行的行锚：顶行与量它的探针是同一行、同一布局代次才算量到了。
    /// 量不到就不记行（只留像素偏移）——不拿上一次记录的行号拼这一次的偏移。
    static func measuredRow(topId: String?, probeId: String?, probeGeneration: Int, generation: Int) -> String? {
        guard let topId, !topId.isEmpty, probeId == topId, probeGeneration == generation else { return nil }
        return topId
    }
}

/// 位置记忆的落盘：键 `dsh.pos.<hostKey>.<sessionId>`，值 JSON 编码。
enum ConversationPositionStore {
    private static let prefix = "dsh.pos."
    /// 最多留这么多条：位置是便利，不该在手机上无限长。
    static let keep = 200

    private static var defaults: UserDefaults { .standard }

    /// 主机键与草稿同一口径（`host:port`，见 `DraftStore.hostKey(for:)`）。
    static func hostKey(for endpoint: Endpoint) -> String {
        DraftStore.hostKey(for: endpoint)
    }

    static func load(sessionId: String, host: String) -> ConversationPosition? {
        guard let data = defaults.data(forKey: key(sessionId, host)) else { return nil }
        return try? JSONDecoder().decode(ConversationPosition.self, from: data)
    }

    static func save(_ position: ConversationPosition, sessionId: String, host: String) {
        guard let data = try? JSONEncoder().encode(position) else { return }
        defaults.set(data, forKey: key(sessionId, host))
        prune()
    }

    /// 归档的会话不再保留位置：与该会话同一键上的记录删掉。
    static func remove(sessionId: String, host: String) {
        defaults.removeObject(forKey: key(sessionId, host))
    }

    private static func key(_ sessionId: String, _ host: String) -> String {
        prefix + host + "." + sessionId
    }

    /// 按 `savedAt` 淘汰到 `keep` 条：读不出来的按最旧算，先删。
    private static func prune() {
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }
        guard keys.count > keep else { return }
        let stamps = keys.map { key -> (String, Date) in
            let savedAt = defaults.data(forKey: key)
                .flatMap { try? JSONDecoder().decode(ConversationPosition.self, from: $0) }?
                .savedAt ?? .distantPast
            return (key, savedAt)
        }
        for (old, _) in stamps.sorted(by: { $0.1 > $1.1 }).dropFirst(keep) {
            defaults.removeObject(forKey: old)
        }
    }
}
