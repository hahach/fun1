import Foundation
import XCTest
@testable import DshClientCore

final class ProfileStoreTests: XCTestCase {
    private func tempStore() -> ProfileStore {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profile-store-tests-\(UUID().uuidString)")
        return ProfileStore(directory: directory)
    }

    func testRoundTrip() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        var profile = Profile(user: "tester", host: "example.com", port: 2222, privateKeyPEM: "PEM-BODY")
        profile.knownHosts = ["example.com:2222": "SHA256:abc"]
        try store.save(profile)

        let loaded = try store.load()
        XCTAssertEqual(loaded, profile)
        XCTAssertEqual(loaded?.endpoint, Endpoint(user: "tester", host: "example.com", port: 2222))
        XCTAssertEqual(loaded?.hosts.decide(host: "example.com", port: 2222, fingerprint: "SHA256:abc"), .match)
    }

    func testMissingFileIsNil() throws {
        XCTAssertNil(try tempStore().load())
    }

    func testCorruptFileThrows() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.fileURL)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? ProfileStoreError, .corrupt)
        }
    }

    func testDelete() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(Profile(user: "u", host: "h", port: 22, privateKeyPEM: "p"))
        try store.delete()
        XCTAssertNil(try store.load())
    }

    func testLegacySingleProfileIsReadAsOneEntry() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(Profile(user: "root", host: "192.0.2.10", port: 22, privateKeyPEM: "KEY"))

        let all = try store.loadAll()

        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.host, "192.0.2.10")
    }

    func testUpsertKeepsOneEntryPerEndpoint() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.upsert(Profile(user: "root", host: "a", port: 22, privateKeyPEM: "K1"))
        try store.upsert(Profile(user: "root", host: "b", port: 22, privateKeyPEM: "K2"))
        try store.upsert(Profile(user: "root", host: "a", port: 22, privateKeyPEM: "K3"))

        let all = try store.loadAll()

        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first(where: { $0.host == "a" })?.privateKeyPEM, "K3")
    }

    func testRemoveDropsOnlyThatEndpoint() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let keep = Profile(user: "root", host: "a", port: 22, privateKeyPEM: "K1")
        let drop = Profile(user: "root", host: "b", port: 22, privateKeyPEM: "K2")
        try store.saveAll([keep, drop])

        try store.remove(drop)

        XCTAssertEqual(try store.loadAll().map(\.host), ["a"])
    }

    func testListFileIsPrivate() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.saveAll([Profile(user: "root", host: "a", port: 22, privateKeyPEM: "K1")])

        let attributes = try FileManager.default.attributesOfItem(atPath: store.listURL.path)

        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    /// 首次写多档案后要清掉旧 profile.json：旧明文私钥不能继续留在磁盘上。
    func testSaveAllRemovesLegacyProfileFile() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(Profile(user: "root", host: "old", port: 22, privateKeyPEM: "OLD-KEY"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))

        try store.saveAll([Profile(user: "root", host: "new", port: 22, privateKeyPEM: "NEW-KEY")])

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertEqual(try store.loadAll().map(\.host), ["new"])
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(Set(entries), Set(["profiles.json"]))
    }

    /// 从旧单档案迁移后做 upsert/remove 同样不能把旧私钥文件留下。
    func testUpsertRemovesLegacyProfileFile() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(Profile(user: "root", host: "old", port: 22, privateKeyPEM: "OLD-KEY"))

        try store.upsert(Profile(user: "root", host: "new", port: 22, privateKeyPEM: "NEW-KEY"))

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        let all = try store.loadAll()
        XCTAssertEqual(all.map(\.host), ["old", "new"])
        XCTAssertEqual(all.first(where: { $0.host == "new" })?.privateKeyPEM, "NEW-KEY")
    }

    /// 清除/替换私钥后旧文件的内容不能再被读到。
    func testClearedKeyDoesNotRemainInLegacyFile() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(Profile(user: "root", host: "a", port: 22, privateKeyPEM: "SECRET"))
        try store.saveAll([])

        XCTAssertNil(try store.loadAll().first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(leftovers, ["profiles.json"])
    }

    func testDeleteRemovesBothProfileFiles() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.saveAll([Profile(user: "root", host: "a", port: 22, privateKeyPEM: "K1")])
        try store.save(Profile(user: "root", host: "b", port: 22, privateKeyPEM: "K2"))

        try store.delete()

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.listURL.path))
        XCTAssertNil(try store.load())
        XCTAssertEqual(try store.loadAll(), [])
    }

    func testDeleteWhenOnlyListExists() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.saveAll([Profile(user: "root", host: "a", port: 22, privateKeyPEM: "K1")])

        try store.delete()

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.listURL.path))
    }

    /// 覆盖写入仍保持 0600，且不留下临时文件。
    func testOverwriteKeepsPrivatePermissionsWithoutLeftovers() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.saveAll([Profile(user: "root", host: "a", port: 22, privateKeyPEM: "K1")])
        try store.saveAll([Profile(user: "root", host: "b", port: 22, privateKeyPEM: "K2")])

        let attributes = try FileManager.default.attributesOfItem(atPath: store.listURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(entries, ["profiles.json"])
        XCTAssertEqual(try store.loadAll().map(\.host), ["b"])
    }
}
