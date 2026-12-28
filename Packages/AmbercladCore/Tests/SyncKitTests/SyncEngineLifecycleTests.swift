import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Phase 4 Wave B Step 9: sleep/wake, termination persistence + bounded
/// flush, and crash recovery of the persisted playhead.
final class SyncEngineLifecycleTests: XCTestCase {
    private typealias D = EngineTestDefaults

    private func makeSetup() async -> (SyncInMemoryStore, ScriptedTransport, SyncEngine) {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1000)
        return (store, transport, engine)
    }

    // MARK: - Sleep / wake

    func testSleepPausesAndPersistsWithoutPhantomProgress() async throws {
        let (store, transport, engine) = await makeSetup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // started report sent + acked
        await engine.handle(.progress(timeMs: D.midItem), sessionID: D.sessionID, now: 1004)

        // Sleep: the active tracker is paused at its playhead and the paused
        // report + mirror playhead are persisted without network I/O.
        await engine.sleep(now: 1005)
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "sleep enqueues exactly the paused report")
        XCTAssertEqual(rows.first?.kind, .timeline)
        if case .timeline(let report) = try XCTUnwrap(rows.first).payload {
            XCTAssertEqual(report.state, "paused")
            XCTAssertEqual(report.timeMs, D.midItem)
        } else {
            XCTFail("expected a paused timeline payload")
        }
        let mirrorRaw = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw)
        XCTAssertEqual(mirror.positionMs, D.midItem, "paused playhead is persisted at sleep")
        let sessionRaw = try await store.loadSessions(scope: D.scope).first
        let session = try XCTUnwrap(sessionRaw)
        XCTAssertEqual(session.snapshot.mode, .paused)
        XCTAssertEqual(session.snapshot.currentTimeMs, D.midItem)
        let callsAtSleep = await transport.allCalls()
        XCTAssertEqual(callsAtSleep.count, 1, "sleep persists first; no network while sleeping")

        // Steps while asleep drain the paused row and never tick phantom progress.
        await engine.step(now: 1010)
        await engine.step(now: 1040)
        await engine.step(now: 1100)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "started + paused only; no heartbeat ticks while asleep")
        XCTAssertEqual(timeline.first?.report?.state, "playing")
        XCTAssertEqual(timeline.last?.report?.state, "paused")
        XCTAssertEqual(timeline.last?.report?.timeMs, D.midItem)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "the paused row drained normally")
        let mirrorAfterRaw = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirrorAfter = try XCTUnwrap(mirrorAfterRaw)
        XCTAssertEqual(mirrorAfter.positionMs, D.midItem, "no phantom progress while asleep")
        let sessionAfterRaw = try await store.loadSessions(scope: D.scope).first
        let sessionAfter = try XCTUnwrap(sessionAfterRaw)
        XCTAssertEqual(sessionAfter.snapshot.currentTimeMs, D.midItem)
        XCTAssertEqual(sessionAfter.snapshot.mode, .paused)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, D.midItem)
        XCTAssertEqual(item.viewCount, 0)

        // Wake + explicit pause→play resumes the heartbeat cadence.
        await engine.wake(now: 1200)
        await engine.handle(.resumed(timeMs: D.midItem), sessionID: D.sessionID, now: 1201)
        await engine.step(now: 1201)
        let timelineAfterWake = await transport.timelineCalls()
        XCTAssertEqual(timelineAfterWake.count, 3, "resume emits one playing report after wake")
        XCTAssertEqual(timelineAfterWake.last?.report?.state, "playing")
        XCTAssertEqual(timelineAfterWake.last?.report?.timeMs, D.midItem)
        let rowsAfterWake = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterWake.isEmpty)
    }

    func testWakeReconcilesBeforeResumingSend() async throws {
        let (store, transport, engine) = await makeSetup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)
        await engine.handle(.progress(timeMs: D.midItem), sessionID: D.sessionID, now: 1004)
        await engine.sleep(now: 1005)
        await engine.step(now: 1005) // paused report sent + acked
        let timelineBeforeWake = await transport.timelineCalls()
        XCTAssertEqual(timelineBeforeWake.count, 2)

        // While this Mac slept another client completed the item remotely.
        await transport.setItem(D.key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 1500)

        // Wake: reconcile(.wake) observes the remote completion BEFORE any
        // resumed report can be emitted.
        await engine.wake(now: 1200)
        await engine.reconcile(reason: .wake, now: 1200)
        let sessionRaw = try await store.loadSessions(scope: D.scope).first
        let session = try XCTUnwrap(sessionRaw)
        XCTAssertTrue(session.snapshot.completionHandled,
                      "wake reconciliation marked the remote completion handled")
        var rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        var setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "a remote completion is never scrobbled on top")
        let completed = await engine.history(scope: D.scope).filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.sessionID, D.sessionID)

        // Resuming after wake must not re-send a completion-shaped report.
        await engine.handle(.resumed(timeMs: D.midItem), sessionID: D.sessionID, now: 1201)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "already-completed session emits no resumed report")
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1215)
        await engine.step(now: 1215)
        await engine.step(now: 1230)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty)
        let timelineAfter = await transport.timelineCalls()
        XCTAssertEqual(timelineAfter.count, 2, "started + paused only; nothing after wake")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "never double-counted after wake")
    }

    // MARK: - Termination

    func testPrepareForTerminationPersistsStoppedBeforeFlush() async throws {
        let (store, transport, engine) = await makeSetup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)
        await engine.handle(.progress(timeMs: D.midItem), sessionID: D.sessionID, now: 1001)

        let hasWork = await engine.prepareForTermination(now: 1002)
        XCTAssertTrue(hasWork, "an active session has durable work to flush before quitting")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.kind, .timeline)
        XCTAssertEqual(rows.first?.status, .pending)
        if case .timeline(let report) = try XCTUnwrap(rows.first).payload {
            XCTAssertEqual(report.state, "stopped")
            XCTAssertEqual(report.timeMs, D.midItem)
            XCTAssertEqual(report.continuing, true, "stopped below threshold remains resumable")
        } else {
            XCTFail("expected a stopped timeline payload")
        }
        let sessionRaw = try await store.loadSessions(scope: D.scope).first
        let session = try XCTUnwrap(sessionRaw)
        XCTAssertEqual(session.snapshot.mode, .stopped)
        XCTAssertEqual(session.snapshot.currentTimeMs, D.midItem)
        let mirrorRaw = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw)
        XCTAssertEqual(mirror.positionMs, D.midItem)
        let stoppedHistory = await engine.history(scope: D.scope).filter { $0.event == .stopped }
        XCTAssertEqual(stoppedHistory.count, 1)
        XCTAssertEqual(stoppedHistory.first?.positionMs, D.midItem)
        let timelineBeforeFlush = await transport.timelineCalls()
        XCTAssertEqual(timelineBeforeFlush.count, 1, "prepareForTermination persists; flush sends")

        let flushed = await engine.flushForTermination(timeout: 1.0, now: 1003)
        XCTAssertTrue(flushed)
        let rowsAfter = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfter.isEmpty)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2)
        XCTAssertEqual(timeline.last?.report?.state, "stopped")
        XCTAssertEqual(timeline.last?.report?.timeMs, D.midItem)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, D.midItem)
        XCTAssertEqual(item.viewCount, 0)
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty)
    }

    func testTerminationFlushTimeoutLeavesDurableRow() async throws {
        let (store, transport, engine) = await makeSetup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)
        await engine.handle(.progress(timeMs: D.midItem), sessionID: D.sessionID, now: 1001)
        let hasWork = await engine.prepareForTermination(now: 1002)
        XCTAssertTrue(hasWork)

        // The send hangs; the bounded flush times out and keeps the row durable.
        await transport.queueFault(.hang)
        let started = Date()
        let flushed = await engine.flushForTermination(timeout: 0.15, now: 1003)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertFalse(flushed, "a bounded flush that times out reports unfinished work")
        XCTAssertLessThan(elapsed, 2.0, "flush is bounded by the timeout")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "the row stays durable for a later run")
        XCTAssertEqual(rows.first?.kind, .timeline)
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertNotNil(rows.first?.nextAttemptAt)
        if case .timeline(let report) = try XCTUnwrap(rows.first).payload {
            XCTAssertEqual(report.state, "stopped")
            XCTAssertEqual(report.timeMs, D.midItem)
        } else {
            XCTFail("expected a stopped timeline payload")
        }
        let status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.pending, 1)
        XCTAssertEqual(status.connectivity, .offline)
        let mirrorRaw = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw)
        XCTAssertEqual(mirror.positionMs, D.midItem)

        // Simulated next launch: recovery restores and replays the durable row.
        let restarted = await store.copyForRestart()
        let transportB = ScriptedTransport()
        let engineB = makeEngine(store: restarted, transport: transportB)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        let rowsAfterRestart = await engineB.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterRestart.count, 1)
        XCTAssertEqual(rowsAfterRestart.first?.kind, .timeline)
        let mirrorAfterRestartRaw = try await restarted.mirror(scope: D.scope, ratingKey: D.key)
        let mirrorAfterRestart = try XCTUnwrap(mirrorAfterRestartRaw)
        XCTAssertEqual(mirrorAfterRestart.positionMs, D.midItem)
    }

    // MARK: - Crash recovery

    func testCrashRecoveryRestoresPlayheadAndFinalizesSession() async throws {
        let (store, transport, engineA) = await makeSetup()
        await D.begin(engineA, startTimeMs: D.belowThreshold, now: 1000)
        await engineA.step(now: 1000)
        // Seek + progress persist the mirror synchronously; the periodic
        // snapshot carries the playhead without any stop/termination event.
        await engineA.handle(.seeked(timeMs: 260_000), sessionID: D.sessionID, now: 1001)
        await engineA.step(now: 1001)
        await engineA.handle(.progress(timeMs: 600_000), sessionID: D.sessionID, now: 1007)

        let crashedRaw = try await store.loadSessions(scope: D.scope).first
        let crashed = try XCTUnwrap(crashedRaw)
        XCTAssertEqual(crashed.state, .active)
        XCTAssertEqual(crashed.snapshot.currentTimeMs, 600_000)
        let mirrorCrashedRaw = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirrorCrashed = try XCTUnwrap(mirrorCrashedRaw)
        XCTAssertEqual(mirrorCrashed.positionMs, 600_000)
        let rowsAtCrash = await engineA.rows(scope: D.scope)
        XCTAssertTrue(rowsAtCrash.isEmpty)

        // Crash → relaunch from the durable state (a new transport/engine).
        let restarted = await store.copyForRestart()
        let transportB = ScriptedTransport()
        let engineB = makeEngine(store: restarted, transport: transportB)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        await engineB.step(now: 2000)

        let timeline = await transportB.timelineCalls()
        XCTAssertEqual(timeline.count, 1, "recovery emits the single final stopped report")
        XCTAssertEqual(timeline.first?.report?.state, "stopped")
        XCTAssertEqual(timeline.first?.report?.timeMs, 600_000,
                       "stopped at the persisted playhead, never zero")
        let item = await transportB.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 600_000)
        let rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let endedRaw = try await restarted.loadSessions(scope: D.scope).first
        let ended = try XCTUnwrap(endedRaw)
        XCTAssertEqual(ended.state, .ended)
        XCTAssertEqual(ended.snapshot.mode, .stopped)
        XCTAssertEqual(ended.snapshot.currentTimeMs, 600_000)
        let mirrorAfterRaw = try await restarted.mirror(scope: D.scope, ratingKey: D.key)
        let mirrorAfter = try XCTUnwrap(mirrorAfterRaw)
        XCTAssertEqual(mirrorAfter.positionMs, 600_000)
        let setWatched = await transportB.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty)
        // The crashed engine's transport saw only the pre-crash reports.
        let callsBeforeCrash = await transport.timelineCalls()
        XCTAssertEqual(callsBeforeCrash.count, 2)
    }
}
