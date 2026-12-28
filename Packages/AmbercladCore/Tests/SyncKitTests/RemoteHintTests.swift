import XCTest
@testable import SyncKit
@testable import PlexKit

/// Phase 4 Step 14: SSE hint mapping (own-echo filtered), debounce through
/// the engine's existing remote-hint path, and failure fallback to polling.
final class RemoteHintTests: XCTestCase {
    private typealias D = EngineTestDefaults

    private struct StopRun: Error {}

    private actor ScriptedHintSource: HintSource {
        enum Step: Sendable {
            case fail(String)
            case events([PlexNotificationEvent], failAfter: String?)
        }

        private var steps: [Step]
        private(set) var openCount = 0

        init(_ steps: [Step]) {
            self.steps = steps
        }

        func events() async throws -> AsyncThrowingStream<PlexNotificationEvent, Error> {
            openCount += 1
            guard !steps.isEmpty else { throw PlexAPIError.transport("no scripted attempts left") }
            let step = steps.removeFirst()
            switch step {
            case .fail(let message):
                throw PlexAPIError.transport(message)
            case .events(let events, let failAfter):
                return AsyncThrowingStream { continuation in
                    for event in events { continuation.yield(event) }
                    if let failAfter {
                        continuation.finish(throwing: PlexAPIError.transport(failAfter))
                    } else {
                        continuation.finish()
                    }
                }
            }
        }
    }

    private actor Recorder {
        private(set) var modes: [SyncRemoteMode] = []
        private(set) var modesAtHint: [SyncRemoteMode] = []
        private(set) var hints: [RemoteHint] = []
        private(set) var sleeps: [TimeInterval] = []
        private var sleepCount = 0

        func addMode(_ mode: SyncRemoteMode) { modes.append(mode) }
        func addModeAtHint(_ mode: SyncRemoteMode) { modesAtHint.append(mode) }
        func addHint(_ hint: RemoteHint) { hints.append(hint) }
        /// Records one injected backoff sleep; returns true once `stopAfter`
        /// sleeps were requested (the test sleep then aborts the loop).
        func recordSleep(_ delay: TimeInterval, stopAfter: Int) -> Bool {
            sleeps.append(delay)
            sleepCount += 1
            return sleepCount >= stopAfter
        }
    }

    private func note(_ ratingKey: String, client: String?, state: String,
                      viewOffset: Int? = nil, sessionKey: String? = "42") -> PlaySessionStateNotification {
        PlaySessionStateNotification(sessionKey: sessionKey, clientIdentifier: client,
                                     guid: "plex://episode/1", ratingKey: ratingKey,
                                     url: "/library/metadata/\(ratingKey)",
                                     key: "/library/metadata/\(ratingKey)",
                                     viewOffset: viewOffset, state: state)
    }

    func testOwnEchoAndUnknownFieldsAreFiltered() {
        let mapper = RemoteHintMapper(ownClientIdentifier: "own-client")
        let ownEcho = PlexNotificationEvent.playSession(
            note("1142", client: "own-client", state: "playing", viewOffset: 257_362))
        XCTAssertNil(mapper.hint(for: ownEcho, at: 1000), "PMS echoes our own session-state frame")

        let remote = PlexNotificationEvent.playSession(
            note("1142", client: "other-client", state: "paused", viewOffset: 250_000))
        let signal = mapper.hint(for: remote, at: 1001)
        XCTAssertEqual(signal?.ratingKey, "1142")
        XCTAssertEqual(signal?.state, .paused)
        XCTAssertEqual(signal?.viewOffsetMs, 250_000)
        XCTAssertEqual(signal?.clientIdentifier, "other-client")
        XCTAssertEqual(signal?.remoteHint, RemoteHint(ratingKeys: ["1142"], receivedAt: 1001))

        // Missing clientIdentifier is not treated as our echo; missing ratingKey is dropped.
        let anonymous = PlexNotificationEvent.playSession(note("20082", client: nil, state: "stopped"))
        XCTAssertEqual(mapper.hint(for: anonymous, at: 1002)?.state, .stopped)
        let empty = PlexNotificationEvent.playSession(note("", client: "other", state: "playing"))
        XCTAssertNil(mapper.hint(for: empty, at: 1003))

        // Timeline tolerates coarse state too.
        let timeline = PlexNotificationEvent.timeline(
            TimelineEntry(ratingKey: "30001", state: "buffering", time: 5_000))
        let timelineSignal = mapper.hint(for: timeline, at: 1004)
        XCTAssertEqual(timelineSignal?.ratingKey, "30001")
        XCTAssertEqual(timelineSignal?.state, .buffering)
        XCTAssertEqual(timelineSignal?.viewOffsetMs, 5_000)
        XCTAssertEqual(RemoteHintMapper.state(nil), .unknown)
        XCTAssertEqual(RemoteHintMapper.state("weird"), .unknown)
    }

    func testHintMapsToRatingKeyAndDebounces() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1000)
        let mapper = RemoteHintMapper(ownClientIdentifier: "own-client")

        let ownEcho = mapper.hint(for: .playSession(
            note(D.key, client: "own-client", state: "playing")), at: 1000)
        XCTAssertNil(ownEcho)
        let first = try XCTUnwrap(mapper.hint(for: .playSession(
            note(D.key, client: "other-client", state: "paused", viewOffset: 250_000)), at: 1001.0))
        let second = try XCTUnwrap(mapper.hint(for: .playSession(
            note("20082", client: "other-client", state: "stopped")), at: 1001.1))
        XCTAssertEqual(first.remoteHint.ratingKeys, [D.key])
        XCTAssertEqual(second.remoteHint.ratingKeys, ["20082"])

        // Burst: both hints go through the engine's existing remote-hint entry.
        await engine.handleRemoteHint(first.remoteHint, now: 1001.0)
        await engine.handleRemoteHint(second.remoteHint, now: 1001.1)
        await engine.step(now: 1001.3) // trailing debounce (0.5 s after last hint) not due
        let fetchesDuringDebounce = await transport.fetchCalls()
        XCTAssertTrue(fetchesDuringDebounce.isEmpty, "hint burst is debounced")

        await engine.step(now: 1001.65)
        let fetches = await transport.fetchCalls()
        XCTAssertEqual(Set(fetches.compactMap { call -> String? in
            if case .fetch(let key) = call.kind { return key }
            return nil
        }), [D.key, "20082"], "one batch reconciles every hinted key")
        XCTAssertEqual(fetches.count, 2, "one fetch per key for the whole burst")
        let invalidated = await engine.consumeHubInvalidation()
        XCTAssertEqual(invalidated, [D.key, "20082"])
    }

    func testHintSourceFailureFallsBackToPolling() async throws {
        // 1) Connection failures: mode stays polling, backoff grows 2 → 4.
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1000)
        // Seed a pending mirror key so the periodic poll has something to read
        // (proves polling is still alive after the hint source failed).
        let pendingMirror = WatchStateRow(scope: D.scope, ratingKey: D.key, positionMs: 0,
                                          durationMs: D.duration, localUpdatedAt: 1000,
                                          source: .playback, pending: true, title: "The Crossing")
        try await store.commit(SyncCommit(upsertMirror: [pendingMirror]))

        let recorder = Recorder()
        let failing = ScriptedHintSource([.fail("offline"), .fail("offline")])
        let connection = RemoteHintConnection(
            source: failing,
            configuration: .init(ownClientIdentifier: "own-client", baseDelay: 2, maxDelay: 30),
            sleep: { delay in
                if await recorder.recordSleep(delay, stopAfter: 2) { throw StopRun() }
            },
            now: { 1001 },
            onMode: { mode in
                await engine.setRemoteMode(mode)
                await recorder.addMode(mode)
            },
            onHint: { hint in
                await recorder.addHint(hint)
            })
        await connection.run()
        let failModes = await recorder.modes
        XCTAssertEqual(failModes, [.polling, .polling], "connection failures report polling mode")
        let failSleeps = await recorder.sleeps
        XCTAssertEqual(failSleeps, [2, 4], "backoff grows 2 s → 4 s on consecutive failures")
        let failOpenCount = await failing.openCount
        XCTAssertEqual(failOpenCount, 2)
        let statusAfterFailure = await engine.status(scope: D.scope)
        XCTAssertEqual(statusAfterFailure.remoteMode, .polling)

        // Polling backstop still runs on its 10 s cadence after the source failed.
        await engine.step(now: 1010)
        let pollFetches = await transport.fetchCalls()
        XCTAssertEqual(pollFetches.count, 1, "polling continues untouched after hint-source failure")

        // 2) Connected stream: push only while connected; drop → polling + 2 s retry.
        let transportB = ScriptedTransport()
        let engineB = makeEngine(store: store, transport: transportB)
        await engineB.activateScope(D.scope, now: 2000)
        let recorderB = Recorder()
        let remoteEvent = PlexNotificationEvent.playSession(
            note(D.key, client: "other-client", state: "paused", viewOffset: 250_000))
        let ownEvent = PlexNotificationEvent.playSession(
            note(D.key, client: "own-client", state: "playing"))
        let scripted = ScriptedHintSource([
            .events([ownEvent, remoteEvent], failAfter: "stream dropped"),
            .events([], failAfter: "stream dropped again"),
        ])
        let connectionB = RemoteHintConnection(
            source: scripted,
            configuration: .init(ownClientIdentifier: "own-client", baseDelay: 2, maxDelay: 30),
            sleep: { delay in
                if await recorderB.recordSleep(delay, stopAfter: 2) { throw StopRun() }
            },
            now: { 2001 },
            onMode: { mode in
                await engineB.setRemoteMode(mode)
                await recorderB.addMode(mode)
            },
            onHint: { hint in
                let currentMode = await engineB.status(scope: D.scope).remoteMode
                await recorderB.addModeAtHint(currentMode)
                await recorderB.addHint(hint)
                await engineB.handleRemoteHint(hint, now: 2001)
            })
        await connectionB.run()
        let modesB = await recorderB.modes
        XCTAssertEqual(modesB, [.push, .polling, .push, .polling],
                       "push only while connected; any drop returns to polling")
        let modesAtHint = await recorderB.modesAtHint
        XCTAssertEqual(modesAtHint, [.push], "hints are forwarded only while connected")
        let hintsB = await recorderB.hints
        XCTAssertEqual(hintsB.map(\.ratingKeys), [[D.key]], "own echo was filtered out")
        let sleepsB = await recorderB.sleeps
        XCTAssertEqual(sleepsB, [2, 2], "reconnect backoff resets to base after a connected stream")
        let statusB = await engineB.status(scope: D.scope)
        XCTAssertEqual(statusB.remoteMode, .polling, "stream failure leaves polling mode")
        XCTAssertEqual(statusB.scope, D.scope)

        // The forwarded hint is still processed by the existing debounced path
        // after the stream failed, and polling mode remains usable.
        await engineB.step(now: 2001.6)
        let fetchB = await transportB.fetchCalls()
        XCTAssertTrue(fetchB.contains { call in
            if case .fetch(let key) = call.kind { return key == D.key }
            return false
        }, "hints flow through the engine's existing debounce/reconcile path")
    }

    func testReconnectAfterFailureThenConnectedStreamResetsWait() async throws {
        // Regression (verifier m1): after consecutive failures raise the backoff
        // (2 → 4 → next wait 8), a stream that connects and then drops must
        // reconnect after the *base* delay, not the elevated one. Old ordering
        // captured `wait = delay` before the connected-reset, yielding [2, 4, 8].
        let recorder = Recorder()
        let scripted = ScriptedHintSource([
            .fail("offline"),
            .fail("offline"),
            .events([], failAfter: "stream dropped"),
            .fail("offline again"),
        ])
        let connection = RemoteHintConnection(
            source: scripted,
            configuration: .init(ownClientIdentifier: "own-client", baseDelay: 2, maxDelay: 30),
            sleep: { delay in
                if await recorder.recordSleep(delay, stopAfter: 3) { throw StopRun() }
            },
            now: { 3001 },
            onMode: { mode in await recorder.addMode(mode) },
            onHint: { _ in })
        await connection.run()
        let sleeps = await recorder.sleeps
        XCTAssertEqual(sleeps, [2, 4, 2],
                       "failure backoff grows 2 → 4, then a connected-then-dropped stream waits the base 2 s again")
        let modes = await recorder.modes
        XCTAssertEqual(modes, [.polling, .polling, .push, .polling],
                       "push only reported while the stream was connected")
    }
}
