import Foundation

public struct HTTPResult: Equatable {
    public let status: Int
    /// 原始 Set-Cookie 行，可能多条。
    public let setCookie: [String]

    public init(status: Int, setCookie: [String] = []) {
        self.status = status
        self.setCookie = setCookie
    }
}

/// 一次 GET。iOS 用 URLSession 实现，测试用假实现；只暴露 bootstrap 需要的最小面。
public protocol HTTPFetching {
    func get(_ url: URL) async throws -> HTTPResult

    /// 带 Cookie 的根路径校验；默认忽略 Cookie 走 `get(_:)`，测试替身可按需覆盖。
    func get(_ url: URL, cookie: String?) async throws -> HTTPResult

    /// 带 Cookie 且显式限时的校验；默认转给 `get(_:cookie:)`，测试替身可忽略超时。
    func get(_ url: URL, cookie: String?, timeout: TimeInterval) async throws -> HTTPResult
}

public extension HTTPFetching {
    func get(_ url: URL, cookie: String?) async throws -> HTTPResult {
        try await get(url)
    }

    func get(_ url: URL, cookie: String?, timeout: TimeInterval) async throws -> HTTPResult {
        try await get(url, cookie: cookie)
    }
}
