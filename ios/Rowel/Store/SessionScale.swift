import Foundation

/// 大会话判据：服务端要整份解码日志，客户端只能用手上已有的事实判断值不值得自动重开流。
///
/// 首选 Conversation.cursor：它是这次快照覆盖到的日志序号（含），也就是服务端为了
/// 给出这份快照折过的截止事件数。PM 那几个大会话是 8k–11k，普通会话通常几百到一两千，
/// 所以 3000 是能落地的分界，而不是拍脑袋的 UI 条目数。
///
/// 缓存快照只有尾部 25 条消息（maxMessages: 25），条目数和压缩字节都可能很小，
/// 因此它们只作为 cursor 缺失时的兜底判据。
enum SessionScale {
    static let largeEventCursor = 3_000
    static let largeItemCount = 3_000
    static let largeCacheBytes = 1_024 * 1_024

    static func isLarge(eventCursor: Int?, itemCount: Int, cacheBytes: Int?) -> Bool {
        if let eventCursor {
            return eventCursor >= largeEventCursor
        }
        if itemCount >= largeItemCount {
            return true
        }
        return (cacheBytes ?? 0) >= largeCacheBytes
    }
}
