import Foundation
import DshClientCore

/// myAILab 幂等判重命中（409 对象型 `detail`）：调用方据此接管，不得当失败。
struct MyAILabDuplicateError: Error, Equatable, Sendable {
    let endpoint: String
    let messageId: Int
    let state: String
}

/// myAILab HTTP/SSE 客户端抽象。生产实现是 `MyAILabHTTPClient`，测试可注入假实现。
protocol MyAILabHTTP: Sendable {
    /// 规范化后的 `host:port`，供界面显示与缓存键使用。
    var host: String { get }

    /// 按 D1 §1 查状态并登录；成功后 Cookie 已存入 profile。
    func connect() async throws

    /// 一次 JSON 调用（2xx 返回解析后的 JSON；空响应体返回空对象）。
    func json(_ method: String, _ path: String, query: [URLQueryItem], body: JSONValue?) async throws -> JSONValue

    /// 一次 SSE 调用。非 2xx 在返回流之前抛错；409 对象型 duplicate 抛 `MyAILabDuplicateError`。
    func sse(_ method: String, _ path: String, body: JSONValue?) async throws -> AsyncThrowingStream<SSEFrame, Error>

    /// 上传一张图片（`POST /api/chat/attachments`，multipart 字段名 `file`）。
    func upload(filename: String, mime: String, data: Data) async throws -> JSONValue

    /// 取二进制响应（附件回读）。
    func raw(_ path: String) async throws -> (data: Data, contentType: String?)

    /// 提交提问回答；200 与 409（already_answered／closed）都原样返回响应体。
    func answer(callId: String, body: JSONValue) async throws -> JSONValue
}

/// myAILab 的真实 HTTP/SSE 客户端。
///
/// - 基址 `http://<host>:<port>`，全部接口在 `/api` 下（D1 §0.1）。
/// - 手动携带 `Cookie: myailab_session=…`，关闭 URLSession 的自动 Cookie 存储，
///   避免系统 Cookie 罐与 profile 各存一份。
/// - 业务端点 401 且 `detail == "未登录"` 时重登一次并重放一次（D1 §1.6）。
/// - SSE 用 `URLSession.bytes(for:)` 逐行读取，交给 Core 的 `SSEParser` 分帧。
final class MyAILabHTTPClient: MyAILabHTTP, @unchecked Sendable {
    let host: String
    let normalizedBaseURL: String

    private let profileStore: MyAILabProfileStore
    private let password: String?
    private let session: URLSession

    private let lock = NSLock()
    private var cookie: String?
    private var authRequired: Bool?
    private var loadedProfile = false

    /// 登录单飞：并发 401 自愈只跑一次登录。
    private let loginLock = NSLock()
    private var loginTask: Task<Void, Error>?

    init(baseURL: String, password: String?, profileStore: MyAILabProfileStore) {
        let normalized = Self.normalizeBaseURL(baseURL)
        self.normalizedBaseURL = normalized
        self.host = Self.hostString(normalized)
        self.profileStore = profileStore
        self.password = password

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 提问等待期服务端每 10 秒发心跳，300 秒足够覆盖长静默；SSE 不设短超时。
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    // MARK: - 地址规范化

    /// 去首尾空白、缺 scheme 补 `http://`、去尾部斜杠（与连接页同一口径）。
    static func normalizeBaseURL(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// `host:port`（IPv6 加方括号）；解析不出时退回规范化地址。
    static func hostString(_ normalized: String) -> String {
        guard let components = URLComponents(string: normalized), let rawHost = components.host, !rawHost.isEmpty else {
            return normalized
        }
        let hostPart = rawHost.contains(":") ? "[\(rawHost)]" : rawHost
        if let port = components.port { return "\(hostPart):\(port)" }
        return hostPart
    }

    /// 路径段转义（会话 id／call_id／附件 id 用）。
    static func encodePathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - 连接与登录

    func connect() async throws {
        loadProfileIfNeeded()
        let (data, response) = try await sendRaw("GET", "/api/auth/status", bodyData: nil, contentType: nil)
        guard (200..<300).contains(response.statusCode) else {
            try throwIfError(response.statusCode, data)
            return
        }
        let value = try JSONValue(data: data)
        let required = value["auth_required"]?.boolValue ?? false
        let authenticated = value["authenticated"]?.boolValue ?? false
        setAuthRequired(required)
        if !required {
            // 开放模式：后续请求不带 Cookie 也可；仍记住服务地址，并清掉同地址的旧 Cookie。
            setCookie(nil)
            persistOpenProfile()
            return
        }
        if authenticated {
            persistProfileIfNeeded()
            return
        }
        guard let password, !password.isEmpty else {
            throw CallError(code: "unauthorized", message: "需要访问口令")
        }
        try await loginSingleFlight()
    }

    private func loadProfileIfNeeded() {
        lock.lock()
        if loadedProfile { lock.unlock(); return }
        loadedProfile = true
        lock.unlock()

        let loaded: MyAILabProfile?
        if let value = try? profileStore.load() {
            loaded = value
        } else {
            loaded = nil
        }
        guard let profile = loaded else { return }
        guard Self.normalizeBaseURL(profile.baseURL) == normalizedBaseURL else { return }
        lock.lock()
        cookie = profile.cookie.isEmpty ? nil : profile.cookie
        lock.unlock()
    }

    /// 开放模式是否要写档案：地址变了，或同地址还留着旧 Cookie。
    static func openModeNeedsSave(existingBaseURL: String?, existingCookie: String?,
                                  normalizedBaseURL: String) -> Bool {
        guard let existingBaseURL else { return true }
        if normalizeBaseURL(existingBaseURL) != normalizedBaseURL { return true }
        return !(existingCookie ?? "").isEmpty
    }

    /// 开放模式没有会话 Cookie：写 {baseURL, cookie:""}，不保存口令。
    private func persistOpenProfile() {
        let existing: MyAILabProfile?
        if let loaded = try? profileStore.load() {
            existing = loaded
        } else {
            existing = nil
        }
        guard Self.openModeNeedsSave(
            existingBaseURL: existing?.baseURL,
            existingCookie: existing?.cookie,
            normalizedBaseURL: normalizedBaseURL
        ) else { return }
        saveProfile(cookie: "")
    }

    private func persistProfileIfNeeded() {
        guard let current = currentCookie(), !current.isEmpty else { return }
        let existing: MyAILabProfile?
        if let loaded = try? profileStore.load() {
            existing = loaded
        } else {
            existing = nil
        }
        if let existing, Self.normalizeBaseURL(existing.baseURL) == normalizedBaseURL, existing.cookie == current {
            return
        }
        saveProfile(cookie: current)
    }

    private func saveProfile(cookie: String) {
        let profile = MyAILabProfile(baseURL: normalizedBaseURL, cookie: cookie, updatedAt: Date())
        // 写盘失败不影响本次连接：Cookie 仍在内存里；下次连接会再次尝试保存。
        try? profileStore.save(profile)
    }

    private func loginSingleFlight() async throws {
        loginLock.lock()
        if let task = loginTask {
            loginLock.unlock()
            try await task.value
            return
        }
        guard canReloginLocked() else {
            loginLock.unlock()
            throw CallError(code: "unauthorized", message: "需要访问口令")
        }
        let task = Task { try await self.performLogin() }
        loginTask = task
        loginLock.unlock()
        defer {
            loginLock.lock()
            loginTask = nil
            loginLock.unlock()
        }
        try await task.value
    }

    /// 401 自愈：只有失败请求用的仍是当前 Cookie 时才真去登录，否则说明别的请求已经换过 Cookie。
    private func reauthenticate(failedCookie: String?) async throws {
        loginLock.lock()
        if currentCookie() != failedCookie {
            loginLock.unlock()
            return
        }
        if let task = loginTask {
            loginLock.unlock()
            try await task.value
            return
        }
        guard canReloginLocked() else {
            loginLock.unlock()
            throw CallError(code: "unauthorized", message: "未登录")
        }
        let task = Task { try await self.performLogin() }
        loginTask = task
        loginLock.unlock()
        defer {
            loginLock.lock()
            loginTask = nil
            loginLock.unlock()
        }
        try await task.value
    }

    private func performLogin() async throws {
        guard let password, !password.isEmpty else {
            throw CallError(code: "unauthorized", message: "需要访问口令")
        }
        let body = try JSONEncoder().encode(JSONValue.object(["password": .string(password)]))
        let (data, response) = try await sendRaw("POST", "/api/auth/login", bodyData: body, contentType: "application/json")
        switch response.statusCode {
        case 200..<300:
            guard let token = Self.sessionCookie(from: response), !token.isEmpty else {
                throw CallError(code: "internal", message: "myAILab 登录未返回会话 Cookie")
            }
            setCookie(token)
            setAuthRequired(true)
            saveProfile(cookie: token)
        case 409:
            // 未设置口令，当前为开放模式：视为已登录态，后续请求可直接重放（D1 §1.6）。
            setAuthRequired(false)
            setCookie(nil)
            persistOpenProfile()
        case 401:
            throw CallError(code: "unauthorized", message: Self.detailString(data) ?? "口令错误")
        default:
            try throwIfError(response.statusCode, data)
        }
    }

    /// 从 `Set-Cookie` 里取 `myailab_session` 的值（只存值，不存整行属性）。
    static func sessionCookie(from response: HTTPURLResponse) -> String? {
        var candidates: [String] = []
        if let header = response.value(forHTTPHeaderField: "Set-Cookie") { candidates.append(header) }
        for (key, value) in response.allHeaderFields {
            guard let key = key as? String, key.lowercased() == "set-cookie", let value = value as? String else { continue }
            if !candidates.contains(value) { candidates.append(value) }
        }
        for candidate in candidates {
            guard let range = candidate.range(of: "myailab_session=") else { continue }
            let rest = candidate[range.upperBound...]
            if rest.hasPrefix("\"") {
                let after = rest.dropFirst()
                if let end = after.firstIndex(of: "\"") { return String(after[..<end]) }
            }
            let token = rest.prefix { $0 != ";" && $0 != "," && !$0.isWhitespace }
            return String(token)
        }
        return nil
    }

    // MARK: - JSON 调用

    func json(_ method: String, _ path: String, query: [URLQueryItem], body: JSONValue?) async throws -> JSONValue {
        let bodyData = try body.map { try JSONEncoder().encode($0) }
        let (data, _) = try await sendWithRetry(
            method,
            path,
            query: query,
            bodyData: bodyData,
            contentType: body == nil ? nil : "application/json",
            accept: "application/json"
        )
        if data.isEmpty { return .emptyObject }
        do {
            return try JSONValue(data: data)
        } catch {
            throw CallError(code: "internal", message: "myAILab 响应不是合法 JSON")
        }
    }

    // MARK: - 上传／回读／回答

    func upload(filename: String, mime: String, data: Data) async throws -> JSONValue {
        let boundary = "----myailab-\(UUID().uuidString)"
        let safeName = filename.replacingOccurrences(of: "\"", with: "_")
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mime)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let (responseData, _) = try await sendWithRetry(
            "POST",
            "/api/chat/attachments",
            bodyData: body,
            contentType: "multipart/form-data; boundary=\(boundary)",
            accept: "application/json"
        )
        if responseData.isEmpty { return .emptyObject }
        return try JSONValue(data: responseData)
    }

    func raw(_ path: String) async throws -> (data: Data, contentType: String?) {
        let (data, response) = try await sendWithRetry("GET", path, accept: "*/*")
        return (data, response.value(forHTTPHeaderField: "Content-Type"))
    }

    func answer(callId: String, body: JSONValue) async throws -> JSONValue {
        let bodyData = try JSONEncoder().encode(body)
        let path = "/api/chat/questions/\(Self.encodePathSegment(callId))/answer"
        let (data, _) = try await sendWithRetry(
            "POST",
            path,
            bodyData: bodyData,
            contentType: "application/json",
            accept: "application/json",
            acceptStatuses: [409]
        )
        if data.isEmpty { return .emptyObject }
        return try JSONValue(data: data)
    }

    // MARK: - SSE

    func sse(_ method: String, _ path: String, body: JSONValue?) async throws -> AsyncThrowingStream<SSEFrame, Error> {
        let bodyData = try body.map { try JSONEncoder().encode($0) }
        return try await sseWithRetry(
            method,
            path,
            bodyData: bodyData,
            contentType: body == nil ? nil : "application/json",
            attempt: 0
        )
    }

    private func sseWithRetry(
        _ method: String,
        _ path: String,
        bodyData: Data?,
        contentType: String?,
        attempt: Int
    ) async throws -> AsyncThrowingStream<SSEFrame, Error> {
        let cookieUsed = currentCookie()
        let request = try makeRequest(
            method,
            path,
            query: [],
            bodyData: bodyData,
            contentType: contentType,
            accept: "text/event-stream",
            cookie: cookieUsed
        )
        let opened = try await openBytes(request)
        let bytes = opened.0
        let response = opened.1
        guard let http = response as? HTTPURLResponse else {
            throw CallError(code: "internal", message: "myAILab 响应不是 HTTP")
        }
        if http.statusCode == 401, attempt == 0, canRelogin() {
            let data = try await collect(bytes, limit: 64 * 1024)
            if Self.detailString(data) == "未登录" {
                try await reauthenticate(failedCookie: cookieUsed)
                return try await sseWithRetry(method, path, bodyData: bodyData, contentType: contentType, attempt: 1)
            }
            try throwIfError(http.statusCode, data)
        }
        guard (200..<300).contains(http.statusCode) else {
            let data = try await collect(bytes, limit: 64 * 1024)
            try throwIfError(http.statusCode, data)
            throw CallError(code: "internal", message: "myAILab 返回 HTTP \(http.statusCode)")
        }
        return Self.frameStream(bytes)
    }

    /// 把 `URLSession.AsyncBytes` 逐行喂给 Core 的 `SSEParser`，转成帧流。
    private static func frameStream(_ bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<SSEFrame, Error> {
        AsyncThrowingStream<SSEFrame, Error>(bufferingPolicy: .unbounded) { continuation in
            let task = Task {
                var parser = SSEParser()
                do {
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        for frame in parser.feed(Data((line + "\n").utf8)) {
                            continuation.yield(frame)
                        }
                    }
                    if !Task.isCancelled {
                        for frame in parser.finish() { continuation.yield(frame) }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: Self.mapURLError(error))
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func collect(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> Data {
        var data = Data()
        data.reserveCapacity(min(limit, 4096))
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit { break }
            }
        } catch {
            throw Self.mapURLError(error)
        }
        return data
    }

    // MARK: - 请求构造与响应判定

    private func sendWithRetry(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        bodyData: Data? = nil,
        contentType: String? = nil,
        accept: String = "application/json",
        acceptStatuses: Set<Int> = []
    ) async throws -> (Data, HTTPURLResponse) {
        let cookieUsed = currentCookie()
        let request = try makeRequest(
            method,
            path,
            query: query,
            bodyData: bodyData,
            contentType: contentType,
            accept: accept,
            cookie: cookieUsed
        )
        let (data, response) = try await perform(request)

        if response.statusCode == 401, !acceptStatuses.contains(401), canRelogin(),
           Self.detailString(data) == "未登录" {
            try await reauthenticate(failedCookie: cookieUsed)
            let retryRequest = try makeRequest(
                method,
                path,
                query: query,
                bodyData: bodyData,
                contentType: contentType,
                accept: accept,
                cookie: currentCookie()
            )
            let (retryData, retryResponse) = try await perform(retryRequest)
            if acceptStatuses.contains(retryResponse.statusCode) { return (retryData, retryResponse) }
            try throwIfError(retryResponse.statusCode, retryData)
            return (retryData, retryResponse)
        }

        if acceptStatuses.contains(response.statusCode) { return (data, response) }
        try throwIfError(response.statusCode, data)
        return (data, response)
    }

    private func sendRaw(
        _ method: String,
        _ path: String,
        bodyData: Data?,
        contentType: String?,
        accept: String = "application/json"
    ) async throws -> (Data, HTTPURLResponse) {
        let request = try makeRequest(
            method,
            path,
            query: [],
            bodyData: bodyData,
            contentType: contentType,
            accept: accept,
            cookie: currentCookie()
        )
        return try await perform(request)
    }

    private func makeRequest(
        _ method: String,
        _ path: String,
        query: [URLQueryItem],
        bodyData: Data?,
        contentType: String?,
        accept: String,
        cookie: String?
    ) throws -> URLRequest {
        let fullPath = path.hasPrefix("/") ? path : "/" + path
        guard var components = URLComponents(string: normalizedBaseURL + fullPath) else {
            throw CallError(code: "internal", message: "myAILab 服务地址无效")
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw CallError(code: "internal", message: "myAILab 服务地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 300
        request.httpBody = bodyData
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let cookie, !cookie.isEmpty {
            request.setValue("myailab_session=\(cookie)", forHTTPHeaderField: "Cookie")
        }
        return request
    }

    private func openBytes(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        do {
            return try await session.bytes(for: request)
        } catch {
            throw Self.mapURLError(error)
        }
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw CallError(code: "internal", message: "myAILab 响应不是 HTTP")
            }
            return (data, http)
        } catch {
            throw Self.mapURLError(error)
        }
    }

    private func throwIfError(_ status: Int, _ data: Data) throws {
        guard !(200..<300).contains(status) else { return }
        let value = try? JSONValue(data: data)
        let detail = value?["detail"]
        if status == 409, let object = detail?.objectValue, object["code"]?.stringValue == "duplicate" {
            throw MyAILabDuplicateError(
                endpoint: object["endpoint"]?.stringValue ?? "",
                messageId: object["message_id"]?.intValue ?? 0,
                state: object["state"]?.stringValue ?? ""
            )
        }
        throw CallError(
            code: Self.errorCode(status: status),
            message: Self.errorMessage(detail: detail, status: status, data: data),
            details: detail ?? .null
        )
    }

    static func detailString(_ data: Data) -> String? {
        guard let value = try? JSONValue(data: data) else { return nil }
        return value["detail"]?.stringValue
    }

    private static func errorMessage(detail: JSONValue?, status: Int, data: Data) -> String {
        if let text = detail?.stringValue, !text.isEmpty { return text }
        if let object = detail?.objectValue {
            if let message = object["message"]?.stringValue, !message.isEmpty { return message }
            if let code = object["code"]?.stringValue, !code.isEmpty { return code }
        }
        if detail?.arrayValue != nil { return "myAILab 请求格式错误（HTTP \(status)）" }
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty, text.count <= 300, !text.hasPrefix("<") {
            return text
        }
        return "myAILab 返回 HTTP \(status)"
    }

    private static func errorCode(status: Int) -> String {
        switch status {
        case 400, 422: return "invalid"
        case 401: return "unauthorized"
        case 404: return "not-found"
        case 409: return "conflict"
        case 413: return "too-large"
        case 415: return "unsupported"
        case 429: return "rate-limited"
        case 500...599: return "internal"
        default: return "http-\(status)"
        }
    }

    static func mapURLError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let call = error as? CallError { return call }
        if let duplicate = error as? MyAILabDuplicateError { return duplicate }
        guard let urlError = error as? URLError else {
            return CallError(code: "internal", message: error.localizedDescription)
        }
        switch urlError.code {
        case .cancelled:
            return CancellationError()
        case .timedOut:
            return CallError(code: "timeout", message: "myAILab 请求超时")
        case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .networkConnectionLost, .secureConnectionFailed, .serverCertificateUntrusted:
            return CallError(code: "disconnected", message: "myAILab 连接失败：\(urlError.localizedDescription)")
        default:
            return CallError(code: "internal", message: "myAILab 请求失败：\(urlError.localizedDescription)")
        }
    }

    // MARK: - Cookie 状态

    private func currentCookie() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return cookie
    }

    private func setCookie(_ value: String?) {
        lock.lock()
        cookie = value
        lock.unlock()
    }

    private func setAuthRequired(_ value: Bool) {
        lock.lock()
        authRequired = value
        lock.unlock()
    }

    private func canRelogin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return authRequired != false && !(password ?? "").isEmpty
    }

    /// 调用方已持有 `loginLock`；这里只读状态锁。
    private func canReloginLocked() -> Bool {
        canRelogin()
    }
}
