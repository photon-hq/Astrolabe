enum EngineMode: String, Sendable {
    case apply
    case dryRun = "dry_run"
}

@MainActor
final class Engine<App: Astrolabe> {
    let app: App
    let store: RecordStore
    let clock: EngineClock
    let mode: EngineMode
    let telemetry: any AstrolabeTelemetry
    let wake = Wake()
    let cache = ObservationCache()
    private(set) var registry = ResourceRegistry()
    private(set) var statuses = StatusRegistry()
    private(set) var controllers: [ResourceID: ResourceController] = [:]
    private var dirty = true
    private var wakeBlocked = false
    private var stopping = false
    private var sequence = 0
    private var conflicts: Set<ResourceID> = []
    private var ambiguousKinds: Set<String> = []
    private var undeclared: Set<ResourceID> = []

    init(
        app: App, resourceTypes: [any Resource.Type], store: RecordStore,
        clock: any Clock<Duration> = ContinuousClock(), mode: EngineMode = .apply,
        telemetry: any AstrolabeTelemetry = NoopAstrolabeTelemetry()
    ) {
        self.app = app
        self.store = store
        self.clock = EngineClock(clock)
        self.mode = mode
        self.telemetry = telemetry
        for type in resourceTypes { register(type) }
    }

    var environment: EnvironmentValues { EnvironmentValues(registry: statuses) }

    private func register(_ type: any Resource.Type) {
        if case .conflict = registry.register(type) { ambiguousKinds.insert(type.kind) }
    }

    func run() async {
        do {
            try store.load()
        } catch {
            telemetry.log(.error, "astrolabe.records.load_failed")
            print("[Astrolabe] Unable to read records; writes suspended")
        }
        telemetry.log(.info, "astrolabe.engine.started", attributes: TelemetryAttributes.runAttributes(
            App.self, mode: mode, records: store.records.count, telemetry: telemetry
        ))
        while !Task.isCancelled {
            let now = clock.now()
            for controller in controllers.values {
                expire(controller, now: now)
                if let time = controller.reconsiderAt, now >= time {
                    controller.reconsiderAt = nil
                    dirty = true
                }
            }
            if dirty { declare(now: now) }
            if dirty {
                await Task.yield()
                continue
            }
            let nudge = wakeBlocked
            wakeBlocked = false
            var deadline: Duration?
            for controller in controllers.values {
                if Task.isCancelled || dirty { break }
                let target = controller.target
                if let time = controller.reconsiderAt { deadline = min(deadline ?? time, time) }
                if controller.active, nudge, controller.operation != nil {
                    controller.readinessPending = true
                }
                if controller.active, controller.operation == nil {
                    if nudge || controller.readinessPending, case .blocked = statuses.entries[target.id]?.condition,
                       controller.retryAt ?? now <= now, !controller.waiting {
                        controller.scheduleCheck(at: now)
                    }
                    controller.readinessPending = false
                    if let due = controller.due, due <= now {
                        start(controller, now: now)
                    }
                }
                if let time = controller.operation == nil ? controller.due : controller.operation?.deadline {
                    deadline = min(deadline ?? time, time)
                }
            }
            await wake.wait(until: deadline, clock: clock)
        }
        await shutdown()
    }

    func invalidate() {
        dirty = true
        wake.signal()
    }

    private func declare(now: Duration) {
        dirty = false
        let reads = MissingReads()
        let snapshot = EnvironmentValues(registry: statuses, missingReads: reads)
        var declaration = EnvironmentValues.$current.withValue(snapshot) {
            Declaration(Flatten.resources(of: app))
        }
        let missing = reads.keys.withLock { $0 }.filter {
            declaration.items[$0.key]?.kind != $0.value && declaration.conflicts[$0.key] == nil
        }
        for (id, kind) in missing where !undeclared.contains(id) {
            telemetry.log(.warning, "astrolabe.declaration.undeclared_read", attributes:
                TelemetryAttributes.resourceAttributes(id: id.rawValue, kind: kind, verbose: telemetry.verboseNodeAttributes))
            print("[Astrolabe] No declaration for \(id); state is unknown")
        }
        undeclared = Set(missing.keys)
        for target in declaration.items.values { register(target.type) }
        for target in declaration.items.values where ambiguousKinds.contains(target.kind) {
            declaration.freeze(target)
        }
        for (id, controller) in controllers where controller.active && declaration.items[id] == nil {
            pause(controller, now: now)
        }
        for (id, resource) in declaration.conflicts {
            let target = controllers[id]?.target ?? resource
            if !conflicts.contains(id) {
                report(.error, "astrolabe.declaration.conflict", target)
            }
            update(target, .paused)
        }
        conflicts = Set(declaration.conflicts.keys)
        for (id, resource) in declaration.items {
            if let controller = controllers[id] {
                if controller.active && controller.target == resource {
                    controller.target = resource
                    continue
                }
                guard controller.reconsiderAt == nil else { continue }
                guard controller.canActivate(now: now) else {
                    pause(controller, now: now)
                    report(.warning, "astrolabe.declaration.unstable", resource)
                    continue
                }
                cancel(controller, reason: .superseded, now: now)
                controller.replace(with: resource, now: now)
            } else {
                controllers[id] = ResourceController(resource, now: now)
            }
            if let controller = controllers[id] {
                do {
                    controller.verified = resource.isWritable ? try store.previous(for: resource, registry: registry) : nil
                } catch {
                    controller.due = nil
                    report(.error, "astrolabe.records.undecodable", resource)
                    update(resource, .failed(message: "Incompatible recovery record"))
                    continue
                }
            }
            update(resource, .unknown)
        }
    }

    private func pause(_ controller: ResourceController, now: Duration) {
        controller.active = false
        controller.due = nil
        cancel(controller, reason: .superseded, now: now)
        update(controller.target, .paused)
    }

    private func update(_ resource: AnyResource, _ condition: ResourceCondition, _ value: ObservationValue? = nil) {
        let previous = statuses.entries[resource.id]?.condition
        guard statuses.update(resource, condition, value) else { return }
        if case .blocked = previous, previous != condition {
            controllers[resource.id]?.blockedSince = nil
            controllers[resource.id]?.warnedBlocked = false
        }
        if previous != .ready, condition == .ready { wakeBlocked = true }
        if mode == .dryRun, condition != previous || (condition == .unknown && value == nil) {
            print("[Astrolabe] dry run: \(resource.id) \(describe(resource, condition))")
        }
        if previous != nil || condition != .unknown { invalidate() }
    }

    func describe(_ target: AnyResource, _ condition: ResourceCondition) -> String {
        switch condition {
        case .unknown: target.presence == .absent ? "ensure absent (not verified)" : "not verified"
        case .ready: "ready"
        case .drifted(let reason):
            target.isWritable ? "drifted; would roll out: \(reason)" : "drifted (read-only): \(reason)"
        case .blocked(let reason): "blocked: \(reason)"
        case .paused: "paused"
        case .failed(let message): "failed: \(message)"
        case .absent: "absent"
        }
    }

    private func start(_ controller: ResourceController, now: Duration) {
        let kind = controller.next
        guard let resource = kind.restoring ? controller.restoration : controller.target else {
            controller.finishRollback(now: now)
            return
        }
        controller.due = nil
        guard mode != .dryRun || !kind.writes else {
            if resource.presence == .present { controller.scheduleCheck(at: now + resource.interval) }
            return
        }
        if kind.writes {
            do {
                try store.begin(resource)
            } catch {
                recordFailure(controller, now: now)
                return
            }
        }
        sequence += 1
        let number = sequence
        let attributes = TelemetryAttributes.operationAttributes(
            id: resource.id.rawValue, kind: resource.kind, operation: kind.rawValue,
            attempt: (kind.writes ? controller.failures : controller.readFailures) + 1, verbose: telemetry.verboseNodeAttributes
        )
        let publisher = StatusPublisher { [weak self] value in
            self?.publish(value, id: resource.id, number: number) ?? false
        }
        let task = Task { [weak self, telemetry, mode, cache, clock] in
            let result: Result<Satisfaction, Error>
            do {
                let value = try await telemetry.withSpan("astrolabe.operation", attributes: attributes) {
                    try await ResourceContext.execute(
                        resource, kind: kind, publisher: publisher, dryRun: mode == .dryRun, cache: cache, clock: clock
                    )
                }
                result = .success(value)
            } catch {
                result = .failure(error)
            }
            self?.finish(id: resource.id, number: number, result: result)
        }
        controller.operation = .init(number: number, kind: kind, task: task, deadline: now + resource.timeout)
        telemetry.log(.debug, "astrolabe.operation.started", attributes: attributes)
    }

    private func publish(_ value: ObservationValue, id: ResourceID, number: Int) -> Bool {
        guard !stopping, let controller = controllers[id], controller.active,
              let operation = controller.operation, operation.number == number,
              operation.cancellation == nil, !operation.kind.restoring, operation.kind != .remove,
              controller.target.accepts(value),
              let deadline = operation.deadline, clock.now() < deadline else { return false }
        controller.operation?.observation = value
        let entry = statuses.entries[id]
        var condition = entry?.condition ?? .unknown
        if condition == .ready && entry?.observation != value { condition = .unknown }
        update(controller.target, condition, value)
        return true
    }

    private func finish(id: ResourceID, number: Int, result: Result<Satisfaction, Error>) {
        guard let controller = controllers[id], controller.operation?.number == number else { return }
        let now = clock.now()
        expire(controller, now: now)
        guard let operation = controller.operation else { return }
        controller.operation = nil
        wake.signal()
        guard !stopping, controller.active, operation.cancellation == nil else { return }
        let resource = controller.target
        if case .success(.satisfied) = result, mode == .apply, resource.isWritable,
           let verified = operation.kind.restoring ? controller.restoration : resource {
            do {
                try store.verify(verified, wrote: operation.kind.writes)
            } catch {
                recordFailure(controller, now: now)
                return
            }
        }
        if operation.kind.restoring {
            if operation.kind == .checkRollback, case .success(.drifted) = result {
                controller.next = .rollback
                controller.due = now
            } else {
                if case .failure = result { report(.error, "astrolabe.rollback.failed", resource) }
                controller.finishRollback(now: now)
            }
            return
        }
        switch result {
        case .success(let decision):
            let condition = controller.accept(decision, from: operation.kind, now: now)
            update(resource, condition, operation.observation)
            if case .blocked(let reason) = condition {
                if let since = controller.blockedSince {
                    if now - since >= .seconds(300), !controller.warnedBlocked {
                        controller.warnedBlocked = true
                        report(.warning, "astrolabe.resource.still_blocked", resource)
                        print("[Astrolabe] \(id) still blocked: \(reason)")
                    }
                } else {
                    controller.blockedSince = now
                    report(.info, "astrolabe.resource.blocked", resource)
                }
            }
        case .failure(let error):
            let message = (error as? any ResourceFailure)?.failureMessage ?? TelemetryAttributes.errorTypeName(error)
            fail(controller, kind: operation.kind, now: now, message: message)
        }
    }

    private func recordFailure(_ controller: ResourceController, now: Duration) {
        controller.readFailed(now: now)
        update(controller.target, .failed(message: "Recovery record could not be saved"))
        report(.error, "astrolabe.records.write_failed", controller.target)
    }

    private func fail(_ controller: ResourceController, kind: OperationKind, now: Duration, message: String) {
        if kind.restoring {
            controller.finishRollback(now: now)
        } else if kind.writes {
            controller.writeFailed(now: now)
        } else {
            controller.readFailed(now: now)
        }
        update(controller.target, .failed(message: message))
        report(.error, "astrolabe.operation.failed", controller.target)
    }

    private func expire(_ controller: ResourceController, now: Duration) {
        guard let operation = controller.operation, let deadline = operation.deadline, deadline <= now else { return }
        if operation.cancellation == nil {
            cancel(controller, reason: .timedOut, now: now)
            fail(controller, kind: operation.kind, now: now, message: "Timed out")
        } else {
            controller.operation?.deadline = nil
            report(.error, "astrolabe.operation.wedged", controller.target)
        }
    }

    private func cancel(_ controller: ResourceController, reason: CancelReason, now: Duration) {
        guard let operation = controller.operation, operation.cancellation == nil else { return }
        controller.operation?.cancellation = reason
        controller.operation?.deadline = now + Scheduler.cancelGrace
        operation.task.cancel()
        telemetry.log(.debug, "astrolabe.operation.cancelled", attributes: TelemetryAttributes.cancelAttributes(reason))
    }

    private func shutdown() async {
        stopping = true
        let now = clock.now()
        let deadline = now + Scheduler.shutdownGrace
        for controller in controllers.values { cancel(controller, reason: .shutdown, now: now) }
        while controllers.values.contains(where: { $0.operation != nil }), clock.now() < deadline {
            await Task { [wake, clock] in await wake.wait(until: deadline, clock: clock) }.value
        }
        let count = controllers.values.filter { $0.operation != nil }.count
        if count > 0 {
            telemetry.log(.warning, "astrolabe.engine.shutdown_abandoned", attributes: TelemetryAttributes.shutdownAttributes(abandoned: count))
        }
        telemetry.log(.info, "astrolabe.engine.stopped")
    }

    private func report(_ level: TelemetryLogLevel, _ event: String, _ resource: AnyResource) {
        let attrs = TelemetryAttributes.resourceAttributes(
            id: resource.id.rawValue, kind: resource.kind, verbose: telemetry.verboseNodeAttributes
        )
        telemetry.log(level, event, attributes: attrs)
        if level == .error || level == .warning { print("[Astrolabe] \(event): \(resource.id)") }
    }
}
