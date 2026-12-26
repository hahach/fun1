/// Just enough Markdown.
///
/// Agents write in a narrow dialect: paragraphs, fenced code, bullets, the odd
/// heading, quotes, rules, pipe tables, and inline emphasis. A full CommonMark
/// engine would be a dependency, a build-time cost, and a source of layout
/// surprises for the constructs that actually turn up. This handles those and
/// renders anything else as the literal text, which is the honest failure mode
/// — nothing disappears.
///
/// Tables scroll sideways when they do not fit, because reflowing a table into
/// cards loses the comparison the table was for.
///
/// Inline formatting is `AttributedString`'s Markdown parser, which is in the
/// system and understands bold, italic, inline code, and links.

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Which way a table column is set, taken from the separator row's colons.
enum MarkdownAlignment: Equatable {
    case leading, center, trailing

    var text: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var frame: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

/// One parsed block.
enum MarkdownBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case bullet(items: [String], ordered: Bool)
    case quote(String)
    case code(language: String?, text: String)
    /// A pipe table. Alignments come from the separator row and are worth
    /// keeping: a column of numbers is much easier to compare right-aligned,
    /// and that is most of what an agent puts in a table.
    case table(header: [String], rows: [[String]], alignments: [MarkdownAlignment])
    case rule
}

enum Markdown {
    /// Split a `| a | b |` row into its cells.
    ///
    /// 只认未被反斜杠转义、且不在行内代码 span 里的 `|`；`\|` 还原成字面竖线。
    static func cells(_ line: String) -> [String] {
        let body = line.trimmingCharacters(in: .whitespaces)
        let chars = Array(body)
        var cells: [String] = []
        var current = ""
        var codeTicks: Int?
        var endedWithDelimiter = false
        var index = 0
        while index < chars.count {
            let ch = chars[index]
            if ch == "\\", index + 1 < chars.count {
                let next = chars[index + 1]
                if next == "|" || next == "\\" || next == "`" {
                    current.append(next)
                    endedWithDelimiter = false
                    index += 2
                    continue
                }
            }
            if ch == "`" {
                var run = 1
                while index + run < chars.count, chars[index + run] == "`" { run += 1 }
                if let open = codeTicks {
                    if run == open { codeTicks = nil }
                } else {
                    codeTicks = run
                }
                current.append(String(repeating: "`", count: run))
                endedWithDelimiter = false
                index += run
                continue
            }
            if ch == "|", codeTicks == nil {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                endedWithDelimiter = true
                index += 1
                continue
            }
            current.append(ch)
            endedWithDelimiter = false
            index += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        // 可选的首尾竖线只吞掉它们自己产生的空单元；`|` 单独一行仍留一个空单元。
        if chars.first == "|", cells.first == "", cells.count > 1 {
            cells.removeFirst()
        }
        if endedWithDelimiter, cells.last == "", cells.count > 1 {
            cells.removeLast()
        }
        return cells
    }

    /// Read a separator row, or decide this is not one.
    ///
    /// Returns nil for anything that is not `|---|:--:|`, which is what stops an
    /// ordinary sentence containing a pipe from being promoted to a table.
    static func separator(_ line: String) -> [MarkdownAlignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("|") else { return nil }
        let parts = cells(trimmed)
        guard !parts.isEmpty else { return nil }
        var alignments: [MarkdownAlignment] = []
        for part in parts {
            guard part.contains("-"), part.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
            let left = part.hasPrefix(":"), right = part.hasSuffix(":")
            alignments.append(left && right ? .center : right ? .trailing : .leading)
        }
        return alignments
    }

    /// Split source into blocks. Linear, single pass, with one line of lookahead
    /// for a table's separator row — which is why an unterminated fence swallows
    /// the rest of the text rather than throwing: that is what a half-streamed
    /// code block is.
    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var bullets: [String] = []
        var ordered = false
        var fence: (marker: String, language: String?)?
        var code: [String] = []

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph = []
        }
        func flushBullets() {
            guard !bullets.isEmpty else { return }
            blocks.append(.bullet(items: bullets, ordered: ordered))
            bullets = []
        }
        func flush() {
            flushParagraph()
            flushBullets()
        }

        let lines = source.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let open = fence {
                if trimmed.hasPrefix(open.marker) {
                    blocks.append(.code(language: open.language, text: code.joined(separator: "\n")))
                    code = []
                    fence = nil
                } else {
                    code.append(line)
                }
                continue
            }

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let marker = String(trimmed.prefix(3))
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                fence = (marker, language.isEmpty ? nil : language)
                continue
            }

            if trimmed.isEmpty {
                flush()
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flush()
                blocks.append(.rule)
                continue
            }

            if let heading = heading(trimmed) {
                flush()
                blocks.append(heading)
                continue
            }

            if let item = bullet(trimmed) {
                flushParagraph()
                if !bullets.isEmpty && ordered != item.ordered { flushBullets() }
                ordered = item.ordered
                bullets.append(item.text)
                continue
            }

            if trimmed.hasPrefix("> ") {
                flush()
                blocks.append(.quote(String(trimmed.dropFirst(2))))
                continue
            }

            // A table is the one construct here that cannot be recognised from
            // its first line alone: `| a | b |` is only a header if the *next*
            // line is `|---|---|`. Without that check every pipe-containing
            // sentence would become a one-row table.
            if trimmed.hasPrefix("|"), index < lines.count,
               let alignments = Markdown.separator(lines[index]) {
                flush()
                let header = Markdown.cells(trimmed)
                index += 1
                var rows: [[String]] = []
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix("|") else { break }
                    rows.append(Markdown.cells(next))
                    index += 1
                }
                blocks.append(.table(header: header, rows: rows, alignments: alignments))
                continue
            }

            flushBullets()
            paragraph.append(line)
        }

        if let open = fence {
            // Still streaming, or the author forgot to close it. Either way the
            // text is code and showing it as such beats showing the fence.
            blocks.append(.code(language: open.language, text: code.joined(separator: "\n")))
        }
        flush()
        return blocks
    }

    private static func heading(_ line: String) -> MarkdownBlock? {
        let hashes = line.prefix { $0 == "#" }.count
        guard hashes >= 1, hashes <= 6, line.dropFirst(hashes).hasPrefix(" ") else { return nil }
        return .heading(level: hashes, text: String(line.dropFirst(hashes + 1)))
    }

    private static func bullet(_ line: String) -> (text: String, ordered: Bool)? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            return (String(line.dropFirst(2)), false)
        }
        // "1. " through "999. "
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return (String(rest.dropFirst(2)), true)
    }

    /// Split streaming prose at its last block boundary — the last blank line,
    /// outside any code fence, that already has content after it.
    ///
    /// Everything before that line is settled: `parse` flushes at blank lines,
    /// so no later delta can change how the prefix reads, and a view over it
    /// can be skipped by equality instead of rebuilt. The remainder is the one
    /// block still being written. The blank line itself carries nothing and is
    /// returned with neither half.
    ///
    /// A blank only counts once a later non-blank line exists. The final line
    /// of a stream is the one thing appending can still rewrite — a blank
    /// there may become the first characters of content — and a boundary that
    /// moved back would re-render the very prefix this split protects.
    /// - Parameter source: the full text so far.
    /// - Returns: the settled prefix (possibly empty) and the live tail.
    static func settle(_ source: String) -> (settled: String, live: String) {
        // Ranges into `source` rather than a copy of every line: this runs on
        // every render of a streaming bubble, which can be a few hundred
        // kilobytes, and splitting it into strings cost more than parsing the
        // block that is actually changing.
        let lines = lineRanges(source)
        var fence: String?
        var lastBlank = -1
        var boundary = -1
        for (index, range) in lines.enumerated() {
            let lead = source[contentStart(source, range)..<range.upperBound].unicodeScalars
            if let marker = fence {
                if lead.starts(with: marker.unicodeScalars) { fence = nil }
            } else if lead.isEmpty {
                lastBlank = index
            } else {
                if lastBlank >= 0 { boundary = lastBlank }
                if lead.starts(with: "```".unicodeScalars) || lead.starts(with: "~~~".unicodeScalars) {
                    fence = String(String.UnicodeScalarView(lead.prefix(3)))
                }
            }
        }
        guard boundary > 0 else { return ("", source) }
        // The newline before the blank line and the one after it belong to
        // neither half, exactly as joining the lines on either side would give.
        return (
            String(source[source.startIndex..<lines[boundary - 1].upperBound]),
            String(source[lines[boundary + 1].lowerBound...])
        )
    }

    /// Where a line's content begins, past the whitespace `trimmingCharacters(in:
    /// .whitespaces)` would remove. ASCII first — a space, a tab, or anything
    /// else below 0x80 settles it in a byte comparison — and the Unicode set
    /// only for the rare line that starts with something wider.
    private static func contentStart(_ source: String, _ range: Range<String.Index>) -> String.Index {
        let utf8 = source.utf8
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = utf8[index]
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
                index = utf8.index(after: index)
                continue
            }
            if byte < 0x80 { return index }
            let rest = source[index..<range.upperBound].unicodeScalars
            return rest.firstIndex { !CharacterSet.whitespaces.contains($0) } ?? range.upperBound
        }
        return index
    }

    /// Where each line of `source` lies, split at every `\n` the way
    /// `components(separatedBy:)` splits it — which is how `parse` reads lines,
    /// and the two must agree on where a line ends.
    static func lineRanges(_ source: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        let utf8 = source.utf8
        var start = utf8.startIndex
        var index = utf8.startIndex
        while index != utf8.endIndex {
            if utf8[index] == UInt8(ascii: "\n") {
                ranges.append(start..<index)
                start = utf8.index(after: index)
            }
            index = utf8.index(after: index)
        }
        ranges.append(start..<utf8.endIndex)
        return ranges
    }

    /// Inline emphasis, code, and links, via the system parser. A source string
    /// the parser rejects comes back verbatim.
    static func inline(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
    }
}

// MARK: - Rendering

/// 流式文本的增量切分器。
///
/// 只在源串追加时从上次的末尾继续扫，复用已经定稿的 settled 字符串；
/// 已定稿的内容不变时返回同一个字符串值（MarkdownBlocks 的版本相等闸门 O(1)），
/// 不每个 delta 都复制/重扫整段文本。源串被替换时整体重置。
private final class MarkdownStreamSplitter {
    private struct Boundary {
        let settledEnd: Int
        let liveStart: Int
    }

    private var hasSource = false
    private var lastSource = ""
    private var lineStart = 0
    private var inFence: [Unicode.Scalar]?
    private var lastBlankStart: Int?
    private var lastBlankNewline: Int?
    private var committedBoundary: Boundary?
    private var lineBlank = true
    private var lineLead: [Unicode.Scalar] = []
    private var lastBoundary: Boundary?
    private var settledText = ""
    private var liveText = ""
    private var settledRevision = 0
    private var lastResult: (settled: String, live: String, revision: Int) = ("", "", 0)

    func split(_ source: String) -> (settled: String, live: String, revision: Int) {
        if hasSource, source == lastSource { return lastResult }
        let oldBoundary = lastBoundary
        let oldByteCount = hasSource ? lastSource.utf8.count : 0
        let newByteCount = source.utf8.count
        let appended = hasSource && newByteCount >= oldByteCount && source.hasPrefix(lastSource)
        let previousBoundary = appended ? oldBoundary : nil
        let previousByteCount = appended ? oldByteCount : 0
        if appended {
            feed(source, from: oldByteCount, to: newByteCount)
        } else {
            reset()
            feed(source, from: 0, to: newByteCount)
        }
        let newBoundary = activeBoundary()
        if let boundary = newBoundary {
            if let previous = previousBoundary, boundary.settledEnd >= previous.settledEnd {
                if boundary.settledEnd > previous.settledEnd {
                    settledText += Self.slice(source, from: previous.settledEnd, to: boundary.settledEnd)
                }
            } else {
                settledText = Self.slice(source, from: 0, to: boundary.settledEnd)
            }
            if let previous = previousBoundary, boundary.liveStart == previous.liveStart {
                liveText += Self.slice(source, from: previousByteCount, to: newByteCount)
            } else {
                liveText = Self.slice(source, from: boundary.liveStart, to: newByteCount)
            }
            if previousBoundary?.settledEnd != boundary.settledEnd {
                settledRevision += 1
            }
            lastResult = (settledText, liveText, settledRevision)
        } else {
            if previousBoundary != nil { settledText = "" }
            liveText = ""
            lastResult = ("", source, settledRevision)
        }
        lastBoundary = newBoundary
        lastSource = source
        hasSource = true
        return lastResult
    }

    private func reset() {
        lastSource = ""
        lineStart = 0
        inFence = nil
        lastBlankStart = nil
        lastBlankNewline = nil
        committedBoundary = nil
        lineBlank = true
        lineLead = []
        lastBoundary = nil
        settledText = ""
        liveText = ""
        settledRevision += 1
    }

    private func feed(_ source: String, from start: Int, to end: Int) {
        guard start < end else { return }
        let utf8 = source.utf8
        let suffix: String
        if let decoded = utf8.withContiguousStorageIfAvailable({ buffer -> String in
            String(decoding: buffer[start..<end], as: UTF8.self)
        }) {
            suffix = decoded
        } else {
            suffix = String(decoding: Array(utf8)[start..<end], as: UTF8.self)
        }
        var offset = start
        for scalar in suffix.unicodeScalars {
            if scalar.value == 0x0A {
                completeLine(newlineOffset: offset)
                offset += 1
                lineStart = offset
                lineBlank = true
                lineLead = []
                continue
            }
            if lineBlank {
                if !CharacterSet.whitespaces.contains(scalar) {
                    lineBlank = false
                    if lineLead.count < 3 { lineLead.append(scalar) }
                }
            } else if lineLead.count < 3 {
                lineLead.append(scalar)
            }
            offset += Self.utf8Width(of: scalar)
        }
    }

    private func completeLine(newlineOffset: Int) {
        if let marker = inFence {
            if lineLead.count >= 3,
               lineLead[0] == marker[0], lineLead[1] == marker[1], lineLead[2] == marker[2] {
                inFence = nil
            }
            return
        }
        if lineBlank {
            lastBlankStart = lineStart
            lastBlankNewline = newlineOffset
            return
        }
        if let blank = lastBlankStart, let newline = lastBlankNewline {
            committedBoundary = blank > 0
                ? Boundary(settledEnd: blank - 1, liveStart: newline + 1)
                : nil
        }
        if lineLead.count >= 3 {
            let first = lineLead[0]
            if (first.value == 0x60 || first.value == 0x7E),
               lineLead[1] == first, lineLead[2] == first {
                inFence = [first, first, first]
            }
        }
    }

    private func activeBoundary() -> Boundary? {
        // 仍在代码围栏里：未完成行最多是把围栏关上，不算内容也不算空行。
        if inFence != nil { return committedBoundary }
        if lineBlank { return committedBoundary }
        if let blank = lastBlankStart, let newline = lastBlankNewline {
            return blank > 0 ? Boundary(settledEnd: blank - 1, liveStart: newline + 1) : nil
        }
        return committedBoundary
    }

    private static func utf8Width(of scalar: Unicode.Scalar) -> Int {
        let value = scalar.value
        if value < 0x80 { return 1 }
        if value < 0x800 { return 2 }
        if value < 0x10000 { return 3 }
        return 4
    }

    private static func slice(_ source: String, from start: Int, to end: Int) -> String {
        guard start < end else { return "" }
        let utf8 = source.utf8
        if let decoded = utf8.withContiguousStorageIfAvailable({ buffer -> String in
            String(decoding: buffer[start..<end], as: UTF8.self)
        }) {
            return decoded
        }
        let bytes = Array(utf8)
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }
}

/// A block of agent-written prose.
///
/// Rendered in two halves. A streaming reply re-renders on every delta, and
/// the cost of a rebuild is the whole bubble — hundreds of blocks for a long
/// one, which is enough to starve the main thread of touch events. Only the
/// block still being written can change, so everything before the last block
/// boundary sits behind an equality check that lets SwiftUI skip it wholesale;
/// each delta rebuilds just the tail. Settled text splits the same way, once,
/// and renders identically — the seam spacing is the block spacing.
struct MarkdownText: View {
    let source: String
    var size: CGFloat = 15
    /// 仍在流式输出时才按「已定稿/最后一块」切开；完成态整段渲染，
    /// 否则一个回复会被拆成两个文本视图，选区跨不过那条缝。
    var streaming: Bool = false
    /// 增量切分与已定稿内容复用，跟着视图身份留到下一帧。
    @State private var splitter = MarkdownStreamSplitter()

    var body: some View {
        if streaming {
            let split = splitter.split(source)
            VStack(alignment: .leading, spacing: Metrics.tight) {
                if !split.settled.isEmpty {
                    // 流式内容不进共享缓存（每个 delta 都是新键），靠版本闸门跳过重绘。
                    MarkdownBlocks(source: split.settled, size: size, cache: false, revision: split.revision).equatable()
                }
                if !split.live.isEmpty {
                    MarkdownBlocks(source: split.live, size: size, cache: false)
                }
            }
        } else {
            MarkdownBlocks(source: source, size: size).equatable()
        }
    }
}

/// The parsed-and-drawn half of `MarkdownText`. `Equatable` on its inputs so
/// the settled half short-circuits before parsing anything.
private enum MarkdownBlockGroup {
    case paragraphs([String])
    case other(MarkdownBlock)
}

private struct MarkdownBlocks: View, Equatable {
    /// 相邻段落并成一组：一个文本视图内的选区才能跨段。
    static func groups(_ blocks: [MarkdownBlock]) -> [MarkdownBlockGroup] {
        var out: [MarkdownBlockGroup] = []
        var run: [String] = []
        func flush() {
            if !run.isEmpty { out.append(.paragraphs(run)); run = [] }
        }
        for block in blocks {
            if case .paragraph(let text) = block {
                run.append(text)
            } else {
                flush()
                out.append(.other(block))
            }
        }
        flush()
        return out
    }

    /// 段落原文按空行拼接后再解析一次：既保住行内格式，又不需要拼接 AttributedString。
    static func merged(_ parts: [String]) -> AttributedString {
        MarkdownCache.inline(parts.joined(separator: "\n\n"))
    }

    /// 预热：把这份源在 `body` 里要用到的分块与行内属性串都过一遍缓存。
    ///
    /// 与 `body` 走同一套分组与解析，所以这里填的键就是滚到这一行时真正要读的键。
    static func warm(_ source: String) {
        for group in groups(MarkdownCache.blocks(for: source)) {
            switch group {
            case .paragraphs(let parts):
                _ = merged(parts)
            case .other(.paragraph(let text)), .other(.quote(let text)):
                _ = MarkdownCache.inline(text)
            case .other(.heading(_, let text)):
                _ = MarkdownCache.inline(text)
            case .other(.bullet(let items, _)):
                for item in items { _ = MarkdownCache.inline(item) }
            case .other(.table(let header, let rows, _)):
                for cell in header { _ = MarkdownCache.inline(cell) }
                for row in rows { for cell in row { _ = MarkdownCache.inline(cell) } }
            case .other(.code), .other(.rule):
                break
            }
        }
    }

    let source: String
    let size: CGFloat
    /// 流式半区不进共享缓存，也不跨 delta 留全文键。
    var cache: Bool = true
    /// 流式已定稿半区的内容版本：非 nil 时相等只看版本，不再整串比较。
    var revision: Int? = nil

    static func == (lhs: MarkdownBlocks, rhs: MarkdownBlocks) -> Bool {
        guard lhs.size == rhs.size, lhs.cache == rhs.cache else { return false }
        if let lhsRevision = lhs.revision, let rhsRevision = rhs.revision {
            return lhsRevision == rhsRevision
        }
        return lhs.source == rhs.source
    }

    private var blocks: [MarkdownBlock] {
        cache ? MarkdownCache.blocks(for: source) : Markdown.parse(source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.tight) {
            // Position is the identity within one source: two identical blocks —
            // two `---` rules, which agents write all the time — must stay
            // distinct rows, so a streaming delta updates one block instead of
            // tearing down and rebuilding it.
            ForEach(Array(MarkdownBlocks.groups(blocks).enumerated()), id: \.offset) { _, group in
                switch group {
                case .paragraphs(let parts):
                    // 连续段落合成一个文本视图：选区才能跨段，否则每段各是一个控件。
                    SelectableText(attributed: MarkdownBlocks.merged(parts), fontSize: size)
                case .other(.paragraph(let text)):
                    // 单段落也会走这里（groups 不会产出这种组合，但 switch 要求穷尽）。
                    SelectableText(attributed: MarkdownCache.inline(text), fontSize: size)
                case .other(.heading(let level, let text)):
                    SelectableText(attributed: MarkdownCache.inline(text),
                                   fontSize: size + (level <= 2 ? 4 : 2),
                                   weight: .semibold)
                        .padding(.top, 4)
                case .other(.bullet(let items, let ordered)):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(ordered ? "\(index + 1)." : "•")
                                    .font(.system(size: size))
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: ordered ? 18 : 10, alignment: .trailing)
                                SelectableText(attributed: MarkdownCache.inline(item), fontSize: size)
                            }
                        }
                    }
                case .other(.quote(let text)):
                    HStack(spacing: Metrics.tight) {
                        Rectangle()
                            .fill(Palette.line)
                            .frame(width: 2)
                        SelectableText(attributed: MarkdownCache.inline(text),
                                       fontSize: size,
                                       color: UIColor.secondaryLabel)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case .other(.code(let language, let text)):
                    CodeBlock(language: language, text: text)
                case .other(.table(let header, let rows, let alignments)):
                    MarkdownTable(header: header, rows: rows, alignments: alignments).equatable()
                case .other(.rule):
                    Rectangle().fill(Palette.line).frame(height: 1)
                }
            }
        }
    }
}

/// 预热入口：把一批 Markdown 原文按 `MarkdownBlocks` 的那一套解析走一遍，填满缓存。
///
/// 会话页的行都在 `VStack` 里，但离屏的文本视图还没建，解析要到滚到那一行才第一次跑；
/// 载入完成后在后台把这一步提前做掉，滚过去时读的是缓存。
enum MarkdownWarm {
    /// - Parameter sources: 各行要画的 Markdown 原文，空串跳过。
    /// - Returns: 实际处理的份数。
    @discardableResult
    static func run(_ sources: [String]) -> Int {
        var count = 0
        for source in sources where !source.isEmpty {
            MarkdownBlocks.warm(source)
            count += 1
        }
        return count
    }
}

/// Fenced code. Scrolls sideways rather than wrapping, because wrapped code is
/// harder to read than code you have to push.
///
/// Drawn in slices of `sliceLines` lines, each its own `Text` behind an
/// equality check. One `Text` for the whole block was laid out whole on every
/// change, and an agent writing a file into a block changes it thirty times a
/// second: at 60 KB that layout took about a second, so the screen delivered
/// three frames a second for as long as the file was being written (an upstream
/// stress-test measurement). Sliced, an append re-lays out the last slice and
/// skips the rest. The price is that a selection stays within one slice.
struct CodeBlock: View {
    let language: String?
    let text: String

    /// Lines per separately drawn slice.
    static let sliceLines = 40
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, !language.isEmpty {
                Text(language)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, Metrics.gap)
                    .padding(.top, 7)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                let slices = CodeBlock.slices(text)
                Group {
                    // Most blocks are a few lines; they skip the slicing
                    // machinery, which costs more than it saves at that size.
                    if slices.count == 1 {
                        CodeSlice(text: text)
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(slices.enumerated()), id: \.offset) { _, slice in
                                CodeSlice(text: slice).equatable()
                            }
                        }
                    }
                }
                .padding(Metrics.gap)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous))
        // 代码块在横向滚动里，长按会被滚动手势吃掉，选不中；给一个整块复制的出口。
        .overlay(alignment: .topTrailing) {
            Button(action: copyCode) {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    if copied {
                        Text("已复制")
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(copied ? Palette.good : .secondary)
                .padding(6)
                .background(Palette.surface.opacity(0.92),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(6)
            .accessibilityLabel(copied ? "已复制" : "复制代码")
        }
        .contextMenu {
            Button(action: copyCode) {
                Label("复制代码", systemImage: "doc.on.doc")
            }
        }
    }

    /// 复制按钮的短暂确认：图标换勾并显示「已复制」，1.5 秒后恢复。
    private func copyCode() {
        DshClipboard.copy(text)
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }

    /// Cut `text` into runs of `sliceLines` lines. Lossless: joining the slices
    /// with newlines gives back `text` exactly.
    static func slices(_ text: String) -> [String] {
        let lines = Markdown.lineRanges(text)
        return stride(from: 0, to: lines.count, by: sliceLines).map { start in
            String(text[lines[start].lowerBound..<lines[min(start + sliceLines, lines.count) - 1].upperBound])
        }
    }
}

/// One slice of a `CodeBlock`. Equatable so an unchanged slice is skipped.
private struct CodeSlice: View, Equatable {
    let text: String

    var body: some View {
        Text(text)
            .font(.code(12.5))
            .textSelection(.enabled)
    }
}


/// A pipe table, drawn as one.
///
/// Scrolled sideways rather than reflowed. A table exists so two rows can be
/// compared column by column, and every "responsive" trick that turns rows into
/// stacked cards destroys exactly that. A phone is narrow; the honest answer is
/// to let the table be its own width and move it under the finger.
///
/// The header stays put while the body scrolls with it — they are one grid, so
/// columns cannot drift apart, which is the failure of drawing them separately.
///
/// 布局代价：这张表是竖向滚动里的横向滚动视图，`Grid` 排一次版要给每格量一次理想
/// 尺寸，代价随单元格数线性增长。所以整张表按输入做相等闸门——父视图重算时数据没变
/// 的表不再重建 `Grid`、不再把全部单元格重新量一遍。
private struct MarkdownTable: View, Equatable {
    let header: [String]
    let rows: [[String]]
    let alignments: [MarkdownAlignment]

    /// 建视图那一刻（系统开机计时）：`onAppear` 里减出「从建出来到画上去」的耗时。
    private let bornAt = ProcessInfo.processInfo.systemUptime
    /// 首屏诊断只记一条。
    @State private var loggedLayout = false

    /// 相等只看表数据：`bornAt` 与 `loggedLayout` 是诊断状态，不参与比较。
    static func == (lhs: MarkdownTable, rhs: MarkdownTable) -> Bool {
        lhs.header == rhs.header && lhs.rows == rhs.rows && lhs.alignments == rhs.alignments
    }

    /// 取表头与所有数据行里最宽的列数：比表头宽的行也不能把尾部单元丢掉。
    private var columnCount: Int {
        max(header.count, rows.map(\.count).max() ?? 0)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(0..<columnCount, id: \.self) { column in
                        cellView(column < header.count ? header[column] : "", column: column, header: true)
                    }
                }
                Divider()
                    .gridCellUnsizedAxes(.horizontal)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    GridRow {
                        // Pad short rows rather than dropping them: a ragged
                        // table is still information, and a missing cell should
                        // read as empty rather than shift the columns left.
                        ForEach(0..<columnCount, id: \.self) { column in
                            cellView(column < row.count ? row[column] : "", column: column, header: false)
                        }
                    }
                    if index < rows.count - 1 {
                        Divider().opacity(0.4).gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous))
        // 一张表一条：表格首次上屏的耗时，真机上据此判断卡顿是不是落在这张表的排版上。
        .onAppear {
            guard !loggedLayout else { return }
            loggedLayout = true
            let ms = Int((ProcessInfo.processInfo.systemUptime - bornAt) * 1000)
            Diagnostics.shared.log(.info, "会话页", "表格布局 行=\(rows.count) 列=\(columnCount) 耗时=\(ms)ms")
        }
    }

    /// 单元格不换行，所以不挂 `fixedSize`。
    ///
    /// 横向滚动视图给内容的宽度提议是 nil，`Grid` 因此按各格的理想宽度定列宽，每格
    /// 排到的宽度不小于自己的理想宽度，文字必然是单行。`fixedSize(vertical:)` 在这套
    /// 提议下只是拿另一套提议把同一段文字再量一遍——每次排版每格多一次测量，而量出来
    /// 的高度与不挂时相同。
    private func cellView(_ text: String, column: Int, header: Bool) -> some View {
        let alignment = column < alignments.count ? alignments[column] : .leading
        return Text(MarkdownCache.inline(text))
            .font(.system(size: 14, weight: header ? .semibold : .regular))
            .multilineTextAlignment(alignment.text)
            .frame(minWidth: 44, alignment: alignment.frame)
            .padding(.horizontal, Metrics.gap)
            .padding(.vertical, 7)
    }
}
