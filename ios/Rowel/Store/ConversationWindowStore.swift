import Foundation

/// 离开会话后还留在进程里的转录窗口。
///
/// 会话页退场时把已经加载的 `Conversation` 放进来，下次进入同一会话先把它取回去
/// （`take` 取走即删：同一时刻只有一个视图持有），不再从最新一页重来。旧页只在内存，
/// 不落盘；磁盘上仍只有快照缓存里那份最新一页。
///
/// 最多留 `limit` 个会话、合计不超过 `maxItems` 条消息，超出按最久未用淘汰；
/// 空窗口与单会话就超过上限的不留。键是 `host|sessionId`：同一 sessionId 在
/// 两台主机上是两个窗口（与位置记录、快照缓存同一口径）。归档时由 `DshBoard` 清掉。
@MainActor
final class ConversationWindowStore {
    static let shared = ConversationWindowStore()

    private struct Entry {
        let conversation: Conversation
        let host: String
        let sessionId: String
        var usedAt: Int
    }

    private var entries: [String: Entry] = [:]
    private var clock = 0
    private let limit: Int
    private let maxItems: Int

    /// 生产用 `shared`；测试注入更小的上限。
    init(limit: Int = 3, maxItems: Int = 2400) {
        self.limit = max(1, limit)
        self.maxItems = max(1, maxItems)
    }

    private func key(host: String, sessionId: String) -> String {
        host + "|" + sessionId
    }

    /// 取回并移除：窗口交给这一页，别的页不会再拿到同一份。
    func take(host: String, sessionId: String) -> Conversation? {
        entries.removeValue(forKey: key(host: host, sessionId: sessionId))?.conversation
    }

    /// 存下窗口并记为最近使用；空窗口与单会话超上限的不留。
    func put(host: String, sessionId: String, conversation: Conversation) {
        let key = key(host: host, sessionId: sessionId)
        guard !conversation.items.isEmpty, conversation.items.count <= maxItems else {
            entries.removeValue(forKey: key)
            return
        }
        clock += 1
        entries[key] = Entry(conversation: conversation, host: host, sessionId: sessionId, usedAt: clock)
        evict()
    }

    func remove(host: String, sessionId: String) {
        entries.removeValue(forKey: key(host: host, sessionId: sessionId))
    }

    func remove(host: String) {
        entries = entries.filter { $0.value.host != host }
    }

    func removeAll() {
        entries.removeAll()
    }

    /// 当前留了几个窗口：只给测试与诊断用。
    var count: Int { entries.count }

    /// 超出会话数或总条数上限时淘汰最久未用，直到都满足。
    /// 单个窗口装得下（`put` 已拦过超上限的），所以只剩一个时会自己停下。
    private func evict() {
        while entries.count > 1, entries.count > limit || totalItems > maxItems {
            guard let oldest = entries.min(by: { $0.value.usedAt < $1.value.usedAt }) else { return }
            entries.removeValue(forKey: oldest.key)
        }
    }

    private var totalItems: Int {
        entries.values.reduce(0) { $0 + $1.conversation.items.count }
    }
}
