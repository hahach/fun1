import Foundation
import DshClientCore

/// 供 App 测试层引用的 SSE 帧类型别名（测试目标不必直接依赖 DshClientCore）。
typealias MyAILabSSEFrame = SSEFrame

/// 生成中的 assistant 行的实时覆盖（来自会话事件总线当前活跃的续流任务）。
struct MyAILabLiveOverride: Equatable, Sendable {
    var text: String
    var reasoning: String
    var attemptId: String
    var turn: Int
    var step: Int
    var startedAfterSeq: Int
}

/// follow 订阅者缓冲的一条总线项：事件项带发布时的 assistant mid，便于和快照对账。
struct MyAILabBufferedItem: Sendable {
    var item: JSONValue
    var mid: Int?
}

/// 快照里正在生成的那条 assistant 消息；用于启动 `GET /api/chat/stream/{mid}` 续流。
struct MyAILabGenerating: Equatable, Sendable {
    var mid: Int
    var turn: Int
    var step: Int
    var attemptId: String
    var text: String
    var reasoning: String
    var startedAfterSeq: Int
    var time: Double
}

/// 快照合成结果：dsh 形状的快照，以及供会话运行时更新的元数据。
struct MyAILabSnapshotResult: Sendable {
    var snapshot: JSONValue
    var nextSeq: Int
    var cursor: Int
    var turnCount: Int
    var midTurns: [Int: Int]
    var lastAssistantMid: Int?
    var messageIds: Set<Int>
    var generating: MyAILabGenerating?
    var usedLiveOverride: Bool
}

struct MyAILabSnapshotOptions: Sendable {
    var maxMessages: Int
    var title: String?
    var selection: JSONValue?
    var overrides: [Int: MyAILabLiveOverride]
    var attemptNumbers: [Int: Int]
    var minAsOfSeq: Int
    var rpcOverrides: [Int: String]
    var focusMid: Int?

    init(maxMessages: Int = 25,
         title: String? = nil,
         selection: JSONValue? = nil,
         overrides: [Int: MyAILabLiveOverride] = [:],
         attemptNumbers: [Int: Int] = [:],
         minAsOfSeq: Int = 0,
         rpcOverrides: [Int: String] = [:],
         focusMid: Int? = nil) {
        self.maxMessages = maxMessages
        self.title = title
        self.selection = selection
        self.overrides = overrides
        self.attemptNumbers = attemptNumbers
        self.minAsOfSeq = minAsOfSeq
        self.rpcOverrides = rpcOverrides
        self.focusMid = focusMid
    }
}

/// 一张图片在 dsh user/message image 块里的引用信息。
struct MyAILabImageRef: Equatable, Sendable {
    var id: String
    var mediaType: String
    var bytes: Int?
    var width: Int?
    var height: Int?
    var name: String?

    init(id: String, mediaType: String, bytes: Int? = nil, width: Int? = nil, height: Int? = nil, name: String? = nil) {
        self.id = id
        self.mediaType = mediaType
        self.bytes = bytes
        self.width = width
        self.height = height
        self.name = name
    }
}

/// myAILab → dsh 形状的纯语义函数（无网络、无状态）。
enum MyAILabSemantics {
    // MARK: - 事件／帧构造

    /// 把一条 JSON 事件包成 SSE 帧（供测试与内部夹具使用）。
    static func sseFrame(_ data: JSONValue) -> SSEFrame {
        let encoded = (try? JSONEncoder().encode(data)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return SSEFrame(event: data["type"]?.stringValue, data: encoded)
    }

    /// 用 Core 的 SSEParser 一次性解析整段 SSE 文本。
    static func parseSSE(_ text: String) -> [SSEFrame] {
        SSEParser.parse(text)
    }

    static func eventItem(type: String, seq: Int, time: Double, data: JSONValue) -> JSONValue {
        .object([
            "type": .string("event"),
            "event": .object([
                "type": .string(type),
                "seq": .number(Double(seq)),
                "time": .number(time),
                "data": data
            ])
        ])
    }

    static func imageBlock(_ image: MyAILabImageRef) -> JSONValue {
        var attachment: [String: JSONValue] = [
            "attachmentId": .string(image.id),
            "mediaType": .string(image.mediaType)
        ]
        if let bytes = image.bytes { attachment["bytes"] = .number(Double(bytes)) }
        if let width = image.width { attachment["width"] = .number(Double(width)) }
        if let height = image.height { attachment["height"] = .number(Double(height)) }
        if let name = image.name { attachment["name"] = .string(name) }
        return .object(["type": .string("image"), "attachment": .object(attachment)])
    }

    static func userContentBlocks(text: String, images: [MyAILabImageRef]) -> [JSONValue] {
        var blocks: [JSONValue] = []
        if !text.isEmpty { blocks.append(.object(["type": .string("text"), "text": .string(text)])) }
        for image in images { blocks.append(imageBlock(image)) }
        return blocks
    }

    static func assistantContentBlocks(text: String, reasoning: String) -> [JSONValue] {
        var blocks: [JSONValue] = []
        if !reasoning.isEmpty { blocks.append(.object(["type": .string("reasoning"), "text": .string(reasoning)])) }
        if !text.isEmpty { blocks.append(.object(["type": .string("text"), "text": .string(text)])) }
        return blocks
    }

    /// 一条实时 user/message 事件。DSH 的 user/message data 是消息本体（role/content/source/id
    /// 在顶层），不是 assistant/message 那种 data.message；turn 作为 myAILab 额外字段保留。
    static func userMessageEvent(seq: Int, turn: Int, messageId: String?, text: String,
                                 images: [MyAILabImageRef], rpcId: String?, time: Double) -> JSONValue {
        var message: [String: JSONValue] = [
            "role": .string("user"),
            "content": .array(userContentBlocks(text: text, images: images)),
            "source": .object(dropping: [
                "kind": .string("user"),
                "rpcId": rpcId.map(JSONValue.string)
            ])
        ]
        if let messageId { message["id"] = .string(messageId) }
        message["turn"] = .number(Double(turn))
        return eventItem(type: "user/message", seq: seq, time: time, data: .object(message))
    }

    // MARK: - 会话列表

    static func sessionListRow(_ row: JSONValue) -> JSONValue? {
        guard let id = row["id"]?.stringValue else { return nil }
        let updatedAt = parseTimestampMillis(row["updated_at"]?.stringValue) ?? 0
        let running = row["generating"]?.boolValue ?? false
        let blank = (row["message_count"]?.intValue ?? 0) == 0
        var values: [String: JSONValue] = [:]
        if let title = row["title"]?.stringValue { values["title"] = .string(title) }
        if row["title_pending"]?.boolValue == true { values["titlePending"] = .bool(true) }
        return .object([
            "sessionId": .string(id),
            "updatedAt": .number(updatedAt),
            "running": .bool(running),
            "blank": .bool(blank),
            "projections": .object(["values": .object(values)])
        ])
    }

    static func sessionList(_ conversations: JSONValue) -> JSONValue {
        let rows = conversations.arrayValue ?? conversations["items"]?.arrayValue ?? []
        return .object(["items": .array(rows.compactMap(sessionListRow))])
    }

    // MARK: - 模型目录

    static func isLLMProvider(_ provider: JSONValue) -> Bool {
        // 服务端 /api/providers 的 has_key／is_ollama 是 SQLite 的 0/1 整数，
        // 不是 JSON bool（D1 §8.3 的 true 只是示意）。两种形态都收，否则全部
        // 供应商会被滤掉，模型目录变成空的。本地 Ollama 可以无 key，也要保留。
        let hasKey = provider["has_key"]?.boolValue == true || provider["has_key"]?.intValue == 1
        let isOllama = provider["is_ollama"]?.boolValue == true || provider["is_ollama"]?.intValue == 1
        guard hasKey || isOllama else { return false }
        if let types = provider["types"]?.arrayValue {
            return types.contains { $0.stringValue == "llm" }
        }
        return provider["kind"]?.stringValue == "llm"
    }

    static func isChatModel(_ model: JSONValue) -> Bool {
        // 服务端模型 enabled 目前是 SQLite 的 0/1 整数；与供应商字段同口径，bool 也收。
        let enabled = model["enabled"]?.boolValue == true || model["enabled"]?.intValue == 1
        guard enabled else { return false }
        let type = model["type"]?.stringValue ?? ""
        return type == "chat" || type == "multimodal"
    }

    /// 按 D2 §2.5 拼 `models/catalog`：`{default, groups, failures, routableProviders}`。
    static func catalog(providers: [JSONValue], modelsByProvider: [String: JSONValue],
                        defaultSelection: JSONValue? = nil,
                        failures: [JSONValue] = []) -> JSONValue {
        var groups: [JSONValue] = []
        var routable: [String] = []
        var firstModel: (provider: String, model: String)?
        var available: Set<String> = []

        for provider in providers where isLLMProvider(provider) {
            guard let pid = provider["id"]?.stringValue else { continue }
            routable.append(pid)
            let name = provider["name"]?.stringValue ?? pid
            let rows = modelsByProvider[pid]?["models"]?.arrayValue ?? []
            var models: [JSONValue] = []
            for row in rows where isChatModel(row) {
                guard let modelId = row["id"]?.stringValue else { continue }
                available.insert(modelId)
                if firstModel == nil { firstModel = (pid, modelId) }
                models.append(.object(["id": .string(modelId), "name": .string(modelId)]))
            }
            groups.append(.object([
                "id": .string(pid),
                "name": .string(name),
                "models": .array(models)
            ]))
        }

        var selected: JSONValue? = nil
        if let defaultSelection,
           let provider = defaultSelection["provider"]?.stringValue,
           let model = defaultSelection["model"]?.stringValue,
           available.contains(model),
           routable.contains(provider) {
            selected = .object(["provider": .string(provider), "model": .string(model)])
        } else if let firstModel {
            selected = .object(["provider": .string(firstModel.provider), "model": .string(firstModel.model)])
        }

        var result: [String: JSONValue] = [
            "groups": .array(groups),
            "failures": .array(failures),
            "routableProviders": .array(routable.map(JSONValue.string))
        ]
        if let selected { result["default"] = selected }
        return .object(result)
    }

    // MARK: - 投影

    static func modelSelectionValue(_ selection: JSONValue?) -> JSONValue? {
        guard let selection, selection["provider"] != nil, selection["model"] != nil else { return nil }
        return .object(["next": selection, "lastUsed": selection])
    }

    static func projections(asOfSeq: Int, title: String?, selection: JSONValue?) -> JSONValue {
        var values: [String: JSONValue] = [:]
        if let title { values["title"] = .string(title) }
        if let value = modelSelectionValue(selection) { values["modelSelection"] = value }
        return .object([
            "asOfSeq": .number(Double(max(asOfSeq, 0))),
            "values": .object(values)
        ])
    }

    // MARK: - 提问面

    static func ready(clientId: String) -> JSONValue {
        .object(["type": .string("ready"), "clientId": .string(clientId)])
    }

    static func questionCancel(_ eventId: String) -> JSONValue {
        .object(["type": .string("cancel"), "eventId": .string(eventId)])
    }

    /// 把同轮 `tool_call.arguments.questions[]` 映射成 `$events` 的 waterfall。
    static func questionWaterfall(conversationId: String, callId: String, arguments: String) -> JSONValue? {
        guard let data = arguments.data(using: .utf8),
              let parsed = try? JSONValue(data: data),
              let questions = parsed["questions"]?.arrayValue,
              !questions.isEmpty else { return nil }
        var mapped: [JSONValue] = []
        for item in questions {
            guard var fields = item.objectValue else { continue }
            if let multi = fields["multi_select"] {
                fields["multiSelect"] = multi
                fields.removeValue(forKey: "multi_select")
            }
            if fields["multiSelect"] == nil { fields["multiSelect"] = .bool(false) }
            fields.removeValue(forKey: "intent")
            mapped.append(.object(fields))
        }
        guard !mapped.isEmpty else { return nil }
        return .object([
            "type": .string("waterfall"),
            "event": .string("user-questions/request"),
            "eventId": .string(callId),
            "agentId": .string(conversationId),
            "request": .object(["questions": .array(mapped)])
        ])
    }

    // MARK: - 终态映射

    static func turnEndReason(status: String?, errorMessage: String?) -> JSONValue {
        switch status ?? "done" {
        case "done":
            return .object(["kind": .string("completed")])
        case "stopped":
            return .object(["kind": .string("cancelled")])
        case "incomplete":
            return .object(["kind": .string("incomplete")])
        case "error", "timeout":
            let message = errorMessage?.isEmpty == false ? errorMessage! : "生成失败"
            return .object([
                "kind": .string("failed"),
                "error": .object(["message": .string(message)])
            ])
        default:
            return .object(["kind": .string("completed")])
        }
    }

    static func mapUsage(_ usage: JSONValue?) -> JSONValue? {
        guard let usage, usage.objectValue != nil else { return nil }
        let input = usage["prompt_tokens"]?.doubleValue
        let output = usage["completion_tokens"]?.doubleValue
        guard input != nil || output != nil else { return nil }
        var result: [String: JSONValue] = [:]
        if let input { result["inputTokens"] = .number(input) }
        if let output { result["outputTokens"] = .number(output) }
        return .object(result)
    }

    // MARK: - 时间与截断

    static func parseTimestampMillis(_ text: String?) -> Double? {
        guard let text, !text.isEmpty else { return nil }
        let formats = [
            "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX",
            "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
            "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date.timeIntervalSince1970 * 1000 }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date.timeIntervalSince1970 * 1000 }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date.timeIntervalSince1970 * 1000 }
        return nil
    }

    /// D2 §1.5 的订阅前截断：按 Unicode 码点截到服务端已推送字符数（0 合法）。
    static func truncateCodePoints(_ text: String, to count: Int) -> String {
        guard count > 0 else { return "" }
        let scalars = text.unicodeScalars
        if scalars.count <= count { return text }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars.prefix(count))
        return String(view)
    }

    static func truncatedSuffix(output: String) -> String {
        output.isEmpty ? "（已截断）" : "\n（已截断）"
    }

    // MARK: - 快照／翻页

    static func snapshot(messages: [JSONValue], toolCalls: [JSONValue],
                         options: MyAILabSnapshotOptions) -> MyAILabSnapshotResult {
        let history = buildHistory(messages: messages, toolCalls: toolCalls, options: options)
        let total = history.blocks.count
        let limit = options.maxMessages
        let start: Int
        if limit > 0, total > limit { start = total - limit } else { start = 0 }
        let selected: [Block]
        if start < history.blocks.count {
            selected = Array(history.blocks[start...])
        } else {
            selected = []
        }
        let records: [JSONValue] = selected.flatMap { $0.events }
        let cursor = records.last?.path("event", "seq")?.intValue ?? -1
        let hasMore = start > 0

        var generating = history.generating
        if let active = history.activeAssistantBlockIndex, active < start { generating = nil }
        let usedOverride = generating != nil && history.usedLiveOverride

        var values: [String: JSONValue] = [:]
        if let title = options.title { values["title"] = .string(title) }
        if let selection = modelSelectionValue(options.selection) { values["modelSelection"] = selection }
        let asOfSeq = max(cursor, options.minAsOfSeq, 0)

        var assistantStream: [String: JSONValue] = ["revision": .number(0)]
        if let generating {
            assistantStream["activeAttempt"] = .object([
                "attemptId": .string(generating.attemptId),
                "turn": .number(Double(generating.turn)),
                "step": .number(Double(generating.step)),
                "stream": .array(activeAttemptStreamRecords(
                    text: generating.text,
                    reasoning: generating.reasoning,
                    time: generating.time
                )),
                "startedAfterSeq": .number(Double(generating.startedAfterSeq))
            ])
        }

        let snapshot: JSONValue = .object([
            "type": .string("snapshot"),
            "cursor": .number(Double(cursor)),
            "records": .array(records),
            "hasMore": .bool(hasMore),
            "projections": .object([
                "asOfSeq": .number(Double(asOfSeq)),
                "values": .object(values)
            ]),
            "assistantStream": .object(assistantStream)
        ])
        return MyAILabSnapshotResult(
            snapshot: snapshot,
            nextSeq: history.nextSeq,
            cursor: cursor,
            turnCount: history.turnCount,
            midTurns: history.midTurns,
            lastAssistantMid: history.lastAssistantMid,
            messageIds: history.messageIds,
            generating: generating,
            usedLiveOverride: usedOverride
        )
    }

    /// `session/events`：用全量消息与工具卡按 `beforeSeq` 切片，seq 与快照同源；
    /// 响应带 dsh 0.4 的 `cursor`（本次读到的日志切口）。
    static func page(messages: [JSONValue], toolCalls: [JSONValue],
                     throughSeq: Int?, beforeSeq: Int?, maxMessages: Int) -> JSONValue {
        guard let beforeSeq else {
            return .object([
                "records": .array([]),
                "hasMore": .bool(false),
                "cursor": .number(Double(throughSeq ?? -1))
            ])
        }
        let history = buildHistory(messages: messages, toolCalls: toolCalls,
                                   options: MyAILabSnapshotOptions(maxMessages: 0))
        // 以消息块为单位翻页：不能把一条 assistant/message 与它的工具卡切开，
        // 否则老人页只有 tool/result 没有 tool/call（或反过来），卡片永远停在进行中。
        let filtered = history.blocks.filter { block in
            guard let firstSeq = block.events.first?.path("event", "seq")?.intValue,
                  let lastSeq = block.events.last?.path("event", "seq")?.intValue else { return false }
            guard lastSeq < beforeSeq else { return false }
            if let throughSeq, firstSeq > throughSeq { return false }
            return true
        }
        let limit = maxMessages > 0 ? maxMessages : filtered.count
        let selected = filtered.count > limit ? Array(filtered.suffix(limit)) : filtered
        let records = selected.flatMap { $0.events }
        let hasMore = filtered.count > limit
        let logEnd = history.blocks.last?.events.last?.path("event", "seq")?.intValue ?? -1
        let cursor = throughSeq ?? logEnd
        return .object([
            "records": .array(records),
            "hasMore": .bool(hasMore),
            "cursor": .number(Double(cursor))
        ])
    }
}

// MARK: - 历史事件构造

extension MyAILabSemantics {
    private struct Row {
        var index: Int
        var id: Int?
        var role: String
        var content: String
        var reasoning: String
        var status: String?
        var streamOffset: Int?
        var createdAt: Double
        var attachments: [JSONValue]
        var turn: Int
    }

    private struct ToolItem {
        var callId: String
        var name: String
        var arguments: String
        var output: String?
        var hasOutput: Bool
        var truncated: Bool
        var messageId: Int?
        var createdAt: Double
        var seq: Int
        var order: Int
    }

    private struct Descriptor {
        var type: String
        var time: Double
        var data: JSONValue
        var isActiveTurnStart = false
        var isActiveUserMessage = false
    }

    private struct Block {
        var rowIndex: Int
        var events: [JSONValue]
    }

    private struct HistoryBuild {
        var blocks: [Block]
        var nextSeq: Int
        var turnCount: Int
        var midTurns: [Int: Int]
        var lastAssistantMid: Int?
        var messageIds: Set<Int>
        var generating: MyAILabGenerating?
        var usedLiveOverride: Bool
        var activeAssistantBlockIndex: Int?
    }

    private static func buildHistory(messages: [JSONValue], toolCalls: [JSONValue],
                                     options: MyAILabSnapshotOptions) -> HistoryBuild {
        var rows: [Row] = []
        var allMessageIds: Set<Int> = []
        var turn = 0
        for (index, raw) in messages.enumerated() {
            if let id = raw["id"]?.intValue { allMessageIds.insert(id) }
            guard let role = raw["role"]?.stringValue, role == "user" || role == "assistant" else { continue }
            if role == "user" { turn += 1 }
            let rowTurn = role == "user" ? turn : max(1, turn)
            rows.append(Row(
                index: index,
                id: raw["id"]?.intValue,
                role: role,
                content: raw["content"]?.stringValue ?? "",
                reasoning: raw["reasoning"]?.stringValue ?? "",
                status: raw["status"]?.stringValue,
                streamOffset: raw["stream_offset"]?.intValue,
                createdAt: parseTimestampMillis(raw["created_at"]?.stringValue) ?? 0,
                attachments: raw["attachments"]?.arrayValue ?? [],
                turn: rowTurn
            ))
        }

        var activeAssistantRow: Row? = nil
        if let focusMid = options.focusMid {
            activeAssistantRow = rows.last { $0.role == "assistant" && $0.id == focusMid }
        } else {
            for row in rows where row.role == "assistant" && row.status == "generating" {
                activeAssistantRow = row
            }
        }
        var activeUserRow: Row? = nil
        if let active = activeAssistantRow {
            activeUserRow = rows.last { $0.role == "user" && $0.index < active.index && $0.turn == active.turn }
        }

        let activeOverride: MyAILabLiveOverride? = {
            guard let active = activeAssistantRow, let id = active.id else { return nil }
            return options.overrides[id]
        }()
        let activeTurn = activeOverride?.turn ?? activeAssistantRow?.turn ?? 0
        let activeStep = activeOverride?.step ?? 1

        // 工具卡挂到 assistant：优先 message_id，null／对不上时按 created_at 推断。
        let assistantRows = rows.filter { $0.role == "assistant" }
        var toolsByRow: [Int: [ToolItem]] = [:]
        var tools: [ToolItem] = []
        for (order, raw) in toolCalls.enumerated() {
            guard let callId = raw["call_id"]?.stringValue else { continue }
            let created = parseTimestampMillis(raw["created_at"]?.stringValue) ?? 0
            let messageId = raw["message_id"]?.intValue
            let outputValue = raw["output"]
            let item = ToolItem(
                callId: callId,
                name: raw["name"]?.stringValue ?? "tool",
                arguments: raw["arguments"]?.stringValue ?? "null",
                output: outputValue?.stringValue ?? "",
                hasOutput: outputValue?.stringValue != nil,
                truncated: raw["truncated"]?.boolValue ?? false,
                messageId: messageId,
                createdAt: created,
                seq: raw["seq"]?.intValue ?? 0,
                order: order
            )
            tools.append(item)
        }
        tools.sort { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.order < rhs.order
        }
        for tool in tools {
            var target: Row? = nil
            if let messageId = tool.messageId {
                target = assistantRows.first { $0.id == messageId }
            }
            if target == nil {
                if tool.createdAt > 0 {
                    let preceding = assistantRows.filter { $0.createdAt > 0 && $0.createdAt <= tool.createdAt }
                        .max { $0.createdAt < $1.createdAt }
                    if let preceding {
                        target = preceding
                    } else {
                        target = assistantRows.filter { $0.createdAt > tool.createdAt }
                            .min { $0.createdAt < $1.createdAt }
                    }
                }
                if target == nil { target = assistantRows.last }
            }
            guard let target else { continue }
            toolsByRow[target.index, default: []].append(tool)
        }

        var blocks: [Block] = []
        var activeAssistantBlockIndex: Int? = nil
        var generating: MyAILabGenerating? = nil
        var midTurns: [Int: Int] = [:]
        var lastAssistantMid: Int? = nil
        var usedLiveOverride = false
        var activeTurnStartSeq: Int? = nil
        var activeUserMessageSeq: Int? = nil
        var nextSeq = 0

        for row in rows {
            var descriptors: [Descriptor] = []
            let isActiveAssistant = activeAssistantRow?.index == row.index
            let isActiveUser = activeUserRow?.index == row.index
            let rowTime = row.createdAt

            if isActiveAssistant {
                descriptors.append(Descriptor(
                    type: "turn/start",
                    time: rowTime,
                    data: .object(["turn": .number(Double(activeTurn))]),
                    isActiveTurnStart: true
                ))
            }

            if row.role == "user" {
                var images: [MyAILabImageRef] = []
                for attachment in row.attachments {
                    guard let id = attachment["id"]?.stringValue else { continue }
                    images.append(MyAILabImageRef(
                        id: id,
                        mediaType: attachment["mime"]?.stringValue ?? "image/png",
                        bytes: attachment["byte_size"]?.intValue ?? attachment["bytes"]?.intValue,
                        width: attachment["width"]?.intValue,
                        height: attachment["height"]?.intValue,
                        name: attachment["filename"]?.stringValue ?? attachment["name"]?.stringValue
                    ))
                }
                var source: [String: JSONValue] = ["kind": .string("user")]
                if let id = row.id, let rpc = options.rpcOverrides[id] { source["rpcId"] = .string(rpc) }
                var message: [String: JSONValue] = [
                    "role": .string("user"),
                    "content": .array(userContentBlocks(text: row.content, images: images)),
                    "source": .object(source)
                ]
                if let id = row.id { message["id"] = .string("m\(id)") }
                message["turn"] = .number(Double(row.turn))
                descriptors.append(Descriptor(
                    type: "user/message",
                    time: rowTime,
                    data: .object(message),
                    isActiveUserMessage: isActiveUser
                ))
            }

            if row.role == "assistant" {
                for tool in toolsByRow[row.index] ?? [] {
                    let time = tool.createdAt > 0 ? tool.createdAt : rowTime
                    descriptors.append(Descriptor(
                        type: "tool/call",
                        time: time,
                        data: .object([
                            "callId": .string(tool.callId),
                            "name": .string(tool.name),
                            "arguments": .string(tool.arguments)
                        ])
                    ))
                    if tool.hasOutput {
                        let output = tool.output ?? ""
                        let text = output + (tool.truncated ? truncatedSuffix(output: output) : "")
                        descriptors.append(Descriptor(
                            type: "tool/result",
                            time: time,
                            data: .object([
                                "message": .object([
                                    "source": .object(["callId": .string(tool.callId)]),
                                    "content": .array([
                                        .object(["type": .string("text"), "text": .string(text)])
                                    ])
                                ])
                            ])
                        ))
                    }
                }

                var text = row.content
                var reasoning = row.reasoning
                var messageTurn = row.turn
                var messageStep = 1
                if isActiveAssistant {
                    if let override = activeOverride {
                        text = override.text
                        reasoning = override.reasoning
                        messageTurn = override.turn
                        messageStep = override.step
                        usedLiveOverride = true
                    } else if let offset = row.streamOffset {
                        text = truncateCodePoints(text, to: offset)
                    }
                }
                let content = assistantContentBlocks(text: text, reasoning: reasoning)
                // 生成中的行不落成完整气泡：它的正文由 assistantStream.activeAttempt.stream 续上，
                // 由 Conversation.resume 建一个未完成气泡，随后 chunk 帧继续往里写（D2 §1.5/§2.4）。
                if !isActiveAssistant, row.status != "generating", !content.isEmpty {
                    var message: [String: JSONValue] = [
                        "role": .string("assistant"),
                        "content": .array(content)
                    ]
                    if let id = row.id { message["id"] = .string("m\(id)") }
                    descriptors.append(Descriptor(
                        type: "assistant/message",
                        time: rowTime,
                        data: .object([
                            "turn": .number(Double(messageTurn)),
                            "step": .number(Double(messageStep)),
                            "message": .object(message)
                        ])
                    ))
                }
                if let id = row.id {
                    midTurns[id] = messageTurn
                    lastAssistantMid = id
                }
            }

            var events: [JSONValue] = []
            for descriptor in descriptors {
                let seq = nextSeq
                nextSeq += 1
                events.append(eventItem(type: descriptor.type, seq: seq, time: descriptor.time, data: descriptor.data))
                if descriptor.isActiveTurnStart { activeTurnStartSeq = seq }
                if descriptor.isActiveUserMessage { activeUserMessageSeq = seq }
            }
            if isActiveAssistant { activeAssistantBlockIndex = blocks.count }
            blocks.append(Block(rowIndex: row.index, events: events))
        }

        if let active = activeAssistantRow, let id = active.id {
            let attemptNumber = options.attemptNumbers[id] ?? 1
            let attemptId = activeOverride?.attemptId ?? "m\(id):\(attemptNumber)"
            let startedAfter = activeOverride?.startedAfterSeq ?? activeUserMessageSeq ?? activeTurnStartSeq ?? 0
            let activeText: String
            if let override = activeOverride {
                activeText = override.text
            } else if let offset = active.streamOffset {
                activeText = truncateCodePoints(active.content, to: offset)
            } else {
                activeText = active.content
            }
            generating = MyAILabGenerating(
                mid: id,
                turn: activeTurn,
                step: activeStep,
                attemptId: attemptId,
                text: activeText,
                reasoning: activeOverride?.reasoning ?? active.reasoning,
                startedAfterSeq: startedAfter,
                time: active.createdAt
            )
        }

        return HistoryBuild(
            blocks: blocks,
            nextSeq: nextSeq,
            turnCount: turn,
            midTurns: midTurns,
            lastAssistantMid: lastAssistantMid,
            messageIds: allMessageIds,
            generating: generating,
            usedLiveOverride: usedLiveOverride,
            activeAssistantBlockIndex: activeAssistantBlockIndex
        )
    }

    private static func activeAttemptStreamRecords(text: String, reasoning: String, time: Double) -> [JSONValue] {
        var records: [JSONValue] = []
        if !reasoning.isEmpty {
            records.append(.object([
                "type": .string("reasoning-chunks"),
                "time0": .number(time),
                "index": .number(0),
                "dt": .array([]),
                "texts": .array([.string(reasoning)])
            ]))
        }
        if !text.isEmpty {
            records.append(.object([
                "type": .string("text-chunks"),
                "time0": .number(time),
                "index": .number(1),
                "dt": .array([]),
                "texts": .array([.string(text)])
            ]))
        }
        return records
    }
}

// MARK: - follow 缓冲对账

extension MyAILabSemantics {
    /// 快照到达后，对订阅期间缓冲的总线项做一次对账。
    ///
    /// 不变量：订阅者先看到快照（历史权威），再看到“快照没有覆盖”的实时项；
    /// 这些项里的事件 seq 从快照的 nextSeq 起重新编号，因此不会被
    /// Conversation.seen 静默丢掉。已经被快照覆盖的 user/message、
    /// assistant/message、turn/start、assistant/attempt、工具卡与
    /// assistant-stream 帧直接丢弃；对快照里仍在生成的 attempt，若任务在
    /// 订阅之后才启动（订阅时没有 live override），缓冲 chunk 会去掉快照
    /// activeAttempt 已种下的正文前缀，避免重复。
    static func reconcileBuffered(_ buffered: [MyAILabBufferedItem],
                                  snapshot: MyAILabSnapshotResult,
                                  overrides: [Int: MyAILabLiveOverride]) -> (snapshot: JSONValue, items: [JSONValue], nextSeq: Int) {
        let records = snapshot.snapshot["records"]?.arrayValue ?? []
        var userMessages: [(rpcId: String?, turn: Int, signature: String, seq: Int)] = []
        var userSeqByTurn: [Int: Int] = [:]
        var turnStartSeqByTurn: [Int: Int] = [:]
        var assistantSeqById: [String: Int] = [:]
        var assistantSeqByStep: [String: Int] = [:]
        var toolCallSeq: [String: Int] = [:]
        var toolResultSeq: [String: Int] = [:]
        for record in records {
            guard let event = record["event"] else { continue }
            let type = event["type"]?.stringValue ?? ""
            let seq = event["seq"]?.intValue ?? 0
            let data = event["data"] ?? .emptyObject
            switch type {
            case "user/message":
                let turn = data["turn"]?.intValue ?? 0
                // DSH 形状：data 即 user 消息本体（id/content/source 在顶层）。
                let message = data
                let rpcId = message.path("source", "rpcId")?.stringValue
                userMessages.append((rpcId, turn, messageSignature(message), seq))
                if userSeqByTurn[turn] == nil { userSeqByTurn[turn] = seq }
            case "turn/start":
                let turn = data["turn"]?.intValue ?? 0
                if turnStartSeqByTurn[turn] == nil { turnStartSeqByTurn[turn] = seq }
            case "assistant/message":
                let message = data["message"] ?? .emptyObject
                if let id = message["id"]?.stringValue { assistantSeqById[id] = seq }
                let turn = data["turn"]?.intValue ?? 0
                let step = data["step"]?.intValue ?? 0
                assistantSeqByStep["\(turn).\(step)"] = seq
            case "tool/call":
                if let callId = data["callId"]?.stringValue { toolCallSeq[callId] = seq }
            case "tool/result":
                if let callId = data.path("message", "source", "callId")?.stringValue { toolResultSeq[callId] = seq }
            default:
                break
            }
        }

        var bufferedTextByAttempt: [String: String] = [:]
        var bufferedReasoningByAttempt: [String: String] = [:]
        for bufferedItem in buffered {
            guard bufferedItem.item["type"]?.stringValue == "assistant-stream",
                  let frame = bufferedItem.item["frame"],
                  frame["type"]?.stringValue == "chunk",
                  let attemptId = frame["attemptId"]?.stringValue,
                  let chunk = frame["chunk"] else { continue }
            let text = chunk["text"]?.stringValue ?? ""
            switch chunk["type"]?.stringValue {
            case "text-delta":
                bufferedTextByAttempt[attemptId, default: ""] += text
            case "reasoning-delta":
                bufferedReasoningByAttempt[attemptId, default: ""] += text
            default:
                break
            }
        }

        var stripText: [String: String] = [:]
        var stripReasoning: [String: String] = [:]
        if let generating = snapshot.generating, overrides[generating.mid] == nil {
            if !generating.text.isEmpty,
               scalarHasPrefix(bufferedTextByAttempt[generating.attemptId] ?? "", generating.text) {
                stripText[generating.attemptId] = generating.text
            }
            if !generating.reasoning.isEmpty,
               scalarHasPrefix(bufferedReasoningByAttempt[generating.attemptId] ?? "", generating.reasoning) {
                stripReasoning[generating.attemptId] = generating.reasoning
            }
        }

        enum Decision {
            case drop
            case keepEvent(Int)
            case keepFrame
            case keepOther
        }
        var decisions: [Decision] = []
        var seqMap: [Int: Int] = [:]
        var rpcIdsBySeq: [Int: String] = [:]
        var nextSeq = snapshot.nextSeq

        for (index, bufferedItem) in buffered.enumerated() {
            let item = bufferedItem.item
            if item["type"]?.stringValue == "event", let event = item["event"] {
                let type = event["type"]?.stringValue ?? ""
                let data = event["data"] ?? .emptyObject
                let oldSeq = event["seq"]?.intValue ?? 0
                var drop = false
                var mappedSeq: Int? = nil
                switch type {
                case "user/message":
                    let message = data
                    let turn = data["turn"]?.intValue ?? 0
                    let rpcId = message.path("source", "rpcId")?.stringValue
                    let signature = messageSignature(message)
                    if let rpcId, !rpcId.isEmpty,
                       let match = userMessages.first(where: { $0.rpcId == rpcId }) {
                        drop = true
                        mappedSeq = match.seq
                    } else if let match = userMessages.first(where: { $0.turn == turn && $0.signature == signature }) {
                        drop = true
                        mappedSeq = match.seq
                    } else if turn > 0, turn <= snapshot.turnCount, userSeqByTurn[turn] == nil {
                        // 快照的尾页没有这条 user 消息（窗口截断）：缓冲里的旧事件不再补发。
                        drop = true
                        mappedSeq = userSeqByTurn[turn]
                    }
                case "assistant/message":
                    let message = data["message"] ?? .emptyObject
                    let messageId = message["id"]?.stringValue ?? ""
                    let turn = data["turn"]?.intValue ?? 0
                    let step = data["step"]?.intValue ?? 0
                    let key = "\(turn).\(step)"
                    let mid = bufferedItem.mid ?? midFromIdentifier(messageId)
                    if let mid, snapshot.messageIds.contains(mid), snapshot.generating?.mid != mid {
                        drop = true
                        mappedSeq = assistantSeqById[messageId] ?? assistantSeqByStep[key]
                    } else if let seq = assistantSeqById[messageId] {
                        drop = true
                        mappedSeq = seq
                    } else if let seq = assistantSeqByStep[key] {
                        drop = true
                        mappedSeq = seq
                    }
                case "turn/start":
                    let turn = data["turn"]?.intValue ?? 0
                    if let seq = turnStartSeqByTurn[turn] {
                        drop = true
                        mappedSeq = seq
                    } else if turn > 0, turn <= snapshot.turnCount,
                              snapshot.midTurns.values.contains(turn) {
                        // 快照里这一轮已经有落定回答；缓冲的 turn/start 属于旧事件。
                        drop = true
                    }
                case "assistant/attempt":
                    let turn = data["turn"]?.intValue ?? 0
                    let step = data["step"]?.intValue ?? 0
                    let key = "\(turn).\(step)"
                    if let mid = bufferedItem.mid, snapshot.messageIds.contains(mid), snapshot.generating?.mid != mid {
                        drop = true
                    } else if assistantSeqByStep[key] != nil {
                        drop = true
                    } else if let generating = snapshot.generating, generating.turn == turn, generating.step == step {
                        if let endAttempt = nextEndAttemptId(buffered, after: index), endAttempt != generating.attemptId {
                            drop = true
                        }
                    }
                case "tool/call":
                    if let callId = data["callId"]?.stringValue, let seq = toolCallSeq[callId] {
                        drop = true
                        mappedSeq = seq
                    }
                case "tool/result":
                    if let callId = data.path("message", "source", "callId")?.stringValue, let seq = toolResultSeq[callId] {
                        drop = true
                        mappedSeq = seq
                    }
                default:
                    break
                }
                if drop {
                    if let mappedSeq {
                        seqMap[oldSeq] = mappedSeq
                        if type == "user/message",
                           let rpcId = data.path("source", "rpcId")?.stringValue,
                           !rpcId.isEmpty {
                            // 快照里的同一条 user 消息补上 rpcId，乐观气泡才能被撤掉。
                            rpcIdsBySeq[mappedSeq] = rpcId
                        }
                    }
                    decisions.append(.drop)
                } else {
                    seqMap[oldSeq] = nextSeq
                    decisions.append(.keepEvent(nextSeq))
                    nextSeq += 1
                }
                continue
            }
            if item["type"]?.stringValue == "assistant-stream", let frame = item["frame"] {
                let frameType = frame["type"]?.stringValue ?? ""
                let attemptId = frame["attemptId"]?.stringValue ?? ""
                let mid = bufferedItem.mid ?? midFromIdentifier(attemptId)
                var drop = false
                if let mid {
                    if let generating = snapshot.generating, generating.mid == mid {
                        if attemptId != generating.attemptId {
                            drop = true
                        } else if frameType == "start" {
                            drop = true
                        }
                    } else if snapshot.messageIds.contains(mid) {
                        drop = true
                    }
                }
                decisions.append(drop ? .drop : .keepFrame)
                continue
            }
            decisions.append(.keepOther)
        }

        var remainingText = stripText
        var remainingReasoning = stripReasoning
        var output: [JSONValue] = []
        for (index, bufferedItem) in buffered.enumerated() {
            let item = bufferedItem.item
            switch decisions[index] {
            case .drop:
                continue
            case .keepEvent(let seq):
                output.append(replacingEventSeq(item, seq: seq))
            case .keepFrame:
                guard var frame = item["frame"]?.objectValue else {
                    output.append(item)
                    continue
                }
                let frameType = frame["type"]?.stringValue ?? ""
                if frameType == "chunk", let attemptId = frame["attemptId"]?.stringValue,
                   var chunk = frame["chunk"]?.objectValue {
                    let kind = chunk["type"]?.stringValue ?? ""
                    if kind == "text-delta" || kind == "reasoning-delta" {
                        let text = chunk["text"]?.stringValue ?? ""
                        var stripped = text
                        if kind == "text-delta", let remaining = remainingText[attemptId], !remaining.isEmpty {
                            let result = stripScalarPrefix(remaining, from: text)
                            stripped = result.text
                            remainingText[attemptId] = result.remaining
                        } else if kind == "reasoning-delta", let remaining = remainingReasoning[attemptId], !remaining.isEmpty {
                            let result = stripScalarPrefix(remaining, from: text)
                            stripped = result.text
                            remainingReasoning[attemptId] = result.remaining
                        }
                        if stripped.isEmpty { continue }
                        chunk["text"] = .string(stripped)
                        frame["chunk"] = .object(chunk)
                    }
                } else if frameType == "start" {
                    if let old = frame["startedAfterSeq"]?.intValue {
                        if let mapped = seqMap[old] {
                            frame["startedAfterSeq"] = .number(Double(mapped))
                        } else if let turn = frame["turn"]?.intValue, let snap = userSeqByTurn[turn] {
                            frame["startedAfterSeq"] = .number(Double(snap))
                        }
                    }
                } else if frameType == "end", var outcome = frame["outcome"]?.objectValue {
                    if let old = outcome["seq"]?.intValue, let mapped = seqMap[old] {
                        outcome["seq"] = .number(Double(mapped))
                        frame["outcome"] = .object(outcome)
                    }
                }
                var root = item.objectValue ?? [:]
                root["frame"] = .object(frame)
                output.append(.object(root))
            case .keepOther:
                output.append(item)
            }
        }
        let finalSnapshot = rpcIdsBySeq.isEmpty
            ? snapshot.snapshot
            : patchingSnapshot(snapshot.snapshot, rpcIdsBySeq: rpcIdsBySeq)
        return (finalSnapshot, output, nextSeq)
    }

    private static func patchingSnapshot(_ snapshot: JSONValue, rpcIdsBySeq: [Int: String]) -> JSONValue {
        guard var root = snapshot.objectValue, var records = root["records"]?.arrayValue else { return snapshot }
        for index in records.indices {
            guard var record = records[index].objectValue,
                  var event = record["event"]?.objectValue,
                  let rpcId = rpcIdsBySeq[event["seq"]?.intValue ?? -1],
                  event["type"]?.stringValue == "user/message" else { continue }
            var data = event["data"]?.objectValue ?? [:]
            var source = data["source"]?.objectValue ?? [:]
            source["rpcId"] = .string(rpcId)
            data["source"] = .object(source)
            event["data"] = .object(data)
            record["event"] = .object(event)
            records[index] = .object(record)
        }
        root["records"] = .array(records)
        return .object(root)
    }

    private static func messageSignature(_ message: JSONValue) -> String {
        let blocks = message["content"]?.arrayValue ?? []
        var parts: [String] = []
        for block in blocks {
            switch block["type"]?.stringValue {
            case "text":
                let text = (block["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                parts.append("t:" + text)
            case "image":
                parts.append("i:" + (block["attachment"]?["attachmentId"]?.stringValue ?? ""))
            default:
                break
            }
        }
        return parts.joined(separator: "\u{1f}")
    }

    private static func midFromIdentifier(_ value: String) -> Int? {
        guard value.hasPrefix("m") else { return nil }
        let digits = value.dropFirst().prefix { $0.isNumber }
        return digits.isEmpty ? nil : Int(digits)
    }

    private static func nextEndAttemptId(_ buffered: [MyAILabBufferedItem], after index: Int) -> String? {
        let limit = min(buffered.count, index + 4)
        var cursor = index + 1
        while cursor < limit {
            let item = buffered[cursor].item
            if item["type"]?.stringValue == "assistant-stream", let frame = item["frame"] {
                if frame["type"]?.stringValue == "end" { return frame["attemptId"]?.stringValue }
            } else if item["type"]?.stringValue == "event", item["event"]?["type"]?.stringValue == "turn/end" {
                break
            }
            cursor += 1
        }
        return nil
    }

    private static func replacingEventSeq(_ item: JSONValue, seq: Int) -> JSONValue {
        guard var root = item.objectValue, var event = root["event"]?.objectValue else { return item }
        event["seq"] = .number(Double(seq))
        root["event"] = .object(event)
        return .object(root)
    }

    private static func scalarHasPrefix(_ text: String, _ prefix: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        let wanted = Array(prefix.unicodeScalars)
        guard scalars.count >= wanted.count else { return false }
        return Array(scalars.prefix(wanted.count)) == wanted
    }

    private static func stripScalarPrefix(_ prefix: String, from text: String) -> (text: String, remaining: String) {
        let p = Array(prefix.unicodeScalars)
        let t = Array(text.unicodeScalars)
        if t.count >= p.count, Array(t.prefix(p.count)) == p {
            return (scalarString(t.dropFirst(p.count)), "")
        }
        if p.count >= t.count, Array(p.prefix(t.count)) == t {
            return ("", scalarString(p.dropFirst(t.count)))
        }
        return (text, "")
    }

    private static func scalarString<S: Sequence>(_ scalars: S) -> String where S.Element == UnicodeScalar {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
}
