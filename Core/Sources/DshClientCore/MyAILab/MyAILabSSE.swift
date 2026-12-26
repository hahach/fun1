import Foundation

/// 一条 SSE 帧：`event` 为 `event:` 字段（缺省为 nil），`data` 为同一帧内多行 `data:` 以换行拼接。
public struct SSEFrame: Equatable, Sendable {
    public var event: String?
    public var data: String

    public init(event: String? = nil, data: String) {
        self.event = event
        self.data = data
    }
}

/// 增量 SSE 解析器：按行累积，空行分帧，多行 `data:` 以 `\n` 拼接，
/// 忽略注释行（`:` 开头）与未知字段，兼容 CRLF，`finish()` 冲刷末尾未以空行结束的帧。
public struct SSEParser {
    private var lineBytes: [UInt8] = []
    private var eventName: String?
    private var dataLines: [String] = []

    public init() {}

    /// 喂入单个字节；若该字节结束了一帧则返回该帧。
    public mutating func feed(_ byte: UInt8) -> [SSEFrame] {
        if byte == 0x0A {
            let line = String(decoding: lineBytes, as: UTF8.self)
            lineBytes.removeAll(keepingCapacity: true)
            return process(line: line)
        }
        lineBytes.append(byte)
        return []
    }

    /// 喂入一段字节，返回其中已完成的帧。
    public mutating func feed(_ data: Data) -> [SSEFrame] {
        var frames: [SSEFrame] = []
        for byte in data {
            frames.append(contentsOf: feed(byte))
        }
        return frames
    }

    /// 流结束：把尚未以换行结束的最后一行当作完整行处理，并冲刷当前未分帧的数据。
    public mutating func finish() -> [SSEFrame] {
        var frames: [SSEFrame] = []
        if !lineBytes.isEmpty {
            let line = String(decoding: lineBytes, as: UTF8.self)
            lineBytes.removeAll(keepingCapacity: true)
            frames.append(contentsOf: process(line: line))
        }
        if !dataLines.isEmpty {
            frames.append(SSEFrame(event: eventName, data: dataLines.joined(separator: "\n")))
        }
        reset()
        return frames
    }

    /// 一次性解析整段 SSE 文本（供夹具测试）。
    public static func parse(_ text: String) -> [SSEFrame] {
        var parser = SSEParser()
        var frames = parser.feed(Data(text.utf8))
        frames.append(contentsOf: parser.finish())
        return frames
    }

    private mutating func process(line rawLine: String) -> [SSEFrame] {
        var line = rawLine
        if line.hasSuffix("\r") {
            line.removeLast()
        }
        if line.isEmpty {
            guard !dataLines.isEmpty else {
                // 空行仍会重置未成帧的 event 字段。
                eventName = nil
                return []
            }
            let frame = SSEFrame(event: eventName, data: dataLines.joined(separator: "\n"))
            reset()
            return [frame]
        }
        if line.hasPrefix(":") {
            return []
        }
        let field: String
        var value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            let after = line[line.index(after: colon)...]
            value = after.hasPrefix(" ") ? String(after.dropFirst()) : String(after)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event":
            eventName = value
        case "data":
            dataLines.append(value)
        default:
            break
        }
        return []
    }

    private mutating func reset() {
        eventName = nil
        dataLines.removeAll(keepingCapacity: true)
    }
}
