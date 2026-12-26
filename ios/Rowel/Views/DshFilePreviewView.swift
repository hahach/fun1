import SwiftUI
import Foundation
import UIKit
import DshClientCore

/// 文件预览：走隧道里的 `GET /api/file?path=<绝对路径>`。
///
/// 对话里点 md 里的文件链接时用它——不必为了看一眼文件去开 web UI。
struct DshFilePreviewView: View {
    let transport: any RowelTransport
    let path: String

    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var image: UIImage?
    @State private var errorText: String?
    @State private var loading = true
    @State private var copied = false

    /// 预览上限：文本/Markdown 超过 1 MiB 解析会卡主线程，图片超过 8 MiB 解码峰值过高。
    private static let maxTextBytes = 1 * 1024 * 1024
    private static let maxImageBytes = 8 * 1024 * 1024

    private enum FileKind {
        case image, text, unsupported
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "tif", "tiff", "ico"
    ]

    private static let textExtensions: Set<String> = [
        "md", "markdown", "mdx", "txt", "text", "log", "json", "jsonl", "yaml", "yml",
        "toml", "xml", "csv", "tsv", "ini", "conf", "cfg", "sh", "bash", "zsh", "fish",
        "py", "rb", "js", "jsx", "ts", "tsx", "swift", "c", "h", "cc", "cpp", "hpp",
        "m", "mm", "java", "kt", "kts", "go", "rs", "php", "html", "htm", "css", "scss",
        "less", "sql", "gradle", "properties", "plist", "gitignore", "editorconfig"
    ]

    var body: some View {
        NavigationStack {
            Group {
                if transport.sshSession == nil {
                    Text("此连接不支持文件预览")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding()
                } else if let image {
                    ScrollView {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .padding()
                    }
                } else if let text {
                    ScrollView {
                        if isMarkdown {
                            // md 文件与回复正文同一个渲染器；其余文本保持等宽原文。
                            MarkdownText(source: text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        } else {
                            Text(text)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                    }
                } else if let errorText {
                    Text(errorText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .padding()
                } else if loading {
                    ProgressView("读取文件…")
                }
            }
            .navigationTitle((path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        DshClipboard.copy(text ?? path)
                        copied = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copied = false
                        }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel(copied ? "已复制" : "复制文件内容")
                    .disabled(text == nil)
                }
            }
            .task { await load() }
        }
    }

    private var isMarkdown: Bool {
        ["md", "markdown", "mdx"].contains((path as NSString).pathExtension.lowercased())
    }

    private func load() async {
        loading = true
        errorText = nil
        text = nil
        image = nil
        defer { loading = false }
        guard let session = transport.sshSession else {
            errorText = "此连接不支持文件预览"
            return
        }
        var components = URLComponents(url: session.baseURL.appendingPathComponent("api/file"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "path", value: path)]
        guard let url = components?.url else { return }
        let httpSession = URLSession(configuration: .ephemeral)
        var headMime = ""
        // 先 HEAD 看长度/类型，超限或二进制文件不下载正文；HEAD 不受支持时退回 GET 再判。
        do {
            let (_, head) = try await httpSession.data(for: makeRequest(url: url, method: "HEAD", session: session))
            if let http = head as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) {
                    headMime = (http.mimeType ?? "").lowercased()
                    let kind = fileKind(for: path, mime: headMime)
                    switch kind {
                    case .unsupported:
                        errorText = unsupportedMessage(mime: headMime)
                        return
                    case .image, .text:
                        let limit = kind == .image ? Self.maxImageBytes : Self.maxTextBytes
                        if head.expectedContentLength > Int64(limit) {
                            errorText = "文件过大（上限 \(limit / (1024 * 1024)) MiB）"
                            return
                        }
                    }
                } else if http.statusCode != 405 {
                    errorText = "HTTP \(http.statusCode)"
                    return
                }
            }
        } catch {
            // 预检失败不挡 GET：旧服务器或代理可能不支持 HEAD，GET 响应再兜底。
        }
        do {
            let (data, response) = try await httpSession.data(for: makeRequest(url: url, method: "GET", session: session))
            guard !Task.isCancelled else { return }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                errorText = "HTTP \(status)"
                return
            }
            let mime = (http?.mimeType ?? headMime).lowercased()
            let kind = fileKind(for: path, mime: mime)
            switch kind {
            case .unsupported:
                errorText = unsupportedMessage(mime: mime)
                return
            case .image:
                guard data.count <= Self.maxImageBytes else {
                    errorText = "文件过大（上限 \(Self.maxImageBytes / (1024 * 1024)) MiB）"
                    return
                }
                let decoded = await Task.detached(priority: .userInitiated) { UIImage(data: data) }.value
                guard !Task.isCancelled else { return }
                guard let decoded else {
                    errorText = "无法解码图片"
                    return
                }
                image = decoded
            case .text:
                guard data.count <= Self.maxTextBytes else {
                    errorText = "文件过大（上限 \(Self.maxTextBytes / (1024 * 1024)) MiB）"
                    return
                }
                let decoded = await Task.detached(priority: .userInitiated) {
                    String(data: data, encoding: .utf8)
                }.value
                guard !Task.isCancelled else { return }
                guard let decoded else {
                    errorText = "不是 UTF-8 文本"
                    return
                }
                text = decoded
            }
            Diagnostics.shared.log(.info, "文件", "读取成功 \(path)（\(data.count) 字节）")
        } catch {
            if Task.isCancelled { return }
            errorText = DshBoard.message(error)
            Diagnostics.shared.log(.fail, "文件", DshBoard.message(error))
        }
    }

    private func makeRequest(url: URL, method: String, session: DshSession) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        let credentials = session.credentials
        request.setValue("\(credentials.cookieName)=\(credentials.cookieValue)", forHTTPHeaderField: "Cookie")
        request.timeoutInterval = 30
        return request
    }

    private func fileKind(for path: String, mime: String) -> FileKind {
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("text/")
            || mime == "application/json" || mime == "application/xml"
            || mime == "application/javascript"
            || mime.hasSuffix("+json") || mime.hasSuffix("+xml") {
            return .text
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if Self.imageExtensions.contains(ext) { return .image }
        if Self.textExtensions.contains(ext) { return .text }
        return .unsupported
    }

    private func unsupportedMessage(mime: String) -> String {
        mime.isEmpty ? "不支持预览此类型" : "不支持预览此类型（\(mime)）"
    }
}
