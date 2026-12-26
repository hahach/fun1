import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 一台主机上次成功的 dsh 登录：cookie 与本地转发端口。
///
/// dsh 的 `dsh-auth-*` cookie 名和负载都绑定 Host authority（App 走
/// `127.0.0.1:<本地端口>`）。本地端口每次随机时 cookie 不能复用，因此端口必须
/// 和 cookie 一起保存；只有本次绑定到同一端口时才拿去校验。
public struct DshCachedCredential: Codable, Equatable, Sendable {
    public var cookieName: String
    public var cookieValue: String
    public var localPort: Int

    public init(cookieName: String, cookieValue: String, localPort: Int) {
        self.cookieName = cookieName
        self.cookieValue = cookieValue
        self.localPort = localPort
    }

    public var credentials: DshCredentials {
        DshCredentials(cookieName: cookieName, cookieValue: cookieValue)
    }
}

public enum DshCredentialCacheError: Error, Equatable, LocalizedError {
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let reason):
            return "dsh 登录缓存写入失败：\(reason)"
        }
    }
}

/// dsh 登录缓存：`<directory>/dsh-cookie-cache.json`，按 `user@host:port` 存
/// 上次成功的 cookie 与本地端口，权限 0600（同 ProfileStore；iOS 另加数据保护）。
///
/// 缓存不是凭据账本：损坏或丢失只会让下次连接退回「取 token 换 cookie」，
/// 不阻塞连接。同一个目录只应使用一个实例（App 用静态共享实例），文件访问由实例锁串行化。
public final class DshCredentialCacheStore: @unchecked Sendable {
    public let directory: URL
    private let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    public var fileURL: URL {
        directory.appendingPathComponent("dsh-cookie-cache.json")
    }

    public func load(for endpoint: Endpoint) -> DshCachedCredential? {
        lock.lock()
        defer { lock.unlock() }
        return readEntries()[endpoint.address]
    }

    public func save(_ cached: DshCachedCredential, for endpoint: Endpoint) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = readEntries()
        entries[endpoint.address] = cached
        try write(entries)
    }

    public func remove(for endpoint: Endpoint) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = readEntries()
        guard entries.removeValue(forKey: endpoint.address) != nil else { return }
        try write(entries)
    }
}

private extension DshCredentialCacheStore {
    /// 读取全部条目；文件不存在、损坏都按空处理，损坏时由下次 save 覆盖重建。
    func readEntries() -> [String: DshCachedCredential] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        do {
            return try JSONDecoder().decode([String: DshCachedCredential].self, from: data)
        } catch {
            CoreLog.shared.log(.warn, "连接", "dsh 登录缓存损坏，忽略并重建")
            return [:]
        }
    }

    func write(_ entries: [String: DshCachedCredential]) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(entries)
        } catch {
            throw DshCredentialCacheError.writeFailed("编码失败：\(error.localizedDescription)")
        }
        try writeSecure(data)
    }

    /// 0600 之外补数据保护属性（iOS 专属；Linux 测试路径不设）。
    static var fileAttributes: [FileAttributeKey: Any] {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if os(iOS)
        attributes[FileAttributeKey("NSFileProtectionKey")] = "NSFileProtectionCompleteUntilFirstUserAuthentication"
        #endif
        return attributes
    }

    /// 先以 0600 建同目录临时文件、写入内容，确认权限后用 rename 原子替换目标；
    /// 任何一步失败都删除临时文件并报错，不发布半成品。
    func writeSecure(_ data: Data) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw DshCredentialCacheError.writeFailed("创建目录失败：\(error.localizedDescription)")
        }
        let destination = fileURL
        let temp = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        if !fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            let code = errno
            throw DshCredentialCacheError.writeFailed("创建临时档案失败（errno \(code)）")
        }
        var handle: FileHandle?
        do {
            try fm.setAttributes(Self.fileAttributes, ofItemAtPath: temp.path)
            let opened = try FileHandle(forWritingTo: temp)
            handle = opened
            try opened.write(contentsOf: data)
            handle = nil
            try opened.close()
            let renamed = temp.path.withCString { oldPath in
                destination.path.withCString { newPath in
                    rename(oldPath, newPath)
                }
            }
            if renamed != 0 {
                let code = errno
                try? fm.removeItem(at: temp)
                throw DshCredentialCacheError.writeFailed("替换档案失败（errno \(code)）")
            }
        } catch {
            try? handle?.close()
            try? fm.removeItem(at: temp)
            if let storeError = error as? DshCredentialCacheError { throw storeError }
            throw DshCredentialCacheError.writeFailed("写入档案失败：\(error.localizedDescription)")
        }
    }
}
