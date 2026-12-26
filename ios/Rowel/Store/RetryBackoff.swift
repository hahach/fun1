import Foundation

/// 指数退避 + 抖动 + 上限。纯值类型，不读时钟，也不自己睡——
/// 调用方决定等多久、等的是什么信号。
struct RetryBackoff: Equatable, Sendable {
    /// 第 1 次失败的延迟。
    var initialDelay: TimeInterval = 1
    /// 每次失败后乘的倍数。
    var multiplier: Double = 2
    /// 单次延迟上限；抖动后的结果也不会超过它。
    var maximumDelay: TimeInterval = 30
    /// 抖动幅度：0.2 表示 ±20%。抖动只用于打散同时重试的客户端。
    var jitterFraction: Double = 0.2

    /// 第 attempt 次失败后的延迟；attempt 从 1 开始。
    ///
    /// jitterUnit 是 0…1 的确定性输入，供单测用；生产走下面的随机重载。
    func delay(forAttempt attempt: Int, jitterUnit: Double) -> TimeInterval {
        let exponent = max(0, attempt - 1)
        let base = min(maximumDelay, initialDelay * pow(multiplier, Double(exponent)))
        let unit = min(max(jitterUnit, 0), 1)
        let factor = 1 + jitterFraction * (unit * 2 - 1)
        return min(maximumDelay, max(0, base * factor))
    }

    /// 第 attempt 次失败后的延迟，抖动取随机值。
    func delay(forAttempt attempt: Int) -> TimeInterval {
        delay(forAttempt: attempt, jitterUnit: Double.random(in: 0...1))
    }
}

/// 连续失败计数：成功时 reset()，下一次失败重新从第 1 档开始。
struct RetryBackoffState: Equatable, Sendable {
    private(set) var attempt = 0

    /// 记一次失败，返回这一次应等的延迟。
    mutating func recordFailure(using policy: RetryBackoff, jitterUnit: Double) -> TimeInterval {
        attempt += 1
        return policy.delay(forAttempt: attempt, jitterUnit: jitterUnit)
    }

    /// 记一次失败，抖动取随机值。
    mutating func recordFailure(using policy: RetryBackoff) -> TimeInterval {
        recordFailure(using: policy, jitterUnit: Double.random(in: 0...1))
    }

    /// 收到成功信号后清零；下一次失败从 `initialDelay` 起。
    mutating func reset() {
        attempt = 0
    }
}
