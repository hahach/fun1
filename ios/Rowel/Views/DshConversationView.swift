import Combine
import DshClientCore
import SwiftUI
import UIKit
import PhotosUI

/// 会话详情：跟随一条会话、显示历史、发一条消息。
///
/// 事件折叠复用上游的 `Conversation`（它已按当前 DSH 的帧格式写好），
/// 这里只负责开流、把三类帧喂进去、以及把输入框接到 `Harness.prompt`（普通会话 `session/prompt`，子代理 `subagents/prompt`）。
struct DshConversationView: View {
    let transport: any RowelTransport
    let summary: SessionSummary
    @ObservedObject var board: DshBoard
    /// 子代理会话要靠父会话寻址，dsh 才肯读它自己的日志。
    let parent: SubagentParent?
    /// 子代理会话在父会话 catalog 里的显示名；普通会话为 nil。
    let subagentLabel: String?
    @Environment(\.scenePhase) private var scenePhase
    /// 本地通知：一轮结束且人不在前台时响一次（60 秒同会话限频在 Notifier 里）。
    @Environment(\.notifier) private var notifier: Notifier?

    @State private var conversation: Conversation
    /// 草稿 UI 状态在 DraftComposer 内；动作点通过 DraftBox 读当前值，父 body 不订阅 draft。
    @State private var draftBox = DraftBox()
    @State private var errorText: String?
    @State private var pumping: Task<Void, Never>?
    /// 本页唯一的跟随流句柄：换流与停流都经过它（见 `FollowStreamBox`）。
    @State private var followStream = FollowStreamBox()
    /// 跟随流代数：每次 `startFollowing` 自增；旧循环凭它判断自己是否已经过期。
    @State private var followGeneration = 0
    @State private var needsReconnect = false
    /// 本页主动重连是否在途：事件回调据此避免把横幅重新点亮或重复补流，不触发 body 重算。
    @State private var reconnectInFlight = ReconnectInFlightBox()
    @State private var terminal: TerminalSession?
    /// 列表滚动代理：只服务于诊断页点条目时跳到那一行（用户显式指定的一行）。
    @State private var scrollProxy: ScrollViewProxy?
    @State private var showingTrace = false
    @State private var showingText = false
    /// 本页发起的运行状态：发送即真，`turn/end` 即假；桌面侧发起的轮次靠跟随流补。
    @State private var runningNow = false
    /// 回前台到首帧快照之间，本地忙态不作数：先收起停止按钮，等首帧快照按真值定（B-161）。
    @State private var busyUnknown = false
    /// 忙态未知的 5 秒兜底任务：再次回前台时先取消旧的，不叠两条超时。
    @State private var busyUnknownTimeout: Task<Void, Never>?
    /// 向 DSH 核对 running 的任务：新的核对/退场取消旧的。
    @State private var stateCheckTask: Task<Void, Never>?
    /// 忙态证据代次：本地发送、事件与快照改变忙态时自增，迟到的状态核对凭它作废。
    @State private var busyEpoch = BusyEpochBox()
    /// 本页 prompt RPC 在途计数：核对忙态时不能把本地乐观 runningNow 误清。
    @State private var sendInFlight = SendInFlightBox()
    /// 退到后台的时刻。回前台时据此判断这一趟离开是否够久、需要重连一次。
    @State private var leftForegroundAt: Date?
    /// 本地缓存快照的压缩字节数：大会话判据的兜底输入，只读一次。
    @State private var cachedSnapshotBytes: Int?
    /// 是否在后台：后台不自动重开 follow，失败后也不在后台空转重试。
    @State private var isInBackground = false
    /// follow 连续失败计数：收到快照即清零，下一次失败重新从 1s 起。
    @State private var followBackoffState = RetryBackoffState()
    /// 等退避窗口后再补开 follow 的任务；回后台、退场、换代都要作废它。
    @State private var followRestartTask: Task<Void, Never>?
    /// 本页的 .task 已经跑过：scenePhase 的首次 active 早于它时不要抢先开流/亮横幅。
    @State private var hasEntered = false
    /// 当前这一代 follow 循环是否还在跑：Task 没有公开的 isFinished，用它判断“断了没有”。
    @State private var followRunning = false
    /// 已经展开的过程段。空＝全部折叠；展开状态只活在本页。
    @State private var openGroups: Set<String> = []
    /// 进场取到的那份快照之后又有新内容：退场时要把缓存刷一次。
    @State private var snapshotDirty = false
    /// 进场缓存的那一行日志：在 `init` 里备好，`.task` 里报一次。
    /// `init` 会随父视图重算重入，日志写在那里就跟着重入。
    @State private var cacheNote: String?
    /// 进页读到的那份位置记录：`.onAppear` 里读，决定这一趟是「落底」还是「按像素直落」。
    @State private var resumePosition: ConversationPosition?
    /// 位置恢复的一次性状态：落成或用户接管后都算收口。
    @State private var positionRestore = PositionRestoreBox()
    /// 进场先不显示转录区：等按记录位置落成后再露出，避免先画出默认偏移的一帧。
    @State private var transcriptRevealed = false
    /// 位置恢复等不到落成时的露出兜底任务。
    @State private var positionRevealTask: Task<Void, Never>?
    /// 进场按记录的行锚补页找回那一行的任务；用户接管、退场或换代即取消。
    @State private var anchorRecoveryTask: Task<Void, Never>?
    /// 顶部可见行（行 id）：可见性回调在滚动里反复更新，写引用盒不触发整页重算。
    @State private var topVisibleRow = TopVisibleRowBox()
    /// 顶部可见行的位置探针当前挂在哪一行：只在活快照到来前跟着顶行走。
    @State private var topVisibleRowProbeId: String?
    /// 顶部可见行在内容坐标里的位置（探针回调写，带布局代次）。
    @State private var topVisibleRowProbe = TopVisibleRowProbeBox()
    /// 活快照换掉缓存内容时的一次性锚点校正。
    @State private var liveSnapshotSwap = LiveSnapshotSwapBox()
    /// 进场首帧的「载入完成」日志每页只做一次（有缓存时 `loaded` 已在 init 为真）。
    @State private var didHandleLoaded = false
    /// Markdown 预热每页一次：有缓存时 .task 就预热，否则首个活快照后预热。
    @State private var didPrewarmMarkdown = false
    /// 最近一次布局偏好确认的当前内容布局（代次 + 高度）；引用盒，不触发重绘。
    @State private var liveLayout = LiveLayoutBox()
    /// 视图出现代次：退场/重进场让还在飞的 reconnect 作废。
    @State private var entryEpoch = 0
    /// 活快照到过一次：缓存采纳也会把 `loaded` 置真，首帧日志只认这个标志。
    @State private var sawFirstSnapshot = false
    /// 进场时刻：首帧日志的计时起点。
    @State private var enteredAt: Date?
    /// 进场各段耗时：body 不读，只给首帧那一拍汇总成一行日志（B-187）。
    @State private var timing = EntryTimingBox()
    /// 上一次「流式合并」日志里的分片数与写回次数：只报增量，累计值不重复刷。
    @State private var streamLoggedFrames = 0
    @State private var streamLoggedFlushes = 0
    /// 跨端草稿同步的执行层。开关关闭时恒为 nil，本页只走本地草稿。
    /// 控制器不进父 body 的依赖图；界面出口只写 DraftBox（引用盒）。
    @State private var draftSync: DraftSync?
    /// 本页已为草稿建过控制器：`.task` 随出现重跑，重复 `enterSession` 会把记账清零。
    @State private var draftEntered = false
    @AppStorage("draft.syncEnabled") private var draftSyncEnabled = true
    /// 此刻该冻结的那一段（没有就是 nil）。
    ///
    /// 只存算完的段 id，不存段的帧：段在视口坐标里每帧都在动，把帧数组写进 @State
    /// 等于「滚一下就把整页 body 重算一遍」——行是 VStack 常驻的，展开的大过程块整棵重算
    /// 一遍就是一滑一卡的来源。
    @State private var stickyCandidate: String?
    /// 上一拍算出的冻结候选：阈值附近会来回抖，连续两拍相同才写 `stickyCandidate`。
    /// 引用盒不进 body，回调每帧读写也不会重算页面。
    @State private var stickyPending = StickyPendingBox()
    /// 正在编辑的待发消息。
    @State private var editingQueued: QueuedMessage?
    /// 待发区轮询：inbox 不在事件流里，只随 session/projections 走。
    @State private var projectionsPump: Task<Void, Never>?
    /// 待发送的图片（base64 直接进 prompt，不需要上传）。
    @State private var attachments: [PendingImage] = []
    @State private var pickedItem: PhotosPickerItem?
    /// 从 md 链接点开的文件。
    @State private var previewPath: String?
    /// 滚动容器的像素真源：落底、判离底、翻页补位都问它。
    @State private var scroller: TranscriptScroller
    /// 滑动闸门：手还在滑的时候点到的链接不算数。信号来自 scroller。
    @State private var tapGuard: ScrollTapGuard
    /// 正在「先让一拍」的链接点击：再点一次就把旧的作废。
    @State private var pendingPreview: Task<Void, Never>?
    /// 吃过一次活快照：进场落底每页只做一次（B-162）。
    @State private var sawLiveSnapshot = false
    /// 跟随意图：只在手离开、惯性停稳之后按 `scroller.isAtBottom` 回写，长高不改它。
    @State private var follows = true
    /// 等滚动停稳的任务：手指离开后还在惯性滑行时，等它停再回写跟随意图。
    @State private var settleTask: Task<Void, Never>?
    /// 翻页持锁的锚点行：补偿只认这一行在内容坐标里的位移。
    @State private var holdAnchorId: String?
    /// 锚点行在持锁开始那一刻的位置（y0）：只由插入之前的那一次回调确定。
    @State private var holdAnchorY0: CGFloat?
    /// 本次持锁记了几条锚点回调日志（最多 6 条，防刷屏）。
    @State private var anchorCallbackLogs = 0
    /// `/` 之后的候选：技能（文本）与命令（机器执行）两类合在一起。
    @State private var slash: [SlashCommand] = []
    @State private var slashLoading = false
    /// 命令执行后的一行提示：dsh 只回值，界面上原来什么也看不到。
    /// 引用盒：DraftSync 回调只捕获盒子，不把整个视图带进闭包。
    @StateObject private var notice = NoticeBox()
    /// 输入框上方那排工具要的数据：模型目录与权限预设。
    @State private var models: ModelCatalog?
    @State private var permissionOptions: [PermissionChoice.Option] = []
    /// 机器的默认权限预设：会话自己的 `permissions` 投影还没到时用它兜底显示。
    @State private var accessDefault: PermissionChoice?
    /// 历史图片的缩略图来源。上游的 AttachmentLoader 只在 rowel 自己的 ConversationView
    /// 注入；dsh 路径不注入就永远画占位。
    @State private var attachmentLoader: AttachmentLoader
    /// 行表缓存：一页里 `sortedRows` 会被读好几处（body、落底判据、持锁锚点），
    /// 每次全量折叠一遍，展开的大过程块就跟着重算好几遍。
    @State private var rowsCache = RowsCache()
    /// 这一次进场已经落过一次底：同一次进场只认第一次（见 `skipEntryLanding`）。
    @State private var entryLanding = EntryLandingBox()
    /// 进场是否已经决定好用哪份窗口（onAppear 取回内存窗口之后才让转录行出场）。
    /// 转录行若在 onAppear 之前就按缓存渲染一遍，取回窗口后还要再整页渲染一遍：
    /// 进场要布局两遍，多花一倍时间（长会话可达数百毫秒）。
    @State private var entryWindowDecided = false
    /// 键盘此刻是否弹起：只给通知回调写、给同一处读，body 不读。
    @State private var keyboardUp = KeyboardUpBox()
    /// 键盘当前高度：只为日志留一个读数，body 不读。
    @State private var keyboardHeight: CGFloat = 0

    init(
        transport: any RowelTransport,
        summary: SessionSummary,
        board: DshBoard,
        parent: SubagentParent? = nil,
        subagentLabel: String? = nil
    ) {
        self.transport = transport
        self.summary = summary
        _board = ObservedObject(wrappedValue: board)
        self.parent = parent
        self.subagentLabel = subagentLabel
        _attachmentLoader = State(initialValue: AttachmentLoader(harness: Harness(transport: transport), sessionId: summary.id))
        // 滚动容器与滑动闸门同一处建：闸门的信号源就是容器的像素事实。
        let scroller = TranscriptScroller()
        _scroller = State(initialValue: scroller)
        _tapGuard = State(initialValue: ScrollTapGuard(signal: scroller))
        let opening = Conversation(sessionId: summary.id, title: summary.title, cwd: summary.cwd)
        // 快照缓存按主机分键：同一 sessionId 在两台主机上不串内容。
        let snapshotHost = transport.hostKey
        // 先画上一次的快照，网络回来由 follow 的第一帧整体替换（观感上不再等一秒白屏）。
        // 缓存那一路不认忙态：它记的是存盘那一刻的状态，结束它的那条事件不在文件里。
        // 缓存耗时单独计时（读盘＋采纳），发生在 .task 之前，不与 enteredAt 相减（B-187）。
        let cacheStarted = ProcessInfo.processInfo.systemUptime
        if let cached = SnapshotCache.load(sessionId: summary.id, host: snapshotHost) {
            let busy = opening.adoptCached(snapshot: cached) ? "真" : "假"
            _cacheNote = State(initialValue: "进场采纳缓存 running=\(busy) 条数=\(opening.items.count)")
        }
        let timingBox = EntryTimingBox()
        timingBox.cacheMs = Int((ProcessInfo.processInfo.systemUptime - cacheStarted) * 1000)
        _timing = State(initialValue: timingBox)
        _conversation = State(initialValue: opening)
        _cachedSnapshotBytes = State(initialValue: SnapshotCache.byteSize(sessionId: summary.id, host: snapshotHost))
    }

    var body: some View {
        VStack(spacing: 0) {
            if needsReconnect {
                Button {
                    Task { await reconnect() }
                } label: {
                    Label("连接已中断，点此重连", systemImage: "arrow.clockwise")
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal, Metrics.gutter)
                .padding(.top, 8)
            }

            ForEach(board.approvals(for: summary.id)) { approval in
                ApprovalCard(request: approval) { allow in
                    let ok = await board.answer(approval, allow: allow)
                    if !ok { errorText = board.errorText ?? "审批提交失败，请重试" }
                    return ok
                }
                .padding(.horizontal, Metrics.gutter)
                .padding(.top, 8)
            }

            ForEach(board.questions(for: summary.id)) { question in
                QuestionCard(request: question) { answers in
                    let ok = await board.answer(question, answers: answers)
                    if !ok { errorText = board.errorText ?? "提问提交失败，请重试" }
                    return ok
                }
                .padding(.horizontal, Metrics.gutter)
                .padding(.top, 8)
            }

            childrenBar

            transcriptPane

            SlashCommandHost(box: draftBox, commands: slash) { picked in
                Task { await run(picked) }
            }

            if !conversation.todos.isEmpty {
                TodoStrip(todos: conversation.todos)
                    .padding(.horizontal, Metrics.gutter)
                    .padding(.bottom, 6)
            }

            if !attachments.isEmpty {
                attachmentStrip
            }

            if transport.capabilities.queue && !conversation.queue.isEmpty {
                DshQueuedBar(items: conversation.queue, canModify: canMutateQueue, isListed: conversation.isListed) { item in
                    editingQueued = item
                } onRemove: { item in
                    Task { await removeQueued(item) }
                } onSteer: { item in
                    Task { await steerQueued(item) }
                }
            }

            VStack(spacing: 0) {
                composerTools
                DraftComposer(
                    box: draftBox,
                    planning: conversation.planning,
                    isBusy: isBusy,
                    canQueue: transport.capabilities.queue,
                    attachments: attachments,
                    notice: notice.text,
                    onCompose: composeDraft,
                    onSend: send,
                    onFocusChange: handleComposerFocus,
                    onResolveConflict: { action in
                        switch action {
                        case .loadRemote:
                            draftSync?.userAskedRemote()
                        case .overwrite:
                            draftSync?.userAskedOverwrite()
                        }
                    },
                    onConsumedChoice: { choice in
                        switch choice {
                        case .clear:
                            draftSync?.userChoseClearConsumed()
                            draftBox.consumed = nil
                        case .keep:
                            draftSync?.userChoseKeepConsumed()
                            draftBox.consumed = nil
                        }
                    },
                    onSaveAndSuspend: saveDraftAndSuspend
                )
                statusStrip
            }
            .background(Palette.surface)
        }
        .background(Palette.paper.ignoresSafeArea(.container, edges: .bottom))
        // 底部那块空白是容器安全区：让整页铺到屏幕底，装配区自己留 6pt 呼吸。
        // 状态栏为空时（myAILab 新会话常见）那行 36pt 的垫高不存在，输入区会贴进
        // 底部安全区：这时不再忽略底部安全区，让输入区自己避开 Home 指示条。
        .ignoresSafeArea(.container, edges: needsBottomSafeArea ? [] : .bottom)
        .environment(attachmentLoader)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingText = true
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .accessibilityLabel("选择文本")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingTrace = true
                } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let terminal {
                    NavigationLink {
                        DshTerminalScreen(session: terminal)
                    } label: {
                        Image(systemName: "terminal")
                    }
                }
            }
        }
        .navigationTitle(subagentTitle ?? liveSummary?.displayTitle ?? summary.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Palette.surface, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task {
            entryEpoch += 1
            // 首帧日志的计时起点：`.task` 随视图出现重跑，每次进场重新起算。
            enteredAt = Date()
            // 从进场这一拍起重新记布局与排版：同一次进场重跑 .task 时也重新起算。
            scroller.firstContentAt = nil
            timing.layoutStartedAt = ProcessInfo.processInfo.systemUptime
            timing.markdownMs = nil
            if let note = cacheNote { Diagnostics.shared.log(.info, "会话页", note) }
            // 有缓存时 loaded 在 init 已为真、onChange 不会触发：进场就预热这份缓存。
            if conversation.loaded { prewarmMarkdown() }
            ReadState.shared.markRead(summary.id)
            // 草稿：换页、回前台、重启都不丢（桌面端的草稿在浏览器里，取不到）。
            enterDraftIfNeeded()
            if terminal == nil, transport.capabilities.terminal, let session = transport.sshSession {
                // 会话页的终端仍走传输层：打开失败先整栈重建再试一次。
                // 降级态下的终端入口在连接页（那边注入的是 `session.retryDsh`）。
                // 两个闭包只捕获 Sendable 的局部常量，不把整个视图带进 `@Sendable` 闭包里。
                let live = transport
                terminal = TerminalSession(
                    open: { cols, rows in try await session.openShell(cols: cols, rows: rows) },
                    retry: { try await live.refresh(trigger: "终端") }
                )
            }
            conversation.loading = true
            hasEntered = true
            board.startEvents()
            startFollowing()
            startProjectionPolling()
            verifyRunning()
            // 从子页返回时若位置恢复还没落成，这里补一次尝试（信号已齐时立即落）。
            applyRecordedPositionIfNeeded()
            applyLiveSnapshotSwapIfNeeded()
            await loadSlash()
            await loadTools()
        }
        .onDisappear {
            hasEntered = false
            entryEpoch += 1
            followRestartTask?.cancel()
            followRestartTask = nil
            positionRevealTask?.cancel()
            positionRevealTask = nil
            stopFollowing()
            stopProjectionPolling()
            stateCheckTask?.cancel()
            stateCheckTask = nil
            pendingPreview?.cancel()
            settleTask?.cancel()
            // 位置先记下来：退场就是离开这一页（换会话也会拆掉本页），下次进场回到这个偏移。
            savePosition()
            cancelAnchorRecovery()
            // 键盘还开着时退场可能收不到隐藏通知：状态在现场复位，别把旧距底带进下一轮。
            keyboardUp.up = false
            keyboardHeight = 0
            draftBox.focused = false
            scroller.resetKeyboardState()
            scroller.onContentGrowth = nil
            scroller.onContentLayout = nil
            scroller.onLanded = nil
            scroller.onUserScrollingChanged = nil
            scroller.onOffsetChanged = nil
            conversation.streamingPaused = false
            // 离开这一页：已加载的窗口留在进程里供下次进场复用。归档的会话不保留阅读记忆
            // （位置与窗口），取消归档后再进入按最新内容从头。
            if board.archived.contains(summary.id) {
                ConversationWindowStore.shared.remove(host: snapshotHost, sessionId: summary.id)
            } else {
                ConversationWindowStore.shared.put(host: snapshotHost, sessionId: summary.id, conversation: conversation)
            }
            // 退场前把缓存刷新到最新：不刷的话下次进来先画上一版。
            Task { await refreshSnapshotCache() }
        }
        .sheet(item: $editingQueued) { item in
            DshTextEditSheet(title: "编辑待发消息", initial: item.text) { text in
                Task { await saveQueuedEdit(item, text: text) }
            }
        }
        .sheet(isPresented: Binding(
            get: { previewPath != nil },
            set: { if !$0 { previewPath = nil } }
        )) {
            if let previewPath {
                DshFilePreviewView(transport: transport, path: previewPath)
            }
        }
        .onChange(of: draftSyncEnabled) { _, on in
            if on {
                // 重新打开：按当前输入框接上（旧键的一次性迁移在本页第一次进场时已经做过）。
                draftEntered = false
                draftSync = nil
                enterDraftIfNeeded()
            } else {
                // 关掉即停：撤掉控制器与提示条，此后本页只写本地。
                draftSync?.suspend()
                draftSync = nil
                saveDraft(draftBox.text)
            }
        }
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            Task { await loadPicked(item) }
        }
        .environment(\.openURL, OpenURLAction { url in
            // 表格单元格这类 SwiftUI 渲染的链接走这里；正文段落的链接走下面那条。
            if let path = LinkTargetPath.absolute(from: url, cwd: summary.cwd, keepingFragment: false) {
                openPreview(path)
                return .handled
            }
            return .systemAction
        })
        // 正文段落由 UITextView 承载，它的链接点击不经过 openURL 环境；
        // 同一个判定在这里再挂一次，两条渲染路径进同一个预览。
        .environment(\.dshLinkTap, { url in
            guard let path = LinkTargetPath.absolute(from: url, cwd: summary.cwd, keepingFragment: false) else { return false }
            openPreview(path)
            return true
        })
        // 长按链接的「复制绝对路径」用同一条 cwd 补全相对路径。
        .environment(\.sessionWorkingDirectory, summary.cwd)
        .sheet(isPresented: $showingText) { copyTextSheet }
        .sheet(isPresented: $showingTrace) { traceSheet }

        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                // 只记「真正进后台」的时刻：面容解锁会让 scene 短暂 inactive，
                // 拿 inactive 当起点会把离开时长算成几秒，回前台就不重连了。
                if leftForegroundAt == nil { leftForegroundAt = Date() }
                // 后台不自动重开：跟随流若在挂起中失败，等回前台重新判断。
                isInBackground = true
                followRestartTask?.cancel()
                followRestartTask = nil
                stateCheckTask?.cancel()
                stateCheckTask = nil
                // 挂起前位置也要记：被系统收走时 onDisappear 不一定会跑。
                savePosition()
                // 被系统挂起前也试一次：挂起后这一轮内容就进不了缓存了。
                Task { await refreshSnapshotCache() }
            case .active:
                isInBackground = false
                // B-161 中性态只针对普通会话；子代理会话快照小、没有遮掩主线程卡顿的必要，
                // 用户要立刻看到停止入口，所以不置未知态。
                if parent == nil {
                    busyUnknown = true
                    Diagnostics.shared.log(.info, "会话页", "忙态 未知：回前台，等首帧快照")
                }
                busyUnknownTimeout?.cancel()
                // 判据＝首帧快照未到，5 秒是上限：网络慢也不能一直停在未知态。
                busyUnknownTimeout = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled, busyUnknown else { return }
                    busyUnknown = false
                    busyUnknownTimeout = nil
                    Diagnostics.shared.log(.info, "会话页", "忙态 未知超时：按本地状态")
                }
                let away = leftForegroundAt.map { Date().timeIntervalSince($0) } ?? 0
                leftForegroundAt = nil
                // 回前台自动重连：后台挂起会掐断 SSH 的长流，而 RPC 可能已经能通——
                // 此时跟随流不出数据也不报错，页面就那么冻着。断网期间不启动注定失败的重连。
                guard hasEntered, transport.isNetworkSatisfied else { return }
                verifyRunning()
                let wantsReconnect = needsReconnect || away >= Self.foregroundReconnectAfter
                if wantsReconnect {
                    // 大会话也先自动重连；自动重开上限后由 follow 失败处理亮手动横幅。
                    scheduleReconnect(reason: "回前台，离开 \(Int(away)) 秒")
                } else if !followRunning {
                    // 回前台补流也要先等退避窗口，不在 scene 切换的瞬间连打。
                    scheduleFollowStart(after: nextFollowDelay(), reason: "回前台补流")
                }
                // 回前台重读一次草稿：离开这段时间里别的设备可能写过（契约 §13.2）。
                draftSync?.refresh()
            default:
                break
            }
        }
        // 键盘布局仍归系统：通知里只记事实并开关「按住」，偏移由 scroller 重放（见 handleKeyboardFrame）。
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            handleKeyboardFrame(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            handleKeyboardHide()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dshTransportRecovered)) { _ in
            // 传输已经修好了：这里只重开流，**不再 refresh**——refresh 会换掉 mux 的物理连接，
            // 又让本页的跟随流失败，反过来再触发一次重连，形成振荡。
            // 旧流可能挂在已被换掉的连接上，既不报错也不出数据。
            guard hasEntered else { return }
            verifyRunning()
            // 首次载入失败的工具数据（模型目录、命令/技能候选）随传输恢复补取；
            // 不阻塞下面的流重连，重复触发由各自的 guard 收敛。
            Task { await retryCatalogsAfterRecovery() }
            // 主动重连在途：refresh 返回后 reconnect() 自己会开流，这里不重开、不重新亮横幅。
            if reconnectInFlight.isActive {
                startProjectionPolling()
                return
            }
            needsReconnect = false
            errorText = nil
            // 大会话也先自动补流；自动重开上限后由 follow 失败处理亮手动横幅。
            scheduleFollowStart(after: nextFollowDelay(), reason: "传输恢复")
            startProjectionPolling()
        }
    }

    /// 键盘顶上来时视口变矮：原来看的是末尾就落回底部，避免中段空一块。
    private func handleComposerFocus(_ focused: Bool) {
        guard focused else { return }
        abandonPositionRestore("输入框聚焦")
        Diagnostics.shared.log(.info, "会话页", "键盘 焦点=真 跟随=\(follows ? "是" : "否")")
        if follows { scroller.scrollToBottom("键盘") }
        scroller.captureKeyboardBase()
    }

    private func reconnect() async {
        // 同一时刻只跑一次重连；重复点击直接并入在途这次，避免重复 startFollowing。
        guard hasEntered, !reconnectInFlight.isActive else { return }
        reconnectInFlight.isActive = true
        defer { reconnectInFlight.isActive = false }
        // 手动重连先撤掉排着的自动重连/补流任务，免得它随后再刷一次并重开流。
        followRestartTask?.cancel()
        followRestartTask = nil
        let epoch = entryEpoch
        needsReconnect = false
        do {
            try await transport.refresh(trigger: "会话页回前台")
            // 刷新在飞期间退场/重进场：这次的结果不属于当前这一页，不许再起常驻任务。
            guard hasEntered, !Task.isCancelled, epoch == entryEpoch else { return }
            errorText = nil
            board.startEvents()
            board.restartWorkspaces()
            // 跟随流要重开：重连换掉的是 mux 的物理连接，旧流即使不报错也不会再有数据。
            startFollowing()
            startProjectionPolling()
            verifyRunning()
            // refresh 期间可能收到传输恢复通知；跟随流已经重新打开，横幅必须收掉。
            needsReconnect = false
        } catch {
            guard hasEntered, !Task.isCancelled, epoch == entryEpoch else { return }
            errorText = DshBoard.message(error)
            needsReconnect = true
        }
    }

    /// 下一次 follow 重开/重连要等的退避延迟；连续失败越久，等得越久。
    private func nextFollowDelay() -> TimeInterval {
        Self.followBackoff.delay(forAttempt: max(1, followBackoffState.attempt + 1))
    }

    /// 回前台/持续失败后的重连：先等退避窗口，再走原来的 refresh + 重开流。
    private func scheduleReconnect(reason: String) {
        let delay = nextFollowDelay()
        followRestartTask?.cancel()
        if DshLog.follow {
            Diagnostics.shared.log(.info, "会话页", "重连退避 \(String(format: "%.1fs", delay)) 原因=\(reason)")
        }
        followRestartTask = Task { @MainActor in
            // 等的是上一次失败/回前台的退避窗口；期间回后台或退场就作废。
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, !isInBackground else { return }
            followRestartTask = nil
            await reconnect()
        }
    }

    /// 小会话自动补开 follow：延迟由退避策略给出，不在恢复/回前台的那一拍直接打。
    private func scheduleFollowStart(after delay: TimeInterval, reason: String) {
        followRestartTask?.cancel()
        let generation = followGeneration
        if DshLog.follow {
            Diagnostics.shared.log(
                .info, "会话页",
                "跟随流补开退避 \(String(format: "%.1fs", delay)) 原因=\(reason) 大会话=\(isLargeSession ? "是" : "否")"
            )
        }
        followRestartTask = Task { @MainActor in
            // 等的是退避窗口；期间回后台、退场或已经换代，都不再补开。
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, !isInBackground, generation == followGeneration else { return }
            followRestartTask = nil
            startFollowing()
        }
    }

    /// 跟随流：会话开着就一直开。审批不在本视图收，`board` 的 `$events` 统一管，
    /// 这样停在列表页也能看到并作答。
    private func startFollowing() {
        // 本页同一时刻只允许一条跟随流：还有活着的任务说明上一轮没停干净，先记一笔再停旧的。
        if let live = pumping, !live.isCancelled {
            Diagnostics.shared.log(.warn, "会话页", "跟随流重复启动：先停旧的")
        }
        stopFollowing()
        // 代数在创建任务这一拍定下来并传进去：任务体可能晚一拍才开始跑，
        // 那时读到的可能已经是下一次的代数，两条循环会同时以为自己是最新的。
        followGeneration += 1
        let generation = followGeneration
        followRunning = true
        pumping = Task { await pump(generation: generation) }
    }

    private func stopFollowing() {
        followRestartTask?.cancel()
        followRestartTask = nil
        followRunning = false
        // 先关流再取消任务：取消任务只是让循环不再迭代，dsh 那边那条流还在推。
        if followStream.cancelCurrent() {
            Diagnostics.shared.log(.info, "会话页", "跟随流已取消（含 stream.cancel）")
        }
        pumping?.cancel()
        pumping = nil
    }

    /// 跟随流句柄盒：本页同一时刻只有一条活流，换流时旧的那条当场关掉。
    /// 用引用盒装句柄，而不是把 `TunnelStream` 直接放进 `@State`：换流与停流不触发重绘，
    /// 也不把一条网络资源挂进渲染图。只在视图的 MainActor 上下文里用
    /// （`startFollowing`／`stopFollowing`／`pump` 都在这里）。
    private final class FollowStreamBox {
        private var live: TunnelStream?

        /// 换上新流；返回被换下的那条，由调用方 `cancel()`。
        func replace(with next: TunnelStream) -> TunnelStream? {
            let old = live
            live = next
            return old
        }

        /// 取消并摘掉当前流；返回是否真的有一条流在手。
        @discardableResult
        func cancelCurrent() -> Bool {
            guard let stream = live else { return false }
            live = nil
            stream.cancel()
            return true
        }

        /// 只摘掉 sid 对得上的那条：旧循环收尾时不能误伤已经换上来的新流。
        func clear(sid: String) {
            if live?.sid == sid { live = nil }
        }
    }

    /// 待发区不在事件流里，只随 `session/projections` 走：会话开着就轮询，
    /// 桌面侧的插话与被轮次收走的条目才能实时出现/消失。
    private func startProjectionPolling() {
        stopProjectionPolling()
        projectionsPump = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, transport.isNetworkSatisfied else { continue }
                if let block = try? await transport.call(
                    "session/projections",
                    .object(["request": .object(["sessionId": .string(summary.id)])])
                ) {
                    conversation.absorbProjections(block)
                }
            }
        }
    }

    private func stopProjectionPolling() {
        projectionsPump?.cancel()
        projectionsPump = nil
    }

    /// 往前翻一页：点下去那一刻就把视口钉住，直到这一页量完才解锁。
    /// 窗口可能在翻页途中被快照替换，那这一页就丢掉。
    private func loadOlder() async {
        abandonPositionRestore("加载更早")
        _ = await loadOlderPage()
    }

    /// 取一页更早的消息接在前面并持锁补位；返回是否真的插入了内容。
    /// 手动翻页与进场按行锚找回共用这一条：插入时钉住锚点行，不把正在看的内容推走。
    private func loadOlderPage() async -> Bool {
        guard conversation.hasMore, let before = conversation.oldestSeq, let through = conversation.cursor,
              !conversation.loading else { return false }
        let generation = conversation.generation
        // 锚：此刻最上面那条条目行。y0 由 beginHold 逼出来的那一次回调给——
        // 那一拍内容还没插进来，所以拿到的是插入之前的位置。
        holdAnchorId = Self.firstItemId(sortedRows)
        holdAnchorY0 = nil
        anchorCallbackLogs = 0
        // 钉住从点下去那一刻算起：等网络这段时间按钮文案换成「加载中…」，那个高度变化也不许位移。
        // 容器可能被 SwiftUI 换掉而桥接件没收到通知：持锁前先按需重找一次。
        scroller.ensureContainer()
        scroller.beginHold()
        conversation.loading = true
        defer {
            // 抛错、代数变化、提前返回都要解锁并摘掉探针，否则整页滚不动、探针一直挂着。
            scroller.endHold()
            holdAnchorId = nil
            holdAnchorY0 = nil
            if conversation.generation == generation { conversation.loading = false }
        }
        do {
            let page = try await Harness(transport: transport).page(
                sessionId: summary.id,
                parent: parent,
                throughSeq: through,
                beforeSeq: before,
                maxMessages: 25
            )
            // 等网络期间任务被取消（用户接管或退场）：这一页不插，锁由 defer 放掉。
            guard conversation.generation == generation, !Task.isCancelled else { return false }
            // 人往上翻就是在读历史：跟随意图收掉，别让后面的长高把人拽回底部。
            follows = false
            let itemsBefore = conversation.items.count
            conversation.absorb(page: page)
            // 先标记已插入，再看有没有真插进来：空页与失败路径不该触发任何对齐。
            scroller.noteHoldInserted(true)
            if conversation.items.count == itemsBefore {
                // 这一页什么都没插进来：撤回标记，没有要等的内容，直接解锁。
                scroller.noteHoldInserted(false)
                return false
            }
            // 文案换回「加载更早的消息」同样是一次高度变化：先换掉，再等这一页稳下来解锁。
            conversation.loading = false
            await scroller.settleHold()
            return true
        } catch {
            if !Task.isCancelled, conversation.generation == generation {
                errorText = DshBoard.message(error)
            }
            return false
        }
    }

    /// 给两个子页用的轻量翻页：与会话页「加载更早的消息」同一批，
    /// 但不碰滚动持锁、锚点与跟随意图，免得子页退场后会话停在错的位置。
    /// - Returns: 实际发起了这一页请求为 true；因正在加载或没有更多而跳过为 false（sheet 据此不误报失败）。
    private func loadOlderLight() async -> Bool {
        guard conversation.hasMore, let before = conversation.oldestSeq, let through = conversation.cursor,
              !conversation.loading else { return false }
        let generation = conversation.generation
        conversation.loading = true
        defer {
            if conversation.generation == generation { conversation.loading = false }
        }
        do {
            let page = try await Harness(transport: transport).page(
                sessionId: summary.id,
                parent: parent,
                throughSeq: through,
                beforeSeq: before,
                maxMessages: 25
            )
            guard conversation.generation == generation else { return true }
            conversation.absorb(page: page)
        } catch {
            errorText = DshBoard.message(error)
        }
        return true
    }

    /// 一条行：条目直接画，过程段按展开态包一层。
    @ViewBuilder
    private func rowBody(_ row: TranscriptRow, lastGroupId: String?) -> some View {
        switch row {
        case .item(let item, let settled):
            // 条目的输入只有 item 与两个开关，全部参与比较：流式文本变长就不相等，
            // 工具卡状态与轮末时间戳同样在 item 里，闸门吞不掉这些刷新。
            TranscriptItem(item: item, showsSettledAt: settled, showsReasoning: false)
                .equatable()
        case .process(let group):
            // 闸门按输入逐字段比较：展开态、live 与 group 内容（文本/工具卡状态）变化都会放行（见 ProcessRow）。
            ProcessRow(
                group: group,
                expanded: openGroups.contains(group.id),
                live: group.id == lastGroupId
            ) {
                toggle(group.id)
            }
            .equatable()
        }
    }

    /// 持锁探针：只挂在一条行上，量它在内容坐标里的位置。滚动不改这个坐标，只有上方内容变化才改。
    /// 行在外层 VStack 里，永远在渲染树中——插入把它推下去多少，这里就报多少。
    /// 代数变了就重建探针（`id(nonce)`），位置没变也会有投递：y0 靠这一次投递在插入之前拿到。
    @ViewBuilder
    private func anchorProbe(for id: String, probeId: String?, nonce: Int) -> some View {
        if id == probeId {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: HoldAnchorKey.self,
                    value: HoldAnchorFrame(
                        id: id,
                        minY: geometry.frame(in: .named(Self.contentSpace)).minY,
                        nonce: nonce
                    )
                )
            }
            .id(nonce)
        }
    }

    /// 顶部可见行的位置探针：活快照换内容前量它在内容坐标里的位置。
    /// 换内容后按 generation 强制重建，坐标没变也会重新投递。
    @ViewBuilder
    private func topRowProbe(for id: String, probeId: String?) -> some View {
        if id == probeId {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: TopVisibleRowProbeKey.self,
                    value: TopVisibleRowProbeFrame(
                        id: id,
                        minY: geometry.frame(in: .named(Self.contentSpace)).minY,
                        generation: conversation.generation
                    )
                )
            }
            .id(conversation.generation)
        }
    }

    /// 锚点行在内容坐标里动了：把容器 offset 重设到「点下去那一刻 + 这一行的位移」。
    /// 每次都用固定的 y0 与固定的起点 offset，不累加，所以反复收敛不会越补越多。
    private func handleAnchorFrame(_ anchor: HoldAnchorFrame) {
        guard !anchor.id.isEmpty else { return }
        // 这几条回调足以判死：探针有没有回报、y0 拿到没有、拒绝走的是哪条分支。
        if anchorCallbackLogs < 6 {
            anchorCallbackLogs += 1
            let y0 = holdAnchorY0.map { "\(Int($0))" } ?? "nil"
            Diagnostics.shared.log(
                .info, "会话页",
                "锚点回调 id=\(anchor.id) minY=\(Int(anchor.minY)) 代数=\(anchor.nonce)"
                + " 持锁=\(scroller.isHolding ? "是" : "否") 锚=\(holdAnchorId ?? "nil")"
                + " y0=\(y0) 已插入=\(scroller.holdInserted ? "是" : "否")"
            )
        }
        guard scroller.isHolding, let holdAnchorId, anchor.id == holdAnchorId else { return }
        scroller.noteHoldMeasurement()
        if scroller.holdInserted {
            // 插入之后：这是位移输入。没有 y0 说明这一页没量到，交给 endHold 的兜底。
            guard let y0 = holdAnchorY0 else { return }
            scroller.applyHoldCompensation(y0: y0, y1: anchor.minY)
        } else if holdAnchorY0 == nil {
            // 插入之前的那一拍：定基线，不动位置。
            holdAnchorY0 = anchor.minY
        }
    }

    /// 第一条「正文／用户／提示」行：翻页钉它（段行的身份由段内首条派生，前插后会换主）。
    private static func firstItemId(_ rows: [TranscriptRow]) -> String? {
        rows.first { if case .item = $0 { return true } else { return false } }?.id
    }

    /// 子代理只放一个入口行：一次开了二十个子代理的会话，逐行铺开会把正文挤没。
    private var childrenBar: some View {
        let children = transport.capabilities.subagents ? board.children(of: summary.id) : []
        return Group {
            if !children.isEmpty {
                NavigationLink {
                    DshSubagentListView(transport: transport, board: board, parent: summary)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.caption2)
                        Text("子代理 \(children.count)")
                            .font(.footnote)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Metrics.gutter)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    /// 把 ScrollViewReader 给的代理留下：诊断页点条目时要用它跳行。
    private func attach(_ proxy: ScrollViewProxy) {
        scrollProxy = proxy
    }

    /// 把缓存刷成本次看到的样子：缓存原来只存「进场那一刻的快照」，这一轮新生成的内容
    /// 永远进不去，下次进来就先画旧的一版、再跳成新的。
    ///
    /// 靠再开一条跟随流取它的第一帧，而不是自己拼快照 JSON——拼错格式等于写坏缓存。
    private func refreshSnapshotCache() async {
        guard snapshotDirty else { return }
        let stream = await Harness(transport: transport).follow(sessionId: summary.id, parent: parent, maxMessages: 25)
        defer { stream.cancel() }
        // 服务端不回也不该挂着：3 秒收摊，缓存保持旧样。
        let guardTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            stream.cancel()
        }
        defer { guardTask.cancel() }
        do {
            for try await item in stream.items where item["type"]?.stringValue == "snapshot" {
                // 没写进去就把脏标记留着：下次退场再试，别假装缓存已经是最新的。
                if await noteCacheSave(item) { snapshotDirty = false }
                return
            }
        } catch {
            Diagnostics.shared.log(.warn, "会话页", "缓存刷新失败：\(DshBoard.message(error))")
        }
    }

    /// 进场读到的记录里有没有一个可直接落位的偏移（贴顶 0 也算）。
    private var hasRecordedPosition: Bool { resumePosition?.hasValidOffset == true }

    /// 有位置记录、还没收口：首帧与流式长高都要让位给位置恢复。
    private var isRestoringPosition: Bool { hasRecordedPosition && !positionRestore.didFinish }

    /// 按记录的偏移直落。有缓存时缓存一量出就落位并立刻露出，不等网络；
    /// 没有缓存时才等活快照。活快照换掉缓存内容后的校正另走 `applyLiveSnapshotSwapIfNeeded`。
    private func applyRecordedPositionIfNeeded() {
        guard !positionRestore.didFinish else { return }
        guard let record = resumePosition, record.hasValidOffset, let y = record.offsetY else { return }
        // 没有缓存时进场首帧是空内容：仍等活快照，和原来一样。
        guard sawLiveSnapshot || cacheNote != nil else { return }
        scroller.ensureContainer()

        if !sawLiveSnapshot {
            // 缓存阶段：内容一量出就按记录落位（超出缓存高度就夹到底）并立刻露出。
            // 不再等网络快照：有缓存就必须先看见缓存。
            // 进场先定窗口再渲染转录行（entryWindowDecided）：必须等这一版布局确实
            // 把转录行放进去，且滚动容器的内容高跟上了这一版布局，再按记录落位。
            // 否则按钮/留白的“空内容”也算量出过高度，落位会被夹到顶部并收口，位置就丢了。
            guard liveLayout.rowsPresent, currentLayoutReady, contentSizeSettled else { return }
            let generation = conversation.generation
            guard positionRestore.appliedGeneration != generation else { return }
            guard scroller.restoreOffset(CGFloat(y)) else {
                if !positionRestore.missLogged {
                    positionRestore.missLogged = true
                    Diagnostics.shared.log(.warn, "会话页", "位置直落 未落成 请求=\(Int(y)) 原因=容器未挂，等下次布局重试")
                }
                return
            }
            positionRestore.appliedGeneration = generation
            let actual = scroller.offsetY
            // 进场时的跟随意图按记录里是否在底部定：缓存窗口比记录所在窗口短时落位会被夹到底，
            // 那不算人原来在底部，后续长高也不许把人拉回底部。
            follows = resumePosition?.atBottom ?? scroller.isAtBottom
            Diagnostics.shared.log(
                .info, "会话页",
                "位置直落 请求=\(Int(y)) 实到=\(Int(actual)) 内容=\(Int(scroller.contentHeight)) 跟随=\(follows ? "是" : "否") 来源=缓存 代次=\(generation)"
            )
            positionRestore.didFinish = true
            keepEntryPositionIfShifted()
            revealTranscript()
            return
        }

        // 没有缓存（或缓存尚未量出就等到了活快照）：等这一代内容量稳再落位。
        guard currentLayoutReady else { return }
        guard contentSizeSettled else {
            if !positionRestore.contentWaitLogged {
                positionRestore.contentWaitLogged = true
                Diagnostics.shared.log(
                    .info, "会话页",
                    "位置直落 等待内容 请求=\(Int(y)) 布局高=\(Int(liveLayout.height)) 内容=\(Int(scroller.currentContentHeight)) 代次=\(conversation.generation)"
                )
            }
            return
        }
        let generation = conversation.generation
        // 同一代次布局只落一次：长高回调会反复来，不能每次重新写偏移。
        guard positionRestore.appliedGeneration != generation else {
            positionRestore.didFinish = true
            revealTranscript()
            return
        }
        guard scroller.restoreOffset(CGFloat(y)) else {
            if !positionRestore.missLogged {
                positionRestore.missLogged = true
                Diagnostics.shared.log(.warn, "会话页", "位置直落 未落成 请求=\(Int(y)) 原因=容器未挂，等下次布局重试")
            }
            return
        }
        positionRestore.appliedGeneration = generation
        let actual = scroller.offsetY
        // 同缓存阶段：进场以记录的是否在底部为准，避免新窗口较短时夹到底被当成跟随。
        follows = resumePosition?.atBottom ?? scroller.isAtBottom
        Diagnostics.shared.log(
            .info, "会话页",
            "位置直落 请求=\(Int(y)) 实到=\(Int(actual)) 内容=\(Int(scroller.contentHeight)) 跟随=\(follows ? "是" : "否") 来源=活快照 代次=\(generation)"
        )
        positionRestore.didFinish = true
        revealTranscript()
        // 无缓存或缓存还没量出就等到了活快照：记录的行不在新窗口里时同样按行锚补页找回。
        armSavedAnchorRecoveryIfNeeded()
    }

    /// 进场缓存已显示、用户还没接管：系统补安全区把滚动偏移挪走时，把它扶回保存的位置。
    /// 只在活快照换内容之前生效；用户一滚、聚焦、翻页、发送或活快照到来即停。
    private func keepEntryPositionIfShifted() {
        guard !sawLiveSnapshot,
              cacheNote != nil,
              positionRestore.didFinish,
              !follows,
              !liveSnapshotSwap.released,
              !liveSnapshotSwap.pending,
              let record = resumePosition,
              record.hasValidOffset,
              let y = record.offsetY,
              !scroller.isUserScrolling,
              !scroller.isHolding
        else { return }
        let desired = CGFloat(y)
        let before = scroller.offsetY
        guard abs(before - desired) > 0.5 else { return }
        // 安全区的补正只应发生一次；连续多次再改就停手，避免和系统来回拉扯。
        guard liveSnapshotSwap.positionReasserts < 3 else { return }
        liveSnapshotSwap.positionReasserts += 1
        guard scroller.restoreOffset(desired) else { return }
        Diagnostics.shared.log(
            .info, "会话页",
            "进场保持位置 系统移偏移=\(Int(before)) 目标=\(Int(desired)) 实到=\(Int(scroller.offsetY)) 内边距上=\(Int(scroller.currentTopInset))"
        )
    }

    /// 活快照换掉缓存内容前，记下视口锚点：用户在底部就回底部；否则记下顶部可见行与
    /// 视口顶到该行顶部的距离，换完内容量稳后把同一行放回同一位置。
    private func recordLiveSnapshotAnchorIfNeeded() {
        guard !sawLiveSnapshot, cacheNote != nil, positionRestore.didFinish else { return }
        liveSnapshotSwap.pending = true
        liveSnapshotSwap.finished = false
        liveSnapshotSwap.waitLogged = false
        let currentY = scroller.offsetY
        liveSnapshotSwap.fallbackOffset = currentY
        // 有位置记录时以记录的「是否在底部」为准：缓存窗口比记录所在窗口短，落位被夹到底
        // 并不代表人原来在底部；用户接管过才看当前跟随意图。
        let savedAtBottom = resumePosition?.atBottom
        let atBottom = liveSnapshotSwap.released ? follows : (savedAtBottom ?? follows)
        liveSnapshotSwap.atBottom = atBottom
        if atBottom {
            Diagnostics.shared.log(
                .info, "会话页",
                "活快照换内容 锚=底部 旧偏移=\(Int(currentY)) 旧内容=\(Int(scroller.contentHeight))"
            )
            return
        }
        // 记录里的行与行内偏移是进场的主锚：不认被系统挪动后的当前偏移。
        // 记录的行此刻不在缓存里也照样记下——活快照到后按行找回，找不到就补页。
        if !liveSnapshotSwap.released,
           let savedRow = liveSnapshotSwap.savedRowId,
           let savedY = liveSnapshotSwap.savedOffset {
            liveSnapshotSwap.anchorRowId = savedRow
            liveSnapshotSwap.preferSavedAnchor = true
            liveSnapshotSwap.fallbackOffset = savedY
            let probeMatched = topVisibleRowProbe.id == savedRow
                && topVisibleRowProbe.generation == conversation.generation
            if let rowOffset = liveSnapshotSwap.savedRowOffset {
                liveSnapshotSwap.intraOffset = rowOffset
            } else if probeMatched {
                // 旧记录没有 rowOffsetY：缓存里量到了同一行，就用记录偏移减行顶补出来。
                liveSnapshotSwap.intraOffset = savedY - topVisibleRowProbe.minY
            } else {
                liveSnapshotSwap.intraOffset = 0
            }
            Diagnostics.shared.log(
                .info, "会话页",
                "活快照换内容 锚=\(savedRow) 行内偏移=\(Int(liveSnapshotSwap.intraOffset)) 记录偏移=\(Int(savedY)) 当前偏移=\(Int(currentY)) 旧内容=\(Int(scroller.contentHeight))"
                + (liveSnapshotSwap.savedRowOffset == nil && !probeMatched ? " 行内=无" : "")
            )
            return
        }
        if let top = topVisibleRow.id,
           topVisibleRowProbe.id == top,
           topVisibleRowProbe.generation == conversation.generation {
            liveSnapshotSwap.anchorRowId = top
            liveSnapshotSwap.intraOffset = currentY - topVisibleRowProbe.minY
            Diagnostics.shared.log(
                .info, "会话页",
                "活快照换内容 锚=\(top) 行内偏移=\(Int(liveSnapshotSwap.intraOffset)) 当前偏移=\(Int(currentY)) 旧内容=\(Int(scroller.contentHeight))"
            )
        } else {
            Diagnostics.shared.log(
                .info, "会话页",
                "活快照换内容 锚=无 当前偏移=\(Int(currentY)) 旧内容=\(Int(scroller.contentHeight))"
            )
        }
    }

    /// 活快照替换缓存内容后，按换之前记下的锚点落回同一位置。等这一代内容量稳再落；
    /// 行不在新内容里或没有量到行位置时，退回换之前的像素偏移（夹取由 restoreOffset 负责）。
    private func applyLiveSnapshotSwapIfNeeded() {
        guard liveSnapshotSwap.pending, !liveSnapshotSwap.finished, sawLiveSnapshot else { return }
        // 记录的行还在窗口里（过程段前插换主时按段内首件认回）：锚点跟着认回，探针钉在那一行。
        if liveSnapshotSwap.preferSavedAnchor, let saved = liveSnapshotSwap.savedRowId,
           let matched = TranscriptLayout.anchorRowId(for: saved, in: sortedRows) {
            if liveSnapshotSwap.anchorRowId != matched { liveSnapshotSwap.anchorRowId = matched }
            if topVisibleRowProbeId != matched { topVisibleRowProbeId = matched }
        }
        scroller.ensureContainer()
        guard currentLayoutReady else { return }
        guard contentSizeSettled else {
            if !liveSnapshotSwap.waitLogged {
                liveSnapshotSwap.waitLogged = true
                Diagnostics.shared.log(
                    .info, "会话页",
                    "活快照换内容 等待内容 布局高=\(Int(liveLayout.height)) 内容=\(Int(scroller.currentContentHeight)) 代次=\(conversation.generation)"
                )
            }
            return
        }
        if liveSnapshotSwap.atBottom {
            if follows { scroller.scrollToBottom("活快照换内容") }
            liveSnapshotSwap.finished = true
            Diagnostics.shared.log(
                .info, "会话页",
                "活快照换内容 方式=底部 实到=\(Int(scroller.offsetY)) 内容=\(Int(scroller.contentHeight))"
            )
            return
        }
        // 记录的行还没出现、后面还有更早的消息：补页找回那一刻再落位，不先退回错位。
        if liveSnapshotSwap.preferSavedAnchor, !liveSnapshotSwap.released {
            if liveSnapshotSwap.awaitingAnchor { return }
            if startAnchorRecoveryIfNeeded() { return }
        }
        let fallback = liveSnapshotSwap.fallbackOffset ?? scroller.offsetY
        guard let anchor = liveSnapshotSwap.anchorRowId else {
            scroller.restoreOffset(fallback)
            follows = scroller.isAtBottom
            liveSnapshotSwap.finished = true
            Diagnostics.shared.log(
                .info, "会话页",
                "活快照换内容 方式=偏移 原因=无锚 请求=\(Int(fallback)) 实到=\(Int(scroller.offsetY)) 内容=\(Int(scroller.contentHeight))"
            )
            return
        }
        guard sortedRows.contains(where: { $0.id == anchor }) else {
            scroller.restoreOffset(fallback)
            follows = scroller.isAtBottom
            liveSnapshotSwap.finished = true
            Diagnostics.shared.log(
                .info, "会话页",
                "活快照换内容 方式=偏移 原因=锚不在新内容 锚=\(anchor) 请求=\(Int(fallback)) 实到=\(Int(scroller.offsetY)) 内容=\(Int(scroller.contentHeight))"
            )
            return
        }
        guard topVisibleRowProbe.id == anchor,
              topVisibleRowProbe.generation == conversation.generation else { return }
        let target = topVisibleRowProbe.minY + liveSnapshotSwap.intraOffset
        guard scroller.restoreOffset(target) else { return }
        follows = scroller.isAtBottom
        liveSnapshotSwap.finished = true
        Diagnostics.shared.log(
            .info, "会话页",
            "活快照换内容 方式=行锚 锚=\(anchor) 请求=\(Int(target)) 实到=\(Int(scroller.offsetY)) 内容=\(Int(scroller.contentHeight)) 跟随=\(follows ? "是" : "否")"
        )
    }

    /// 已经按像素把记录位置落上了，但记录的行不在当前窗口、后面还有更早的消息：
    /// 把换内容的目标改回记录的行锚并开始补页。无缓存（或缓存尚未量出）的进场走这一条。
    private func armSavedAnchorRecoveryIfNeeded() {
        guard !liveSnapshotSwap.pending, !liveSnapshotSwap.finished, !liveSnapshotSwap.released,
              // 已经补过一次（不论成败）：不反复打服务端。
              liveSnapshotSwap.recoveryPages == 0,
              resumePosition?.atBottom != true,
              let saved = liveSnapshotSwap.savedRowId, !saved.isEmpty,
              let savedY = liveSnapshotSwap.savedOffset,
              // 旧记录没有行内偏移（rowOffsetY）：不自动追页，直接按像素偏移落位。
              liveSnapshotSwap.savedRowOffset != nil,
              TranscriptLayout.anchorRowId(for: saved, in: sortedRows) == nil,
              conversation.hasMore, !conversation.loading
        else { return }
        liveSnapshotSwap.pending = true
        liveSnapshotSwap.finished = false
        liveSnapshotSwap.waitLogged = false
        liveSnapshotSwap.atBottom = false
        liveSnapshotSwap.preferSavedAnchor = true
        liveSnapshotSwap.anchorRowId = saved
        liveSnapshotSwap.fallbackOffset = savedY
        let probeMatched = topVisibleRowProbe.id == saved
            && topVisibleRowProbe.generation == conversation.generation
        if let rowOffset = liveSnapshotSwap.savedRowOffset {
            liveSnapshotSwap.intraOffset = rowOffset
        } else if probeMatched {
            liveSnapshotSwap.intraOffset = savedY - topVisibleRowProbe.minY
        } else {
            liveSnapshotSwap.intraOffset = 0
        }
        _ = startAnchorRecoveryIfNeeded()
    }

    /// 活快照换完窗口后核对记录的行锚：行在就按它落位；不在且还有更早的消息，就补页找回。
    private func resolveEntryAnchorAfterSnapshot() {
        guard liveSnapshotSwap.pending, !liveSnapshotSwap.finished,
              liveSnapshotSwap.preferSavedAnchor, !liveSnapshotSwap.released,
              let saved = liveSnapshotSwap.savedRowId else { return }
        if let matched = TranscriptLayout.anchorRowId(for: saved, in: sortedRows) {
            liveSnapshotSwap.anchorRowId = matched
            if topVisibleRowProbeId != matched { topVisibleRowProbeId = matched }
            return
        }
        // 没有更早的页可补时 start 返回假，留给 apply 的偏移退回分支。
        _ = startAnchorRecoveryIfNeeded()
    }

    /// 作废正在跑的记录行补页：取消任务、清掉补页标记并换代，旧的取回结果一律丢弃。
    /// 合并快照（reconcile）不调用：旧页还在窗口里，补页接着跑；整窗换掉才调用。
    private func cancelAnchorRecovery() {
        liveSnapshotSwap.recoveryEpoch += 1
        anchorRecoveryTask?.cancel()
        anchorRecoveryTask = nil
        liveSnapshotSwap.awaitingAnchor = false
    }

    /// 记录的行不在当前窗口、还有更早的消息：自动往回取页找回那一行（上限 10 页）。
    /// 只取页、不动当前窗口也不锁滚动；找齐后一次性接上再按行锚落位。
    /// 只补一次；用户接管、退场、窗口整窗换掉才取消（合并快照不动这趟任务）。
    @discardableResult
    private func startAnchorRecoveryIfNeeded() -> Bool {
        guard liveSnapshotSwap.pending, !liveSnapshotSwap.finished,
              liveSnapshotSwap.preferSavedAnchor, !liveSnapshotSwap.released,
              !liveSnapshotSwap.awaitingAnchor,
              let saved = liveSnapshotSwap.savedRowId,
              // 旧记录没有行内偏移：不自动追页，直接按像素偏移落位。
              liveSnapshotSwap.savedRowOffset != nil,
              liveSnapshotSwap.recoveryPages == 0,
              TranscriptLayout.anchorRowId(for: saved, in: sortedRows) == nil,
              conversation.hasMore,
              let before = conversation.oldestSeq, let through = conversation.cursor,
              !conversation.loading,
              !scroller.isHolding
        else { return liveSnapshotSwap.awaitingAnchor }
        liveSnapshotSwap.awaitingAnchor = true
        // 这一趟补页的代次：合并快照（reconcile）不动它，整窗换掉/取消才作废。
        let token = liveSnapshotSwap.recoveryEpoch + 1
        liveSnapshotSwap.recoveryEpoch = token
        let entry = entryEpoch
        Diagnostics.shared.log(
            .info, "会话页",
            "锚恢复 开始 行=\(saved) 记录偏移=\(Int(liveSnapshotSwap.fallbackOffset ?? 0))"
            + " 行内偏移=\(Int(liveSnapshotSwap.intraOffset)) 内容=\(Int(scroller.contentHeight)) 条数=\(conversation.items.count)"
        )
        anchorRecoveryTask = Task { @MainActor in
            defer {
                // 只有还是当前这一趟才收尾：被取消/重开后，旧任务不能抹掉新任务的状态。
                if liveSnapshotSwap.recoveryEpoch == token {
                    liveSnapshotSwap.awaitingAnchor = false
                    anchorRecoveryTask = nil
                }
            }
            // 设计评审 §7.7：锚点不在窗口内按 loadOlder 补页，上限 10 页。
            // 只取回内存，不动当前窗口：取页期间滚动不受影响，划走就整批丢弃。
            let limit = 10
            let probe = Conversation(sessionId: summary.id)
            var pages: [JSONValue] = []
            var beforeSeq: Int? = before
            var more = conversation.hasMore
            var found = false
            var fetchFailed = false
            while pages.count < limit, more, let cursorBefore = beforeSeq {
                if Task.isCancelled || liveSnapshotSwap.released
                    || liveSnapshotSwap.recoveryEpoch != token || entryEpoch != entry { return }
                guard let page = await fetchOlderPageBeforeAnchor(
                    cursorBefore, through: through, token: token
                ) else {
                    fetchFailed = true
                    break
                }
                if Task.isCancelled || liveSnapshotSwap.released
                    || liveSnapshotSwap.recoveryEpoch != token || entryEpoch != entry { return }
                let records = page["records"]?.arrayValue ?? []
                pages.append(page)
                liveSnapshotSwap.recoveryPages = pages.count
                more = page["hasMore"]?.boolValue ?? false
                if let first = records.first?["event"]?["seq"]?.intValue {
                    beforeSeq = first
                } else {
                    more = false
                }
                probe.absorb(page: page)
                found = TranscriptLayout.anchorRowId(
                    for: saved,
                    in: TranscriptLayout.rows(probe.items, turnEnds: [])
                ) != nil
                Diagnostics.shared.log(
                    .info, "会话页",
                    "锚恢复 取页 第=\(pages.count) 记录=\(records.count) 行命中=\(found ? "是" : "否") 还有更多=\(more ? "是" : "否")"
                )
                if found || records.isEmpty { break }
            }
            if Task.isCancelled || liveSnapshotSwap.released
                || liveSnapshotSwap.recoveryEpoch != token || entryEpoch != entry { return }
            // 只有找到了那一行才把这一批页接上；没找到不动当前窗口，按原窗口退回像素偏移。
            if found, !pages.isEmpty {
                follows = false
                for page in pages { conversation.absorb(page: page) }
            }
            if let matched = TranscriptLayout.anchorRowId(for: saved, in: sortedRows) {
                liveSnapshotSwap.anchorRowId = matched
                if topVisibleRowProbeId != matched { topVisibleRowProbeId = matched }
                Diagnostics.shared.log(
                    .info, "会话页",
                    "锚恢复 找到 行=\(matched) 页数=\(pages.count) 条数=\(conversation.items.count)"
                )
                // 先收掉「补页中」，否则接下来的 apply 会把这一拍当成还在补页而空转。
                liveSnapshotSwap.awaitingAnchor = false
                applyLiveSnapshotSwapIfNeeded()
                return
            }
            let reason = fetchFailed ? "取页失败" : (more ? "超过\(limit)页" : "已到最早")
            Diagnostics.shared.log(
                .info, "会话页",
                "锚恢复 失败 原因=\(reason) 行=\(saved) 退回偏移=\(Int(liveSnapshotSwap.fallbackOffset ?? 0)) 条数=\(conversation.items.count)"
            )
            // 找不到那一行：退回原来的像素偏移（下一次 apply 走偏移分支）。
            liveSnapshotSwap.anchorRowId = nil
            liveSnapshotSwap.preferSavedAnchor = false
            liveSnapshotSwap.awaitingAnchor = false
            applyLiveSnapshotSwapIfNeeded()
        }
        return true
    }

    /// 只取一页更早的消息，不动当前窗口：给进场行锚找回用。任务被取消或补页代次变了时不返回。
    private func fetchOlderPageBeforeAnchor(_ beforeSeq: Int, through: Int, token: Int) async -> JSONValue? {
        do {
            let page = try await Harness(transport: transport).page(
                sessionId: summary.id,
                parent: parent,
                throughSeq: through,
                beforeSeq: beforeSeq,
                maxMessages: 25
            )
            guard liveSnapshotSwap.recoveryEpoch == token, !Task.isCancelled else { return nil }
            return page
        } catch {
            if !Task.isCancelled, liveSnapshotSwap.recoveryEpoch == token {
                Diagnostics.shared.log(.warn, "会话页", "锚恢复 取页失败：\(DshBoard.message(error))")
            }
            return nil
        }
    }

    /// 用户已经接管滚动/输入：初始恢复不再等，后续布局回调也不能再把视口拽回旧记录。
    private func abandonPositionRestore(_ reason: String) {
        liveSnapshotSwap.released = true
        cancelAnchorRecovery()
        if !sawLiveSnapshot, let top = topVisibleRow.id, topVisibleRowProbeId != top {
            topVisibleRowProbeId = top
        }
        guard isRestoringPosition else { return }
        positionRestore.didFinish = true
        revealTranscript()
        Diagnostics.shared.log(.info, "会话页", "位置直落 放弃 原因=\(reason)")
    }

    /// 露出转录区；位置恢复的等待超时一并撤掉。
    private func revealTranscript() {
        if !transcriptRevealed { transcriptRevealed = true }
        positionRevealTask?.cancel()
        positionRevealTask = nil
    }

    /// 等不到位置落成时露出内容并放弃恢复：不能把页面一直藏着，也不能之后又跳。
    private func armPositionRevealTimeout() {
        positionRevealTask?.cancel()
        guard hasRecordedPosition, !positionRestore.didFinish, !transcriptRevealed else { return }
        positionRevealTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, !positionRestore.didFinish, !transcriptRevealed else { return }
            abandonPositionRestore("等待超时")
        }
    }

    /// 当前代次的内容布局已被 SwiftUI 量出。只用于确认活快照这一代内容已经上屏。
    private var currentLayoutReady: Bool {
        liveLayout.generation == conversation.generation && liveLayout.height > 0
    }

    /// 滚动容器内容高已经跟上这一代 SwiftUI 布局（容差见 Scroller.contentSizeSettled）。
    /// 旧缓存高度与这一代差得远时不能落位。
    private var contentSizeSettled: Bool {
        TranscriptScroller.contentSizeSettled(
            contentHeight: scroller.currentContentHeight,
            layoutHeight: liveLayout.height
        )
    }

    /// 内容布局完成（含快照换代但高度不变）的信号：记录当前代次的布局，
    /// 再按滚动容器能否原样容纳记录偏移来落位。
    private func handleContentLayout(_ layout: TranscriptContentLayout) {
        guard layout.generation == conversation.generation else { return }
        liveLayout.generation = layout.generation
        liveLayout.height = layout.height
        liveLayout.rowsPresent = layout.rowsPresent
        applyRecordedPositionIfNeeded()
        applyLiveSnapshotSwapIfNeeded()
    }

    /// 可见行集合 → 顶部可见行：官方不保证集合顺序，按当前行表（即屏幕上的先后）取最靠前的一个。
    private func noteVisibleRows(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let visible = Set(ids)
        // 表里一行都没命中（内容刚被整体换掉）：这一拍不写，留着上一条。
        guard let top = sortedRows.first(where: { visible.contains($0.id) })?.id else { return }
        topVisibleRow.id = top
        // 记录里的锚点行还在、用户没接管：探针钉在它上面，不随顶行换；
        // 系统挪动偏移时只改滚动 offset，行顶的内容坐标不变。
        // 只在换内容/补页那段窗口里钉住：落定或用户接管后探针跟着当前顶行走，
        // 否则离开时量不到新顶行的行内偏移。记录的行暂时不在窗口里也先别换探针，
        // 补页找回后才认回它（可能在合并后的过程段里）。
        let swapUnsettled = liveSnapshotSwap.pending && !liveSnapshotSwap.finished
            && !liveSnapshotSwap.released
        let pinSaved = liveSnapshotSwap.savedRowId != nil && !liveSnapshotSwap.released
            && (!sawLiveSnapshot || swapUnsettled)
        let matchedSaved = pinSaved
            ? liveSnapshotSwap.savedRowId.flatMap { TranscriptLayout.anchorRowId(for: $0, in: sortedRows) }
            : nil
        if let matchedSaved, topVisibleRowProbeId != matchedSaved {
            topVisibleRowProbeId = matchedSaved
        }
        // 不钉锚点时探针跟着当前顶行。
        if !pinSaved, topVisibleRowProbeId != top {
            topVisibleRowProbeId = top
        }
    }

    /// 位置记忆的键：主机 + 会话，与草稿同一口径。
    private var positionHost: String {
        transport.hostKey
    }

    /// 快照缓存的键：同一主机口径（主机 + 端口），跨主机不共用缓存。
    private var snapshotHost: String {
        transport.hostKey
    }

    /// 记下此刻的位置：在底部就记底部，停在中间（含贴顶）就记视口顶部的偏移与行锚。
    private func savePosition() {
        // 归档的会话不保留阅读记忆：位置记录删掉之后不再写回。
        guard !board.archived.contains(summary.id) else {
            Diagnostics.shared.log(.info, "会话页", "位置未记 原因=会话已归档")
            return
        }
        // 位置恢复还没落成：当前读到的是占位/缓存高度，别拿它把有效记录覆盖掉。
        guard !isRestoringPosition else {
            Diagnostics.shared.log(.info, "会话页", "位置未记 原因=位置恢复未落成")
            return
        }
        // 按记录行补页找回还没结束（或活快照正按记录的行锚换内容）：此刻是旧窗口的偏移，
        // 记下来会把正确记录覆盖成错位的那一条，先不记。
        guard !liveSnapshotSwap.awaitingAnchor, anchorRecoveryTask == nil,
              !(liveSnapshotSwap.pending && liveSnapshotSwap.preferSavedAnchor
                && !liveSnapshotSwap.finished && !liveSnapshotSwap.released)
        else {
            Diagnostics.shared.log(.info, "会话页", "位置未记 原因=锚恢复未完成")
            return
        }
        // 容器在手时先按需重找一次，尽量让偏移与内容来自当前这一页的容器。
        scroller.ensureContainer()
        let container = scroller.hasContainer ? "在" : "丢"
        // 容器丢了也照记：offsetY／contentHeight 是 private(set) 可读的像素事实，
        // 保留容器丢失前最后一拍的读数；refresh 停了但值不清零。
        // 内容从未量出才放弃——那才是真的没有可读位置。
        guard scroller.contentHeight > 0 else {
            Diagnostics.shared.log(.info, "会话页", "位置未记 原因=内容未量出 容器=\(container)")
            return
        }
        let y = scroller.offsetY
        let atBottom = scroller.isAtBottom
        // 行锚只认这一拍量到的同一行：顶行与探针同一行、同一布局代次才写行内偏移。
        // 量不到就只留像素偏移，不拿上一次记录的行号拼这一次的偏移。
        let rowId = ConversationPosition.measuredRow(
            topId: topVisibleRow.id,
            probeId: topVisibleRowProbe.id,
            probeGeneration: topVisibleRowProbe.generation,
            generation: conversation.generation
        )
        let rowOffset = rowId.map { _ in Double(y - topVisibleRowProbe.minY) }
        // 贴顶 offsetY 是 -adjustedContentInset.top（常为负），按偏移直落；
        // 0 同样是合法位置，不再按正负拦。
        ConversationPositionStore.save(
            ConversationPosition(
                topId: "", rowId: rowId, rowOffsetY: rowOffset, offsetY: Double(y),
                atBottom: atBottom, savedAt: Date()
            ),
            sessionId: summary.id,
            host: positionHost
        )
        Diagnostics.shared.log(
            .info, "会话页",
            "位置已记 偏移=\(Int(y)) 行=\(rowId ?? "无") 行内=\(rowOffset.map { "\(Int($0))" } ?? "无") 底部=\(atBottom ? "是" : "否") 内容=\(Int(scroller.contentHeight)) 容器=\(container) 判据=实测·\(atBottom ? "底部" : (y <= 1 ? "贴顶" : "中段"))"
        )
    }

    /// 进场落底的闸门：同一次进场只认第一次落底。
    ///
    /// 进场这一拍内容会被活快照整体换掉，换之前与换之后各落一次，两次之间差的那二十几像素
    /// 就是「先偏下再上跳」。活快照到达即进场结束，此后照常落底。
    /// - Returns: 这一次要不要跳过。
    private func skipEntryLanding(_ source: String) -> Bool {
        // 进场窗口最多 2 秒：活快照一直不来时也不能把跟随一直拦着。
        if let enteredAt, Date().timeIntervalSince(enteredAt) > 2 { return false }
        guard !entryLanding.liveSnapshotSeen, entryLanding.done else { return false }
        Diagnostics.shared.log(.info, "会话页", "落底跳过 来源=\(source)")
        return true
    }

    /// 进场期间的落底：第一次照常落；之后的只排「内容量出之后再落一次」，不先写旧布局的落点。
    private func landDuringEntry(_ reason: String) {
        // 有位置记录：进场落点归位置恢复，快照/载入完成都不许自动落底。
        guard !hasRecordedPosition else { return }
        guard !skipEntryLanding(reason) else {
            scroller.armSettleLanding(reason)
            return
        }
        scroller.scrollToBottomSettling(reason)
    }

    // MARK: - 键盘

    /// 键盘帧变化：本页只记两件事——弹起/收起这个开关（引用盒，body 不读）与当前高度。
    /// 位置由 `TranscriptScroller` 按「与输入框的相对距离」重放（见 replayKeyboardOffset）。
    ///
    /// 重叠 = 键盘顶到屏幕底之间被盖住的高度，扣掉底部安全区。
    @MainActor
    private func handleKeyboardFrame(_ note: Notification) {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let window = Self.keyWindow else { return }
        let overlap = max(0, window.bounds.maxY - end.minY - window.safeAreaInsets.bottom)
        // 别处的输入框（设置页、主机编辑页）也发键盘帧：本页视口没变却按自己的状态开始重放，
        // 收起时就把位置写错。收起（重叠=0）一律照旧，保证本页按住的能收尾。
        if overlap > 0, !draftBox.focused, !keyboardUp.up {
            Diagnostics.shared.log(
                .info, "会话页",
                "键盘 非本页字段，忽略 重叠=\(Int(overlap)) 视口=\(Int(scroller.viewportHeight))"
            )
            return
        }
        if keyboardHeight != overlap { keyboardHeight = overlap }
        if overlap > 0 {
            if !keyboardUp.up {
                // 容器可能在视图重建时丢了：先按强引用的 probe 自愈一次，失败就不置按住标志，
                // 否则收起那一拍会对着一个没启动的按住状态收尾。
                scroller.ensureContainer()
                guard scroller.hasContainer else {
                    Diagnostics.shared.log(.warn, "会话页", "键盘按住 跳过：容器未挂")
                    return
                }
                keyboardUp.up = true
                // 弹起这一刻定下「内容底到视口底」的距离，此后每一拍按它把偏移写回去。
                scroller.beginKeyboardHold()
            }
        } else if keyboardUp.up {
            keyboardUp.up = false
            scroller.endKeyboardHold()
        }
        logKeyboard(overlap: overlap)
    }

    /// 键盘收起：同样只记事实，并交回 scroller 把内容放回（人已接管滚动就不放）。
    @MainActor
    private func handleKeyboardHide() {
        Diagnostics.shared.log(
            .info, "会话页",
            "键盘收起通知 偏移=\(Int(scroller.offsetY)) 视口=\(Int(scroller.viewportHeight))"
            + " 内容=\(Int(scroller.contentHeight))"
        )
        if keyboardHeight != 0 { keyboardHeight = 0 }
        if keyboardUp.up {
            keyboardUp.up = false
            scroller.endKeyboardHold()
        }
        logKeyboard(overlap: 0)
    }

    /// 键盘那一条事实日志：重叠、视口、偏移、内容四件套，格式固定好对照。
    private func logKeyboard(overlap: CGFloat) {
        Diagnostics.shared.log(
            .info, "会话页",
            "键盘 重叠=\(Int(overlap)) 高度=\(Int(keyboardHeight)) 视口=\(Int(scroller.viewportHeight))"
            + " 偏移=\(Int(scroller.offsetY)) 内容=\(Int(scroller.contentHeight))"
            + " 按住=\(keyboardUp.up ? "是" : "否")"
        )
    }

    /// 当前前台窗口：键盘帧与屏幕底都在它的坐标系里量，不碰已弃用的 `UIScreen.main`。
    @MainActor
    private static var keyWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow
    }

    /// 落盘结果如实进日志：超限与失败都不能再报「已刷新」。
    /// - Returns: 真的写进去了没有。
    private func noteCacheSave(_ item: JSONValue) async -> Bool {
        switch await SnapshotCache.save(item, sessionId: summary.id, host: snapshotHost) {
        case .saved(let bytes, let count):
            Diagnostics.shared.log(.info, "会话页", "缓存已保存 字节=\(bytes) 条数=\(count)")
            return true
        case .tooLarge(let bytes):
            Diagnostics.shared.log(.warn, "会话页", "缓存未保存：超过上限 字节=\(bytes)")
            return false
        case .failed(let reason):
            Diagnostics.shared.log(.warn, "会话页", "缓存保存失败：\(reason)")
            return false
        }
    }

    /// 跟随流：开一条、拿快照、一直读下去。**没拿到快照就重开**——mux 刚换过连接时
    /// 这条流可能开在旧连接上：不报错也不出数据，页面就停在"载入中"。
    /// 两条流同时 receive 会让流式文本重复，这里两条防线：换流前先关旧流
    /// （`stream.cancel()` 停掉 dsh 那条流，旧循环下一次迭代就退出），以及每轮循环、每条帧
    /// 之前核对代数（取消失效时旧循环也立刻收手）。`pumping` 由 `startFollowing` 置入，`pump` 收尾清掉。
    private func pump(generation: Int) async {
        defer {
            // 只清自己这一代；后来者已经接管时不能把它的运行标记或句柄抹掉。
            if generation == followGeneration {
                followRunning = false
                pumping = nil
            }
        }
        let harness = Harness(transport: transport)
        /// 本代总共打开了几次流：大会话用它限自动重开次数。
        var opens = 0
        /// 连续没收到快照的失败次数：小会话用它限指数退避次数，收到快照即清零。
        var failures = 0
        var gotSnapshotEver = false
        while !Task.isCancelled, generation == followGeneration {
            // 后台不自动重开：已开的流继续读，断掉的等回前台再按退避判断。
            if isInBackground {
                if DshLog.follow {
                    Diagnostics.shared.log(.info, "会话页", "跟随流后台，停止自动重开 代数=\(generation)")
                }
                return
            }
            opens += 1
            Diagnostics.shared.log(.info, "会话页", "跟随流打开（第 \(opens) 次）代数=\(generation) 大会话=\(isLargeSession ? "是" : "否")")
            let stream = await harness.follow(sessionId: summary.id, parent: parent, maxMessages: 25)
            // 开流这一步也要等：等回来时本代可能已经被停掉或换代，这条流绝不能再进句柄盒。
            guard !Task.isCancelled, generation == followGeneration else {
                stream.cancel()
                Diagnostics.shared.log(
                    .info, "会话页",
                    "跟随流关闭 代数=\(generation) 原因=\(Task.isCancelled ? "取消" : "代数变化")"
                )
                return
            }
            // 开流期间进后台了：这条流不进句柄盒，等回前台再按退避决定是否重开。
            if isInBackground {
                stream.cancel()
                if DshLog.follow {
                    Diagnostics.shared.log(.info, "会话页", "跟随流后台，放弃刚打开的流 代数=\(generation)")
                }
                return
            }
            // 换流与关旧流绑在一起做：句柄盒里换下来的那条当场取消。
            if let replaced = followStream.replace(with: stream) {
                replaced.cancel()
                Diagnostics.shared.log(.info, "会话页", "跟随流关闭 代数=\(generation) 原因=被替换")
            }
            var gotSnapshot = false
            var closeReason: String?
            var failureReason = "流结束未到快照"
            do {
                for try await item in stream.items {
                    if Task.isCancelled {
                        closeReason = "取消"
                        break
                    }
                    if generation != followGeneration {
                        closeReason = "代数变化"
                        break
                    }
                    if item["type"]?.stringValue == "snapshot" {
                        gotSnapshot = true
                        gotSnapshotEver = true
                    }
                    receive(item)
                }
                if closeReason == nil {
                    Diagnostics.shared.log(.warn, "会话页", "跟随流结束（第 \(opens) 次，快照 \(gotSnapshot ? "已到" : "未到")）")
                }
            } catch {
                failureReason = DshBoard.message(error)
                Diagnostics.shared.log(.warn, "会话页", "跟随流失败（第 \(opens) 次）：\(failureReason)")
            }
            // 迭代退出不等于 dsh 那边的流已经停：收尾一律关流，再摘掉句柄。
            stream.cancel()
            followStream.clear(sid: stream.sid)
            if let closeReason {
                Diagnostics.shared.log(.info, "会话页", "跟随流关闭 代数=\(generation) 原因=\(closeReason)")
                return
            }

            // 成功收到快照就重置退避；流之后断开按最短一档重开，不继承失败计数。
            if gotSnapshot {
                followBackoffState.reset()
                failures = 0
                // 大会话最多自动重开 1 次（第二次打开后不论成败都转手动）；
                // 否则每次重开都可能让服务端把整份日志再解码一遍。
                if isLargeSession, opens >= 2 {
                    errorText = "连接已中断，点此重连"
                    needsReconnect = true
                    Diagnostics.shared.log(.warn, "会话页", "大会话已自动重开 1 次，改为手动重连 cursor=\(conversation.cursor.map { String($0) } ?? "未知")")
                    return
                }
                let delay = Self.followBackoff.delay(forAttempt: 1)
                if DshLog.follow {
                    Diagnostics.shared.log(.info, "会话页", "跟随流退避重置 已收到快照 重开延迟=\(String(format: "%.1fs", delay))")
                }
                if isInBackground { return }
                // 等的是“成功流结束后的最短重开窗口”，避免立刻换流。
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                continue
            }

            failures += 1
            let delay = followBackoffState.recordFailure(using: Self.followBackoff)
            if DshLog.follow {
                Diagnostics.shared.log(
                    .info, "会话页",
                    "跟随流退避 第\(failures)次 延迟=\(String(format: "%.1fs", delay)) 原因=\(failureReason) 大会话=\(isLargeSession ? "是" : "否")"
                )
            }
            // 大会话只给一次自动重试；第二次仍没拿到快照就转手动。
            if isLargeSession, opens >= 2 {
                errorText = "跟随流没有响应，点重连"
                needsReconnect = true
                Diagnostics.shared.log(.warn, "会话页", "大会话停止自动重开（已打开 \(opens) 次，快照未到），改为手动重连 cursor=\(conversation.cursor.map { String($0) } ?? "未知")")
                return
            }
            if failures >= FollowPolicy.maxAttempts {
                if !gotSnapshotEver {
                    errorText = "跟随流没有响应，点重连"
                }
                needsReconnect = true
                Diagnostics.shared.log(.warn, "会话页", "跟随流停止自动重开（第 \(failures) 次未到快照，快照 \(gotSnapshotEver ? "曾到" : "未到")），改为手动重连")
                return
            }
            if isInBackground {
                if DshLog.follow {
                    Diagnostics.shared.log(.info, "会话页", "跟随流后台，停止自动重开 第\(failures)次")
                }
                return
            }
            // 等的是上一次失败的退避冷却；期间回后台/退场由取消与上面的检查兜住。
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        // 走到这里只可能是被取消、或在这段退避里代数变了；流在上一轮末尾已经关掉。
        if Task.isCancelled || generation != followGeneration {
            Diagnostics.shared.log(
                .info, "会话页",
                "跟随流关闭 代数=\(generation) 原因=\(Task.isCancelled ? "取消" : "代数变化")"
            )
        }
    }
    private func receive(_ item: JSONValue) {
        switch item["type"]?.stringValue {
        case "snapshot":
            // 进场那一拍显示的是缓存里的旧忙态：活快照到达时两侧对一下，
            // 闪的那一下在日志里就有出处。
            let shownBusy = isBusy
            // 缓存采纳也会把 `loaded` 置真：首帧只认这个标志，否则有缓存时这条日志永远不打。
            let firstFrame = !sawFirstSnapshot
            // 活快照能到就说明连接与跟随流都在工作，过期的重连横幅到此为止。
            if needsReconnect {
                needsReconnect = false
                Diagnostics.shared.log(.info, "会话页", "快照到达，清除重连横幅")
            }
            // 活快照与已加载的窗口有重叠：只把更新的记录折进去，旧页留着。接不上或窗口为空
            // 才整窗换掉——换之前记下当前视口锚点，换完后按锚点落回同一位置（B-236）。
            if conversation.canReconcile(snapshot: item) {
                conversation.reconcile(snapshot: item)
                // 内容没有整窗换掉：窗口里的旧页与当前位置仍然成立，在途的换内容锚点
                // 与行锚补页都接着跑（补的是更早的页，与折入的新记录不冲突）。
                // finished 也不能置真：下面还要按记录的行锚决定要不要无锁补页找回。
            } else {
                // 整窗换掉：旧窗口上的补页结果不再可信，取消并允许针对新窗口重来一次。
                cancelAnchorRecovery()
                liveSnapshotSwap.recoveryPages = 0
                recordLiveSnapshotAnchorIfNeeded()
                conversation.adopt(snapshot: item)
            }
            busyEpoch.value += 1
            // 首帧快照到了：忙态由未知转为按真值定，旧的 5 秒兜底自然空转（B-161）。
            if busyUnknown {
                busyUnknown = false
                Diagnostics.shared.log(.info, "会话页", "忙态 已知：首帧快照")
            }
            if firstFrame {
                sawFirstSnapshot = true
                let ms = enteredAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
                // 四段与总耗时打在同一行：布局还没量出写「未完成」，其它计不到的段写「无」（B-187）。
                let cacheText = timing.cacheMs.map { "\($0)ms" } ?? "无"
                let rowsText = rowsCache.buildMs.map { "\($0)ms" } ?? "无"
                let layoutText = scroller.firstContentAt.map {
                    "\(max(0, Int(($0 - timing.layoutStartedAt) * 1000)))ms"
                } ?? "未完成"
                let markdownText = timing.markdownMs.map { "\($0)ms" } ?? "未完成"
                Diagnostics.shared.log(
                    .info, "会话页",
                    "进场首帧 耗时=\(ms)ms 条数=\(conversation.items.count) 缓存=\(cacheText) 行表=\(rowsText) 布局=\(layoutText) 排版=\(markdownText)"
                )
            }
            // 快照是机器此刻的真值：本页发起的那一轮若在这段断线/后台里已经结束，
            // turn/end 没机会到达，乐观标志要跟着收掉（B-161）。DSH 的快照只带尾部
            // 25 条，长轮次的 turn/start 会被截掉、conversation.running 保持 false，
            // 所以 DSH 上改向 session/state 核对 running；本地发送在途时不能误清 runningNow。
            if transport.connectionKind == .dsh {
                verifyRunning()
            } else if runningNow, !conversation.running {
                Diagnostics.shared.log(.info, "会话页", "快照复位忙态：本页发起的那一轮已结束")
                runningNow = false
            }
            if shownBusy != isBusy {
                Diagnostics.shared.log(
                    .info, "会话页",
                    "忙态更正 \(shownBusy ? "真" : "假")→\(isBusy ? "真" : "假")：活快照到达"
                )
            }
            // 快照就是此刻最新的：先同步清脏（这一拍之后的状态以快照为准），
            // 落盘在后台；写失败再把脏标记放回去，下次退场再试。
            snapshotDirty = false
            Task { if await noteCacheSave(item) == false { snapshotDirty = true } }
            conversation.loading = false
            // 活快照整体换掉内容（缓存那版行数常不一样）：跟随时在这一拍落底，
            // 换完的这份内容量出之后再按像素补一次（B-162）。
            // 进场那一趟只认第一次落底（见 landDuringEntry）：这一次只排「量出之后再落」，不先写旧布局的落点。
            if !sawLiveSnapshot {
                sawLiveSnapshot = true
                // 记着有效偏移时用户正停在记录位置，首帧不许把人拽到底部；
                // 只有新会话（无记录）才在快照到达这一拍落底。
                if follows, !hasRecordedPosition { landDuringEntry("快照") }
                // 活快照到过即进场结束：此后的落底不再拦。
                entryLanding.liveSnapshotSeen = true
                // 有 SnapshotCache 时 loaded 在 init 已为真，onChange 永不触发；
                // 首个活快照在这里直接收口「载入完成」与 Markdown 预热。
                handleLoaded(conversation.loaded)
            }
            // 换完窗口核对行锚：记录的行不在窗口里且还有更早的历史，就补页把它找回来。
            // 必须放在 loading=false 之后：补页入口要求当前没有在加载。
            resolveEntryAnchorAfterSnapshot()
            // 合并进窗口（内容没有整窗换掉）后位置已经落过的：记录的行不在窗口里、
            // 还有更早的消息，同样按无锁预取找回那一行。位置还没落的等落位路径自己 arm。
            if positionRestore.didFinish {
                armSavedAnchorRecoveryIfNeeded()
            }
        case "event":
            snapshotDirty = true
            if let event = item["event"] {
                switch event["type"]?.stringValue {
                case "turn/start":
                    runningNow = true
                    busyEpoch.value += 1
                case "turn/end":
                    runningNow = false
                    busyEpoch.value += 1
                    // 一轮结束：前台先挡一次无意义调用，机器/标题与草稿同一口径。
                    // Notifier 是 @MainActor：收进主线程任务里调，别在流回调线程上摸 UI 状态。
                    if let notifier {
                        let knownTitle = subagentTitle
                        let machine = transport.host
                        let sessionId = summary.id
                        let boardRef = board
                        Task { @MainActor in
                            guard !notifier.foreground else { return }
                            let title = knownTitle
                                ?? boardRef.sessions.first { $0.id == sessionId }?.displayTitle
                                ?? String(sessionId.suffix(6))
                            notifier.finished(machine: machine, title: title, sessionId: sessionId)
                        }
                    }
                    // 一轮收尾时把流式合并的账报一次：没有新分片就不打。
                    noteStreamMerge()
                    Task { await board.load() }
                default:
                    break
                }
                conversation.apply(event: event)
            }
        case "assistant-stream":
            snapshotDirty = true
            if let frame = item["frame"] { conversation.receiveStream(frame) }
        default:
            break
        }
    }

    /// 向 DSH 核对会话是否真的在跑：跟随快照只带尾部 25 条，长轮次的 `turn/start`
    /// 可能被截掉，`conversation.running` 会保持 false。只在 DSH 连接上做，失败忽略；
    /// state 为假时 `runningNow` 是否收掉交给 `Conversation.reconcileLiveRunning`（发送在途则保留）。
    /// 新的核对/退场取消旧的，没有轮询。
    private func verifyRunning() {
        stateCheckTask?.cancel()
        stateCheckTask = nil
        guard transport.connectionKind == .dsh else { return }
        let sessionId = summary.id
        let epoch = busyEpoch.value
        let boardRef = board
        stateCheckTask = Task { @MainActor in
            guard let state = await boardRef.liveState(sessionId: sessionId) else { return }
            guard !Task.isCancelled, epoch == busyEpoch.value else { return }
            let shownBusy = isBusy
            if state.running, busyUnknown {
                // state 为真就是忙态的正证据：不必再等首帧快照解除未知态。
                busyUnknown = false
                busyUnknownTimeout?.cancel()
                busyUnknownTimeout = nil
            }
            runningNow = conversation.reconcileLiveRunning(
                state.running,
                localBusy: runningNow,
                sendInFlight: sendInFlight.count > 0
            )
            Diagnostics.shared.log(
                .info, "会话页",
                "忙态核对 running=\(state.running ? "真" : "假") active=\(state.active ? "真" : "假")"
                + " 本地发送在途=\(sendInFlight.count) 保留乐观=\(runningNow ? "是" : "否")"
            )
            if shownBusy != isBusy {
                Diagnostics.shared.log(
                    .info, "会话页",
                    "忙态更正 \(shownBusy ? "真" : "假")→\(isBusy ? "真" : "假")：状态核对"
                )
            }
        }
    }

    /// 报一次流式合并的增量：分片数、真正写回的次数。两者都是累计值，这里只打这一次涨了多少。
    private func noteStreamMerge() {
        let frames = conversation.streamedFrames
        let flushes = conversation.streamedFlushes
        guard frames > streamLoggedFrames else { return }
        Diagnostics.shared.log(
            .info, "会话页",
            "流式合并 帧=\(frames - streamLoggedFrames) 次=\(flushes - streamLoggedFlushes)"
        )
        streamLoggedFrames = frames
        streamLoggedFlushes = flushes
    }

    /// 输入框上方那排：附件、权限预设、模型，最右是停止。
    private var composerTools: some View {
        let live = liveSummary
        return HStack(spacing: 14) {
            PhotosPicker(selection: $pickedItem, matching: .images) {
                Image(systemName: attachments.isEmpty ? "photo" : "photo.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(attachments.isEmpty ? Color.secondary : Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(DshTheme.chip,
                                in: RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous)
                        .stroke(Palette.line, lineWidth: 0.5))
            }
            .buttonStyle(.plain)

            // 子代理没有权限切换端点；commands/execute 会被 session/agent-busy 拒绝。
            if transport.capabilities.permissions && !isSubagentSession {
                Menu {
                    if permissionOptions.isEmpty {
                        Text("权限预设未载入")
                    }
                    ForEach(permissionOptions) { option in
                        Button {
                            Task { await switchPermission(to: option.value) }
                        } label: {
                            if option.value == (live?.permission ?? accessDefault?.current) {
                                Label(option.name, systemImage: "checkmark")
                            } else {
                                Text(option.name)
                            }
                        }
                    }
                } label: {
                    DshChip(text: permissionName(for: live?.permission))
                }
            }

            // 模型：按供应商分组（与桌面一致），思考强度单独一个菜单。
            // 子代理只对 continuable 开放模型选择，one-shot/unknown 隐藏。
            if canSelectModel {
                Menu {
                    if let models, !models.options.isEmpty {
                        ForEach(providerGroups, id: \.name) { group in
                            Section(group.name) {
                                ForEach(group.options) { option in
                                    Button {
                                        Task { await switchModel(to: option, effort: nil) }
                                    } label: {
                                        if option.id == effectiveModelOption?.id {
                                            Label(option.name, systemImage: "checkmark")
                                        } else {
                                            Text(option.name)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Text("模型目录未载入")
                    }
                } label: {
                    DshChip(text: modelLabel, tint: .primary)
                }

                if transport.capabilities.modelEffort {
                    Menu {
                        if let models,
                           let displayModel = models.effectiveCurrent,
                           !models.efforts(for: displayModel).isEmpty {
                            ForEach(models.efforts(for: displayModel)) { level in
                                Button {
                                    if let sessionModel = models.current {
                                        Task { await switchModel(to: sessionModel, effort: level.id) }
                                    } else {
                                        // selectModel 必须带 provider/model，没有只设档位的形态。
                                        // 新会话还没有 session 模型时不能用目录默认顶上，否则点档位
                                        // 会把会话隐式切到默认模型；先不动模型，也没法只存档位。
                                        notice.text = "会话模型已载入后再选强度；现在不能只设强度"
                                    }
                                } label: {
                                    if level.id == models.displayedEffort {
                                        Label(level.name, systemImage: "checkmark")
                                    } else {
                                        Text(level.name)
                                    }
                                }
                            }
                        } else {
                            Text("该模型没有思考强度选项")
                        }
                    } label: {
                        DshChip(text: models?.displayedEffort ?? "强度")
                    }
                }
            }

            Spacer(minLength: 0)

            if isBusy {
                Button {
                    Task { await stop() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold))
                        Text("停止").font(.caption)
                    }
                    .foregroundStyle(Palette.bad)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(DshTheme.dangerChip, in: Capsule())
                    .overlay(Capsule().stroke(Palette.bad.opacity(0.25), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Metrics.gutter)
        .padding(.top, 6)
    }


    /// 输入框下方一行状态：上下文压力、总 token、缓存命中率、工作区（不显示完整路径，免得被截断）。
    private var statusParts: [String] {
        let live = liveSummary ?? summary
        var parts: [String] = []
        // 百分比读本会话的投影：列表摘要不再带 contextPressure，列表值只作回退。
        if transport.capabilities.contextPressure {
            if let fraction = conversation.contextFraction {
                parts.append("上下文 \(Int((fraction * 100).rounded()))%")
            } else if let percent = live.contextPercent {
                parts.append("上下文 \(percent)%")
            }
        }
        if live.totalTokens > 0 {
            parts.append("总 \(Self.tokenText(live.totalTokens))")
            if let rate = live.cacheHitRate { parts.append(String(format: "缓存 %.0f%%", rate * 100)) }
        }
        if let workspace = workspaceName(for: live.cwd) { parts.append(workspace) }
        return parts
    }

    /// 状态栏是否为空：myAILab 新会话常见（没有上下文压力、token 与工作区）。
    private var statusStripIsEmpty: Bool { statusParts.isEmpty }

    /// 空状态栏的 myAILab 页面没有那行 36pt 的垫高：输入区不能再忽略底部安全区。
    /// DSH 的布局保持原样。
    private var needsBottomSafeArea: Bool {
        transport.connectionKind == .myAILab && statusStripIsEmpty
    }

    private var statusStrip: some View {
        let parts = statusParts
        return Group {
            if !parts.isEmpty {
                Text(parts.joined(separator: " · "))
                    .font(.system(size: 15))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(height: 24)
                    .padding(.horizontal, Metrics.gutter)
                    .padding(.bottom, 12)
            }
        }
    }

    /// token 数按 K/M 进位：三个有效位以内，避免出现「入 8703k」。
    private static func tokenText(_ value: Int) -> String {
        let number = Double(value)
        if number >= 1_000_000 { return String(format: "%.1fM", number / 1_000_000) }
        if number >= 1_000 { return String(format: "%.1fK", number / 1_000) }
        return "\(value)"
    }

    private func workspaceName(for cwd: String?) -> String? {
        guard let cwd else { return nil }
        return board.workspaces.first { $0.path == cwd }?.displayTitle
    }

    /// 权限值到中文：主机给的名字是英文，中文更短也更省地方。
    private static let permissionLabels: [String: String] = [
        "read-only": "只读",
        "workspace-write": "工作区可写",
        "danger-full-access": "完全访问",
        "auto": "自动审查",
    ]

    private func permissionName(for value: String?) -> String {
        // 投影还没到时按机器默认显示，别把「权限」两个字摆在那里。
        guard let value = value ?? accessDefault?.current else { return "权限" }
        if let known = Self.permissionLabels[value] { return known }
        if let option = permissionOptions.first(where: { $0.value == value }) { return option.name }
        if let option = accessDefault?.options.first(where: { $0.value == value }) { return option.name }
        return value
    }

    /// Subagent routing: which lifecycle mode this conversation is in.
    /// The follow snapshot normally supplies it; the navigation value seeds it.
    private var effectiveSubagentMode: SubagentChild.Mode? {
        conversation.subagentMode ?? parent.flatMap { SubagentChild.Mode(rawValue: $0.mode) }
    }

    private var isSubagentSession: Bool { parent != nil }

    /// 子代理会话自身没有 title，`SessionSummary.displayTitle` 会退回 cwd（工作区名）。
    /// 导航栏与轮末通知用父会话 catalog 的名字；没有就用模式文案，绝不显示工作区名。
    /// 普通会话返回 nil，保持原回退。
    private var subagentTitle: String? {
        guard parent != nil else { return nil }
        if let label = subagentLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        if effectiveSubagentMode == .continuable { return "Subagent" }
        if effectiveSubagentMode == .oneShot { return "One-shot task" }
        return "子代理"
    }

    /// Host rejects generic `session/selectModel` and `commands/execute` for subagents;
    /// continuable children use `subagents/selectModelByUser`. The permission menu is
    /// hidden for every subagent; one-shot and unknown children also hide model selection.
    private var canSelectModel: Bool { !isSubagentSession || effectiveSubagentMode == .continuable }

    /// `session/updateQueue` admits only ordinary sessions and continuable children.
    private var canMutateQueue: Bool {
        transport.capabilities.queue && (!isSubagentSession || effectiveSubagentMode == .continuable)
    }

    /// 菜单标题：当前模型名（供应商在分组里体现）。
    private var modelLabel: String {
        // 会话自己的模型优先：目录的 current 可能比投影晚一拍。
        if let name = conversation.modelName, !name.isEmpty {
            if let option = catalogOption(model: name, provider: conversation.modelProvider) {
                return option.name
            }
            return name
        }
        // Never paint a remembered preference as this session's live model.
        // When the catalog is unavailable the chip must stay honest.
        if let name = models?.effectiveCurrent?.name { return name }
        return models == nil ? "模型载入中" : "模型"
    }

    /// 把会话模型名（与已知 provider）对到目录选项；provider 对不上时退回按 model 匹配。
    private func catalogOption(model: String, provider: String?) -> ModelOption? {
        guard let models else { return nil }
        if let provider, !provider.isEmpty,
           let exact = models.options.first(where: { $0.model == model && $0.provider == provider }) {
            return exact
        }
        return models.options.first { $0.model == model }
    }

    /// 当前模型的选项：会话自己的 modelName 优先，目录的 effectiveCurrent 兜底。
    /// 勾选不能只看 models.current——它可能还停在上一拍。
    private var effectiveModelOption: ModelOption? {
        if let name = conversation.modelName, !name.isEmpty {
            if let option = catalogOption(model: name, provider: conversation.modelProvider) {
                return option
            }
            return ModelOption(
                provider: conversation.modelProvider ?? "",
                providerName: conversation.modelProvider ?? "",
                model: name,
                name: name,
                description: nil
            )
        }
        return models?.effectiveCurrent
    }

    /// 按供应商分组，保持目录里的先后顺序。
    private var providerGroups: [(name: String, options: [ModelOption])] {
        guard let models else { return [] }
        var order: [String] = []
        var buckets: [String: [ModelOption]] = [:]
        for option in models.options {
            if buckets[option.providerName] == nil { order.append(option.providerName) }
            buckets[option.providerName, default: []].append(option)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    private func loadTools() async {
        let harness = Harness(transport: transport)
        if models == nil {
            models = try? await harness.models(sessionId: summary.id)
            if models == nil {
                // 模型目录请求失败时等一拍重试；仍失败再用机器目录（无当前会话选择）兜底。
                try? await Task.sleep(nanoseconds: 400_000_000)
                if let retried = try? await harness.models(sessionId: summary.id) {
                    models = retried
                } else {
                    models = try? await harness.machineModels()
                }
            }
        }
        if permissionOptions.isEmpty, transport.capabilities.permissions {
            let catalog = try? await harness.permissionPresets()
            permissionOptions = catalog?.options ?? []
            accessDefault = catalog?.defaults
        }
    }

    /// 传输恢复后补取首次载入失败的工具数据：模型目录为空才重试；
    /// 命令/技能按能力补取（已拿全时 loadSlash 自己会跳过）。
    private func retryCatalogsAfterRecovery() async {
        guard hasEntered else { return }
        if models == nil {
            await loadTools()
        }
        let caps = transport.capabilities
        if caps.commands || caps.skills {
            await loadSlash()
        }
    }

    private func switchPermission(to preset: String) async {
        guard parent == nil, transport.capabilities.permissions else { return }
        do {
            _ = try await Harness(transport: transport).command(sessionId: summary.id, line: "/permission " + preset)
            notice.text = "权限已切到 " + preset
            await board.load()
        } catch {
            errorText = DshBoard.message(error)
        }
    }

    private func switchModel(to option: ModelOption, effort: String?) async {
        guard canSelectModel else { return }
        do {
            let harness = Harness(transport: transport)
            try await harness.selectModel(sessionId: summary.id, option: option, reasoningEffort: effort, parent: parent)
            // 主机保存默认是后台异步的；本机先记住，新建会话的标签才不迟钝。只有选择成功才记。
            if parent == nil { ModelMemory.remember(option) }
            notice.text = "模型已切到 " + option.name + (effort.map { " · \($0)" } ?? "")
            models = try? await harness.models(sessionId: summary.id)
            await board.load()
        } catch {
            errorText = DshBoard.message(error)
        }
    }


    private func loadSlash() async {
        // DSH 没有 subagent 版 commands/list（web 客户端对子代理会话也不加载命令／技能）：
        // commands/list 对子代理会被 session/agent-busy 拒绝；skills/list 宿主虽可答，
        // Web/App 对子代理也跳过不加载，这里一并跳过，避免 slash 候选恒空还刷 fail 日志。
        if parent != nil {
            Diagnostics.shared.log(.info, "会话页", "命令候选 跳过：子代理会话")
            return
        }
        let caps = transport.capabilities
        guard caps.commands || caps.skills else {
            slash = []
            return
        }
        // 任一列表还没拿全就允许下次 .task 重试；不再用 slash.isEmpty 永久封死。
        let needsCommands = caps.commands && !conversation.commandsKnown
        let needsSkills = caps.skills && !conversation.skillsKnown
        guard !slashLoading, needsCommands || needsSkills else { return }
        slashLoading = true
        defer { slashLoading = false }
        let harness = Harness(transport: transport)
        if needsCommands {
            do {
                let commands = try await harness.commands(sessionId: summary.id)
                // 发送路径与面板共用同一份机器命令表（Conversation.machineLine 只认它）；
                // 只有真的拿到机器回答才置 commandsKnown，瞬失败留待下次重试。
                conversation.machineCommands = commands
                conversation.commandsKnown = true
            } catch {
                Diagnostics.shared.log(.warn, "会话页", "命令列表载入失败：\(DshBoard.message(error))")
            }
        }
        if needsSkills {
            do {
                conversation.skills = try await harness.skills(sessionId: summary.id)
                conversation.skillsKnown = true
            } catch {
                Diagnostics.shared.log(.warn, "会话页", "技能列表载入失败：\(DshBoard.message(error))")
            }
        }
        slash = conversation.slashCommands
    }

    /// 两类候选的发送路径不同：命令交给机器执行，技能只是文本，留在输入框里等参数。
    private func run(_ picked: SlashCommand) async {
        switch picked.kind {
        case .command:
            // 带参数的机器命令不裸执行：放回输入框让人补参数，再走 send() 统一分流。
            if picked.hint != nil {
                draftBox.text = "/" + picked.name + " "
                return
            }
            draftBox.text = ""
            await executeCommand(line: "/" + picked.name)
        case .skill:
            draftBox.text = "/" + picked.name + " "
        }
    }

    /// 把一行机器命令交给 `commands/execute`；结果与报错都落在本页可见处。
    private func executeCommand(line: String) async {
        do {
            let result = try await Harness(transport: transport).command(sessionId: summary.id, line: line)
            if let result, !result.isEmpty {
                notice.text = result
            } else {
                notice.text = "已执行 " + line
            }
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                notice.text = nil
            }
            await board.load()
        } catch {
            errorText = DshBoard.message(error)
        }
    }

    /// 终止这一轮：机器停下当前 turn，会话还在。
    private func stop() async {
        do {
            try await Harness(transport: transport).cancel(sessionId: summary.id, parent: parent)
            runningNow = false
            busyEpoch.value += 1
            await board.load()
        } catch {
            errorText = DshBoard.message(error)
        }
    }

    /// 转录行列表：从 body 抽出来，避免 ForEach + anchorProbe 的表达式把编译器拖垮。
    @ViewBuilder
    private var transcriptRows: some View {
        let rows = sortedRows
        let lastGroupId: String? = {
            guard conversation.running, case .process(let group)? = rows.last else { return nil }
            return group.id
        }()
        let probeId = holdAnchorId ?? Self.firstItemId(rows)
        let probeNonce = scroller.holdNonce
        ForEach(rows) { row in
            rowBody(row, lastGroupId: lastGroupId)
                .background(anchorProbe(for: row.id, probeId: probeId, nonce: probeNonce))
                .background(topRowProbe(for: row.id, probeId: topVisibleRowProbeId))
        }
    }

    @ViewBuilder
    private var errorBanner: some View {
        if let errorText {
            Text(errorText)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }

    /// 「加载更早的消息」按钮文案：抽成独立属性，避免 body 里的三元表达式让编译器类型检查超时。
    private var olderButtonLabel: String {
        conversation.loading ? "加载中…" : "加载更早的消息"
    }

    /// 抽成独立按钮：避免 ScrollView 里的大表达式让编译器类型检查超时。
    @ViewBuilder
    private var olderLoadButton: some View {
        Button {
            Task { await loadOlder() }
        } label: {
            Text(olderButtonLabel)
                .font(.caption)
        }
        .frame(maxWidth: .infinity)
    }

    /// 载入完成那一拍：从 body 抽成方法，避免 body 里大表达式让编译器类型检查超时（CI archive 失败）。
    private func handleLoaded(_ loaded: Bool) {
        guard loaded, !didHandleLoaded else { return }
        didHandleLoaded = true
        let itemCount = conversation.items.count
        let rowCount = sortedRows.count
        let more = conversation.hasMore
        let landing = follows ? "跟随" : "离底"
        Diagnostics.shared.log(.info, "会话页", "载入完成 items=\(itemCount) rows=\(rowCount) hasMore=\(more) 落底=\(landing)")
        prewarmMarkdown()
        // 进了场且记着有效偏移：用户正停在记录的位置，这一拍不许把人拽到底部。
        // 只有新会话（无记录）才照旧在载入完成时落底。
        guard !hasRecordedPosition else { return }
        follows = true
        landDuringEntry("载入完成")
    }

    /// 两个 sheet 的内容：从 body 抽出，避免闭包 + 视图初始化表达式触发编译器类型检查超时。
    @ViewBuilder
    private var copyTextSheet: some View {
        DshCopyTextSheet(pieces: conversation.pieces,
                         loadOlder: loadOlderLight,
                         hasMore: conversation.hasMore,
                         isLoading: conversation.loading,
                         loadVersion: conversation.oldestSeq.map(String.init) ?? "")
    }

    @ViewBuilder
    private var traceSheet: some View {
        DshTraceView(
            conversation: conversation,
            onJump: { itemId in
                withTransaction(Transaction(animation: nil)) {
                    scrollProxy?.scrollTo(itemId, anchor: .center)
                }
            },
            loadOlder: loadOlderLight
        )
    }


    /// 转录滚动区：连同所有 modifier 从 body 抽出，避免整条 SwiftUI 链类型检查超时（CI archive）。
    @ViewBuilder
    private var transcriptPane: some View {
ScrollViewReader { proxy in
    ScrollView {
        VStack(alignment: .leading, spacing: Metrics.gap) {
        if conversation.hasMore { olderLoadButton }
        errorBanner
        if entryWindowDecided { transcriptRows }
        // 末尾留一段余量：最后一条消息总能滑到输入区上方，不会被输入框压住。
        Color.clear.frame(height: 28)
        if conversation.loading {
            Text("加载中…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        }
        .scrollTargetLayout()
        .padding(.horizontal, Metrics.gutter)
        .padding(.vertical, Metrics.gap)
        .coordinateSpace(name: Self.contentSpace)
        .background(TranscriptScrollProbe(scroller: scroller))
        .background(
            GeometryReader { geometry in
                Color.clear.preference(
                    key: TranscriptContentLayoutKey.self,
                    value: TranscriptContentLayout(
                        generation: conversation.generation,
                        height: geometry.size.height,
                        rowsPresent: entryWindowDecided
                    )
                )
            }
            // 快照换代时强制换一个视图身份：高度没变也要把新的代次投给 onPreferenceChange。
            .id(conversation.generation)
        )
    }
    .coordinateSpace(name: Self.transcriptSpace)
    .scrollDismissesKeyboard(.interactively)
    .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.0) { ids in
        noteVisibleRows(ids)
    }
    .onPreferenceChange(ProcessFrameKey.self) { frames in
        // 段的位置每帧都变，但「该冻结哪一段」只在跨段时才变。阈值附近会来回
        // 抖出 nil/段 id，连续两拍算到同一个值才采纳；只改引用盒的上一拍，
        // 只有真要换冻结段时才写 stickyCandidate，滚动时不重算整页 body。
        let probeStarted = DshLog.perf ? Date() : nil
        let next = Self.stickyGroupId(in: frames)
        if DshLog.perf {
            let ms = Int(probeStarted!.timeIntervalSinceNow * -1000)
            let hit = next == stickyCandidate ? "命中" : "变化"
            Diagnostics.shared.log(.info, "会话页", "ProcessFrame 合流 段数=\(frames.count) 冻结=\(hit) 耗时=\(ms)ms")
        }
        guard stickyPending.last == next else {
            stickyPending.last = next
            return
        }
        if next != stickyCandidate { stickyCandidate = next }
    }
    .onPreferenceChange(HoldAnchorKey.self) { anchor in handleAnchorFrame(anchor) }
    .onPreferenceChange(TopVisibleRowProbeKey.self) { frame in
        guard !frame.id.isEmpty else { return }
        topVisibleRowProbe.id = frame.id
        topVisibleRowProbe.minY = frame.minY
        topVisibleRowProbe.generation = frame.generation
        applyLiveSnapshotSwapIfNeeded()
    }
    .onPreferenceChange(TranscriptContentLayoutKey.self) { layout in handleContentLayout(layout) }
    .overlay(alignment: .top) {
        if let group = stickyGroup {
            ProcessHeader(group: group, expanded: true, live: group.isRunning) {
                toggle(group.id)
            }
            .padding(.horizontal, Metrics.gutter)
            .padding(.top, 12)
        }
    }
    .overlay(alignment: .bottomTrailing) { backToBottomOverlay }
    .onAppear {
        // 上一次离开时留在进程里的窗口：取回来就不再从最新一页重来。
        // 必须赶在读位置记录与 positionRestore 早退之前，取回后读到的位置才对得上这份窗口。
        if let kept = ConversationWindowStore.shared.take(host: snapshotHost, sessionId: summary.id),
           kept !== conversation {
            conversation = kept
            // 窗口换了：按旧窗口发起的补页作废，针对新窗口可以重新找回。
            cancelAnchorRecovery()
            liveSnapshotSwap.recoveryPages = 0
            // 行表与布局量测按代次/水位缓存：换了窗口，旧缓存一律作废。
            rowsCache.revision = -1
            liveLayout.generation = -1
            liveLayout.rowsPresent = false
            if !kept.items.isEmpty {
                cacheNote = "进场复用窗口 条数=\(kept.items.count)"
            }
        }
        // 窗口定下来之后才让转录行出场：onAppear 之前先按缓存渲染一遍、取回窗口再渲染一遍
        // 等于进场布局两遍（多花数百毫秒）。同一次进场只设一次，重入 onAppear 不再触发。
        if !entryWindowDecided { entryWindowDecided = true }
        // 从终端/子代理子页返回时 onDisappear 清过回调，这里每次都重装。
        attach(proxy)
        scroller.onContentGrowth = {
            applyRecordedPositionIfNeeded()
            applyLiveSnapshotSwapIfNeeded()
            followGrowth()
        }
        // 内容变化/布局量出后都按“容器能否原样容纳”尝试直落（含缓存换快照但高度不变的场合）。
        scroller.onContentLayout = {
            applyRecordedPositionIfNeeded()
            applyLiveSnapshotSwapIfNeeded()
        }
        // 系统补安全区会把缓存落好的偏移挪走；扶回记录位置，活快照到达前才认它。
        scroller.onOffsetChanged = {
            keepEntryPositionIfShifted()
        }
        // 落底到位只记一个事实：进场那一趟只认第一次落底（见 skipEntryLanding）。
        scroller.onLanded = { _ in
            entryLanding.done = true
        }
        scroller.onUserScrollingChanged = { dragging in
            if dragging {
                abandonPositionRestore("用户滚动")
                if liveSnapshotSwap.pending, !liveSnapshotSwap.finished {
                    liveSnapshotSwap.finished = true
                    Diagnostics.shared.log(.info, "会话页", "活快照换内容 放弃 原因=用户滚动")
                }
                conversation.streamingPaused = true
                Diagnostics.shared.log(.info, "会话页", "流式写回 暂停：手在拖")
            } else {
                conversation.streamingPaused = false
                conversation.flushStream()
                Diagnostics.shared.log(.info, "会话页", "流式写回 恢复：手已停")
            }
        }
        if positionRestore.didFinish {
            revealTranscript()
            return
        }
        // 进页这一刻读位置记录：onAppear 会随视图重建重入，只读一次，别让后一次进来
        // 把已经读到的记录又盖掉。
        if resumePosition == nil {
            resumePosition = ConversationPositionStore.load(sessionId: summary.id, host: positionHost)
            if let record = resumePosition {
                if let rowId = record.rowId, !rowId.isEmpty {
                    liveSnapshotSwap.savedRowId = rowId
                    // 探针先钉在记录的行上：行顶的内容坐标不随系统挪 offset 改。
                    if topVisibleRowProbeId != rowId {
                        topVisibleRowProbeId = rowId
                    }
                }
                if record.hasValidOffset, let y = record.offsetY {
                    liveSnapshotSwap.savedOffset = CGFloat(y)
                }
                if let rowOffset = record.rowOffsetY {
                    liveSnapshotSwap.savedRowOffset = CGFloat(rowOffset)
                }
            }
        }
        // 有有效记录：先藏着转录区，等按记录位置落成后再露出；超时兜底见 armPositionRevealTimeout。
        // 没有记录（新会话）才照旧立即露出并落底，当场把标志设掉（后续重入 onAppear 不再落）。
        if !hasRecordedPosition {
            positionRestore.didFinish = true
            revealTranscript()
            scroller.scrollToBottomSettling("进场")
        } else {
            armPositionRevealTimeout()
        }
    }
    .onChange(of: conversation.loaded) { _, loaded in
        handleLoaded(loaded)
    }
    .onChange(of: conversation.items.count) { _, _ in
        ReadState.shared.markRead(summary.id)
        // 条数变化不落底：过程块（思考、工具卡）每出一张都把视口拽回去，
        // 折叠块里就表现为逐拍跳动。落底由内容长高与轮次结束驱动。
    }
    .onChange(of: conversation.modelName) { _, _ in
        // 会话模型换了：目录的 current/efforts 可能还是旧模型的。重读一次让勾选与
        // 强度收敛；重读本身不改 conversation.modelName，不会形成循环。
        guard models != nil else { return }
        Task {
            if let refreshed = try? await Harness(transport: transport).models(sessionId: summary.id) {
                models = refreshed
            }
        }
    }
    .onChange(of: isBusy) { _, busy in
        guard !busy else { return }
        // 轮次结束：顺手重读一次列表，把 `running` 拉回真值。
        Task { await board.load() }
        // 落底只在人还跟着的时候做；离底阅读与位置恢复途中都不打扰。
        if follows, !isRestoringPosition { scroller.scrollToBottom("轮次结束") }
    }
    .simultaneousGesture(
        DragGesture(minimumDistance: 8)
            .onEnded { _ in
                // 手离开之后才回写跟随意图：拖动途中改 @State 会重算整页 body，
                // 滚动手势被自己打断，表现为「拉不动」。
                settleFollowsAfterScroll()
            }
    )
    .opacity(transcriptRevealed ? 1 : 0)
}
    }

    /// 「回到底部」浮层：从 body 里抽出来，避免 body 里那个 overlay 表达式过大、编译器类型检查超时。
    @ViewBuilder
    private var backToBottomOverlay: some View {
        Group {
            if !follows {
                Button {
                    resumeFollow()
                } label: {
                    Label("回到底部", systemImage: "arrow.down")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Palette.line, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: follows)
        .padding(.trailing, Metrics.gutter)
        .padding(.bottom, 12)
    }

    /// 忙态两个源：本页发起的轮次、跟随流的 `turn/start..end`（桌面侧发起的轮次只在这里
    /// 出现）。
    ///
    /// 第三个源 `session/list` 的 `running`（`board.isRunning`）已去掉：那是列表某一次载入的
    /// 旧值，进场那一拍正是它最旧的一刻，早已结束的轮次会凭它假忙一下。代价是进场后
    /// 到第一份快照到达之间，真在跑的会话显示为不忙——这段时间发出的消息走正文气泡而不是
    /// 待发区，快照到达后由 `conversation.running` 补上「停止」。宁可短暂显示非忙，也不假忙。
    /// 第四个源：DSH 的 `session/state`（快照到达、进场、回前台与发送失败核对时查询），
    /// 补上快照尾部截掉 `turn/start` 的长轮次，并把服务端已结束的乐观忙态收掉。
    private var isBusy: Bool {
        !busyUnknown && (runningNow || conversation.running)
    }

    /// 大会话：cursor 是快照覆盖到的日志序号（服务端折过的事件数），优先用它；
    /// cursor 还没到时退回条目数/缓存字节。大会话限制 follow 自动重开次数。
    private var isLargeSession: Bool {
        SessionScale.isLarge(
            eventCursor: conversation.cursor,
            itemCount: conversation.items.count,
            cacheBytes: cachedSnapshotBytes
        )
    }

    /// 滚动坐标空间的名字：段在这里量自己的位置，外层据此决定标题何时冻结。
    static let transcriptSpace = "dsh.transcript"
    /// 内容坐标空间的名字：挂在内容容器上，滚动不改变里面的坐标，只有上方内容变化才变。
    static let contentSpace = "dsh.content"

    /// 离开前台超过这么久就重连一次。远大于面容解锁/切控制中心的抖动时长，
    /// 又短于 iOS 掐断空闲连接所需的时间。
    static let foregroundReconnectAfter: TimeInterval = 20

    /// 跟随流与重连的退避：1s、2s、4s……上限 30s；收到快照即重置。
    private static let followBackoff = RetryBackoff(initialDelay: 1, multiplier: 2, maximumDelay: 30, jitterFraction: 0.2)

    /// 小会话的自动重开次数；到顶后转手动重连，避免无限打服务端。
    /// 大会话不适用这档：它在 pump 里最多自动重开 1 次。
    private enum FollowPolicy {
        static let maxAttempts = 6
    }

    /// 行表：`conversation.revision` 没变就复用上次折出来的行。
    /// revision 在每一条改 `items`、改 `running` 的路径上都自增，所以这里不会读到过期行。
    private var sortedRows: [TranscriptRow] {
        let revision = conversation.revision
        if rowsCache.revision == revision { return rowsCache.rows }
        // 只在 cache miss 计时：引用盒写字段不触发重绘，首帧那拍只取数（B-187）。
        let buildStarted = ProcessInfo.processInfo.systemUptime
        let rows = TranscriptLayout.rows(conversation.items, turnEnds: conversation.turnEndIds())
        rowsCache.buildMs = Int((ProcessInfo.processInfo.systemUptime - buildStarted) * 1000)
        rowsCache.revision = revision
        rowsCache.rows = rows
        return rows
    }

    /// 需要冻结的段：标题已经滑过顶端、段身还没走完的那一段（取最靠下的一个）。
    ///
    /// 认的是 stickyCandidate 存下的段 id；段的正文仍从当前的行里取，
    /// 所以段在自己生长的这一拍不会画旧内容。
    private var stickyGroup: ProcessGroup? {
        guard let id = stickyCandidate, openGroups.contains(id) else { return nil }
        for row in sortedRows {
            if case .process(let group) = row, group.id == id { return group }
        }
        return nil
    }

    /// 冻结判据：段标题滑过顶端（minY ≤ 8）、段尾还没走完（maxY > 36），取最靠下的一个。
    /// 段的跨度在行里互不重叠，同一时刻至多一段通过，所以「取 minY 最靠下」与判据等价。
    private static func stickyGroupId(in frames: [String: ProcessFrame]) -> String? {
        let inset: CGFloat = 8
        let passed = frames.filter { $0.value.minY <= inset && $0.value.maxY > inset + 28 }
        return passed.max(by: { $0.value.minY < $1.value.minY })?.key
    }

    /// 展开/收起一段。只做高度动画，不加转场；内容从标题下方长出来，上方不位移。
    private func toggle(_ id: String) {
        let opening = !openGroups.contains(id)
        withAnimation(.easeInOut(duration: 0.2)) {
            if opening {
                openGroups.insert(id)
            } else {
                openGroups.remove(id)
            }
        }
        // 排查包外也要留一条：真机反馈「折叠块卡」时，先确认用户当时展开过哪一段。
        Diagnostics.shared.log(.info, "会话页", "过程 \(opening ? "展开" : "收起") id=\(id)")
    }

    private func removeQueued(_ item: QueuedMessage) async {
        guard canMutateQueue else { return }
        do {
            try await Harness(transport: transport).updateQueue(sessionId: summary.id, itemId: item.id, action: .remove)
            Diagnostics.shared.log(.info, "待发区", "删除完成 item=\(item.id)")
            // 删完立刻反映：本地先移除，再取一次投影对齐（不再等 5 秒轮询）。
            conversation.dropQueued(id: item.id)
            await refreshProjections()
        } catch {
            Diagnostics.shared.log(.fail, "待发区", "删除失败 item=\(item.id)：\(DshBoard.message(error))")
            if await handleQueueGone(error, item: item) { return }
            errorText = DshBoard.message(error)
        }
    }

    private func steerQueued(_ item: QueuedMessage) async {
        guard canMutateQueue else { return }
        // 先本地置为「已插话」：服务端回包前界面就有反馈，不必等下一拍投影。
        conversation.markSteering(id: item.id)
        do {
            try await Harness(transport: transport).updateQueue(sessionId: summary.id, itemId: item.id, action: .steer)
            Diagnostics.shared.log(.info, "待发区", "插话完成 item=\(item.id)")
            await refreshProjections()
        } catch {
            conversation.markQueued(id: item.id)
            Diagnostics.shared.log(.fail, "待发区", "插话失败 item=\(item.id)：\(DshBoard.message(error))")
            if await handleQueueGone(error, item: item) { return }
            // 点下去时这一轮刚好结束（或已进入不再接受插话的阶段）：条目本身没坏，
            // 它会作为下一条消息发出。按服务端的投影重排一次，并说明清楚。
            if let rpc = error as? RPCError, case .remote("session/steer-unavailable", _) = rpc {
                notice.text = "当前轮已不接受插话，这条留在待发区"
                await refreshProjections()
                return
            }
            errorText = DshBoard.message(error)
        }
    }

    /// 内容长高的那一拍：跟着、末尾是正文、手不在滑，就落一次底。
    ///
    /// 过程块（思考、工具卡）长高不落底——那是有意取舍，所以只在末尾是
    /// 正文气泡时跟随。落底只写一次 `contentOffset`，不排拍子、不猜行高。
    /// 进场那一趟只认第一次落底（见 `skipEntryLanding`），这一拍跳过。
    private func followGrowth() {
        // 位置恢复未落成/刚按记录停在中间：长高不跟随（恢复落成后 follows 已按落点定）。
        guard !isRestoringPosition, follows, endsWithText, !scroller.isUserScrolling else { return }
        guard !skipEntryLanding(TranscriptScroller.growthReason) else { return }
        scroller.scrollToBottom(TranscriptScroller.growthReason)
    }

    /// 载入完成那一拍，把这一页要画的 Markdown 原文交给后台过一遍缓存。
    ///
    /// 行都在常驻的 `VStack` 里，但离屏的文本视图还没建，`MarkdownText` 的解析要到
    /// 滚到那一行才第一次跑。这里提前做掉：低优先级、不 await、不占主线程。
    /// 只在这一拍做一次；翻页补进来的旧内容不重复全量预热。
    private func prewarmMarkdown() {
        guard !didPrewarmMarkdown else { return }
        didPrewarmMarkdown = true
        var sources: [String] = []
        for item in conversation.items {
            switch item {
            case .assistant(let turn):
                sources.append(turn.text)
            case .tool(let card):
                // 工具卡的正文与输出是纯文本；只有 `ask_user_question` 的计划正文走 Markdown。
                if case .question(let questions, _) = card.presentation {
                    sources.append(contentsOf: questions.compactMap(\.detail))
                }
            case .user, .notice:
                break
            }
        }
        let started = Date()
        let timingBox = timing
        Task.detached(priority: .utility) {
            let count = MarkdownWarm.run(sources)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            timingBox.markdownMs = ms
            Diagnostics.shared.log(.info, "会话页", "Markdown 预热 条数=\(count) 耗时=\(ms)ms \(MarkdownCache.stats())")
        }
    }

    /// 手离开之后回写跟随意图：只在这一拍与停稳之后各判一次，拖动／滑行途中不动它。
    private func settleFollowsAfterScroll() {
        // 手指刚离开这一拍先收一次口：人停在哪儿就按哪儿判，按钮不必等惯性停稳才出现。
        follows = scroller.isAtBottom
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            // 停稳的判据就是这两个标志变假：拖动结束、惯性滑行结束。
            // 上限约两秒：标志万一一直为真，也不能把任务挂死。
            var waited = 0
            while scroller.isUserScrolling, waited < 120 {
                try? await Task.sleep(nanoseconds: 16_000_000)
                if Task.isCancelled { return }
                waited += 1
            }
            guard !Task.isCancelled else { return }
            // 惯性滑行会把手离开时的位置带到别处：停稳后（或到上限时）按当时的像素事实再判一次。
            follows = scroller.isAtBottom
            Diagnostics.shared.log(.info, "会话页", "滚动后 Markdown \(MarkdownCache.stats())")
        }
    }

    /// 点「回到底部」：恢复跟随并落在末尾。
    private func resumeFollow() {
        follows = true
        // 可能从很远处跳回来：这一拍行高还没量出，落底之后再按量出的高度补一次。
        scroller.scrollToBottomSettling("回到底部")
    }

    /// 末尾是正文气泡：只有这一种长高才跟着落底。
    private var endsWithText: Bool {
        guard let last = sortedRows.last else { return false }
        if case .item(let item, _) = last, case .assistant = item { return true }
        return false
    }

    /// 重取一次会话投影（待发区、上下文、标题都在里面）：队列操作失败后用它对齐服务端。
    private func refreshProjections() async {
        guard let block = try? await transport.call(
            "session/projections",
            .object(["request": .object(["sessionId": .string(summary.id)])])
        ) else { return }
        conversation.absorbProjections(block)
    }

    private func saveQueuedEdit(_ item: QueuedMessage, text: String) async {
        guard canMutateQueue else { return }
        do {
            try await Harness(transport: transport).updateQueue(sessionId: summary.id, itemId: item.id, action: .edit(text))
            conversation.updateQueuedText(id: item.id, text: text)
            await refreshProjections()
        } catch {
            if await handleQueueGone(error, item: item) { return }
            errorText = DshBoard.message(error)
        }
    }

    /// 待发条目已被运行中的轮次收走（或另一端删掉）：服务端已不认，
    /// 本地清掉并重取投影，而不是挂一条红字让条目钉在界面上。
    private func handleQueueGone(_ error: Error, item: QueuedMessage) async -> Bool {
        guard let rpc = error as? RPCError, case .remote("session/queue-item-not-found", _) = rpc else { return false }
        conversation.dropQueued(id: item.id)
        await refreshProjections()
        return true
    }

    /// 待发送图片的缩略图条。
    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        if let image = attachment.thumbnail {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        Button {
                            attachments.removeAll { $0.id == attachment.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .offset(x: 4, y: -4)
                    }
                }
            }
            .padding(.horizontal, Metrics.gutter)
            .padding(.bottom, 4)
        }
    }

    private func loadPicked(_ item: PhotosPickerItem) async {
        defer { pickedItem = nil }
        guard attachments.count < PendingImage.maxCount else {
            notice.text = "每条消息最多添加 \(PendingImage.maxCount) 张图片"
            return
        }
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            notice.text = "图片读取失败，请重试"
            return
        }
        // D1 §7.4 的格式/大小预检与 HEIC 转码都在后台做：base64 与缩略图也只算一次。
        let pixels = 56 * max(1, UITraitCollection.current.displayScale)
        let result = await Task.detached(priority: .userInitiated) {
            PendingImage.preflight(data: data, pixelSide: pixels)
        }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .ready(let prepared):
            // 等解码/转码期间可能又选了几张：追加前再查一次上限。
            guard attachments.count < PendingImage.maxCount else {
                notice.text = "每条消息最多添加 \(PendingImage.maxCount) 张图片"
                return
            }
            attachments.append(prepared)
        case .rejected(let message):
            notice.text = message
        }
    }

    /// 点开文件预览。先让一拍再判：手指还按在屏上时分不清「点」与「滑」。
    ///
    /// 判定要在让拍之后跑——惯性滑行中伸手按停的那一下，抬起时滚动已经停了，
    /// 只剩时间戳还留着刚才在滑的痕迹。
    private func openPreview(_ path: String) {
        pendingPreview?.cancel()
        guard transport.capabilities.filePreview else {
            notice.text = "此连接不支持文件预览"
            return
        }
        pendingPreview = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            guard tapGuard.allowsTap() else {
                Diagnostics.shared.log(.info, "会话页", "链接点击被滑动闸门拦下 \(path)")
                return
            }
            previewPath = path
        }
    }

    private func send() {
        draftBox.focused = false
        let text = draftBox.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        // D1 §7.4：每条消息最多 4 张图；选择路径已拦，这里兜底，别把草稿清掉。
        guard attachments.count <= PendingImage.maxCount else {
            notice.text = "每条消息最多添加 \(PendingImage.maxCount) 张图片"
            return
        }
        abandonPositionRestore("发送")
        // 命令不能带图：先拦在本地，别把命令行当普通消息交给模型。
        if let refusal = draftRefusal(text: text, hasImages: !attachments.isEmpty, among: conversation.machineCommands) {
            notice.text = refusal
            return
        }
        // 断网时不发：发出去也只有一种是"挂住"，内容照样丢。
        guard transport.isNetworkSatisfied else {
            notice.text = "网络不可用，这条没发出去"
            return
        }
        // 不支持排队/插话的后端：轮次运行中不能再发，先提示，别消耗草稿或插乐观气泡。
        if isBusy && !transport.capabilities.queue {
            notice.text = "当前轮次运行中，完成后才能再发送"
            return
        }
        // 手动输入的 `/命令` 与面板点选同一条路：commands/execute，不进 session/prompt。
        if let line = conversation.machineLine(for: text) {
            attachments = []
            cancelPendingDraftSave()
            draftBox.text = ""
            clearDraftLocal()
            Task { await executeCommand(line: line) }
            return
        }
        let requestId = UUID().uuidString
        let held = attachments
        let images = held.map { PromptImage(mediaType: $0.mediaType, base64: $0.base64, name: $0.name) }
        attachments = []
        cancelPendingDraftSave()
        draftBox.text = ""
        // 发送成功即清：本机缓存立刻删，控制器在场时顺带上行空串（§13.2-8）。
        clearDraftLocal()
        let harness = Harness(transport: transport)

        // 发送总是回到跟随：人发话了就看自己发的话。
        follows = true

        // 人主动发话：未知态不能挡住发送，本地乐观忙态立即生效（B-161）。
        if busyUnknown { busyUnknown = false }

        if isBusy && transport.capabilities.queue {
            // 轮次进行中：按桌面语义只进「待发区」，不占正文气泡——
            // 排队消息在被轮次收走前不会成为真实消息，气泡等不到替换会一直挂着。
            conversation.showQueued(text: text, id: requestId)
            sendInFlight.count += 1
            busyEpoch.value += 1
            Task {
                do {
                    try await sendPrompt(harness, requestId: requestId, text: text, images: images)
                    sendInFlight.count = max(0, sendInFlight.count - 1)
                    busyEpoch.value += 1
                    draftSync?.sessionBecameNonBlank()
                    // 立刻取一拍投影：机器给这条排队消息分配自己的 id，拿到之前
                    // 它只有本机 requestId，插话/删除都会被回 queue-item-not-found。
                    await refreshProjections()
                    await board.load()
                } catch {
                    sendInFlight.count = max(0, sendInFlight.count - 1)
                    busyEpoch.value += 1
                    logSendFailure(error, text: text)
                    let accepted = await checkPromptAccepted(requestId: requestId, text: text)
                    if accepted {
                        // 服务端其实已经受理：保留待发条目、不回填原文、不提示没发出去。
                        draftSync?.sessionBecameNonBlank()
                        verifyRunning()
                        await refreshProjections()
                        await board.load()
                        return
                    }
                    conversation.dropQueued(id: requestId)
                    restocked(text: text, images: held, error: error)
                }
            }
            return
        }

        runningNow = true
        busyEpoch.value += 1
        conversation.showPending(text: text, id: requestId)
        // 刚插进来的气泡这一拍还没量出，落底排到量出之后。
        scroller.scrollToBottomSettling("发送")
        sendInFlight.count += 1
        Task {
            do {
                try await sendPrompt(harness, requestId: requestId, text: text, images: images)
                sendInFlight.count = max(0, sendInFlight.count - 1)
                busyEpoch.value += 1
                draftSync?.sessionBecameNonBlank()
                await board.load()
                await confirmQueueAfterSend()
            } catch {
                sendInFlight.count = max(0, sendInFlight.count - 1)
                busyEpoch.value += 1
                logSendFailure(error, text: text)
                let accepted = await checkPromptAccepted(requestId: requestId, text: text)
                if accepted {
                    // 服务端其实已经受理：不撤乐观气泡、不回填原文、不提示没发出去。
                    // 忙态交给跟随流/状态核对收口，避免 runningNow 永久卡真。
                    draftSync?.sessionBecameNonBlank()
                    verifyRunning()
                    await board.load()
                    await confirmQueueAfterSend()
                    return
                }
                conversation.dropPending(id: requestId)
                runningNow = false
                busyEpoch.value += 1
                restocked(text: text, images: held, error: error)
            }
        }
    }

    /// 发出去之后等回执的时限：URLSession 默认要等约 60 秒，挂住太久，人只会以为发丢了。
    private static let sendTimeout: Double = 20

    private struct SendTimedOut: LocalizedError {
        var errorDescription: String? { "发送超时，没收到回执" }
    }

    /// 发一条消息，最多等 `sendTimeout` 秒。超时即取消请求并抛错，交给调用方回填。
    private func sendPrompt(_ harness: Harness, requestId: String, text: String, images: [PromptImage]) async throws {
        let call = Task {
            try await harness.prompt(
                sessionId: summary.id,
                requestId: requestId,
                text: text,
                images: images,
                steer: false,
                parent: parent
            )
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(Self.sendTimeout * 1_000_000_000))
            call.cancel()
        }
        defer { timer.cancel() }
        do {
            try await call.value
        } catch {
            throw call.isCancelled ? SendTimedOut() : error
        }
    }

    /// 发送失败/超时：只记原因与文本长度，不记内容。
    private func logSendFailure(_ error: Error, text: String) {
        let timeout = error is SendTimedOut
        Diagnostics.shared.log(
            .warn, "发送",
            "发送失败 超时=\(timeout ? "是" : "否") 原因=\(DshBoard.message(error)) 文本长度=\(text.count)"
        )
    }

    /// 发送报错后向传输层核对服务端是否其实已经受理（B-229）。
    private func checkPromptAccepted(requestId: String, text: String) async -> Bool {
        let accepted = await transport.promptAccepted(sessionId: summary.id, requestId: requestId, text: text)
        Diagnostics.shared.log(
            .info, "发送",
            "受理核对 结果=\(accepted ? "已受理" : "未受理") request=\(requestId) 文本长度=\(text.count)"
        )
        return accepted
    }

    /// 这条没发出去：把文字和图片放回输入框并写回草稿。人后来又打了新内容时以新内容为准，
    /// 只提示不覆盖——丢一整段话比多一条提示难受得多。
    private func restocked(text: String, images: [PendingImage], error: Error) {
        errorText = DshBoard.message(error)
        if draftBox.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draftBox.text = text
            if attachments.isEmpty { attachments = images }
            // 回填是用户可见的新内容：同样喂给决策机，别让它以为输入框还是空的。
            draftSync?.userEdited(text)
            saveDraft(text)
            notice.text = "这条没发出去，内容已放回输入框"
            Diagnostics.shared.log(.warn, "发送", "回填输入框 文本长度=\(text.count) 图片=\(images.count)")
        } else {
            notice.text = "这条没发出去（输入框里已有新内容，未覆盖）"
            Diagnostics.shared.log(.warn, "发送", "未回填（输入框已有新内容） 文本长度=\(text.count)")
        }
    }

    // MARK: - 草稿：本地缓存与跨端同步

    /// 列表里的同一条会话：取标题、忙态与状态行信息用。
    private var liveSummary: SessionSummary? {
        board.sessions.first { $0.id == summary.id }
    }

    /// 草稿缓存的主机键：同一 sessionId 在不同主机上是两份草稿。
    private var draftHost: String { transport.hostKey }

    /// 进场：开关开着就建控制器（它自己读缓存、先读后写），关着就只读本地缓存。
    /// `.task` 随出现重跑，所以只有第一次进场才 `enterSession`，之后只重读一次。
    private func enterDraftIfNeeded() {
        if draftEntered {
            draftSync?.refresh()
            return
        }
        draftEntered = true
        guard draftSyncEnabled, transport.capabilities.draftSync else {
            if draftBox.text.isEmpty { draftBox.text = DraftStore.text(for: summary.id, host: draftHost) }
            return
        }
        guard draftSync == nil else { return }
        // 存在类型不能 `weak` 捕获；草稿控制器本来就持有传输，这里直接捕获一份局部值。
        let onlineTransport = transport
        let sync = DraftSync(
            caller: DraftTransportCaller(transport),
            sessionId: summary.id,
            isBlank: summary.blank,
            cwd: summary.cwd,
            host: draftHost,
            // 没网就别等请求超时：进会话当场就该显示「草稿未同步」。
            isOnline: { onlineTransport.isNetworkSatisfied }
        )
        // DraftBox 是引用类型：闭包先捕获实例，避免 `draftBox` 走 @State 的动态成员（Binding）。
        let box = draftBox
        // 回调只捕获引用盒（DraftBox／NoticeBox），不捕获视图本身：退场后不形成
        // @State 存储 ↔ DraftSync 闭包的保留环。
        let noticeBox = notice
        sync.onBackfill = { text in
            // 两种来路（§13.2-2）：输入框为空时回填远端文本；远端被清空过而本机没有新编辑时回填空串（草稿已被消费）。
            box.text = text
        }
        sync.onSyncState = { on in box.unsynced = on }
        sync.onConflict = { remote in box.conflict = remote }
        sync.onClearConflict = { box.conflict = nil }
        sync.onConsumed = { remote in box.consumed = remote }
        sync.onConsumedCleared = { box.consumed = nil }
        sync.onTooLarge = { _ in
            // 超限不上行、不截断，本地保留（§13.2-10）。
            noticeBox.text = "草稿过长，暂未同步"
        }
        draftSync = sync
        let local = sync.enter()
        if draftBox.text.isEmpty { draftBox.text = local }
        // 输入框里的内容优先于缓存：开关刚被打开时，最后一个去抖窗口可能还没落盘。
        if draftBox.text != sync.state.localText { sync.userEdited(draftBox.text) }
    }

    /// 发送清空输入框前先撤掉还在去抖窗口里的本地落盘任务：
    /// 旧任务晚到会把发送前的文本写回草稿（B-229）。
    private func cancelPendingDraftSave() {
        draftBox.saveTask?.cancel()
        draftBox.saveTask = nil
    }

    /// 输入变化：先喂决策机（同步、不产生网络），再排本地落盘：控制器在场时由它一并写缓存。
    /// 删光按「清空」处理——契约要求立刻写空串，不等 400 ms 去抖（§13.2-8）。
    private func composeDraft(_ text: String) {
        if text.isEmpty {
            draftSync?.userCleared()
        } else {
            draftSync?.userEdited(text)
        }
        draftBox.saveTask?.cancel()
        draftBox.saveTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            saveDraft(text)
        }
    }

    /// 输入子视图退场时落最后一版草稿并停下同步计时器（在飞请求照常收尾）。
    private func saveDraftAndSuspend(_ text: String) {
        draftBox.saveTask?.cancel()
        draftBox.saveTask = nil
        saveDraft(text)
        draftSync?.suspend()
    }

    /// 本地落盘：控制器在场时连记账一起写，关掉同步时只写文本。
    private func saveDraft(_ text: String) {
        if let sync = draftSync {
            sync.persistLocal(text)
        } else {
            DraftStore.saveText(text, for: summary.id, host: draftHost)
        }
    }

    /// 发送成功／删光：本机缓存立刻清掉；控制器在场时顺带上行空串。
    private func clearDraftLocal() {
        if let sync = draftSync {
            sync.userCleared()
        } else {
            DraftStore.remove(for: summary.id, host: draftHost)
        }
    }


    /// 发送刚被接受就取一拍投影：本页把「忙」误判成「不忙」时，消息实际
    /// 进了待发区，乐观气泡在这里立刻转成待发条，而不是闪到下一次五秒
    /// 轮询才被收走（dsh 的 prompt 响应只有
    /// `{accepted:true}`，排队信息只能从投影取）。
    private func confirmQueueAfterSend() async {
        if let block = try? await transport.call(
            "session/projections",
            .object(["request": .object(["sessionId": .string(summary.id)])])
        ) {
            conversation.absorbProjections(block)
        }
    }
}


/// 行表缓存：(revision, rows)。
///
/// 用引用类型而不是 `@State` 值：`sortedRows` 在 body 里读的时候要顺手写回，
/// 写 `@State` 会被 SwiftUI 判成「更新期间改状态」。revision 变了才算过期。
private final class RowsCache {
    var revision = -1
    var rows: [TranscriptRow] = []
    /// 最近一次 cache miss 的行表构建耗时；只给进场首帧日志读（B-187）。
    var buildMs: Int?
}

/// 进场分段的计时状态：供回调与后台预热写，body 不读，不进 SwiftUI 的依赖图（B-187）。
/// 后台预热跨线程写 `markdownMs`，那一格用锁保护；其余字段只在主线程读写。
private final class EntryTimingBox: @unchecked Sendable {
    private let lock = NSLock()
    /// init 里读盘＋采纳缓存的耗时。
    var cacheMs: Int?
    /// 进场那一刻的系统开机时刻，布局段的零点。
    var layoutStartedAt: TimeInterval = 0
    /// Markdown 预热耗时：后台写、主线程首帧那拍读，锁内存取。
    private var _markdownMs: Int?
    var markdownMs: Int? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _markdownMs
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _markdownMs = newValue
        }
    }
}

/// 冻结候选的上一拍：阈值附近会抖出 nil/段 id，连续两拍相同才写 `stickyCandidate`。
/// 引用盒不进 body，preference 回调每帧读写也不触发重绘。
private final class StickyPendingBox {
    var last: String?
}

/// 进场落底的两个事实：已经落过一次底、活快照已到（进场结束）。
/// 同上，只给回调写，不进 body。
private final class EntryLandingBox {
    /// 这一次进场已经落过一次底。
    var done = false
    /// 活快照已经到了：进场结束，此后不再拦落底。
    var liveSnapshotSeen = false
}

/// 键盘弹起与否：只给键盘通知写，body 不读。
private final class KeyboardUpBox {
    var up = false
}

/// 本页主动重连是否在途：只给事件回调判断，body 不读，引用盒不触发重绘。
private final class ReconnectInFlightBox {
    var isActive = false
}

/// 忙态证据代次：本地发送、事件与快照改变忙态时自增，迟到的状态核对凭它作废。
private final class BusyEpochBox {
    var value = 0
}

/// 本页 prompt RPC 在途计数：核对忙态时不能把本地乐观 runningNow 误清。
private final class SendInFlightBox {
    var count = 0
}

/// 位置恢复的一次性状态：是否已收口（落成或放弃）、缺容器日志是否已记。
/// 引用盒不进 body，滚动与布局回调里写它不会触发整页重算。
private final class PositionRestoreBox {
    var didFinish = false
    var missLogged = false
    /// 容器还不够长、等下一次内容变化的日志只记一次。
    var waitLogged = false
    /// 活快照布局已到但滚动内容高还没跟上，这条等待日志只记一次。
    var contentWaitLogged = false
    /// 最近一次按记录直落时的内容代次：同一代次只落一次，活快照换代后再落一次校正。
    var appliedGeneration: Int?
}

/// 顶部可见行的 id：可见性回调在滚动里反复来，写 `@State` 等于每来一次就重算整页 body；
/// 这里只改引用，不触发重绘。
private final class TopVisibleRowBox {
    var id: String?
}

/// 顶部可见行的内容坐标位置：只在活快照替换缓存内容前量一次。
private final class TopVisibleRowProbeBox {
    var id: String?
    var minY: CGFloat = 0
    var generation = -1
}

/// 活快照替换缓存内容时的一次性校正：换内容前记下锚点与旧偏移，量出后按锚点落回。
private final class LiveSnapshotSwapBox {
    var pending = false
    var finished = false
    var fallbackOffset: CGFloat?
    var anchorRowId: String?
    /// 视口顶端落在锚点行内部的距离（旧偏移 − 锚点行顶）。
    var intraOffset: CGFloat = 0
    var atBottom = false
    var waitLogged = false
    /// 进场记录里的顶部行与偏移：系统补安全区挪动滚动偏移时，用它把位置扶回原处。
    var savedRowId: String?
    var savedOffset: CGFloat?
    /// 记录里的行内偏移（视口顶到行顶）；有了它进场按行顶＋它落位，不依赖系统挪动后的当前偏移。
    var savedRowOffset: CGFloat?
    /// 本次换内容优先回到记录的那一行：不在窗口内就补页找回。
    var preferSavedAnchor = false
    /// 正在为记录的行补页。
    var awaitingAnchor = false
    /// 已经补了几页；同时用作「只补一次」的标记。
    var recoveryPages = 0
    /// 补页任务的代次：取消/重开/整窗换掉时递增，旧任务据此丢弃取回结果。
    var recoveryEpoch = 0
    /// 用户或其他路径接管过位置（滚动、聚焦、翻页、发送、超时）：不再顶住或按保存锚点恢复。
    var released = false
    var positionReasserts = 0
}

/// 把任意传输适配成 `DraftCaller`：DraftCaller 要求 class 身份，存在类型不能直接满足。
private final class DraftTransportCaller: DraftCaller, @unchecked Sendable {
    private let transport: any RowelTransport

    init(_ transport: any RowelTransport) {
        self.transport = transport
    }

    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue {
        try await transport.call(endpoint, args)
    }
}

/// 输入区提示的引用盒：DraftSync 回调只捕获它，不捕获 SwiftUI 视图存储。
private final class NoticeBox: ObservableObject {
    @Published var text: String?
}

/// 最近一次布局偏好确认的当前内容布局（代次 + 高度）。
/// 布局回调每拍更新，body 不读，引用盒不触发重绘。
private final class LiveLayoutBox {
    var generation = -1
    var height: CGFloat = 0
    /// 这一版布局是否已经把转录行放进去了（进场渲染门之前只有按钮/留白）。
    var rowsPresent = false
}

/// 内容布局高度与代次：活快照换代后即使高度不变也投递一次，供位置直落使用。
struct TranscriptContentLayout: Equatable {
    var generation: Int
    var height: CGFloat
    /// 这一拍布局里的转录行是否已出场（进场渲染门之后才为真）。
    var rowsPresent: Bool = false
}

struct TranscriptContentLayoutKey: PreferenceKey {
    static var defaultValue = TranscriptContentLayout(generation: -1, height: 0)

    static func reduce(value: inout TranscriptContentLayout, nextValue: () -> TranscriptContentLayout) {
        let next = nextValue()
        if next.generation >= value.generation { value = next }
    }
}

/// 持锁锚点行在内容坐标里的位置：滚动不改变它，只有它上方的布局变化才改。
/// `nonce` 是持锁代数：位置没变也要变一次，保证点下去那一拍有投递。
struct HoldAnchorFrame: Equatable {
    var id: String
    var minY: CGFloat
    var nonce: Int
}

struct HoldAnchorKey: PreferenceKey {
    static var defaultValue = HoldAnchorFrame(id: "", minY: 0, nonce: 0)

    static func reduce(value: inout HoldAnchorFrame, nextValue: () -> HoldAnchorFrame) {
        // 同一时刻只有一条行挂探针；没挂探针的行什么都不发，别把已有值冲掉。
        let next = nextValue()
        if !next.id.isEmpty { value = next }
    }
}

/// 顶部可见行在内容坐标里的位置与这一拍的布局代次。
struct TopVisibleRowProbeFrame: Equatable {
    var id: String
    var minY: CGFloat
    var generation: Int
}

struct TopVisibleRowProbeKey: PreferenceKey {
    static var defaultValue = TopVisibleRowProbeFrame(id: "", minY: 0, generation: -1)

    static func reduce(value: inout TopVisibleRowProbeFrame, nextValue: () -> TopVisibleRowProbeFrame) {
        let next = nextValue()
        if !next.id.isEmpty { value = next }
    }
}
