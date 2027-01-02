import Foundation
import XCTest
@testable import DshClientCore

final class DshCredentialCacheTests: XCTestCase {
    /// 测试夹具落仓库 `.tmp/tests/dafeiyu-dsh-client/`（AGENTS 约定），不用系统 /tmp。
    private func repoRoot() -> URL {
        var url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
                return url
            }
            url.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    private func tempStore() -> DshCredentialCacheStore {
        let directory = repoRoot()
            .appendingPathComponent(".tmp/tests/dafeiyu-dsh-client", isDirectory: true)
            .appendingPathComponent("dsh-credential-cache-\(UUID().uuidString)", isDirectory: true)
        return DshCredentialCacheStore(directory: directory)
    }

    func testRoundTrip() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let endpoint = Endpoint(user: "root", host: "192.0.2.10", port: 22)
        let cached = DshCachedCredential(cookieName: "dsh-auth-x", cookieValue: "secret", localPort: 41000)

        try store.save(cached, for: endpoint)

        XCTAssertEqual(store.load(for: endpoint), cached)
        XCTAssertEqual(store.load(for: endpoint)?.credentials,
                       DshCredentials(cookieName: "dsh-auth-x", cookieValue: "secret"))
    }

    func testMissingFileIsNil() {
        XCTAssertNil(tempStore().load(for: Endpoint(user: "root", host: "192.0.2.10", port: 22)))
    }

    func testSaveKeepsOtherEndpoints() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let one = Endpoint(user: "root", host: "192.0.2.10", port: 22)
        let two = Endpoint(user: "root", host: "192.0.2.11", port: 22)
        let first = DshCachedCredential(cookieName: "dsh-auth-one", cookieValue: "a", localPort: 41000)
        let second = DshCachedCredential(cookieName: "dsh-auth-two", cookieValue: "b", localPort: 41001)

        try store.save(first, for: one)
        try store.save(second, for: two)

        XCTAssertEqual(store.load(for: one), first)
        XCTAssertEqual(store.load(for: two), second)
    }

    func testRemoveDropsOnlyThatEndpoint() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let one = Endpoint(user: "root", host: "192.0.2.10", port: 22)
        let two = Endpoint(user: "root", host: "192.0.2.11", port: 22)
        let first = DshCachedCredential(cookieName: "dsh-auth-one", cookieValue: "a", localPort: 41000)
        let second = DshCachedCredential(cookieName: "dsh-auth-two", cookieValue: "b", localPort: 41001)
        try store.save(first, for: one)
        try store.save(second, for: two)

        try store.remove(for: one)

        XCTAssertNil(store.load(for: one))
        XCTAssertEqual(store.load(for: two), second)
        XCTAssertNoThrow(try store.remove(for: one))
    }

    func testFileIsPrivate() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(
            DshCachedCredential(cookieName: "dsh-auth-x", cookieValue: "secret", localPort: 41000),
            for: Endpoint(user: "root", host: "192.0.2.10", port: 22)
        )

        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    /// 缓存损坏不能阻塞连接：读按空处理，下一次 save 覆盖重建。
    func testCorruptFileIsIgnoredAndSaveRecovers() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.fileURL)
        let endpoint = Endpoint(user: "root", host: "192.0.2.10", port: 22)

        XCTAssertNil(store.load(for: endpoint))

        let cached = DshCachedCredential(cookieName: "dsh-auth-x", cookieValue: "secret", localPort: 41000)
        try store.save(cached, for: endpoint)
        XCTAssertEqual(store.load(for: endpoint), cached)
    }
}
