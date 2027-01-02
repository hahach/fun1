import Observation
import SwiftUI
import UIKit

/// 会话页滚动容器的像素事实。
///
/// 落底只写 `contentOffset`；判「在底部」只读 `contentOffset`／`contentSize`／`bounds`；
/// 翻页补位只读锚点行实测到的像素位移。`scrollTo(id:)` 给的是布局估算落点，
/// 落不准也没有完成判据，所以这里不拿它当位置来源。
@Observable
final class TranscriptScroller {
    /// 「在底部」的容差：与滚动视图最大偏移相差的像素数。
    static let bottomSlack: CGFloat = 1

    /// 「长高」这一类落底的日志标签：它同时是节流的判据，调用方用这个常量，别写字面量。
    static let growthReason = "长高"
    /// 「长高」落底日志的节流窗口：流式期间每个内容变化都落一次，一秒一条够看，也不冲掉日志环。
    private static let growthLogWindow: TimeInterval = 1
    /// 翻页持锁的静默窗：这么长时间没有新的内容高度变化，就算这一页量完了。
    private static let holdQuietWindow: UInt64 = 150_000_000
    /// 翻页持锁的硬上限：异常路径下也不能把滚动锁死。
    private static let holdLimit: TimeInterval = 4
    /// 一直收不到锚点测量时最多再等多久：等满了就记一条收尾，不把持锁挂死。
    private static let holdFirstMeasureLimit: UInt64 = 1_000_000_000
    /// 键盘期间的重放节拍：视口一变就连补这么多拍，盖过系统随后的修正。
    private static let keyboardReplayTicks = 6
    private static let keyboardReplayStep: UInt64 = 16_000_000

    /// 视口此刻是否到底。
    private(set) var isAtBottom = true
    /// 内容总高（`contentSize.height`）。
    private(set) var contentHeight: CGFloat = 0
    /// 当前纵向偏移（`contentOffset.y`）。
    private(set) var offsetY: CGFloat = 0
    /// 视口高度（`bounds.height`）。
    @ObservationIgnored private(set) var viewportHeight: CGFloat = 0
    /// 底部内边距（`adjustedContentInset.bottom`）：底部安全区与输入区参与布局之后才有值。
    /// 只给事件与任务读，body 不读——它随每一拍布局变化，读进 body 就是每拍重算。
    @ObservationIgnored var bottomInset: CGFloat { scrollView?.adjustedContentInset.bottom ?? 0 }
    /// 最近一次手指驱动滚动的时刻（系统开机计时，不受改系统时间影响）。
    @ObservationIgnored private(set) var lastUserScrollAt: TimeInterval = 0
    /// 进场后内容高度第一次量出大于零的时刻：布局段的终点，视图首帧那拍来读（B-187）。
    @ObservationIgnored var firstContentAt: TimeInterval?

    /// 内容长高的那一拍通知一次。跟不跟随由视图决定：过程块长高不落底。
    @ObservationIgnored var onContentGrowth: (() -> Void)?
    /// 内容量出（含变矮、换快照）后的通知：位置直落等与真实高度有关的动作只认它。
    @ObservationIgnored var onContentLayout: (() -> Void)?
    /// 每次真的把偏移写到底之后通知一次，参数就是落底那条日志的标签。
    /// 进场遮罩靠它知道「已经在末尾了」，不必再赌系统初始锚点。
    @ObservationIgnored var onLanded: ((String) -> Void)?
    /// 手指滚动的起止通知：只给视图挂，body 不读。
    @ObservationIgnored var onUserScrollingChanged: ((Bool) -> Void)?
    /// 滚动偏移每次变化（含系统补安全区挪动）都通知；视图只在进场缓存阶段用它扶回记录位置。
    @ObservationIgnored var onOffsetChanged: (() -> Void)?
    /// 顶部内边距（导航栏/安全区参与布局之后才有值），只给进场位置日志读。
    @ObservationIgnored var currentTopInset: CGFloat { scrollView?.adjustedContentInset.top ?? 0 }

    /// 所在滚动视图。桥接件找到它之后由 KVO 一直盯着。
    @ObservationIgnored private weak var scrollView: UIScrollView?
    /// 最近一次挂接用的桥接件：SwiftUI 换容器不给通知，只能按需从它再往上找一次。
    /// 强引用：它就是当前视图树里的那个 ProbeView，weak 会在重建时被回收、再也找不回容器。
    /// ProbeView 的回调用 [weak scroller]，不会反向持有本对象，无循环引用。
    @ObservationIgnored private var hostView: UIView?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// 翻页持锁：这一页内容量完之前，视口坐标钉在开始那一刻。
    @ObservationIgnored private var hold: Hold?
    /// 这一页到底插进来没有：兜底跳转只在「确实插了内容、却一次也没补上」时发生。
    @ObservationIgnored private(set) var holdInserted = false
    /// 持锁期间最后一次收到锚点测量的时刻：静默窗就是等它不再变。
    @ObservationIgnored private var lastHoldInputAt: TimeInterval = 0
    /// 持锁期间补了几次位（日志与兜底判据用）。
    @ObservationIgnored private var holdCompensations = 0
    /// 补偿被最大偏移夹住时，锚点位移真正要求的位置：等内容量出、上限抬起来之后补齐一次。
    @ObservationIgnored private var holdDesired: CGFloat?
    /// 持锁开始那一刻的内容总高度：只用于结束日志，补偿不读它。
    @ObservationIgnored private var holdStartContentHeight: CGFloat = 0
    /// 上一拍看到的视口高度：只有它变过才算视口变了。
    /// 与 `viewportHeight` 分开存：那个字段任何一次偏移回调都会刷新，拿它做差会漏掉视口变化。
    @ObservationIgnored private var lastBoundsHeight: CGFloat = 0
    /// 键盘按住中：视口还在变、系统还会改偏移，这几拍按「与输入框的相对距离」把偏移写回去。
    @ObservationIgnored private var keyboardHold = false
    /// 键盘弹起那一刻「内容底到视口底」的距离：键盘期间保持它不变。
    @ObservationIgnored private var keyboardDistFromBottom: CGFloat = 0
    /// 弹起前的视口高：键盘缩过视口后仍拿它当基准，收起那一拍也按它算。
    @ObservationIgnored private var keyboardBaseBounds: CGFloat = 0
    /// 这一趟键盘按住期间视口是否真的缩过（比基准小 1 点以上）。
    /// 只认「缩过又弹回」才算键盘已收；帧早于视口收缩时不误判，弹出照常跟随。
    @ObservationIgnored private var keyboardViewportShrunk = false
    /// 输入框拿到焦点那一刻抓住的视口高（键盘帧还没来）：只有它能给出「弹起前」的真值。
    @ObservationIgnored private var keyboardBaseCaptured = false
    /// 抓取时刻：超过几秒的抓取不再算数，免得硬件键盘一类路径留下过期基准。
    @ObservationIgnored private var keyboardBaseCapturedAt: TimeInterval = 0
    /// 最近一次偏移变化时的「内容底到视口底」距离：键盘开始时取它，不用当时的 bounds 现算。
    @ObservationIgnored private var stableDist: CGFloat = 0
    /// `stableDist` 是否已经记过一次。
    @ObservationIgnored private var stableDistValid = false
    /// 这一趟键盘重放写了几次：日志只报前 3 次与最后一次。
    @ObservationIgnored private var keyboardReplays = 0
    /// 已经报过第几次：多于 3 次时只在收尾补一条。
    @ObservationIgnored private var keyboardReplayLogged = 0
    /// 最近一次重放的期望位置与实际位置。
    @ObservationIgnored private var keyboardReplayTarget: CGFloat = 0
    @ObservationIgnored private var keyboardReplayActual: CGFloat = 0
    /// 重放节拍的任务：换一串就撤掉旧的。
    @ObservationIgnored private var keyboardReplayTask: Task<Void, Never>?
    /// 上一拍是不是手指在驱动滚动：靠它认出手势的起止那一拍。
    @ObservationIgnored private var wasUserScrolling = false
    /// 内容量出之后落一次底。
    @ObservationIgnored private var landsOnNextLayout = false
    /// 挂着的落底是哪个调用方要的：补落时按同一个标签记日志。
    @ObservationIgnored private var landingReason = "未标注"
    /// 上一次真的记下「长高」落底日志的时刻（系统开机计时）。
    @ObservationIgnored private var growthLogAt: TimeInterval = 0
    /// 节流窗口里被吞掉的「长高」落底次数，攒到下一次记录时并进那条日志。
    @ObservationIgnored private var growthLogPending = 0

    /// 持锁开始那一刻的偏移与时刻。补偿始终以这个偏移为基准，不逐次累加。
    private struct Hold {
        let offsetY: CGFloat
        let startedAt: TimeInterval
    }

    /// 翻页持锁中：这一页还在往上插，位置不许动。
    var isHolding: Bool { hold != nil }

    /// 持锁代数：每次 beginHold 加一，并进锚点探针的 preference 值。
    /// 探针位置没变时也靠它变一次，逼出一次回调——y0 必须在插入之前到手。
    private(set) var holdNonce = 0

    /// 滚动容器在手：弱引用在视图重建时会变 nil，那一刻写偏移等于没写。
    var hasContainer: Bool { scrollView != nil }

    /// 滚动容器当前的实际内容高（UIKit 布局值）；容器在手时直接读，
    /// 避免 `contentHeight` 字段落后于刚完成的 SwiftUI 布局。
    var currentContentHeight: CGFloat {
        scrollView?.contentSize.height ?? contentHeight
    }

    /// 手指正驱动滚动：拖动中或惯性滑行中。
    var isUserScrolling: Bool {
        guard let scrollView else { return false }
        return scrollView.isDragging || scrollView.isDecelerating
    }

    /// 手指真在屏上：只为键盘让位用；惯性滑行不算，按住照常重放。
    private var isUserDragging: Bool { scrollView?.isDragging == true }

    // MARK: - 挂接

    /// 从视图树里向上找滚动容器。桥接件挂上／移动时调一次，重复调没有副作用。
    func adopt(_ view: UIView) {
        hostView = view
        var node: UIView? = view.superview
        while let current = node {
            if let scroll = current as? UIScrollView {
                attach(scroll)
                return
            }
            node = current.superview
        }
    }

    /// SwiftUI 换容器不给通知：桥接件的 superview 没变时，adopt 的回调不会再来，
    /// scrollView 会悄悄变 nil。这里按需从记下的桥接件再走一次 adopt 的找法，让引用自愈。
    /// 强引用的 hostView 一定是当前视图树里的那个 probe，从它的 superview 往上必能找到新容器。
    /// scrollView 在手时早退，不重复 attach。
    @discardableResult
    func ensureContainer() -> Bool {
        guard scrollView == nil, let hostView else { return scrollView != nil }
        adopt(hostView)
        return scrollView != nil
    }

    private func attach(_ scroll: UIScrollView) {
        guard scroll !== scrollView else { return }
        observations.forEach { $0.invalidate() }
        scrollView = scroll
        // 换了容器，上一份持锁不再对应当前内容。
        hold = nil
        // 键盘按住的基准是上一个容器的像素事实：换容器就作废。
        keyboardHold = false
        keyboardReplayTask?.cancel()
        keyboardReplayTask = nil
        wasUserScrolling = scroll.isDragging || scroll.isDecelerating
        observations = [
            scroll.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                self?.offsetChanged()
            },
            scroll.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                self?.contentSizeChanged()
            },
            // 滚动视图的 bounds.origin 就是 contentOffset，位移也会叫醒这里；
            // 只有高度变了才算视口变了（见 boundsChanged）。
            scroll.observe(\.bounds, options: [.new]) { [weak self] _, _ in
                self?.boundsChanged()
            },
            // 手势的起止不一定伴随偏移变化（惯性停稳那一拍就没有）：单独盯着这两个开关。
            scroll.observe(\.isDragging, options: [.new]) { [weak self] _, _ in
                self?.gestureChanged()
            },
            scroll.observe(\.isDecelerating, options: [.new]) { [weak self] _, _ in
                self?.gestureChanged()
            },
        ]
        Diagnostics.shared.log(
            .info, "会话页",
            "滚动容器已接管 contentSize=\(Int(scroll.contentSize.height)) bounds=\(Int(scroll.bounds.height))"
        )
        // 桥接件可能晚于首次布局才认出滚动视图：这一拍就把像素事实读进来，
        // 并把挂着的落底就地消费掉——此后未必再有一次内容变化来叫醒它。
        lastBoundsHeight = scroll.bounds.height
        refresh()
        rememberStableDist()
        if landsOnNextLayout {
            landsOnNextLayout = false
            scrollToBottom(landingReason)
        }
    }

    // MARK: - 落底

    /// 落到底：最大偏移是滚动视图自己的事实，一次写完，不猜行高。
    /// 内容还没量出时，排到第一次量出之后再落。`reason` 只进日志，用来分辨是哪条路径写的偏移。
    func scrollToBottom(_ reason: String = "未标注") {
        // 持锁期间一律不落底：这一页还在往上插，落底会把钉住的位置顶掉。
        guard !isHolding else { return }
        guard let scrollView, scrollView.bounds.height > 0, scrollView.contentSize.height > 0 else {
            landsOnNextLayout = true
            landingReason = reason
            return
        }
        let target = maxOffsetY(scrollView)
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: target),
            animated: false
        )
        onLanded?(reason)
        logLanding(reason, offset: target, content: scrollView.contentSize.height, viewport: scrollView.bounds.height)
    }

    /// 落底日志：「长高」一秒最多一条，其它路径照常每条都记。
    /// 被吞掉的次数攒着，并进下一条——记下的那条代表了多少次落底。
    private func logLanding(_ reason: String, offset: CGFloat, content: CGFloat, viewport: CGFloat) {
        var label = reason
        if reason == Self.growthReason {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - growthLogAt >= Self.growthLogWindow else {
                growthLogPending += 1
                return
            }
            growthLogAt = now
            if growthLogPending > 0 {
                label = "\(reason)×\(growthLogPending + 1)"
                growthLogPending = 0
            }
        }
        Diagnostics.shared.log(
            .info, "会话页",
            "落底(\(label)) offset=\(Int(offset)) 内容=\(Int(content)) 视口=\(Int(viewport))"
        )
    }

    /// 落到底，并在下一次内容量出之后再落一次。
    /// 「这一拍的 contentSize 还是旧的」场合用：刚进场、刚发送、刚从很远处跳回底部。
    func scrollToBottomSettling(_ reason: String = "未标注") {
        // 持锁期间连「挂起的落底」都不留：解锁后不该莫名跳一下。
        guard !isHolding else { return }
        landsOnNextLayout = true
        landingReason = reason
        scrollToBottom(reason)
    }

    /// 按记录的像素偏移落位：只在容器在手时调用（容器未挂上时写偏移会被系统丢掉）。
    /// 偏移夹在滚动视图允许的范围内；夹完可能仍落在顶／底，跟随与否由调用方按像素事实判。
    @discardableResult
    func restoreOffset(_ y: CGFloat) -> Bool {
        guard let scrollView else { return false }
        let clamped = min(max(y, -scrollView.adjustedContentInset.top), maxOffsetY(scrollView))
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: clamped),
            animated: false
        )
        // 立刻把实到偏移同步进像素事实：调用方要按落点决定 follows 并记日志。
        refresh()
        return true
    }

    /// 活快照内容是否量稳：滚动容器内容高与 SwiftUI 布局高在容差内。
    /// 实测两者稳定相差 26～27px（滚动内容多出底部余量），不能要求相等；
    /// 但旧缓存高度与新一代布局差得远时也不能算稳定。
    static func contentSizeSettled(contentHeight: CGFloat, layoutHeight: CGFloat, tolerance: CGFloat = 40) -> Bool {
        abs(contentHeight - layoutHeight) <= tolerance
    }

    /// 只排一次「内容量出之后再落底」，这一拍不写偏移。
    ///
    /// 进场那一趟用它：快照换完内容再落一次，中间不先按旧布局写一个落点——
    /// 那一次落点与随后按新布局写的那一次差的那二十几像素，就是「先偏下再上跳」。
    func armSettleLanding(_ reason: String = "未标注") {
        guard !isHolding else { return }
        landsOnNextLayout = true
        landingReason = reason
    }

    // MARK: - 键盘期间的位置重放

    /// 键盘弹起：记下这一刻「内容底到视口底」的距离，此后每一拍都按它把偏移写回去。
    ///
    /// 布局仍归系统做（不加内边距、不推输入框、不碰安全区），这里只反复写 `contentOffset`：
    /// 系统的键盘避让随后会自己改一次偏移，重放就是把那一次改回来。
    func beginKeyboardHold() {
        guard let scrollView else {
            Diagnostics.shared.log(.warn, "会话页", "键盘按住 失败：容器未挂")
            return
        }
        guard !isHolding else { return }
        // 已经按住：键盘换高度（表情键盘、候选条）不改定义式，接着按住。
        guard !keyboardHold else { return }
        // 键盘通知常常晚于滚动视图缩视口那一拍：基准取弹起前的视口，不用此刻已缩掉的 bounds。
        // 首选输入框拿到焦点那一刻抓下的值（见 captureKeyboardBase），抓不到才退回上一拍视口。
        let freshCapture = keyboardBaseCaptured
            && ProcessInfo.processInfo.systemUptime - keyboardBaseCapturedAt < 3
            && scrollView.bounds.height <= keyboardBaseBounds + 1
        if !freshCapture {
            keyboardBaseBounds = max(scrollView.bounds.height, lastBoundsHeight)
        }
        keyboardBaseCaptured = false
        // 距底按同一份基准视口算；记住的值差了 2 点以上就说明是上一轮键盘留下的，改用现算。
        let basedDist = scrollView.contentSize.height - scrollView.contentOffset.y - keyboardBaseBounds
        let remembered = stableDistValid && abs(stableDist - basedDist) <= 2
        keyboardDistFromBottom = remembered ? stableDist : basedDist
        keyboardHold = true
        keyboardReplays = 0
        keyboardReplayLogged = 0
        // 新一轮按住：从「还没缩过」开始，上面刚进来的几拍不许被当成键盘已收。
        keyboardViewportShrunk = false
        Diagnostics.shared.log(
            .info, "会话页",
            "键盘按住 距底=\(Int(keyboardDistFromBottom)) 视口=\(Int(scrollView.bounds.height))"
            + " 内容=\(Int(scrollView.contentSize.height))"
            + " 来源=\(remembered ? "记住" : "校正") 基准视口=\(Int(keyboardBaseBounds))"
        )
        scheduleKeyboardReplays()
    }

    /// 输入框拿到焦点：键盘还没来，这一拍把「弹起前」的视口高抓下来。
    /// 之后系统缩视口、键盘帧才到，若那时再读 bounds 已经晚了——距底会被算成上一轮键盘的旧值。
    func captureKeyboardBase() {
        guard let scrollView, !keyboardHold else { return }
        keyboardBaseBounds = scrollView.bounds.height
        keyboardBaseCaptured = true
        keyboardBaseCapturedAt = ProcessInfo.processInfo.systemUptime
    }

    /// 键盘收起：先把内容按同一个定义式放回去，再清状态。人已经接管滚动就不放。
    func endKeyboardHold() {
        guard keyboardHold else { return }
        if isUserDragging {
            Diagnostics.shared.log(.info, "会话页", "键盘收起 人在滚，不重放")
        } else {
            replayKeyboardOffset(fromHoldTick: false)
        }
        keyboardHold = false
        keyboardReplayTask?.cancel()
        keyboardReplayTask = nil
        if let scrollView {
            Diagnostics.shared.log(
                .info, "会话页",
                "键盘收起 偏移=\(Int(scrollView.contentOffset.y)) 视口=\(Int(scrollView.bounds.height))"
                + " 内容=\(Int(scrollView.contentSize.height)) 距底=\(Int(keyboardDistFromBottom))"
                + " 手=\(isUserScrolling ? "是" : "否") 重放=\(keyboardReplays)"
            )
        }
        flushKeyboardReplayLog()
        Diagnostics.shared.log(.info, "会话页", "键盘按住结束 重放=\(keyboardReplays) 次")
    }

    /// 退场复位键盘状态且不重放偏移：视图消失期间可能收不到键盘隐藏通知，
    /// 旧距底/旧基准留着会让下一轮键盘跟随沿用上一轮的值。
    func resetKeyboardState() {
        keyboardHold = false
        keyboardReplayTask?.cancel()
        keyboardReplayTask = nil
        keyboardBaseCaptured = false
        keyboardBaseCapturedAt = 0
        keyboardBaseBounds = 0
        keyboardViewportShrunk = false
        keyboardDistFromBottom = 0
        keyboardReplays = 0
        keyboardReplayLogged = 0
        stableDistValid = false
    }

    /// 重放一次：`目标 = 内容高 − 距底 − 视口高`。
    ///
    /// 与系统怎么改偏移无关，反复写同一个定义式，所以重放多少次都不会累积漂移。
    private func replayKeyboardOffset(fromHoldTick: Bool = false) {
        guard keyboardHold, !isHolding, let scrollView else { return }
        // 手真在屏上才让位；惯性滑行不算，照常重放。
        guard !isUserDragging else {
            keyboardHold = false
            keyboardReplayTask?.cancel()
            keyboardReplayTask = nil
            flushKeyboardReplayLog()
            Diagnostics.shared.log(.info, "会话页", "键盘按住让给手 重放=\(keyboardReplays) 次")
            return
        }
        let bounds = scrollView.bounds.height
        guard bounds > 0, scrollView.contentSize.height > 0 else {
            Diagnostics.shared.log(.info, "会话页", "键盘重放 跳过 视口或内容为零")
            return
        }
        // 只认「视口缩过又弹回」才是键盘已收：帧早于收缩时 bounds 还等于基准，
        // 这里不能跳过，否则刚进按住那几拍全被拦掉、弹出不跟随。收尾交给 endKeyboardHold。
        if fromHoldTick, keyboardViewportShrunk, abs(bounds - keyboardBaseBounds) <= 1 {
            Diagnostics.shared.log(
                .info, "会话页",
                "键盘重放 跳过 键盘已收 视口=\(Int(bounds)) 基准视口=\(Int(keyboardBaseBounds))"
            )
            return
        }
        // 视口高取「此刻」那一份：键盘占掉多少就让内容跟着上移多少（跟随），
        // 距底本身已按弹起前的视口校正过，不会再把收缩量算第二遍。
        let target = scrollView.contentSize.height - keyboardDistFromBottom - bounds
        let clamped = min(max(target, -scrollView.adjustedContentInset.top), maxOffsetY(scrollView))
        guard abs(scrollView.contentOffset.y - clamped) > 1 else { return }
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: clamped),
            animated: false
        )
        keyboardReplayTarget = clamped
        keyboardReplayActual = scrollView.contentOffset.y
        keyboardReplays += 1
        if keyboardReplays <= 3 {
            keyboardReplayLogged = keyboardReplays
            logKeyboardReplay(n: keyboardReplays)
        }
    }

    /// 视口一变就重新起一串节拍：系统随后的修正落在这几拍里被盖掉。
    private func scheduleKeyboardReplays() {
        guard keyboardHold else { return }
        keyboardReplayTask?.cancel()
        keyboardReplayTask = Task { @MainActor [weak self] in
            for _ in 0..<Self.keyboardReplayTicks {
                try? await Task.sleep(nanoseconds: Self.keyboardReplayStep)
                if Task.isCancelled { return }
                guard let self, self.keyboardHold else { return }
                self.replayKeyboardOffset(fromHoldTick: true)
            }
            guard let self, self.keyboardHold else { return }
            self.flushKeyboardReplayLog()
            self.keyboardReplayTask = nil
        }
    }

    /// 重放日志：目标、实到、距底、第几次。前 3 次逐条记，之后只在收尾补最后一条。
    private func logKeyboardReplay(n: Int) {
        Diagnostics.shared.log(
            .info, "会话页",
            "键盘重放 目标=\(Int(keyboardReplayTarget)) 实到=\(Int(keyboardReplayActual))"
            + " 距底=\(Int(keyboardDistFromBottom)) 第\(n)次"
        )
    }

    /// 这一串节拍跑完：多于 3 次就把最后一次补上（前 3 次已经报过）。
    private func flushKeyboardReplayLog() {
        guard keyboardReplays > keyboardReplayLogged else { return }
        keyboardReplayLogged = keyboardReplays
        logKeyboardReplay(n: keyboardReplays)
    }

    // MARK: - 翻页持锁

    /// 按锚点行的位移补位：offset = 持锁那一刻的 offset + (y1 − y0)。
    ///
    /// 只认这一行在内容坐标里的位移，与内容总高度无关——视口下方（底部文案、还在流式的
    /// 输出）长了多少都不参与计算，所以不会把「下方的增长」误算成阅读位置的变化。
    func applyHoldCompensation(y0: CGFloat, y1: CGFloat) {
        guard let hold, let scrollView else { return }
        let delta = y1 - y0
        let lowest = -scrollView.adjustedContentInset.top
        let desired = hold.offsetY + delta
        let highest = maxOffsetY(scrollView)
        let target = min(max(desired, lowest), highest)
        // 内容还没量完时上限还是旧的，期望位置会被夹掉：记下来，等 contentSize 追上来再补齐。
        if desired > highest {
            holdDesired = desired
            Diagnostics.shared.log(
                .info, "会话页",
                "翻页补偿被夹取 期望=\(Int(desired)) 实际=\(Int(target)) 上限=\(Int(highest))"
            )
        } else {
            holdDesired = nil
        }
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: target),
            animated: false
        )
        holdCompensations += 1
        lastHoldInputAt = ProcessInfo.processInfo.systemUptime
        Diagnostics.shared.log(
            .info, "会话页",
            "翻页补偿 y0=\(Int(y0)) y1=\(Int(y1)) 位移=\(Int(delta)) offset=\(Int(target))"
        )
        refresh()
    }

    /// 标记这一页已经插进来；空页或失败路径撤回。
    func noteHoldInserted(_ inserted: Bool) {
        holdInserted = inserted
    }

    /// 收到一次锚点测量（不论这一拍是否据此补位）：静默窗与「还没测量过」都靠它判。
    func noteHoldMeasurement() {
        lastHoldInputAt = ProcessInfo.processInfo.systemUptime
    }

    /// 开始持锁：记下这一刻的偏移，关掉手指滚动、压住落底，直到锚点行不再动。
    ///
    /// 起点只有这一个偏移；此后每次补偿都是「这个偏移 + 锚点行相对 y0 的位移」，
    /// 不是在上一次结果上再加一次差，所以反复收敛不会越补越多。
    func beginHold() {
        guard hold == nil else { return }
        guard let scrollView else {
            Diagnostics.shared.log(.info, "会话页", "翻页持锁跳过：滚动容器还没挂上")
            return
        }
        hold = Hold(
            offsetY: scrollView.contentOffset.y,
            startedAt: ProcessInfo.processInfo.systemUptime
        )
        holdCompensations = 0
        holdInserted = false
        holdDesired = nil
        lastHoldInputAt = 0
        holdStartContentHeight = scrollView.contentSize.height
        // 持锁期间不落底，也不留挂起的落底。
        landsOnNextLayout = false
        scrollView.isScrollEnabled = false
        // 代数加一：锚点探针的 preference 值随之变一次，插入之前必定拿到一次回调。
        holdNonce += 1
        Diagnostics.shared.log(
            .info, "会话页",
            "翻页持锁开始 offset=\(Int(scrollView.contentOffset.y)) 内容=\(Int(scrollView.contentSize.height))"
            + " 视口=\(Int(scrollView.bounds.height))"
            + " 内边距上=\(Int(scrollView.adjustedContentInset.top)) 下=\(Int(scrollView.adjustedContentInset.bottom))"
            + " 代数=\(holdNonce)"
        )
    }

    /// 解锁：手指滚动还回去。解锁之后不再补任何滚动，人停在哪儿就是哪儿。
    func endHold() {
        guard let hold else { return }
        self.hold = nil
        scrollView?.isScrollEnabled = true
        let grown = (scrollView?.contentSize.height ?? holdStartContentHeight) - holdStartContentHeight
        // 确实插进来了、却一次都没补上：说明这条位移没被量到。与其把人留在上方不上不下，
        // 不如落到内容顶端——刚加载出来的那几屏立刻看得见。
        if holdCompensations == 0, holdInserted, grown > 0, let scrollView {
            scrollView.setContentOffset(
                CGPoint(x: scrollView.contentOffset.x, y: -scrollView.adjustedContentInset.top),
                animated: false
            )
            Diagnostics.shared.log(.info, "会话页", "翻页补偿未发生：落到内容顶端")
            refresh()
        }
        let moved = (scrollView?.contentOffset.y ?? hold.offsetY) - hold.offsetY
        Diagnostics.shared.log(
            .info, "会话页",
            "翻页持锁结束 补偿次数=\(holdCompensations) 总高度变化=\(Int(grown)) 最终位移=\(Int(moved))"
        )
    }

    /// 等这一页量完再解锁：锚点行位置连续一个静默窗不变就算量完。
    /// 必须先等到至少一次测量才允许收尾：一直没有测量就再等，最多等满 1 秒并记一条。
    /// 硬上限 4 秒到点同样解锁。返回时一定已经解锁（失败/取消路径靠调用方的 defer 兜）。
    @MainActor
    func settleHold() async {
        guard let startedAt = hold?.startedAt else { return }
        var waitedForFirstMeasure: UInt64 = 0
        while isHolding {
            if Task.isCancelled { endHold(); return }
            if ProcessInfo.processInfo.systemUptime - startedAt >= Self.holdLimit { break }
            let mark = lastHoldInputAt
            try? await Task.sleep(nanoseconds: Self.holdQuietWindow)
            if Task.isCancelled { endHold(); return }
            // 静默窗里锚点又动过：这一页还在量行，重新计时。
            if isHolding, lastHoldInputAt != mark { continue }
            // 一次测量都还没到：再等一个窗，等满上限才认输。
            if lastHoldInputAt == 0 {
                waitedForFirstMeasure += Self.holdQuietWindow
                if waitedForFirstMeasure < Self.holdFirstMeasureLimit { continue }
                Diagnostics.shared.log(.info, "会话页", "翻页测量未到达")
                break
            }
            // 还有被夹掉的期望位置没补齐：这一页还没量完，等 contentSize 追上来。
            if holdDesired != nil { continue }
            break
        }
        endHold()
    }

    // MARK: - 观测

    private func offsetChanged() {
        guard let scrollView else { return }
        if scrollView.isDragging || scrollView.isDecelerating {
            lastUserScrollAt = ProcessInfo.processInfo.systemUptime
            // 手指一动，挂着的「下次量出就落底」就不作数了：人已经在读别处。
            landsOnNextLayout = false
        }
        gestureChanged()
        refresh()
        rememberStableDist()
        onOffsetChanged?()
    }

    /// 手指滚动的起止：只认状态翻转那一拍。
    private func gestureChanged() {
        guard let scrollView else { return }
        let userDriven = scrollView.isDragging || scrollView.isDecelerating
        guard userDriven != wasUserScrolling else { return }
        wasUserScrolling = userDriven
        onUserScrollingChanged?(userDriven)
        // 手真在屏上才让位；用户抬手后的惯性滑行不算，键盘按住照常重放。
        if isUserDragging, keyboardHold {
            keyboardHold = false
            keyboardReplayTask?.cancel()
            keyboardReplayTask = nil
            flushKeyboardReplayLog()
            Diagnostics.shared.log(.info, "会话页", "键盘按住让给手 重放=\(keyboardReplays) 次")
        }
    }

    private func contentSizeChanged() {
        guard let scrollView else { return }
        rememberStableDist()
        // 持锁期间位置由锚点行的位移负责（applyHoldCompensation）：这里既不补偿也不落底。
        // 内容总高度里含着视口下方的增长（底部文案、还在流式的输出），拿它做差会多推。
        if isHolding {
            // 上一拍补偿被旧上限夹掉的，等这一拍上限抬起来补齐；仍然不落底、不触发 onContentGrowth。
            if let desired = holdDesired {
                let target = min(desired, maxOffsetY(scrollView))
                scrollView.setContentOffset(
                    CGPoint(x: scrollView.contentOffset.x, y: target),
                    animated: false
                )
                Diagnostics.shared.log(
                    .info, "会话页",
                    "翻页补偿补齐 期望=\(Int(desired)) 实际=\(Int(target))"
                )
                if abs(desired - target) <= 1 { holdDesired = nil }
            }
            refresh()
            return
        }
        let grew = scrollView.contentSize.height > contentHeight
        if landsOnNextLayout {
            landsOnNextLayout = false
            scrollToBottom(landingReason)
        }
        refresh()
        if grew { onContentGrowth?() }
        onContentLayout?()
    }

    private func boundsChanged() {
        guard let scrollView else { return }
        // 滚动视图的 bounds.origin 就是 contentOffset：纯位移也会叫醒这里，只有高度变了才算视口变了。
        // 差值只认 lastBoundsHeight：viewportHeight 任何一次偏移回调都会刷新，拿它做差会漏掉视口变化。
        let previousHeight = lastBoundsHeight
        let height = scrollView.bounds.height
        guard height != previousHeight else { return }
        lastBoundsHeight = height
        // 键盘真把视口顶小过：记下这一事实，跳过闸只认「缩过又弹回」。
        // 键盘帧早于收缩时 bounds 还等于基准，这里不会置真，那几拍就不会被误判成已收。
        if keyboardHold, height < keyboardBaseBounds - 1 { keyboardViewportShrunk = true }
        let wasAtBottom = isAtBottom
        Diagnostics.shared.log(
            .info, "会话页",
            "视口变化 前=\(Int(previousHeight)) 后=\(Int(height)) 偏移=\(Int(scrollView.contentOffset.y))"
            + " 内容=\(Int(scrollView.contentSize.height)) 底=\(wasAtBottom ? "是" : "否")"
            + " 键盘按住=\(keyboardHold ? "是" : "否") 手=\(isUserScrolling ? "是" : "否")"
            + " 惯性=\(scrollView.isDecelerating ? "是" : "否") 真手=\(isUserDragging ? "是" : "否")"
        )
        refresh()
        // 视口变矮是键盘正在顶上来：保留缩之前的距底，只认变高那一拍。
        if height > previousHeight, !keyboardHold {
            rememberStableDist()
        }
        // 视口变高／变矮（键盘、转屏）而人原本在底部：保持在底部。
        // 视口还是零高（第一次布局前）时不算变过，落底由进场那次负责。
        if previousHeight > 0, wasAtBottom {
            Diagnostics.shared.log(.info, "会话页", "视口变化 贴底")
            scrollToBottom("视口变化")
            // 键盘按住期间系统还会再改一次偏移：写一次即可，别在每一步视口变化都重起一串节拍。
            // 弹出时视口分多步缩（594→519→303→235），每步都重起 6 拍会和键盘动画抢主线程（弹出卡顿）；
            // 键盘帧通知那一次起的节拍已足够覆盖，这里只即时写一次。
            if keyboardHold {
                replayKeyboardOffset()
            }
            return
        }
        // 键盘按住期间视口变化：只即时写一次，不重起节拍串（理由同上，弹出卡顿）。
        if keyboardHold {
            Diagnostics.shared.log(.info, "会话页", "视口变化 重放")
            replayKeyboardOffset()
        }
    }

    /// 记下此刻「内容底到视口底」的距离：偏移真的变过之后、且不在键盘按住中才记。
    ///
    /// 键盘通知里现算会晚一拍——SwiftUI 常先缩视口再送通知，那一刻算出的距底已经少了一整段。
    private func rememberStableDist() {
        guard !keyboardHold, let scrollView,
              scrollView.bounds.height > 0, scrollView.contentSize.height > 0
        else { return }
        stableDist = scrollView.contentSize.height - scrollView.contentOffset.y - scrollView.bounds.height
        stableDistValid = true
    }

    private func refresh() {
        guard let scrollView else { return }
        // 只在值真变了时写：@Observable 每写一次都会让读它的视图重算，滚动里每帧都写等于每帧重绘。
        let height = scrollView.contentSize.height
        if contentHeight != height { contentHeight = height }
        // 第一次量出内容就记一拍：只写 @ObservationIgnored 字段，不改落底/跟随的时序（B-187）。
        if firstContentAt == nil, height > 0 { firstContentAt = ProcessInfo.processInfo.systemUptime }
        let offset = scrollView.contentOffset.y
        if offsetY != offset { offsetY = offset }
        let viewport = scrollView.bounds.height
        if viewportHeight != viewport { viewportHeight = viewport }
        let atBottom = offset >= maxOffsetY(scrollView) - Self.bottomSlack
        if isAtBottom != atBottom { isAtBottom = atBottom }
    }

    /// 滚动视图允许的最大纵向偏移：到底时 `contentOffset.y` 就是它。
    /// 顶部内边距定下限，底部内边距定上限（键盘弹出时由系统加在底部）。
    /// 两个内边距都为零时，判据即 `offset.y + bounds.height >= contentSize.height - ε`。
    private func maxOffsetY(_ scroll: UIScrollView) -> CGFloat {
        let lowest = -scroll.adjustedContentInset.top
        let highest = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
        return max(lowest, highest)
    }
}

/// 把所在滚动容器交给 TranscriptScroller 的桥接件：零尺寸、不参与命中、不改布局。
///
/// 它只借自己的 superview 链：挂上或移动时向上找最近的 `UIScrollView`，找到就交给 scroller。
struct TranscriptScrollProbe: UIViewRepresentable {
    let scroller: TranscriptScroller

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onMove = { [weak scroller] host in scroller?.adopt(host) }
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onMove = { [weak scroller] host in scroller?.adopt(host) }
        scroller.adopt(view)
    }

    /// 只用来回答「我在谁的里面」：不占布局、不吃触摸。
    final class ProbeView: UIView {
        var onMove: ((UIView) -> Void)?

        override var intrinsicContentSize: CGSize { .zero }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onMove?(self)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onMove?(self)
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }
}
