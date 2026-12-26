import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 一次有上限等待的超时错误。
///
/// 独立于 `BootstrapError`：超时不是 `tunnelUnreachable`（不触发整栈重建），
/// 也不是 SSH 通道已关，文案里不含关闭类标记。
public struct DshTimeoutError: Error, LocalizedError, Equatable, Sendable {
    public let operation: String
    public let seconds: TimeInterval

    public init(operation: String, seconds: TimeInterval) {
        self.operation = operation
        self.seconds = seconds
    }

    public var errorDescription: String? {
        let value = seconds >= 1 ? String(format: "%.0f", seconds) : String(format: "%.2f", seconds)
        return "\(operation)超时（\(value) 秒）"
    }
}

/// 统一的取消判定：Swift 并发的 `CancellationError` 与 URLSession 取消时抛出的
/// `URLError.cancelled` 同义，都要按取消传播，不能算网络失败或隧道故障。
enum OperationCancellation {
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    static func normalize(_ error: Error) -> Error {
        isCancellation(error) ? CancellationError() : error
    }

    static func checkCancelled() throws {
        if Task.isCancelled { throw CancellationError() }
    }
}

/// 给不响应取消的底层操作套一层「超时/调用方取消」赛跑。
///
/// 用非结构化 `Task` 执行 work，结果通过锁保护的 continuation 交付：一旦超时或
/// 调用方取消就立刻返回并取消 work Task，不等待它收尾（NIO/Citadel 的阻塞调用
/// 不响应取消时，结构化 TaskGroup 会卡在作用域退出处）。被放弃的 work Task 仍
/// 会继续到自己的调用返回，其晚到的结果被丢弃。
enum TimeoutRace {
    static func run<T>(
        operation: String,
        timeout: TimeInterval,
        work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try OperationCancellation.checkCancelled()
        let state = RaceState<T>()
        let workTask = Task {
            do {
                let value = try await work()
                state.finish(.success(value))
            } catch {
                state.finish(.failure(OperationCancellation.normalize(error)))
            }
        }
        let timerTask = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
            } catch {
                return
            }
            state.finish(.failure(DshTimeoutError(operation: operation, seconds: timeout)))
        }
        do {
            let value = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                    state.wait(continuation)
                }
            } onCancel: {
                state.finish(.failure(CancellationError()))
            }
            workTask.cancel()
            timerTask.cancel()
            return value
        } catch {
            workTask.cancel()
            timerTask.cancel()
            throw error
        }
    }
}

private final class RaceState<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?
    private var finished = false

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let waiter = continuation
        continuation = nil
        if waiter == nil { pending = result }
        lock.unlock()
        waiter?.resume(with: result)
    }

    func wait(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if finished {
            let result = pending
            pending = nil
            lock.unlock()
            if let result {
                continuation.resume(with: result)
            } else {
                continuation.resume(throwing: CancellationError())
            }
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }
}
