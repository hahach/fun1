import XCTest
import Foundation
@testable import Rowel

/// 日志回传的纯逻辑测试：主机选择/回退、退避、目标文件路由与主机命令。不依赖网络。
final class LogUplinkTests: XCTestCase {
    func testHostSelectionPrefersLastUsedAndFallsBackToFirst() {
        let first = "root@first.example:22"
        let second = "root@second.example:22"
        let addresses = [first, second]

        XCTAssertEqual(
            LogHostSelection.selectAddress(addresses: addresses, lastUsedAddress: second),
            second
        )
        XCTAssertEqual(
            LogHostSelection.selectAddress(addresses: addresses, lastUsedAddress: "root@missing.example:22"),
            first
        )
        XCTAssertEqual(LogHostSelection.selectAddress(addresses: addresses, lastUsedAddress: nil), first)
        XCTAssertNil(LogHostSelection.selectAddress(addresses: [], lastUsedAddress: second))
    }

    func testUsableRequiresPrivateKeyAndRecordedFingerprint() {
        XCTAssertFalse(LogHostSelection.isUsable(
            privateKeyPEM: "", host: "host.example", port: 22,
            knownHosts: ["host.example:22": "SHA256:known"]
        ))
        XCTAssertFalse(LogHostSelection.isUsable(
            privateKeyPEM: "key", host: "host.example", port: 22,
            knownHosts: [:]
        ))
        XCTAssertTrue(LogHostSelection.isUsable(
            privateKeyPEM: "key", host: "host.example", port: 22,
            knownHosts: ["host.example:22": "SHA256:known"]
        ))
    }

    func testBackoffSequenceCapsAtSixtyAndResets() {
        var backoff = LogUplinkBackoff()
        XCTAssertEqual(backoff.recordFailure(), 5)
        XCTAssertEqual(backoff.recordFailure(), 15)
        XCTAssertEqual(backoff.recordFailure(), 30)
        XCTAssertEqual(backoff.recordFailure(), 60)
        XCTAssertEqual(backoff.recordFailure(), 60)
        backoff.reset()
        XCTAssertEqual(backoff.recordFailure(), 5)
        XCTAssertEqual(LogUplinkBackoff.delay(afterFailures: 0), 0)
        XCTAssertEqual(LogUplinkBackoff.delay(afterFailures: 99), 60)
    }

    func testTargetFileNamesAndCommandsCoverBothFiles() {
        XCTAssertEqual(RemoteLogTarget.app.fileName(day: "2026-01-02"), "app-2026-01-02.log")
        XCTAssertEqual(RemoteLogTarget.myAILab.fileName(day: "2026-01-02"), "myailab-2026-01-02.log")

        let sweep = RemoteLog.sweepCommand()
        XCTAssertTrue(sweep.contains("app-*.log*"))
        XCTAssertTrue(sweep.contains("myailab-*.log*"))
        XCTAssertTrue(sweep.contains("-mtime +14"))

        let file = "$HOME/.cache/dsh-ios-debug/myailab-2026-01-02.log"
        let rotate = RemoteLog.rotateCommand(file: file)
        XCTAssertTrue(rotate.contains("-gt 8388608"))
        XCTAssertTrue(rotate.contains("mv -f \"\(file)\" \"\(file).1\""))

        let append = RemoteLog.appendCommand(file: file, payload: "aGk=")
        XCTAssertTrue(append.contains("mkdir -p"))
        XCTAssertTrue(append.contains("printf %s 'aGk=' | base64 -d >> \"\(file)\""))
    }

    func testTargetIsFixedAtAppendTimeAcrossSinkHandoff() async {
        let suiteName = "LogUplinkTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: RemoteLog.enabledKey)
        let log = RemoteLog(defaults: defaults)

        log.setRoute(.app)
        log.append("before-connection")
        log.setRoute(.myAILab)
        log.append("during-myailab")

        let recorder = CommandRecorder()
        let token = log.attach(owner: .myAILab) { command in try recorder.run(command) }
        await log.flush()
        log.detach(token: token)

        let appPayload = decodedPayloads(in: recorder.commands, filePrefix: "app-").joined(separator: "\n")
        let myAILabPayload = decodedPayloads(in: recorder.commands, filePrefix: "myailab-").joined(separator: "\n")
        XCTAssertTrue(appPayload.contains("before-connection"))
        XCTAssertFalse(appPayload.contains("during-myailab"))
        XCTAssertTrue(myAILabPayload.contains("during-myailab"))
        XCTAssertFalse(myAILabPayload.contains("before-connection"))
    }

    func testFailedSinkKeepsUnsentLinesForNextSink() async {
        let suiteName = "LogUplinkTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: RemoteLog.enabledKey)
        let log = RemoteLog(defaults: defaults)
        log.setRoute(.app)
        log.append("kept-for-next-sink")

        let failing = CommandRecorder(fail: true)
        let failedToken = log.attach(owner: .myAILab) { command in try failing.run(command) }
        await log.flush()
        log.detach(token: failedToken)

        let recorder = CommandRecorder()
        let token = log.attach(owner: .dsh) { command in try recorder.run(command) }
        await log.flush()
        log.detach(token: token)

        let payload = decodedPayloads(in: recorder.commands, filePrefix: "app-").joined(separator: "\n")
        XCTAssertTrue(payload.contains("kept-for-next-sink"))
    }

    func testDetachingOldTokenDoesNotDropNewSink() async {
        let suiteName = "LogUplinkTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: RemoteLog.enabledKey)
        let log = RemoteLog(defaults: defaults)
        log.setRoute(.app)

        let old = CommandRecorder()
        let oldToken = log.attach(owner: .myAILab) { command in try old.run(command) }
        let fresh = CommandRecorder()
        let freshToken = log.attach(owner: .dsh) { command in try fresh.run(command) }
        log.detach(token: oldToken)
        log.append("after-handoff")
        await log.flush()
        log.detach(token: freshToken)

        let payload = decodedPayloads(in: fresh.commands, filePrefix: "app-").joined(separator: "\n")
        XCTAssertTrue(payload.contains("after-handoff"))
        XCTAssertTrue(old.commands.isEmpty)
    }

    // MARK: - Helpers

    private enum TestFailure: Error { case failed }

    private final class CommandRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        private let fail: Bool

        init(fail: Bool = false) {
            self.fail = fail
        }

        func run(_ command: String) throws {
            if fail { throw TestFailure.failed }
            lock.lock()
            storage.append(command)
            lock.unlock()
        }

        var commands: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func decodedPayloads(in commands: [String], filePrefix: String) -> [String] {
        commands.compactMap { command in
            guard command.contains("/\(filePrefix)"), command.contains("base64 -d >>"),
                  let start = command.range(of: "printf %s '")?.upperBound,
                  let end = command.range(of: "' | base64 -d", range: start..<command.endIndex)?.lowerBound else {
                return nil
            }
            let encoded = String(command[start..<end])
            guard let data = Data(base64Encoded: encoded) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }
}
