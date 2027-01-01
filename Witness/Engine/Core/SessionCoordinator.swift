import Foundation
import AVFoundation
import os

/// ARSession.pause() returns before its capture session releases the camera. Only the
/// next camera owner waits for the stop notification and the remaining settle window.
enum ARKitHandoffGate {
    static let defaultSettleSeconds: Double = 0.15
    static let midStartupSettleSeconds: Double = 0.4
    static let rollbackSettleSeconds: Double = 0.4
    static let maxStopWaitSeconds: Double = 2.0

    final class Tracker: Sendable {
        private struct Entry: Sendable {
            let seq: UInt64
            let isRunning: @Sendable () -> Bool
        }

        private struct State: Sendable {
            var entrySeq: UInt64 = 0
            var running: [ObjectIdentifier: Entry] = [:]
            var pausedAt = 0.0
            var settleUntilHost = 0.0
            var rearmOnStartUntilHost = 0.0
            var pendingSettleSeconds = 0.0
            var awaitingStop = false
            var sawRunningSession = false
            var stopWaitDeadlineHost = 0.0
            var hardStopDeadlineHost = 0.0
            var stopWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

            mutating func drainWaiters() -> [CheckedContinuation<Void, Never>] {
                defer { stopWaiters.removeAll() }
                return Array(stopWaiters.values)
            }

            mutating func finishStopIfEmpty() -> [CheckedContinuation<Void, Never>] {
                guard running.isEmpty, awaitingStop else { return [] }
                awaitingStop = false
                let settle = ClockSync.hostTimeNow() + pendingSettleSeconds
                settleUntilHost = max(settleUntilHost, settle)
                rearmOnStartUntilHost = max(rearmOnStartUntilHost, settle)
                return drainWaiters()
            }
        }

        private let lock = OSAllocatedUnfairLock(initialState: State())

        private func pruneStoppedSessions() {
            // Query AVFoundation outside the lock. A newer start can reuse the same identifier.
            let entries = lock.withLock { state in
                state.running.map { ($0.key, $0.value.seq, $0.value.isRunning) }
            }
            let stopped = entries.filter { !$0.2() }
            guard !stopped.isEmpty else { return }
            let waiters = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
                for (id, seq, _) in stopped where state.running[id]?.seq == seq {
                    state.running.removeValue(forKey: id)
                }
                guard state.sawRunningSession else { return [] }
                return state.finishStopIfEmpty()
            }
            for waiter in waiters { waiter.resume() }
        }

        func markPaused(settleSeconds: Double = defaultSettleSeconds) {
            lock.withLock { state in
                let now = ClockSync.hostTimeNow()
                state.pausedAt = now
                state.settleUntilHost = max(state.settleUntilHost, now + max(0, settleSeconds))
            }
        }

        func beginPause(wasStarting: Bool, settleSeconds: Double? = nil, maxStopWait: Double = maxStopWaitSeconds) {
            pruneStoppedSessions()
            let settle = max(0, settleSeconds ?? (wasStarting ? midStartupSettleSeconds : defaultSettleSeconds))
            lock.withLock { state in
                let now = ClockSync.hostTimeNow()
                state.pausedAt = now
                state.pendingSettleSeconds = state.awaitingStop ? max(state.pendingSettleSeconds, settle) : settle
                state.settleUntilHost = max(state.settleUntilHost, now + settle)
                let hasRunning = !state.running.isEmpty
                // A run queued before the first frame may still be configuring its sensors.
                guard hasRunning || wasStarting else { return }
                state.awaitingStop = true
                state.sawRunningSession = hasRunning
                let wait = max(0, maxStopWait)
                state.stopWaitDeadlineHost = max(state.stopWaitDeadlineHost, now + wait)
                state.hardStopDeadlineHost = max(state.hardStopDeadlineHost, now + wait * 1.5)
                state.rearmOnStartUntilHost = max(state.rearmOnStartUntilHost, now + settle)
            }
        }

        func recordStarted(_ id: ObjectIdentifier, isRunning: @escaping @Sendable () -> Bool) {
            lock.withLock { state in
                state.entrySeq &+= 1
                state.running[id] = Entry(seq: state.entrySeq, isRunning: isRunning)
                let now = ClockSync.hostTimeNow()
                // In-place reconfiguration can restart capture during the settle window.
                guard state.awaitingStop || (now < state.rearmOnStartUntilHost && now < state.hardStopDeadlineHost) else { return }
                state.awaitingStop = true
                state.sawRunningSession = true
                state.stopWaitDeadlineHost = min(state.hardStopDeadlineHost, max(state.stopWaitDeadlineHost, now + 1.0))
            }
        }

        func recordStopped(_ id: ObjectIdentifier) {
            let (waiters, needsPrune) = lock.withLock { state in
                state.running.removeValue(forKey: id)
                let needsPrune = !state.running.isEmpty && state.awaitingStop
                return (state.finishStopIfEmpty(), needsPrune)
            }
            for waiter in waiters { waiter.resume() }
            if needsPrune { pruneStoppedSessions() }
        }

        private func resumeWaiter(_ id: UUID) {
            let waiter = lock.withLock { $0.stopWaiters.removeValue(forKey: id) }
            waiter?.resume()
        }

        private func waitForStop(timeout: Double) async {
            let id = UUID()
            let timer = DispatchWorkItem { self.resumeWaiter(id) }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let registered = lock.withLock { state in
                        guard state.awaitingStop, !Task.isCancelled else { return false }
                        state.stopWaiters[id] = continuation
                        return true
                    }
                    if registered {
                        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: timer)
                    } else {
                        continuation.resume()
                    }
                }
            } onCancel: {
                self.resumeWaiter(id)
            }
            timer.cancel()
        }

        func waitIfNeeded(settleSeconds: Double? = nil) async throws {
            while true {
                try Task.checkCancellation()
                pruneStoppedSessions()
                let (pausedAt, awaitingStop, stopDeadline, settleUntil) = lock.withLock {
                    ($0.pausedAt, $0.awaitingStop, $0.stopWaitDeadlineHost, $0.settleUntilHost)
                }
                guard pausedAt > 0 else { return }
                let now = ClockSync.hostTimeNow()
                if awaitingStop {
                    let rem = stopDeadline - now
                    if rem <= 0.002 {
                        let waiters = lock.withLock { state -> [CheckedContinuation<Void, Never>]? in
                            guard state.awaitingStop, ClockSync.hostTimeNow() >= state.stopWaitDeadlineHost - 0.002 else { return nil }
                            state.awaitingStop = false
                            state.rearmOnStartUntilHost = 0
                            return state.drainWaiters()
                        }
                        if let waiters {
                            for waiter in waiters { waiter.resume() }
                            let ms = Int(((now - pausedAt) * 1000).rounded())
                            AppLogger.warn("session", "ARKit handoff timed out waiting for capture session stop after \(ms) ms")
                        }
                    } else {
                        await waitForStop(timeout: rem)
                        try Task.checkCancellation()
                    }
                    continue
                }

                let deadline = max(settleUntil, pausedAt + (settleSeconds ?? 0))
                let rem = deadline - now
                if rem > 4.0 {
                    lock.withLock { $0.rearmOnStartUntilHost = 0 }
                    return
                }
                if rem > 0.002 {
                    AppLogger.debug("session", "ARKit handoff settle \(Int((rem * 1000).rounded())) ms")
                    try await Task.sleep(nanoseconds: UInt64(rem * 1_000_000_000))
                    continue
                }
                // A restart or another pause may have raced the snapshot above.
                let settled = lock.withLock { state in
                    guard !state.awaitingStop, state.pausedAt == pausedAt,
                          ClockSync.hostTimeNow() >= state.settleUntilHost - 0.002 else { return false }
                    state.rearmOnStartUntilHost = 0
                    return true
                }
                if settled { return }
            }
        }
    }

    #if !targetEnvironment(simulator)
    private static let shared = Tracker()

    private final class WeakCaptureSession: @unchecked Sendable {
        weak var session: AVCaptureSession?
        init(_ session: AVCaptureSession) { self.session = session }
    }

    private final class ObserverBox: @unchecked Sendable {
        var tokens: [NSObjectProtocol] = []
    }

    private static let observers = OSAllocatedUnfairLock(initialState: ObserverBox())
    #endif

    static func installObserversIfNeeded() {
        #if !targetEnvironment(simulator)
        observers.withLock { box in
            guard box.tokens.isEmpty else { return }
            let center = NotificationCenter.default
            box.tokens.append(center.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: nil, queue: nil) { note in
                guard let session = note.object as? AVCaptureSession else { return }
                let weakSession = WeakCaptureSession(session)
                shared.recordStarted(ObjectIdentifier(session)) { weakSession.session?.isRunning == true }
            })
            box.tokens.append(center.addObserver(forName: AVCaptureSession.didStopRunningNotification, object: nil, queue: nil) { note in
                guard let session = note.object as? AVCaptureSession else { return }
                shared.recordStopped(ObjectIdentifier(session))
            })
            box.tokens.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: nil, queue: nil) { note in
                guard let session = note.object as? AVCaptureSession, !session.isRunning else { return }
                shared.recordStopped(ObjectIdentifier(session))
            })
        }
        #endif
    }

    static func beginPause(wasStarting: Bool, settleSeconds: Double? = nil) {
        #if !targetEnvironment(simulator)
        installObserversIfNeeded()
        shared.beginPause(wasStarting: wasStarting, settleSeconds: settleSeconds)
        #else
        _ = wasStarting
        _ = settleSeconds
        #endif
    }

    static func markPaused(settleSeconds: Double = defaultSettleSeconds) {
        #if !targetEnvironment(simulator)
        shared.markPaused(settleSeconds: settleSeconds)
        #else
        _ = settleSeconds
        #endif
    }

    static func waitIfNeeded(settleSeconds: Double? = nil) async throws {
        #if !targetEnvironment(simulator)
        try await shared.waitIfNeeded(settleSeconds: settleSeconds)
        #else
        _ = settleSeconds
        #endif
    }
}

struct SessionSupersededError: Error, Sendable {}

/// Serialized async state machine enforcing strict `SessionOwner` exclusivity.
/// Coalesces rapid transition requests to the latest target using a monotonic generation counter,
/// cancels superseded in-flight starts, and always awaits full teardown of the active owner before
/// starting the next (never spawning a second conflicting `AVCaptureSession`).
actor SessionCoordinator {
    nonisolated static let defaultWatchdogTimeoutSeconds: Double = 15.0

    struct Request: Sendable {
        let generation: UInt64
        let requestSeq: UInt64?
        let target: SessionOwner
        let forceRestart: Bool
        let keepExistingIfARWorld: Bool
        let allowInPlaceReconfigure: Bool
        let start: @Sendable () async throws -> (@Sendable () async -> Void)
        let onComplete: (@Sendable (Result<SessionOwner, Error>) -> Void)?
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<SessionOwner, Never>
    }

    private(set) var currentOwner: SessionOwner = .none
    private(set) var generation: UInt64 = 0
    private var settledGeneration: UInt64 = 0
    private var inFlightTarget: SessionOwner?
    private var inFlightStartTask: Task<(@Sendable () async -> Void), Error>?
    private var activeNeedsRestart = false
    private var activeTeardown: (@Sendable () async -> Void)?
    private var activeOwnerLabel: String = SessionOwner.none.label
    private var pending: Request?
    private var isDraining = false
    private var didEmitCurrentOwner = true
    private var lastSettleError: SessionProblem?
    // The backend can queue a newer request before this actor sees it. Stamp even teardown
    // notifications with the request being drained, before its start closure has run.
    private var activeRequestSeq: UInt64 = 0
    private var stageToken: UInt64 = 0
    private var activeStage: (label: String, isTeardown: Bool, stalled: Bool)?
    private let slowWarningSeconds: Double
    private let watchdogTimeoutSeconds: Double
    private var waiters: [UInt64: [Waiter]] = [:]
    typealias StateChange = @Sendable (SessionOwner, Bool, SessionProblem?, UInt64) -> Void
    private var onStateChange: StateChange?

    init(
        slowWarningSeconds: Double = 2.5,
        watchdogTimeoutSeconds: Double = defaultWatchdogTimeoutSeconds,
        onStateChange: StateChange? = nil
    ) {
        self.slowWarningSeconds = max(0.1, slowWarningSeconds)
        self.watchdogTimeoutSeconds = max(self.slowWarningSeconds + 0.1, watchdogTimeoutSeconds)
        self.onStateChange = onStateChange
    }

    func setStateChangeHandler(_ handler: StateChange?) {
        self.onStateChange = handler
        if let handler, !didEmitCurrentOwner, !isDraining {
            didEmitCurrentOwner = true
            if case .none = currentOwner {
                handler(.none, false, lastSettleError, activeRequestSeq)
            } else {
                handler(currentOwner, true, lastSettleError, activeRequestSeq)
            }
        }
    }

    /// Cancels any currently running `start` task (e.g. on user-initiated Retry).
    func cancelInFlightStart() {
        inFlightStartTask?.cancel()
    }

    /// Returns the currently stalled stage if the watchdog has fired and it has not yet finished.
    func currentStalledStage() -> (stage: String, isTeardown: Bool)? {
        guard let activeStage, activeStage.stalled else { return nil }
        return (activeStage.label, activeStage.isTeardown)
    }

    private func emitState(_ owner: SessionOwner, ready: Bool, error: SessionProblem?) {
        lastSettleError = error
        if let onStateChange {
            didEmitCurrentOwner = true
            onStateChange(owner, ready, error, activeRequestSeq)
        } else {
            didEmitCurrentOwner = false
        }
    }

    private func submit(
        to target: SessionOwner,
        requestSeq: UInt64? = nil,
        forceRestart: Bool,
        keepExistingIfARWorld: Bool,
        allowInPlaceReconfigure: Bool,
        start: @escaping @Sendable () async throws -> (@Sendable () async -> Void),
        onComplete: (@Sendable (Result<SessionOwner, Error>) -> Void)?
    ) -> UInt64 {
        generation &+= 1
        let gen = generation
        // Preserve a restart requirement against the active/in-flight owner across intermediate
        // coalesced targets (e.g. A(force) -> B -> A must still restart A).
        if forceRestart {
            if target == currentOwner || target == inFlightTarget || target == .none {
                activeNeedsRestart = true
            } else if case .arWorld = target {
                if case .arWorld = currentOwner { activeNeedsRestart = true }
                if case .arWorld = inFlightTarget { activeNeedsRestart = true }
            } else if case .avPhoto = target {
                if case .avPhoto = currentOwner { activeNeedsRestart = true }
                if case .avPhoto = inFlightTarget { activeNeedsRestart = true }
            }
        }
        let matchesActive = (target == currentOwner || target == inFlightTarget)
        let effectiveForce = forceRestart
            || (pending?.target == target && pending?.forceRestart == true)
            || (activeNeedsRestart && matchesActive)
        let canKeep = !effectiveForce && !activeNeedsRestart
        pending = Request(
            generation: gen,
            requestSeq: requestSeq,
            target: target,
            forceRestart: effectiveForce,
            keepExistingIfARWorld: keepExistingIfARWorld && canKeep,
            allowInPlaceReconfigure: allowInPlaceReconfigure && canKeep,
            start: start,
            onComplete: onComplete
        )
        // Cancel a superseded in-flight start immediately so engines can abort before startRunning()
        // or between fallback candidates. drainLoop still awaits completion for strict exclusivity.
        if let runningStart = inFlightStartTask, (target != inFlightTarget || effectiveForce) {
            runningStart.cancel()
        }
        if !isDraining {
            isDraining = true
            // Retain self until drainLoop finishes so queued continuations can never be leaked.
            Task {
                await self.drainLoop()
            }
        }
        return gen
    }

    /// Requests a transition to `target`. If another transition is in flight, replaces any queued
    /// intermediate target so only the latest request executes. Returns the settled `SessionOwner`
    /// once this generation (or a superseding generation) completes.
    @discardableResult
    func transition(
        to target: SessionOwner,
        forceRestart: Bool = false,
        keepExistingIfARWorld: Bool = false,
        allowInPlaceReconfigure: Bool = false,
        start: @escaping @Sendable () async throws -> (@Sendable () async -> Void) = { {} }
    ) async -> SessionOwner {
        let gen = submit(
            to: target,
            forceRestart: forceRestart,
            keepExistingIfARWorld: keepExistingIfARWorld,
            allowInPlaceReconfigure: allowInPlaceReconfigure,
            start: start,
            onComplete: nil
        )
        return await wait(for: gen)
    }

    /// Waits until `gen` (or a superseding generation) settles and returns the settled `SessionOwner`.
    /// Resumes promptly with `currentOwner` if the calling task is cancelled.
    func wait(for gen: UInt64) async -> SessionOwner {
        if gen <= settledGeneration || (!isDraining && pending == nil) || Task.isCancelled {
            return currentOwner
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if gen <= settledGeneration || (!isDraining && pending == nil) || Task.isCancelled {
                    cont.resume(returning: currentOwner)
                } else {
                    waiters[gen, default: []].append(Waiter(id: waiterID, continuation: cont))
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID, gen: gen)
            }
        }
    }

    private func cancelWaiter(id: UUID, gen: UInt64) {
        guard var list = waiters[gen], let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let removed = list.remove(at: idx)
        if list.isEmpty {
            waiters.removeValue(forKey: gen)
        } else {
            waiters[gen] = list
        }
        removed.continuation.resume(returning: currentOwner)
    }

    /// Fire-and-forget transition enqueue; returns the assigned generation counter.
    @discardableResult
    func enqueue(
        to target: SessionOwner,
        requestSeq: UInt64? = nil,
        forceRestart: Bool = false,
        keepExistingIfARWorld: Bool = false,
        allowInPlaceReconfigure: Bool = false,
        start: @escaping @Sendable () async throws -> (@Sendable () async -> Void) = { {} },
        onComplete: (@Sendable (Result<SessionOwner, Error>) -> Void)? = nil
    ) -> UInt64 {
        submit(
            to: target,
            requestSeq: requestSeq,
            forceRestart: forceRestart,
            keepExistingIfARWorld: keepExistingIfARWorld,
            allowInPlaceReconfigure: allowInPlaceReconfigure,
            start: start,
            onComplete: onComplete
        )
    }

    /// Tears down whatever owner is currently active and settles on `.none`.
    func stopAll() async {
        _ = await transition(to: .none, forceRestart: true, start: { {} })
    }

    /// Tears down the active owner only if it is still `expected` and no newer transition is queued.
    func stopIfOwned(by expected: SessionOwner) async {
        guard currentOwner == expected, pending == nil else { return }
        await stopAll()
    }

    /// Returns `true` if `gen` is still the latest requested generation.
    func isCurrent(_ gen: UInt64) -> Bool {
        gen == generation
    }

    private func beginWatchdog(
        stage: String,
        shortLabel: String,
        isTeardown: Bool,
        gen: UInt64
    ) -> (token: UInt64, task: Task<Void, Never>) {
        stageToken &+= 1
        let tok = stageToken
        activeStage = (label: stage, isTeardown: isTeardown, stalled: false)
        let warnSec = slowWarningSeconds
        let timeoutSec = watchdogTimeoutSeconds
        let task = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(warnSec * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleWatchdogSlow(token: tok, stage: stage, seconds: warnSec)
            let rem = max(0.05, timeoutSec - warnSec)
            do {
                try await Task.sleep(nanoseconds: UInt64(rem * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleWatchdogTimeout(
                token: tok,
                stage: stage,
                shortLabel: shortLabel,
                isTeardown: isTeardown,
                gen: gen,
                seconds: timeoutSec
            )
        }
        return (tok, task)
    }

    private func endWatchdog(token: UInt64, task: Task<Void, Never>) {
        task.cancel()
        if stageToken == token {
            activeStage = nil
        }
    }

    private func handleWatchdogSlow(token: UInt64, stage: String, seconds: Double) {
        guard stageToken == token, activeStage != nil else { return }
        AppLogger.warn("session", "slow transition stage (\(String(format: "%.1f", seconds))s): \(stage)")
        AppLogger.shared.flushAsync()
    }

    private func handleWatchdogTimeout(
        token: UInt64,
        stage: String,
        shortLabel: String,
        isTeardown: Bool,
        gen: UInt64,
        seconds: Double
    ) {
        guard stageToken == token, var cur = activeStage else { return }
        // A superseding request still has to wait for this stage to release the camera.
        // Unblock old waiters without reporting the outgoing owner's timeout.
        defer { resumeWaiters(upTo: gen, owner: currentOwner, advanceSettled: false) }
        if !isTeardown { inFlightStartTask?.cancel() }
        AppLogger.error("session", "WATCHDOG: stuck \(String(format: "%.1f", seconds))s in \(stage)")
        AppLogger.shared.flushAsync()
        guard gen == generation else { return }
        cur.stalled = true
        activeStage = cur
        let message = isTeardown
            ? "Camera is slow to release (\(shortLabel))."
            : "Camera timed out starting \(shortLabel)."
        emitState(currentOwner, ready: false, error: SessionProblem(.timedOut, detail: message))
    }

    private func runWatchedTeardown(
        _ teardown: @Sendable () async -> Void,
        label: String,
        nextLabel: String,
        gen: UInt64
    ) async {
        let stage = "teardown \(label) -> \(nextLabel) (gen \(gen))"
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("session", "teardown start \(label) -> \(nextLabel) (gen \(gen))")
        AppLogger.shared.flushAsync()
        let wd = beginWatchdog(stage: stage, shortLabel: label, isTeardown: true, gen: gen)
        await teardown()
        endWatchdog(token: wd.token, task: wd.task)
        let ms = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
        AppLogger.info("session", "teardown done \(label) in \(ms) ms (gen \(gen))")
    }

    private func drainLoop() async {
        while let req = pending {
            pending = nil
            if let seq = req.requestSeq { activeRequestSeq = seq }

            let mustRestart = req.forceRestart || (activeNeedsRestart && req.target == currentOwner)
            let hasValidActive = (currentOwner == .none) || (activeTeardown != nil)

            // Fast-path no-op when already on the exact same owner and no restart requested.
            // Do not re-emit ready=true / error=nil when already emitted, because the active engine
            // may be stopped or interrupted externally and re-emitting would wipe `sessionError`.
            if !mustRestart, hasValidActive, req.target == currentOwner, req.generation == generation {
                if !didEmitCurrentOwner {
                    emitState(currentOwner, ready: currentOwner != .none, error: lastSettleError)
                }
                req.onComplete?(.success(currentOwner))
                if pending == nil {
                    resumeWaiters(upTo: req.generation, owner: currentOwner)
                }
                continue
            }

            // Allow serialized in-place reconfiguration for ARWorld (film <-> scan <-> survey)
            // and AVPhoto (probe <-> cleanPlate <-> chart) without tearing down the underlying session.
            let reconfigureInPlace: Bool = {
                guard !mustRestart, !activeNeedsRestart, activeTeardown != nil else { return false }
                if case .arWorld = currentOwner, case .arWorld = req.target {
                    return req.keepExistingIfARWorld || req.allowInPlaceReconfigure
                }
                if case .avPhoto = currentOwner, case .avPhoto = req.target {
                    return req.allowInPlaceReconfigure
                }
                return false
            }()

            var priorInPlaceTeardown: (@Sendable () async -> Void)?
            var priorInPlaceLabel: String = activeOwnerLabel
            if reconfigureInPlace {
                if pending != nil || req.generation != generation {
                    AppLogger.debug("session", "coalesced stale in-place target \(req.target.label) (gen \(req.generation))")
                    continue
                }
                priorInPlaceTeardown = activeTeardown
                priorInPlaceLabel = activeOwnerLabel
                activeTeardown = nil
                AppLogger.info("session", "reconfigure in-place \(currentOwner.label) -> \(req.target.label) (gen \(req.generation))")
            } else if let teardown = activeTeardown {
                // Always tear down the previous owner completely before starting any new owner.
                activeTeardown = nil
                activeNeedsRestart = false
                let prevLabel = activeOwnerLabel
                activeOwnerLabel = SessionOwner.none.label
                currentOwner = .transitioning(to: req.target.label)
                emitState(currentOwner, ready: false, error: nil)
                await runWatchedTeardown(teardown, label: prevLabel, nextLabel: req.target.label, gen: req.generation)
                currentOwner = .none
            }

            // If a newer request arrived during teardown, skip starting this stale target!
            if pending != nil || req.generation != generation {
                if let priorInPlaceTeardown {
                    activeTeardown = priorInPlaceTeardown
                    activeOwnerLabel = priorInPlaceLabel
                }
                AppLogger.debug("session", "coalesced stale target \(req.target.label) (gen \(req.generation))")
                continue
            }

            if case .none = req.target {
                activeNeedsRestart = false
                currentOwner = .none
                activeOwnerLabel = SessionOwner.none.label
                emitState(.none, ready: false, error: nil)
                req.onComplete?(.success(.none))
                resumeWaiters(upTo: req.generation, owner: .none)
                continue
            }

            activeNeedsRestart = false
            inFlightTarget = req.target
            currentOwner = .transitioning(to: req.target.label)
            emitState(currentOwner, ready: false, error: nil)

            let startT0 = ClockSync.hostTimeNow()
            let startStage = "start \(req.target.label) (gen \(req.generation))"
            AppLogger.info("session", "start enter \(req.target.label) (gen \(req.generation))")
            let startClosure = req.start
            let startTask = Task<(@Sendable () async -> Void), Error>(priority: .userInitiated) {
                try await startClosure()
            }
            inFlightStartTask = startTask
            let wd = beginWatchdog(stage: startStage, shortLabel: req.target.label, isTeardown: false, gen: req.generation)
            do {
                let teardown = try await startTask.value
                endWatchdog(token: wd.token, task: wd.task)
                inFlightStartTask = nil
                inFlightTarget = nil
                let ms = Int(((ClockSync.hostTimeNow() - startT0) * 1000).rounded())
                // If superseded while starting, keep `currentOwner` as `.transitioning` (not `req.target`)
                // so the next loop iteration tears down `activeTeardown` even for a same-target request.
                activeTeardown = teardown
                activeOwnerLabel = req.target.label
                if pending != nil || req.generation != generation {
                    AppLogger.info("session", "superseded during start of \(req.target.label) after \(ms) ms (gen \(req.generation))")
                    if pending == nil, let stale = activeTeardown {
                        activeTeardown = nil
                        activeOwnerLabel = SessionOwner.none.label
                        await runWatchedTeardown(stale, label: req.target.label, nextLabel: SessionOwner.none.label, gen: req.generation)
                        currentOwner = .none
                        emitState(.none, ready: false, error: nil)
                    }
                    continue
                }
                AppLogger.info("session", "start done \(req.target.label) in \(ms) ms (gen \(req.generation))")
                currentOwner = req.target
                emitState(req.target, ready: true, error: nil)
                req.onComplete?(.success(req.target))
                resumeWaiters(upTo: req.generation, owner: req.target)
            } catch {
                let wasStalled = activeStage?.stalled == true
                endWatchdog(token: wd.token, task: wd.task)
                inFlightStartTask = nil
                inFlightTarget = nil
                let ms = Int(((ClockSync.hostTimeNow() - startT0) * 1000).rounded())
                if let priorInPlaceTeardown {
                    await runWatchedTeardown(
                        priorInPlaceTeardown,
                        label: priorInPlaceLabel,
                        nextLabel: pending?.target.label ?? SessionOwner.none.label,
                        gen: req.generation
                    )
                }
                activeTeardown = nil
                activeOwnerLabel = SessionOwner.none.label
                currentOwner = .none
                let isCancel = error is CancellationError || error is SessionSupersededError
                let superseded = pending != nil || req.generation != generation
                let msg = wasStalled
                    ? "Camera timed out starting \(req.target.label)."
                    : error.localizedDescription
                if superseded || (isCancel && !wasStalled) {
                    AppLogger.debug("session", "start cancelled/superseded \(req.target.label) after \(ms) ms (gen \(req.generation)): \(msg)")
                } else {
                    AppLogger.error("session", "failed to start \(req.target.label) after \(ms) ms (gen \(req.generation)): \(msg)")
                }
                if !superseded {
                    let reportedError = wasStalled ? SessionProblem(.timedOut, detail: msg)
                        : (isCancel ? nil : SessionProblem(.startFailed, detail: msg))
                    emitState(.none, ready: false, error: reportedError)
                    let surfaced: Error
                    if wasStalled {
                        surfaced = NSError(domain: "anomaly.witness.session", code: -1, userInfo: [NSLocalizedDescriptionKey: msg])
                    } else {
                        surfaced = isCancel ? CancellationError() : error
                    }
                    req.onComplete?(.failure(surfaced))
                    resumeWaiters(upTo: req.generation, owner: .none)
                }
            }
        }
        isDraining = false
        // Resume any straggler waiters safely in generation order.
        resumeWaiters(upTo: generation, owner: currentOwner)
    }

    private func resumeWaiters(upTo gen: UInt64, owner: SessionOwner, advanceSettled: Bool = true) {
        if advanceSettled, gen > settledGeneration { settledGeneration = gen }
        let keys = waiters.keys.filter { $0 <= gen }.sorted()
        for k in keys {
            if let list = waiters.removeValue(forKey: k) {
                for waiter in list {
                    waiter.continuation.resume(returning: owner)
                }
            }
        }
    }
}
