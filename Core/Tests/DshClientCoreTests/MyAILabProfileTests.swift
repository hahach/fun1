import Foundation
import XCTest
@testable import DshClientCore

final class MyAILabProfileTests: XCTestCase {
    private func tempStore() -> MyAILabProfileStore {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("myailab-profile-tests-\(UUID().uuidString)")
        return MyAILabProfileStore(directory: directory)
    }

    private func sample(updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000.123)) -> MyAILabProfile {
        MyAILabProfile(baseURL: "http://192.168.1.20:8080", cookie: "myailab_session=abc123", updatedAt: updatedAt)
    }

    func testRoundTrip() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let profile = sample()

        try store.save(profile)
        let loaded = try store.load()

        XCTAssertEqual(loaded, profile)
        XCTAssertEqual(loaded?.baseURL, "http://192.168.1.20:8080")
        XCTAssertEqual(loaded?.cookie, "myailab_session=abc123")
        XCTAssertEqual(loaded?.updatedAt, profile.updatedAt)
    }

    func testMissingFileIsNil() throws {
        XCTAssertNil(try tempStore().load())
    }

    func testSaveCreatesDirectoryAndNamedFile() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        try store.save(sample())

        XCTAssertEqual(store.fileURL.lastPathComponent, "myailab.json")
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(entries, ["myailab.json"])
    }

    func testFilePermissionsAre0600() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        try store.save(sample())

        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testOverwriteKeepsPrivatePermissionsWithoutLeftovers() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(sample())
        let updated = MyAILabProfile(baseURL: "http://10.0.0.2:9000", cookie: "myailab_session=xyz", updatedAt: Date(timeIntervalSince1970: 1_800_000_000))

        try store.save(updated)

        XCTAssertEqual(try store.load(), updated)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(entries, ["myailab.json"])
    }

    func testCorruptFileThrows() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.fileURL)

        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? MyAILabProfileStoreError, .corrupt)
        }
    }

    func testDeleteRemovesFileAndIsIdempotent() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(sample())
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))

        try store.delete()
        try store.delete()

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertNil(try store.load())
    }

    func testEncodedFileHasOnlyProfileFields() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(sample())

        let raw = try Data(contentsOf: store.fileURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])

        XCTAssertEqual(Set(object.keys), Set(["baseURL", "cookie", "updatedAt"]))
    }

    func testOpenModeProfileRoundTripsEmptyCookie() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let fixed = Date(timeIntervalSince1970: 1_700_000_000.5)
        let profile = MyAILabProfile(baseURL: "http://192.168.1.20:8080", cookie: "", updatedAt: fixed)

        try store.save(profile)

        XCTAssertEqual(try store.load(), profile)
        XCTAssertEqual(try store.load()?.cookie, "")
    }

    func testOpenModeProfileClearsStaleCookie() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(sample())

        let open = MyAILabProfile(baseURL: "http://192.168.1.20:8080", cookie: "")
        try store.save(open)

        let loaded = try store.load()
        XCTAssertEqual(loaded?.baseURL, "http://192.168.1.20:8080")
        XCTAssertEqual(loaded?.cookie, "")
    }
}
