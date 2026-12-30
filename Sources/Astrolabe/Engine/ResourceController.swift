enum CancelReason: String, Sendable {
    case superseded
    case timedOut = "timed_out"
    case shutdown
}

enum OperationKind: String, Sendable {
    case check
    case rollout
    case remove
    case checkRollback
    case rollback

    var writes: Bool { self == .rollout || self == .remove || self == .rollback }
    var restoring: Bool { self == .checkRollback || self == .rollback }
}

@MainActor
final class ResourceController {
    struct Running {
        let number: Int
        let kind: OperationKind
        let task: Task<Void, Never>
        var deadline: Duration?
        var cancellation: CancelReason?
        var observation: ObservationValue?
    }

    var target: AnyResource
    var active = true
    var operation: Running?
    var next: OperationKind
    var due: Duration?
    var failures = 0
    var readFailures = 0
    var retryAt: Duration?
    var readRetryAt: Duration?
    var waiting = false
    var verified: AnyResource?
    var restoration: AnyResource?
    var blockedSince: Duration?
    var warnedBlocked = false
    var readinessPending = false
    var reconsiderAt: Duration?
    private var changes = 0
    private var windowStart: Duration = .zero

    init(_ resource: AnyResource, now: Duration) {
        target = resource
        next = resource.presence == .present ? .check : .remove
        due = now
    }

    func scheduleCheck(at time: Duration) {
        next = target.presence == .present ? .check : .remove
        due = time
    }

    func canActivate(now: Duration) -> Bool {
        if let reconsiderAt, now < reconsiderAt { return false }
        if now - windowStart >= .seconds(1) {
            windowStart = now
            changes = 0
        }
        changes += 1
        if changes > 8 {
            reconsiderAt = now + .seconds(5)
            return false
        }
        return true
    }

    func clearFailure() {
        failures = 0
        readFailures = 0
        waiting = false
        retryAt = nil
        readRetryAt = nil
        restoration = nil
    }

    func replace(with resource: AnyResource, now: Duration) {
        if target != resource { clearFailure() }
        active = true
        target = resource
        restoration = nil
        readinessPending = false
        scheduleCheck(at: max(now, readRetryAt ?? now))
        if resource.presence == .absent {
            due = waiting ? nil : max(now, retryAt ?? now, readRetryAt ?? now)
        }
    }

    func writeFailed(now: Duration) {
        failures += 1
        let policy = target.policy
        let backoff = policy.backoff ?? .standard
        let time = now + max(.seconds(1), backoff.delay(attempt: failures))
        retryAt = time
        scheduleCheck(at: time)
        switch policy {
        case .wait:
            waiting = true
            due = target.presence == .absent ? nil : now + target.interval
        case .rollback:
            if target.presence == .present, let verified, verified != target, verified.type == target.type {
                restoration = verified
                due = now
            }
        case .retry:
            break
        }
    }

    func finishRollback(now: Duration) {
        restoration = nil
        let delay = (target.policy.backoff ?? .standard).delay(attempt: failures)
        retryAt = now + max(.seconds(1), delay)
        scheduleCheck(at: retryAt ?? now)
    }

    func accept(_ result: Satisfaction, from kind: OperationKind, now: Duration) -> ResourceCondition {
        readFailures = 0
        readRetryAt = nil
        scheduleCheck(at: now + target.interval)
        switch result {
        case .satisfied:
            clearFailure()
            if kind == .remove {
                verified = nil
                return .absent
            }
            verified = target.isWritable ? target : nil
            return .ready
        case .blocked(let reason):
            restoration = nil
            return .blocked(reason: reason)
        case .drifted(let reason):
            guard target.isWritable else { return .drifted(reason: reason) }
            if kind == .rollout {
                writeFailed(now: now)
            } else if restoration != nil {
                next = .checkRollback
                due = now
            } else if !waiting {
                if let retryAt, retryAt > now {
                    due = retryAt
                } else {
                    next = .rollout
                    due = now
                }
            }
            return .drifted(reason: reason)
        }
    }

    func readFailed(now: Duration) {
        readFailures += 1
        restoration = nil
        let time = now + Backoff.standard.delay(attempt: readFailures)
        readRetryAt = time
        scheduleCheck(at: time)
    }
}
