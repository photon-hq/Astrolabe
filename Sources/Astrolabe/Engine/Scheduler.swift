/// The engine's view of a clock: time as a `Duration` since the engine was created.
///
/// Wraps any `Clock<Duration>` so the engine can store instants without carrying the clock's
/// `Instant` type around. Tests drive the engine with a manual clock.
struct EngineClock: Sendable {
    let now: @Sendable () -> Duration
    let sleep: @Sendable (_ until: Duration) async throws -> Void

    init(_ clock: any Clock<Duration>) {
        self.init(opening: clock)
    }

    private init<C: Clock<Duration>>(opening clock: C) {
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
        sleep = { deadline in
            try await clock.sleep(until: origin.advanced(by: deadline), tolerance: nil)
        }
    }
}

enum Scheduler {
    static let cancelGrace: Duration = .seconds(60)
    static let shutdownGrace: Duration = .seconds(10)
}
