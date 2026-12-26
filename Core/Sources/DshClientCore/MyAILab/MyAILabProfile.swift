import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// myAILab 连接档案：服务地址与服务端会话 Cookie（不存口令），以及最后更新时间。
/// 开放模式没有会话 Cookie，此时 `cookie` 为空串，仍保留 `baseURL`。
public struct MyAILabProfile: Codable, Equatable, Sendable {
    public var baseURL: String
    public var cookie: String
    public var updatedAt: Date

    public init(baseURL: String, cookie: String, updatedAt: Date = Date()) {
        self.baseURL = baseURL
        self.cookie = cookie
        self.updatedAt = updatedAt
    }
}

public enum MyAILabProfileStoreError: Error, Equatable, LocalizedError {
    case corrupt
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .corrupt:
            return "myAILab 连接档案损坏，无法读取"
        case .writeFailed(let reason):
            return "myAILab 连接档案写入失败：\(reason)"
        }
    }
}

/// myAILab 单档案存储：`<directory>/myailab.json`，文件权限 0600（同 `ProfileStore`）。
public struct MyAILabProfileStore {
    public static var permissionWarning: (@Sendable (String) -> Void)?

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var fileURL: URL {
        directory.appendingPathComponent("myailab.json")
    }

    public func load() throws -> MyAILabProfile? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        guard let data = try? Data(contentsOf: fileURL),
              let profile = try? Self.decoder.decode(MyAILabProfile.self, from: data) else {
            throw MyAILabProfileStoreError.corrupt
        }
        return profile
    }

    public func save(_ profile: MyAILabProfile) throws {
        let data: Data
        do {
            data = try Self.encoder.encode(profile)
        } catch {
            throw MyAILabProfileStoreError.writeFailed("编码失败：\(error.localizedDescription)")
        }
        try writeSecure(data, to: fileURL)
    }

    public func delete() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        do {
            try fm.removeItem(at: fileURL)
        } catch {
            throw MyAILabProfileStoreError.writeFailed("删除失败：\(error.localizedDescription)")
        }
    }
}

private extension MyAILabProfileStore {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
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
    func writeSecure(_ data: Data, to destination: URL) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw MyAILabProfileStoreError.writeFailed("创建目录失败：\(error.localizedDescription)")
        }
        let temp = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        if !fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            let code = errno
            throw MyAILabProfileStoreError.writeFailed("创建临时档案失败（errno \(code)）")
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
                throw MyAILabProfileStoreError.writeFailed("替换档案失败（errno \(code)）")
            }
        } catch {
            try? handle?.close()
            try? fm.removeItem(at: temp)
            if let storeError = error as? MyAILabProfileStoreError { throw storeError }
            throw MyAILabProfileStoreError.writeFailed("写入档案失败：\(error.localizedDescription)")
        }
    }
}
