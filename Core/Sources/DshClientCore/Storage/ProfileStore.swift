import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 一台主机的连接档案：地址、私钥、已知主机指纹。
/// 私钥是明文（LiveContainer 下 Keychain 不可依赖），文件权限收到 0600；口令加密留待后续。
public struct Profile: Codable, Equatable {
    public var user: String
    public var host: String
    public var port: Int
    public var privateKeyPEM: String
    public var knownHosts: [String: String]

    public init(user: String, host: String, port: Int, privateKeyPEM: String, knownHosts: [String: String] = [:]) {
        self.user = user
        self.host = host
        self.port = port
        self.privateKeyPEM = privateKeyPEM
        self.knownHosts = knownHosts
    }

    /// `user@host:port`，档案的选择与去重都用它。
    public var address: String {
        endpoint.address
    }

    public var endpoint: Endpoint {
        Endpoint(user: user, host: host, port: port)
    }

    public var hosts: KnownHosts {
        KnownHosts(rawEntries: knownHosts)
    }
}

public enum ProfileStoreError: Error, Equatable, LocalizedError {
    case corrupt
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .corrupt:
            return "主机档案损坏，无法读取"
        case .writeFailed(let reason):
            return "主机档案写入失败：\(reason)"
        }
    }
}

/// 档案存储：多档案 `<directory>/profiles.json` 与旧版单档案 `<directory>/profile.json`。
/// 目录由调用方给（iOS 用 Application Support）。
public struct ProfileStore {
    /// 写入告警出口（兼容已有调用方）：新写入在发布前收紧权限，失败会删除临时文件并抛错；
    /// 旧 `profile.json` 清理失败也会在这里先报一声。
    public static var permissionWarning: (@Sendable (String) -> Void)?

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var fileURL: URL {
        directory.appendingPathComponent("profile.json")
    }

    public func load() throws -> Profile? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        guard let data = try? Data(contentsOf: fileURL) else { throw ProfileStoreError.corrupt }
        guard let profile = try? JSONDecoder().decode(Profile.self, from: data) else { throw ProfileStoreError.corrupt }
        return profile
    }

    public func save(_ profile: Profile) throws {
        let data = try JSONEncoder().encode(profile)
        try writeSecure(data, to: fileURL)
    }

    /// 明文落盘的决策不变（LiveContainer 下 Keychain 不可依赖）；0600 之外补数据
    /// 保护属性，内容绑到「首次解锁后可读」（iOS 专属；Linux 测试路径不设）。
    private static var fileAttributes: [FileAttributeKey: Any] {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if os(iOS)
        attributes[FileAttributeKey("NSFileProtectionKey")] = "NSFileProtectionCompleteUntilFirstUserAuthentication"
        #endif
        return attributes
    }

    public func delete() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            try fm.removeItem(at: fileURL)
        }
        if fm.fileExists(atPath: listURL.path) {
            try fm.removeItem(at: listURL)
        }
    }
}

extension ProfileStore {
    /// 多档案文件：`profiles.json`（`profile.json` 是它的前一代，`loadAll` 仍可读；
    /// 旧的单档案 `save` 入口仍会写它，多档案流程只写本文件并在成功后清理旧文件）。
    public var listURL: URL {
        directory.appendingPathComponent("profiles.json")
    }

    /// 全部档案。旧版只有一个 `profile.json` 时，把它当作唯一一条读出来。
    public func loadAll() throws -> [Profile] {
        if FileManager.default.fileExists(atPath: listURL.path) {
            guard let data = try? Data(contentsOf: listURL),
                  let list = try? JSONDecoder().decode([Profile].self, from: data) else {
                throw ProfileStoreError.corrupt
            }
            return list
        }
        return (try load()).map { [$0] } ?? []
    }

    /// 写全部档案。目录与权限同单档案。
    public func saveAll(_ profiles: [Profile]) throws {
        let data = try JSONEncoder().encode(profiles)
        try writeSecure(data, to: listURL)
        // 迁移到 profiles.json 后旧 profile.json 不再被读取，必须删掉：
        // 否则旧的明文私钥会在清除/替换后继续留在磁盘上。
        try removeLegacyProfileFile()
    }

    /// 按 `user@host:port` 覆盖或追加一条，返回整个列表。
    @discardableResult
    public func upsert(_ profile: Profile) throws -> [Profile] {
        var list = try loadAll()
        if let index = list.firstIndex(where: { $0.endpoint == profile.endpoint }) {
            list[index] = profile
        } else {
            list.append(profile)
        }
        try saveAll(list)
        return list
    }

    /// 删掉一条（地址相同的都算），返回剩下的。
    @discardableResult
    public func remove(_ profile: Profile) throws -> [Profile] {
        var list = try loadAll()
        list.removeAll { $0.endpoint == profile.endpoint }
        try saveAll(list)
        return list
    }
}

private extension ProfileStore {
    /// 安全落盘：先以 0600 建同目录临时文件、写入内容，再把权限/保护属性确认后
    /// 用 rename 原子替换目标；任何一步失败都删除临时文件并报错，不发布半成品。
    func writeSecure(_ data: Data, to destination: URL) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ProfileStoreError.writeFailed("创建目录失败：\(error.localizedDescription)")
        }
        let temp = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        if !fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            let code = errno
            throw ProfileStoreError.writeFailed("创建临时档案失败（errno \(code)）")
        }
        var handle: FileHandle?
        do {
            // 临时文件此刻为空；写入任何私钥字节之前先确认 0600 与数据保护属性已生效。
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
                throw ProfileStoreError.writeFailed("替换档案失败（errno \(code)）")
            }
        } catch {
            try? handle?.close()
            try? fm.removeItem(at: temp)
            if let storeError = error as? ProfileStoreError { throw storeError }
            throw ProfileStoreError.writeFailed("写入档案失败：\(error.localizedDescription)")
        }
    }

    func removeLegacyProfileFile() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        do {
            try fm.removeItem(at: fileURL)
        } catch {
            Self.permissionWarning?("旧 profile.json 清理失败：\(error)")
            throw ProfileStoreError.writeFailed("清理旧 profile.json 失败：\(error.localizedDescription)")
        }
    }
}
