import Foundation

/// dsh 会把模型输出原样存进会话数据；流式截断可能留下未配对的 UTF-16 代理转义
/// （如 `\ud83d`）。浏览器的 JSON.parse 宽容接受，iOS 的 JSONSerialization 会拒绝，
/// 一条坏转义就让整个 session/list / session/page 解析失败。
/// 解析前把未配对代理转义替换成 `\ufffd`，与浏览器口径对齐。
public enum JSONTolerance {
    public static func sanitize(_ data: Data) -> Data {
        // 快路径：没有反斜杠就没有转义（只做一遍字节扫描）。
        guard data.contains(0x5C) else { return data }
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("\\u") else { return data }
        let scalars = Array(text.unicodeScalars)
        var out = String()
        out.reserveCapacity(text.utf8.count)
        var index = 0
        var changed = false

        func hexDigit(_ scalar: Unicode.Scalar) -> UInt16? {
            switch scalar.value {
            case 0x30...0x39: return UInt16(scalar.value - 0x30)
            case 0x41...0x46: return UInt16(scalar.value - 0x41 + 10)
            case 0x61...0x66: return UInt16(scalar.value - 0x61 + 10)
            default: return nil
            }
        }

        func hex4(at start: Int) -> UInt16? {
            guard start >= 0, start + 4 <= scalars.count else { return nil }
            var value: UInt16 = 0
            for offset in 0..<4 {
                guard let digit = hexDigit(scalars[start + offset]) else { return nil }
                value = (value << 4) | digit
            }
            return value
        }

        func appendRange(_ start: Int, count: Int) {
            for offset in 0..<count {
                out.unicodeScalars.append(scalars[start + offset])
            }
        }

        while index < scalars.count {
            let scalar = scalars[index]
            guard scalar.value == 0x5C else {
                out.unicodeScalars.append(scalar)
                index += 1
                continue
            }
            guard index + 1 < scalars.count else {
                out.unicodeScalars.append(scalar)
                index += 1
                continue
            }
            let next = scalars[index + 1]
            if next.value == 0x75, let unit = hex4(at: index + 2) {
                if (0xD800...0xDBFF).contains(unit) {
                    // 高位代理必须紧跟真正的 \uDC00-\uDFFF 转义才算一对。
                    let pairStart = index + 6
                    if pairStart + 6 <= scalars.count,
                       scalars[pairStart].value == 0x5C,
                       scalars[pairStart + 1].value == 0x75,
                       let low = hex4(at: pairStart + 2),
                       (0xDC00...0xDFFF).contains(low) {
                        appendRange(index, count: 12)
                        index += 12
                    } else {
                        out += "\\ufffd"
                        changed = true
                        index += 6
                    }
                } else if (0xDC00...0xDFFF).contains(unit) {
                    out += "\\ufffd"
                    changed = true
                    index += 6
                } else {
                    appendRange(index, count: 6)
                    index += 6
                }
                continue
            }
            // 反斜杠成对扫描：\\ 是字面反斜杠，后续 u 不再被当成转义起点。
            out.unicodeScalars.append(scalar)
            out.unicodeScalars.append(next)
            index += 2
        }
        guard changed else { return data }
        return Data(out.utf8)
    }
}
