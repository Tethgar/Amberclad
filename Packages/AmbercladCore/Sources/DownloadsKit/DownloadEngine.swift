import Foundation
import PlexKit

// MARK: - Resolution (app supplies; engine never sees a token)

/// What the engine asks the app to resolve for one download before every
/// start/resume: the live part URL + auth headers + expected size, re-derived
/// from CURRENT metadata. The stored `part_key` is diagnostics only and is
/// never used to build a request (PLAN §7 Step 4, §9 "stale part key").
///
/// The plan sketched `resolve: (String) -> ResolvedDownloadSource`, but a bare
/// ratingKey cannot carry the media/part coordinates needed to pick the part;
/// this request struct is the conservative correction (recorded deviation).
public struct DownloadResolveRequest: Sendable, Equatable {
    public var ratingKey: String
    public var mediaIndex: Int
    public var partIndex: Int
    public var variant: DownloadVariant

    public init(ratingKey: String, mediaIndex: Int = 0, partIndex: Int = 0,
                variant: DownloadVariant = .original) {
        self.ratingKey = ratingKey
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
        self.variant = variant
    }
}

/// One resolved fetch: token-free URL + the header dictionary that carries the
/// credential. The engine adds `Range`/`If-Range` itself (it owns resume
/// state); `partKey` is the freshly resolved key stored for diagnostics only.
public struct ResolvedDownloadSource: Sendable, Equatable {
    public var url: URL
    public var headers: [String: String]
    public var expectedSize: Int64?
    public var container: String?
    public var partKey: String?

    public init(url: URL, headers: [String: String], expectedSize: Int64? = nil,
                container: String? = nil, partKey: String? = nil) {
        self.url = url
        self.headers = headers
        self.expectedSize = expectedSize
        self.container = container
        self.partKey = partKey
    }
}

// MARK: - Artwork

/// An artwork fetch request (poster or backdrop) for one downloaded item.
public struct DownloadArtworkRequest: Sendable, Equatable {
    public var ratingKey: String
    public var kind: DownloadPaths.ArtworkKind
    /// The Plex thumb/art key, when the snapshot carried one.
    public var sourceKey: String?

    public init(ratingKey: String, kind: DownloadPaths.ArtworkKind, sourceKey: String? = nil) {
        self.ratingKey = ratingKey
        self.kind = kind
        self.sourceKey = sourceKey
    }
}

/// Artwork bytes handed back by the app's image loader.
public struct ArtworkBytes: Sendable, Equatable {
    public var data: Data
    public init(data: Data) { self.data = data }
}

/// On-demand integrity check result for one completed download.
public struct DownloadVerification: Sendable, Equatable {
    public var fileExists: Bool
    public var bytesMatch: Bool
    public var hashMatch: Bool
    public var isVerified: Bool { fileExists && bytesMatch && hashMatch }

    public init(fileExists: Bool, bytesMatch: Bool, hashMatch: Bool) {
        self.fileExists = fileExists
        self.bytesMatch = bytesMatch
        self.hashMatch = hashMatch
    }
}

// MARK: - Transfer outcome (internal)

/// The terminal state of one transfer, as observed by the engine after the
/// transport returns. The sink records it; the engine acts on it.
enum TransferOutcome: Sendable, Equatable {
    case completed
    case failed(kind: DownloadFailureKind, message: String)
}

// MARK: - The .part-backed sink

/// One transfer's byte pipeline: applies the range policy to the response head,
/// appends body chunks into the `.part` file, and records the terminal outcome.
/// Restart is expressed by removing the `.part` (append then recreates it from
/// zero) because `truncateFile(atOffset: 0)` was measured unreliable here.
actor PartTransferSink: DownloadSink {
    private let fileSystem: any DownloadFileSystem
    private let partURL: URL
    private var expectedTotal: Int64?
    private let resumeOffset: Int64

    private var outcome: TransferOutcome?
    /// Set by the engine when the transfer is paused/cancelled/deleted/wiped
    /// or superseded by a newer generation. Once set, the sink refuses every
    /// further write, so even a transport that does not observe task
    /// cancellation cannot append to the `.part` of a paused/removed row or
    /// finalize a stale generation.
    private var invalidated = false
    private var bytesReceived: Int64 = 0
    /// ETag / Last-Modified from the most recent response head; the engine
    /// persists these so a resume can send `If-Range` (PLAN §5).
    private var responseETag: String?
    private var responseLastModified: String?
    /// The engine hands in a callback so response validators are persisted the
    /// moment the head arrives — not only at completion — which is what makes
    /// `If-Range` available when a paused/interrupted transfer later resumes.
    private let onValidators: (@Sendable (String?, String?) async -> Void)?
    /// Transfer generation owns validator writes as well as byte writes.
    private let generation: Int

    init(fileSystem: any DownloadFileSystem, partURL: URL,
         expectedTotal: Int64?, resumeOffset: Int64, generation: Int,
         onValidators: (@Sendable (String?, String?) async -> Void)? = nil) {
        self.fileSystem = fileSystem
        self.partURL = partURL
        self.expectedTotal = expectedTotal
        self.resumeOffset = resumeOffset
        self.generation = generation
        self.onValidators = onValidators
    }

    /// The engine calls this when the row is paused/cancelled/deleted/wiped or
    /// superseded by a newer generation. From here on the sink refuses every
    /// write (see the guards below); the outcome stays nil so the engine's
    /// post-transfer handling treats the transfer as cancelled, not failed.
    func invalidate() {
        invalidated = true
    }

    func didReceiveResponse(facts: RangeResponseFacts) async throws -> TransferDirective {
        // Already terminal (abort/complete earlier) or invalidated? Stop.
        if outcome != nil || invalidated { return .abort(TransferError.cancelled) }
        // A 416 can be the first response to reveal the resource total when
        // Compatible queue metadata did not include one. Never use an error
        // body's Content-Length; only a 2xx length or Content-Range total is
        // resource metadata. Carrying it into finalization prevents an
        // oversized partial from being accepted with an unknown partSize.
        if expectedTotal == nil {
            expectedTotal = facts.contentRange?.total
                ?? (facts.statusCode >= 200 && facts.statusCode < 300 ? facts.contentLength : nil)
                ?? facts.unsatisfiedTotal
        }
        let decision = DownloadRangePolicy.decide(facts: facts,
                                                  resumeOffset: resumeOffset,
                                                  expectedTotal: expectedTotal)
        switch decision {
        case .append(let offset):
            // Validators belong only to an accepted response. Assign both
            // values, including nil, so an omitted validator clears stale state.
            responseETag = facts.etag
            responseLastModified = facts.lastModified
            if let onValidators {
                await onValidators(facts.etag, facts.lastModified)
            }
            return .append(offset: offset)
        case .restartFromZero:
            // Removal is mandatory: appending after a failed removal would
            // mix two different resources in one partial file.
            do {
                try fileSystem.removeIfExists(at: partURL)
            } catch {
                let transferError = TransferError.fileFailure(for: error)
                guard case .fileFailure(let kind) = transferError else {
                    return .abort(transferError)
                }
                outcome = .failed(kind: kind, message: kind.userMessage)
                return .abort(transferError)
            }
            responseETag = facts.etag
            responseLastModified = facts.lastModified
            if let onValidators {
                await onValidators(facts.etag, facts.lastModified)
            }
            bytesReceived = 0
            return .restart
        case .alreadyComplete:
            outcome = .completed
            return .abort(TransferError.cancelled)
        case .sizeMismatch(let expected, let observed):
            outcome = .failed(kind: .sizeMismatch,
                              message: "Expected \(expected ?? observed) bytes; server reported \(observed).")
            return .abort(TransferError.invalidResponse("size mismatch"))
        case .fail(let kind):
            outcome = .failed(kind: kind, message: kind.userMessage)
            return .abort(TransferError.http(status: 0, snippet: kind.userMessage))
        }
    }

    func didReceiveData(_ data: Data) async throws {
        guard outcome == nil, !invalidated else { return }
        do {
            try fileSystem.append(data: data, to: partURL)
        } catch {
            if error is CancellationError { throw error }
            // Injected file systems may throw a raw POSIX/Foundation error.
            // Normalize it here so the engine cannot mislabel a local write
            // failure as a network failure.
            throw TransferError.fileFailure(for: error)
        }
        bytesReceived += Int64(data.count)
    }

    func didComplete() async throws {
        guard outcome == nil, !invalidated else { return }
        outcome = .completed
    }

    func didFail(error: TransferError) async {
        guard outcome == nil, !invalidated else { return }
        switch error {
        case .transport:
            outcome = .failed(kind: .network, message: DownloadFailureKind.network.userMessage)
        case .http(let status, let snippet):
            let kind = DownloadRangePolicy.failureKind(forStatus: status)
            outcome = .failed(kind: kind,
                              message: snippet.isEmpty ? kind.userMessage : snippet)
        case .writeFailure:
            outcome = .failed(kind: .diskFull, message: DownloadFailureKind.diskFull.userMessage)
        case .fileFailure(let kind):
            outcome = .failed(kind: kind, message: kind.userMessage)
        case .invalidResponse(let detail):
            outcome = .failed(kind: .serverError, message: detail)
        case .cancelled:
            // A cancellation is not a failure; leave the outcome unset so the
            // engine (which initiated the cancel) drives the state change.
            ()
        }
    }

    /// The terminal outcome once the transport has returned (nil if still
    /// running or cancelled without a verdict).
    func currentOutcome() -> TransferOutcome? { outcome }

    /// The resource total learned from an accepted response (including a 416),
    /// when the row did not already know its expected size.
    func capturedExpectedTotal() -> Int64? { expectedTotal }

    /// The ETag observed on the response head, if any.
    func capturedETag() -> String? { responseETag }

    /// The Last-Modified observed on the response head, if any.
    func capturedLastModified() -> String? { responseLastModified }
}

// MARK: - Engine

/// The download engine (Phase 6 PLAN Step 4). An actor that owns the queue
/// lifecycle for one scope: enqueue → resolve → transfer (Range-resuming) →
/// validate → hash → atomic rename, with bounded concurrency, crash recovery,
/// and redacted failure classification. All side effects go through the
/// injected `store`, `fileSystem`, `resolve`, `artwork`, `now`, and `sleep`,
/// so the engine is fully deterministic under test.
public actor DownloadEngine {
    let store: any DownloadsStore
    let transport: any DownloadTransferring
    let fileSystem: any DownloadFileSystem
    let rootProvider: @Sendable (DownloadRootKind) -> URL?
    let resolve: @Sendable (DownloadResolveRequest) async throws -> ResolvedDownloadSource
    let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes?
    let now: @Sendable () -> TimeInterval
    let sleep: @Sendable (TimeInterval) async throws -> Void

    var activeScope: DownloadScope?
    private var preferences: DownloadPreferences
    /// Which root new downloads land in. The coordinator flips this when the
    /// user picks a custom folder or resets to the container.
    var defaultRootKind: DownloadRootKind = .container
    /// downloadID → the running transfer task (one task per id; bounded by
    /// `preferences.maxConcurrent`).
    var activeTasks: [String: Task<Void, Never>] = [:]
    /// downloadID → the sink of the running transfer. Pause/cancel/delete/
    /// wipe/deactivate invalidate the sink so a transport that does not
    /// observe task cancellation still cannot append to the `.part` of a
    /// paused or removed row.
    var activeSinks: [String: PartTransferSink] = [:]
    /// downloadID → the current transfer generation (bumped on every start).
    /// A finishing transfer reports its generation; only the current one may
    /// clear the bookkeeping or finalize, so a stale transfer (superseded by
    /// pause/cancel/resume) cannot clobber the live task or rename a `.part`
    /// it no longer owns.
    var transferGenerations: [String: Int] = [:]
    /// Monotonic source of generation numbers (actor-isolated). Numbers are
    /// NEVER derived from `transferGenerations` values: dict entries get
    /// pruned (cancel/delete/wipe/deactivate, generation-matched finishes),
    /// and deriving "(map ?? 0) + 1" from a pruned entry would restart
    /// numbering at 1 — reusing a number an older in-flight (non-cancellable)
    /// transfer still carries, which would let that stale outcome match the
    /// new transfer's generation. The counter makes every number unique for
    /// the engine's lifetime, so "stale is always stale" holds unconditionally.
    private var nextGeneration: Int = 0
    /// The `/downloadQueue` client for Compatible-variant downloads
    /// (Phase 6 Step 11). The app coordinator injects an adapter over the
    /// server session; nil disables compatible enqueueing (the cycle then
    /// surfaces an actionable failure — never a silent original fallback).
    var compatibleQueueClient: (any DownloadQueueClient)?
    /// Compatible rows with a poll cycle in flight. One cycle per row at a
    /// time: a scheduled re-pump and a user-action pump can overlap (both
    /// read the row as `.queued` before either writes), so the cycle claims
    /// the id synchronously under actor isolation and the loser bails —
    /// otherwise a stale backpressure upsert would clobber the fetch's
    /// `.downloading` row.
    var inFlightCycles: Set<String> = []
    /// The generation owned by each active Compatible queue cycle. It is
    /// shared with the later byte fetch so queue polling and transfer startup
    /// cannot validate different generations of the same row.
    var compatibleCycleGenerations: [String: Int] = [:]
    /// Original-variant resolve/start claim. Unlike activeTasks, this is set
    /// before the resolver await and remains set until the transfer is
    /// registered, preventing two pumps from passing the post-resolve check.
    var inFlightStarts: Set<String> = []

    /// Installs (or clears) the Compatible-variant queue client.
    public func setCompatibleQueueClient(_ client: (any DownloadQueueClient)?) {
        compatibleQueueClient = client
    }

    public init(store: any DownloadsStore,
                transport: any DownloadTransferring,
                fileSystem: any DownloadFileSystem,
                rootProvider: @Sendable @escaping (DownloadRootKind) -> URL?,
                resolve: @Sendable @escaping (DownloadResolveRequest) async throws -> ResolvedDownloadSource,
                artwork: @Sendable @escaping (DownloadArtworkRequest) async -> ArtworkBytes?,
                now: @Sendable @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
                sleep: @Sendable @escaping (TimeInterval) async throws -> Void = {
                    try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000))
                },
                preferences: DownloadPreferences = DownloadPreferences()) {
        self.store = store
        self.transport = transport
        self.fileSystem = fileSystem
        self.rootProvider = rootProvider
        self.resolve = resolve
        self.artwork = artwork
        self.now = now
        self.sleep = sleep
        self.preferences = preferences
    }

    /// Current epoch seconds as integer (matches the store's INTEGER columns).
    func nowInt() -> Int { Int(now()) }

    /// Sets where new downloads land (container vs a user-selected custom root).
    public func setDefaultRootKind(_ kind: DownloadRootKind) {
        defaultRootKind = kind
    }

    // MARK: - Lifecycle

    /// Activates a scope: normalises rows left `downloading` by a crash/quit
    /// (resume from the `.part` offset when valid, else pause), then pumps.
    public func activate(scope: DownloadScope,
                         preferences: DownloadPreferences = DownloadPreferences()) async {
        self.activeScope = scope
        self.preferences = preferences
        await recoverInterrupted(scope)
        await pump()
    }

    /// Stops the engine: cancels in-flight tasks and normalises `downloading`
    /// rows to `paused` (the `.part` survives; next launch resumes).
    public func deactivate() async {
        for (_, sink) in activeSinks { await sink.invalidate() }
        for (_, task) in activeTasks { task.cancel() }
        activeTasks.removeAll()
        activeSinks.removeAll()
        transferGenerations.removeAll() // no live transfers; prune so the map
                                        // does not accumulate a per-row entry
        compatibleCycleGenerations.removeAll()
        if let scope = activeScope {
            await normalizeInterrupted(scope)
        }
        activeScope = nil
    }

    /// Crash/quit recovery: a row still `downloading` becomes `queued` when
    /// its `.part` is resumable (exists and below the expected total), else
    /// `paused`. Mirrors the state machine's `reactivated`/`appDeactivated`.
    private func recoverInterrupted(_ scope: DownloadScope) async {
        let records = (try? await store.records(scope: scope)) ?? []
        for var record in records where record.status == .downloading {
            let partURL = partURL(for: record)
            let onDisk = fileSystem.size(at: partURL) ?? 0
            let expected = record.partSize
            let resumable = fileSystem.exists(at: partURL)
                && (expected == nil || onDisk < expected!)
            if resumable {
                record.status = .queued
                record.startedAt = nil
                record.nextAttemptAt = nil
            } else {
                record.status = .paused
            }
            record.updatedAt = nowInt()
            try? await store.upsert(record)
        }
    }

    /// Quit normalisation (deactivate): `downloading` → `paused`, keeping the
    /// `.part` for the next launch.
    private func normalizeInterrupted(_ scope: DownloadScope) async {
        let records = (try? await store.records(scope: scope)) ?? []
        for var record in records where record.status == .downloading {
            record.status = .paused
            record.updatedAt = nowInt()
            try? await store.upsert(record)
        }
    }

    // MARK: - Enqueue

    /// Queues one item version/part/variant. Builds the immutable snapshot,
    /// rejects a duplicate of the same (item, version, part, variant), runs the
    /// disk-space pre-check, then schedules.
    public func enqueue(item: PlexMetadata, mediaIndex: Int = 0, partIndex: Int = 0,
                        variant: DownloadVariant = .original,
                        serverName: String? = nil,
                        policy: DownloadWatchPolicy = DownloadWatchPolicy()) async throws -> DownloadRecord {
        guard let scope = activeScope else {
            throw DownloadError.storeFailure("engine is not activated")
        }
        // Duplicate guard: the unique index is (server, user, ratingKey, media,
        // part, variant), so an existing row for the tuple blocks a re-enqueue.
        let existing = try await store.records(scope: scope, ratingKey: item.ratingKey)
        if existing.contains(where: {
            $0.mediaIndex == mediaIndex && $0.partIndex == partIndex && $0.variant == variant
        }) {
            throw DownloadError.invalidTransition(status: .queued,
                                                  attempted: "enqueue a duplicate of an existing download")
        }

        let snapshot = DownloadSnapshot(item: item, mediaIndex: mediaIndex, partIndex: partIndex,
                                        profile: variant.label, serverName: serverName,
                                        policy: policy, capturedAt: nowInt(), serverID: scope.serverID)
        let id = UUID().uuidString
        let rootKind = defaultRootKind
        let relativePath = DownloadPaths.mediaRelativePath(
            title: item.title, year: item.year, ratingKey: item.ratingKey,
            profileLabel: variant.label, container: snapshot.container,
            partIndex: partIndex, partCount: snapshot.partCount,
            versionID: DownloadPaths.versionIdentity(item: item, mediaIndex: mediaIndex,
                                                      partIndex: partIndex))
        let tempRelativePath = DownloadPaths.partialRelativePath(id: id)
        let posterPath = DownloadPaths.artworkRelativePath(id: id, kind: .poster)
        let backdropPath = DownloadPaths.artworkRelativePath(id: id, kind: .backdrop)

        // Disk-space pre-check against the active root.
        if let root = rootProvider(rootKind), let expected = snapshot.partSize,
           let available = fileSystem.freeCapacity(at: root) {
            let remaining = max(0, expected)
            if !DownloadSpacePolicy.isSufficient(remainingBytes: remaining, availableBytes: available) {
                throw DownloadError.insufficientSpace(
                    required: DownloadSpacePolicy.requiredBytes(remainingBytes: remaining),
                    available: available)
            }
        }

        let record = DownloadRecord(id: id, scope: scope, ratingKey: item.ratingKey,
                                    mediaType: item.type,
                                    parentRatingKey: item.parentRatingKey,
                                    grandparentRatingKey: item.grandparentRatingKey,
                                    librarySectionID: snapshot.librarySectionID,
                                    title: item.title,
                                    seriesTitle: item.grandparentTitle,
                                    episodeCode: episodeCode(for: item),
                                    year: item.year,
                                    durationMS: (item.duration ?? 0) > 0 ? item.duration : nil,
                                    variant: variant, mediaIndex: mediaIndex, partIndex: partIndex,
                                    partCount: snapshot.partCount,
                                    partKey: snapshot.resolvedPartKey,
                                    partSize: snapshot.partSize,
                                    container: snapshot.container,
                                    profileLabel: variant.label,
                                    rootKind: rootKind,
                                    relativePath: relativePath,
                                    tempRelativePath: tempRelativePath,
                                    artworkPosterPath: posterPath,
                                    artworkBackdropPath: backdropPath,
                                    status: .queued,
                                    availability: .unknown,
                                    snapshot: snapshot,
                                    createdAt: nowInt(),
                                    updatedAt: nowInt())
        try await store.upsert(record)
        await pump()
        return record
    }

    /// Cosmetic episode code ("S01E02") for episodes; nil for everything else.
    func episodeCode(for item: PlexMetadata) -> String? {
        guard item.type == "episode", let season = item.parentIndex, let episode = item.index else {
            return nil
        }
        return String(format: "S%02dE%02d", season, episode)
    }

    // MARK: - User actions

    public func pause(id: String) async throws {
        guard let scope = activeScope, var record = try await store.record(id: id, scope: scope) else {
            throw DownloadError.itemNotFound(id: id)
        }
        guard let transition = DownloadStateMachine.transition(status: record.status, event: .pauseRequested,
                                                                now: nowInt(), attempts: record.attempts) else {
            throw DownloadError.invalidTransition(status: record.status, attempted: "pause")
        }
        // Retire the row before the first suspension. Compatible queue cycles
        // and original resolvers use this same generation fence.
        retireGeneration(id)
        compatibleCycleGenerations.removeValue(forKey: id)
        if let sink = activeSinks[id] { await sink.invalidate() }
        activeSinks.removeValue(forKey: id)
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        // The row stays but its transfer is superseded: the generation was
        // advanced above so an in-flight outcome from the old one is
        // unconditionally stale (a non-cancellable transport can still deliver
        // it later).
        record.status = transition.status
        record.updatedAt = nowInt()
        try await store.upsert(record)
    }

    public func resume(id: String) async throws {
        guard let scope = activeScope, var record = try await store.record(id: id, scope: scope) else {
            throw DownloadError.itemNotFound(id: id)
        }
        guard let transition = DownloadStateMachine.transition(status: record.status, event: .resumeRequested,
                                                                now: nowInt(), attempts: record.attempts) else {
            throw DownloadError.invalidTransition(status: record.status, attempted: "resume")
        }
        // A resume is a new operation, even if an older queue cycle has not
        // returned yet. Invalidate it before publishing the queued state.
        retireGeneration(id)
        compatibleCycleGenerations.removeValue(forKey: id)
        record.status = transition.status
        record.nextAttemptAt = nil
        record.updatedAt = nowInt()
        try await store.upsert(record)
        await pump()
    }

    public func retry(id: String) async throws {
        guard let scope = activeScope, var record = try await store.record(id: id, scope: scope) else {
            throw DownloadError.itemNotFound(id: id)
        }
        guard let transition = DownloadStateMachine.transition(status: record.status, event: .retryRequested,
                                                                now: nowInt(), attempts: record.attempts) else {
            throw DownloadError.invalidTransition(status: record.status, attempted: "retry")
        }
        retireGeneration(id)
        compatibleCycleGenerations.removeValue(forKey: id)
        // Compatible: ask the server to restart the queue item before
        // re-polling (best effort — the cycle re-adds a gone item).
        if record.variant == .compatible, let itemID = record.queueItemID,
           let client = compatibleQueueClient {
            do {
                if let queueID = try await store.queueState(scope: scope)?.queueID {
                    try? await client.restartItem(queueID: queueID, itemID: itemID)
                }
            } catch { /* restart failed — the poll cycle re-adds if needed */ }
        }
        record.status = transition.status
        record.nextAttemptAt = nil
        record.failureKind = nil
        record.errorMessage = nil
        record.attempts = 0 // manual retry starts a fresh backoff ladder
        record.updatedAt = nowInt()
        try await store.upsert(record)
        await pump()
    }

    public func cancel(id: String) async throws {
        guard let scope = activeScope, let record = try await store.record(id: id, scope: scope) else {
            throw DownloadError.itemNotFound(id: id)
        }
        guard let transition = DownloadStateMachine.transition(status: record.status, event: .cancelRequested,
                                                                now: nowInt(), attempts: record.attempts) else {
            throw DownloadError.invalidTransition(status: record.status, attempted: "cancel")
        }
        // Invalidate queue polling before the queue DELETE await; a late cycle
        // must not write a row that this action is about to remove.
        retireGeneration(id)
        compatibleCycleGenerations.removeValue(forKey: id)
        // Compatible: tell the server's queue to drop the item (best effort —
        // the local cancel must not fail on a queue cleanup error).
        if record.variant == .compatible, let itemID = record.queueItemID,
           let client = compatibleQueueClient {
            do {
                if let queueID = try await store.queueState(scope: scope)?.queueID {
                    try? await client.deleteItem(queueID: queueID, itemID: itemID)
                }
            } catch { /* queue lookup failed — the local cancel proceeds */ }
        }
        // Delete the row before removing files. If the store delete fails, the
        // row and its files remain consistent and the active transfer is left
        // untouched. After a successful delete, invalidate before file removal
        // so a non-cancellable writer cannot recreate the partial.
        try await store.delete(id: id, scope: scope)
        if let sink = activeSinks[id] { await sink.invalidate() }
        activeSinks.removeValue(forKey: id)
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        transferGenerations.removeValue(forKey: id)
        var cleanupFailed = false
        if transition.removesFiles {
            do {
                try deleteRecordFiles(record)
            } catch {
                cleanupFailed = true
            }
        }
        // The row is already gone. Always pump the next eligible row, then
        // report incomplete file cleanup without skipping queue progress.
        await pump()
        if cleanupFailed {
            throw DownloadError.transferFailure("One or more download files could not be removed.")
        }
    }

    public func delete(id: String) async throws {
        guard let scope = activeScope, let record = try await store.record(id: id, scope: scope) else {
            throw DownloadError.itemNotFound(id: id)
        }
        guard let transition = DownloadStateMachine.transition(status: record.status, event: .deleteRequested,
                                                                now: nowInt(), attempts: record.attempts) else {
            throw DownloadError.invalidTransition(status: record.status, attempted: "delete")
        }
        retireGeneration(id)
        compatibleCycleGenerations.removeValue(forKey: id)
        try await store.delete(id: id, scope: scope)
        if let sink = activeSinks[id] { await sink.invalidate() }
        activeSinks.removeValue(forKey: id)
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        transferGenerations.removeValue(forKey: id)
        var cleanupFailed = false
        if transition.removesFiles {
            do {
                try deleteRecordFiles(record)
            } catch {
                cleanupFailed = true
            }
        }
        await pump()
        if cleanupFailed {
            throw DownloadError.transferFailure("One or more download files could not be removed.")
        }
    }

    /// Removes every completed download in the scope (files + rows).
    public func clearFinished() async throws {
        guard let scope = activeScope else { return }
        let records = try await store.records(scope: scope)
        var cleanupFailed = false
        for record in records where record.status == .completed {
            // Row-first ordering ensures a failed store delete cannot leave a
            // row pointing at an already-missing final file.
            try await store.delete(id: record.id, scope: scope)
            do {
                try deleteRecordFiles(record)
            } catch {
                cleanupFailed = true
            }
        }
        await pump()
        if cleanupFailed {
            throw DownloadError.transferFailure("One or more download files could not be removed.")
        }
    }

    /// Removes all files for a row, attempting every path and reporting an
    /// incomplete cleanup. The caller deletes the row first, so a failure can
    /// never leave a live row pointing at a missing file.
    private func deleteRecordFiles(_ record: DownloadRecord) throws {
        guard let root = rootProvider(record.rootKind) else {
            throw DownloadError.transferFailure("The download folder is unavailable.")
        }
        var failed = false
        let urls = [
            record.relativePath.map { DownloadPaths.resolve(root, relativePath: $0) },
            record.artworkPosterPath.map { DownloadPaths.resolve(root, relativePath: $0) },
            record.artworkBackdropPath.map { DownloadPaths.resolve(root, relativePath: $0) },
            partURL(for: record),
        ].compactMap { $0 }
        for url in urls {
            do { try fileSystem.removeIfExists(at: url) } catch { failed = true }
        }
        if failed {
            throw DownloadError.transferFailure("One or more download files could not be removed.")
        }
    }

    /// On-demand integrity check of a completed download.
    public func verify(id: String) async throws -> DownloadVerification {
        guard let scope = activeScope, let record = try await store.record(id: id, scope: scope) else {
            throw DownloadError.itemNotFound(id: id)
        }
        guard let root = rootProvider(record.rootKind), let relative = record.relativePath else {
            return DownloadVerification(fileExists: false, bytesMatch: false, hashMatch: false)
        }
        let fileURL = DownloadPaths.resolve(root, relativePath: relative)
        let exists = fileSystem.exists(at: fileURL)
        let actualBytes = fileSystem.size(at: fileURL) ?? 0
        let bytesMatch = record.byteCount == nil || actualBytes == record.byteCount!
        let computed = fileSystem.sha256(at: fileURL)
        let hashMatch = record.sha256 == nil || (computed != nil && computed == record.sha256)
        return DownloadVerification(fileExists: exists, bytesMatch: bytesMatch, hashMatch: hashMatch)
    }

    /// Wipes the active scope: cancels its tasks, removes every row's files,
    /// then clears the rows. Returns one result per wiped scope.
    public func wipeScope() async throws -> [DownloadWipeResult] {
        guard let scope = activeScope else { return [] }
        let records = try await store.records(scope: scope)
        // Wipe the rows first. A failed wipe leaves both rows and files intact;
        // after success, invalidate writers before attempting file cleanup.
        let result = try await store.wipeScope(scope)
        for (_, sink) in activeSinks { await sink.invalidate() }
        for (_, task) in activeTasks { task.cancel() }
        activeTasks.removeAll()
        activeSinks.removeAll()
        transferGenerations.removeAll()
        compatibleCycleGenerations.removeAll()
        var cleanupFailed = false
        for record in records {
            do { try deleteRecordFiles(record) } catch { cleanupFailed = true }
        }
        if cleanupFailed {
            throw DownloadError.transferFailure("One or more download files could not be removed after the scope wipe.")
        }
        return [result]
    }

    /// All records of the active scope (UI feed).
    public func records() async throws -> [DownloadRecord] {
        guard let scope = activeScope else { return [] }
        return try await store.records(scope: scope)
    }

    // MARK: - Scheduling

    func partURL(for record: DownloadRecord) -> URL {
        // Relative to the record's root; the coordinator guarantees the root.
        guard let root = rootProvider(record.rootKind), let temp = record.tempRelativePath else {
            // Fall back to a container-rooted path so tests without a root still work.
            return URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Amberclad/.partial/\(record.id).part")
        }
        return DownloadPaths.resolve(root, relativePath: temp)
    }

    /// Starts eligible queued/due records up to the concurrency bound.
    func pump() async {
        guard let scope = activeScope else { return }
        let records = (try? await store.records(scope: scope)) ?? []
        let nowSeconds = nowInt()
        var eligible: [DownloadRecord] = []
        for record in records {
            guard activeTasks[record.id] == nil,
                  !inFlightStarts.contains(record.id),
                  !inFlightCycles.contains(record.id) else { continue }
            switch record.status {
            case .queued:
                // Compatible rows also wait on the server's queue: the
                // `queuePollAfter` column gates re-polling (Step 11).
                if record.variant == .compatible,
                   let poll = record.queuePollAfter, poll > nowSeconds {
                    continue
                }
                if record.nextAttemptAt == nil || record.nextAttemptAt! <= nowSeconds {
                    eligible.append(record)
                }
            case .failed:
                if let kind = record.failureKind, kind.isTransient,
                   let next = record.nextAttemptAt, next <= nowSeconds {
                    eligible.append(record)
                }
            default:
                continue
            }
        }
        eligible.sort { $0.createdAt < $1.createdAt } // FIFO
        let claimed = Set(activeTasks.keys).union(inFlightStarts).union(inFlightCycles).count
        let slots = preferences.maxConcurrent - claimed
        guard slots > 0 else { return }
        for record in eligible.prefix(slots) {
            await startRecord(record)
        }
    }

    /// Advances the row's transfer generation by one. Every in-flight outcome
    /// from an earlier generation is then unconditionally stale for
    /// `handleTransferOutcome` / `handleSetupFailure`, which only act while the
    /// generation they report is still the current one. Called when a user
    /// action supersedes a running transfer (pause) and at the top of a start
    /// (before the resolve await), so a stale outcome can never finalize or
    /// fail a row a newer transfer is about to own. cancel / delete / wipe /
    /// deactivate instead *prune* the entry (the row leaves or the scope goes),
    /// which also makes any earlier generation stale (`nil != generation`).
    ///
    /// Numbers come from the engine-level monotonic `nextGeneration` counter,
    /// never from this dict's values — pruning an entry can therefore never
    /// cause a generation number to be reused while an older in-flight
    /// transfer still carries it (the dict maps rowId → *current* generation
    /// for the equality gate; the counter guarantees uniqueness).
    @discardableResult
    func retireGeneration(_ recordID: String) -> Int {
        nextGeneration += 1
        transferGenerations[recordID] = nextGeneration
        return nextGeneration
    }

    // MARK: - One transfer

    /// Registers one transfer generation and launches its task. Bumps the
    /// row's generation, tracks the sink (so pause/cancel/delete/wipe can
    /// invalidate it) and the task, then runs the transport to the sink. The
    /// task reports its generation back: only the current generation clears
    /// the bookkeeping or finalizes, so a transfer superseded by a pause/
    /// cancel/resume can neither append to the `.part` nor clobber the live
    /// task's entry.
    func beginTransfer(recordID: String, httpRequest: DownloadHTTPRequest,
                       sink: PartTransferSink, partURL: URL, finalURL: URL?, root: URL,
                       generation: Int) {
        // The caller claimed this monotonic generation before any resolver or
        // queue await; the sink carries the same value for validator fencing.
        transferGenerations[recordID] = generation
        activeSinks[recordID] = sink
        let capturedTransport = transport
        let task = Task {
            do {
                try await capturedTransport.run(httpRequest, sink: sink)
            } catch {
                // A sink exception must also close the write gate on every exit
                // path, including transports that throw before didFail.
                await sink.invalidate()
                await self.handleSetupFailure(recordID: recordID, error: error, generation: generation)
                return
            }
            let outcome = await sink.currentOutcome()
            let resourceTotal = await sink.capturedExpectedTotal()
            let etag = await sink.capturedETag()
            let lastModified = await sink.capturedLastModified()
            await self.handleTransferOutcome(recordID: recordID, outcome: outcome,
                                             generation: generation,
                                             partURL: partURL, finalURL: finalURL, root: root,
                                             resourceTotal: resourceTotal,
                                             etag: etag, lastModified: lastModified)
        }
        activeTasks[recordID] = task
    }

    private func startRecord(_ record: DownloadRecord) async {
        // Claim before any await, including the compatible queue cycle and the
        // original resolver. The defer runs only after transfer registration or
        // an abort, so overlapping pumps cannot both pass the status check.
        guard inFlightStarts.insert(record.id).inserted else { return }
        defer { inFlightStarts.remove(record.id) }
        guard let scope = activeScope else { return }
        // Compatible-variant rows poll the server's `/downloadQueue` item
        // first; the byte fetch starts through the same transfer machinery
        // once the item is ready (Step 11).
        if record.variant == .compatible {
            await runCompatibleCycle(record)
            return
        }
        guard let root = rootProvider(record.rootKind) else {
            // The destination root is unavailable (e.g. a revoked bookmark):
            // surface an actionable permission failure, never fall back silently.
            var broken = record
            broken.status = .failed
            broken.failureKind = .permissionDenied
            broken.errorMessage = DownloadFailureKind.permissionDenied.userMessage
            broken.updatedAt = nowInt()
            try? await store.upsert(broken)
            return
        }
        let partURL = DownloadPaths.resolve(root, relativePath: record.tempRelativePath ?? DownloadPaths.partialRelativePath(id: record.id))
        let finalURL = record.relativePath.map { DownloadPaths.resolve(root, relativePath: $0) }

        var resumeOffset = fileSystem.size(at: partURL) ?? 0
        let expectedTotal = record.partSize

        // Already on disk (resume past the end): finalise without a transfer.
        if let expected = expectedTotal, resumeOffset >= expected, fileSystem.exists(at: partURL) {
            await finalizeCompleted(record, partURL: partURL, finalURL: finalURL, root: root)
            return
        }

        // Advance the row's generation *before* the resolve await below. The
        // resolve suspends the actor, so a stale outcome from an earlier
        // generation must already be stale by the time it can land here (a
        // pause/cancel advanced the generation when the user acted; this also
        // covers a fresh start and any re-pump). Without it, a finishing
        // earlier transfer could finalize/fail the row in the window between
        // this start's `.downloading` upsert and its `beginTransfer`.
        let startGeneration = retireGeneration(record.id)

        // Re-resolve from live metadata before every start/resume.
        let request = DownloadResolveRequest(ratingKey: record.ratingKey,
                                             mediaIndex: record.mediaIndex,
                                             partIndex: record.partIndex,
                                             variant: record.variant)
        let source: ResolvedDownloadSource
        do {
            source = try await resolve(request)
        } catch {
            await handleStartFailure(recordID: record.id, scope: scope,
                                     generation: startGeneration, error: error)
            return
        }

        // The resolver suspended the actor. Revalidate both the generation and
        // the current row before any further write; pause/cancel/delete/wipe/
        // deactivate all invalidate this claim. Use the fresh row, never the
        // pre-await snapshot, for the subsequent upsert.
        guard activeScope == scope,
              transferGenerations[record.id] == startGeneration else { return }
        guard let current = try? await store.record(id: record.id, scope: scope) else { return }
        guard activeScope == scope,
              transferGenerations[record.id] == startGeneration,
              current.status == .queued || current.status == .failed else { return }

        // The partial length is disk truth and may have changed while the
        // resolver was suspended; recompute it before constructing Range.
        resumeOffset = fileSystem.size(at: partURL) ?? 0

        // Re-check space with the freshly resolved total.
        let freshExpected = source.expectedSize ?? current.partSize
        if let freshExpected, let available = fileSystem.freeCapacity(at: root) {
            let remaining = max(0, freshExpected - resumeOffset)
            if !DownloadSpacePolicy.isSufficient(remainingBytes: remaining, availableBytes: available) {
                var full = current
                full.status = .failed
                full.failureKind = .diskFull
                full.errorMessage = DownloadFailureKind.diskFull.userMessage
                full.updatedAt = nowInt()
                try? await store.upsert(full)
                return
            }
        }

        var headers = source.headers
        if resumeOffset > 0 {
            headers["Range"] = "bytes=\(resumeOffset)-"
            if let etag = current.etag { headers["If-Range"] = etag }
        }
        let httpRequest = DownloadHTTPRequest(url: source.url, headers: headers)

        // Persist the freshly resolved part key + size as diagnostics.
        var refreshed = current
        refreshed.partKey = source.partKey
        refreshed.partSize = source.expectedSize ?? current.partSize
        refreshed.container = source.container ?? current.container
        refreshed.status = .downloading
        refreshed.startedAt = nowInt()
        refreshed.failureKind = nil
        refreshed.errorMessage = nil
        refreshed.nextAttemptAt = nil
        refreshed.updatedAt = nowInt()
        try? await store.upsert(refreshed)
        // The upsert itself suspends. A pause/cancel/delete/wipe may have won
        // while it was in flight; never register a transfer for a stale row.
        guard activeScope == scope,
              transferGenerations[record.id] == startGeneration else { return }

        do {
            try fileSystem.ensureDirectory(at: DownloadPaths.partialDirectory(root))
        } catch {
            let transferError = TransferError.fileFailure(for: error)
            guard case .fileFailure(let failureKind) = transferError else { return }
            var denied = refreshed
            denied.status = .failed
            denied.failureKind = failureKind
            denied.errorMessage = failureKind.userMessage
            denied.updatedAt = nowInt()
            try? await store.upsert(denied)
            return
        }

        let sink = PartTransferSink(fileSystem: fileSystem, partURL: partURL,
                                    expectedTotal: freshExpected, resumeOffset: resumeOffset,
                                    generation: startGeneration,
                                    onValidators: { etag, lastModified in
                                        await self.persistValidators(recordID: record.id,
                                                                     generation: startGeneration,
                                                                     etag: etag, lastModified: lastModified)
                                    })
        beginTransfer(recordID: record.id, httpRequest: httpRequest, sink: sink,
                      partURL: partURL, finalURL: finalURL, root: root,
                      generation: startGeneration)
    }

    /// Persists a response's ETag / Last-Modified as soon as the head arrives,
    /// so a paused or interrupted transfer can advertise `If-Range` when it
    /// later resumes. A no-op when the response carried neither validator.
    func persistValidators(recordID: String, generation: Int,
                          etag: String?, lastModified: String?) async {
        guard let scope = activeScope,
              transferGenerations[recordID] == generation else { return }
        guard let record = try? await store.record(id: recordID, scope: scope) else { return }
        // Revalidate after the store await; a pause/cancel/wipe may have landed.
        guard activeScope == scope,
              transferGenerations[recordID] == generation,
              record.status == .downloading else { return }
        var updated = record
        // Both values are assigned: a new response without ETag/Last-Modified
        // clears validators from an older resource instead of leaving stale ones.
        updated.etag = etag
        updated.lastModified = lastModified
        updated.updatedAt = nowInt()
        try? await store.upsert(updated)
    }

    func handleSetupFailure(recordID: String, error: Error, generation: Int) async {
        // Only the current generation acts. A stale transfer (superseded by a
        // pause/cancel/resume that advanced the generation, or by a wipe/
        // deactivate that pruned it) must not clear the live task's bookkeeping
        // nor record a failure on a row it no longer owns — the user action
        // already drove the state change.
        guard transferGenerations[recordID] == generation else { return }
        activeTasks.removeValue(forKey: recordID)
        activeSinks.removeValue(forKey: recordID)
        // The transfer ended and no newer one owns the row yet: prune the
        // generation so the map does not accumulate a per-row entry (a retry's
        // `beginTransfer` starts a fresh generation).
        transferGenerations.removeValue(forKey: recordID)
        // Cancellation (a task cancelled by pause/cancel/quit, or a transport
        // surfacing TransferError.cancelled) is not a failure. `classifySetupError`
        // returns nil for it, so this path simply ends.
        guard let (kind, message) = classifySetupError(error) else { return }
        guard let scope = activeScope,
              let record = try? await store.record(id: recordID, scope: scope) else { return }
        guard activeScope == scope,
              transferGenerations[recordID] == nil,
              record.status == .downloading else { return } // a user action already moved it on
        await applyFailure(record, kind: kind, message: message)
    }

    /// A resolve failure before the transfer starts: classify and record the
    /// failure (the row is still `queued`; `applyFailure` moves it to `failed`
    /// and keeps/removes the `.part` per the kind).
    private func handleStartFailure(recordID: String, scope: DownloadScope,
                                    generation: Int, error: Error) async {
        // A resolve cancelled mid-flight is not a failure. On every error path,
        // re-read and fence the row: a late resolver throw after pause/cancel/
        // delete/wipe/deactivate must not resurrect or fail a newer state.
        guard let (kind, message) = classifySetupError(error) else { return }
        guard activeScope == scope,
              transferGenerations[recordID] == generation,
              let record = try? await store.record(id: recordID, scope: scope) else { return }
        guard activeScope == scope,
              transferGenerations[recordID] == generation,
              record.status == .queued || record.status == .failed else { return }
        await applyFailure(record, kind: kind, message: message)
    }

    func handleTransferOutcome(recordID: String, outcome: TransferOutcome?, generation: Int,
                               partURL: URL, finalURL: URL?, root: URL,
                               resourceTotal: Int64?, etag: String?, lastModified: String?) async {
        // A stale generation (superseded by a pause/cancel/resume while it ran)
        // must not clear the live task's bookkeeping or finalize a `.part` it
        // no longer owns.
        guard transferGenerations[recordID] == generation else {
            await pump()
            return
        }
        activeTasks.removeValue(forKey: recordID)
        activeSinks.removeValue(forKey: recordID)
        // The transfer ended and this was the current generation: prune the
        // generation so a finished row does not leave a per-row entry behind
        // (a retry's `beginTransfer` starts a fresh generation).
        transferGenerations.removeValue(forKey: recordID)
        guard let scope = activeScope,
              let record = try? await store.record(id: recordID, scope: scope) else {
            return
        }
        guard activeScope == scope,
              transferGenerations[recordID] == nil,
              record.status == .downloading else {
            // Paused/cancelled/deleted by a user action while the transfer ran.
            await pump()
            return
        }
        // Persist the response validators so a later resume can send If-Range.
        var updated = record
        // A 416 may have supplied the only known resource total. Persist it
        // before finalization so the exact-size guard cannot be skipped.
        if updated.partSize == nil { updated.partSize = resourceTotal }
        // Assign both values, including nil: a new resource response that omits
        // a validator must clear the previous resource's If-Range state.
        updated.etag = etag
        updated.lastModified = lastModified
        switch outcome {
        case .completed:
            await finalizeCompleted(updated, partURL: partURL, finalURL: finalURL, root: root)
        case .failed(let kind, let message):
            await applyFailure(updated, kind: kind, message: message)
        case nil:
            // Cancelled without a verdict (pause/cancel already handled it).
            await pump()
        }
        await pump()
    }

    private func finalizeCompleted(_ record: DownloadRecord, partURL: URL,
                                   finalURL: URL?, root: URL) async {
        let actualBytes = fileSystem.size(at: partURL) ?? 0
        let expected = record.partSize
        // A nil `partSize` skips the exact-total check by design: Compatible
        // rows only learn their total once the server's queue item completes,
        // so there is nothing to compare against. The SHA-256 is still recorded
        // below; only the size-mismatch guard is unavailable in that case.
        if let expected, actualBytes != expected {
            // The bytes on disk do not match the expected total.
            try? fileSystem.removeIfExists(at: partURL)
            var mismatched = record
            mismatched.status = .failed
            mismatched.failureKind = .sizeMismatch
            mismatched.errorMessage = DownloadFailureKind.sizeMismatch.userMessage
            mismatched.updatedAt = nowInt()
            try? await store.upsert(mismatched)
            return
        }
        // Atomic .part → final rename (same root/volume).
        if let finalURL {
            do {
                try fileSystem.ensureDirectory(at: finalURL.deletingLastPathComponent())
                try fileSystem.move(from: partURL, to: finalURL)
            } catch {
                var moved = record
                moved.status = .failed
                moved.failureKind = .permissionDenied
                moved.errorMessage = DownloadFailureKind.permissionDenied.userMessage
                moved.updatedAt = nowInt()
                try? await store.upsert(moved)
                return
            }
        }
        let hash = fileSystem.sha256(at: finalURL ?? partURL)
        var completed = record
        completed.status = .completed
        completed.byteCount = actualBytes
        completed.sha256 = hash
        completed.completedAt = nowInt()
        completed.availability = .ok
        completed.failureKind = nil
        completed.errorMessage = nil
        completed.updatedAt = nowInt()
        // Capture artwork before the terminal upsert so a `.completed` row
        // implies the artwork files are already on disk.
        await captureArtwork(for: completed, root: root)
        try? await store.upsert(completed)
    }

    private func captureArtwork(for record: DownloadRecord, root: URL) async {
        let snapshot = record.snapshot
        for kind in [DownloadPaths.ArtworkKind.poster, .backdrop] {
            let sourceKey = kind == .poster ? snapshot.posterKey : snapshot.backdropKey
            guard let sourceKey else { continue }
            let relative = kind == .poster ? record.artworkPosterPath : record.artworkBackdropPath
            guard let relative else { continue }
            let request = DownloadArtworkRequest(ratingKey: record.ratingKey, kind: kind, sourceKey: sourceKey)
            if let bytes = await artwork(request) {
                try? fileSystem.append(data: bytes.data, to: DownloadPaths.resolve(root, relativePath: relative))
            }
        }
    }

    /// Applies a classified failure: transient keeps the `.part` and schedules
    /// a backoff retry; terminal removes the `.part` and never auto-retries.
    private func applyFailure(_ record: DownloadRecord, kind: DownloadFailureKind, message: String) async {
        var updated = record
        updated.attempts += 1
        updated.status = .failed
        updated.failureKind = kind
        updated.errorMessage = message
        updated.updatedAt = nowInt()
        if kind.isTransient {
            updated.nextAttemptAt = nowInt() + DownloadStateMachine.backoffSeconds(attempt: updated.attempts)
            // Keep the `.part` for resume.
            let delay = Double(max(0, updated.nextAttemptAt! - nowInt()))
            Task {
                try? await self.sleep(delay)
                await self.pump()
            }
        } else {
            updated.nextAttemptAt = nil
            try? fileSystem.removeIfExists(at: partURL(for: record))
        }
        try? await store.upsert(updated)
    }

    /// Classifies a setup/transport error into a persisted failure. Returns nil
    /// when the error is a cancellation — a task cancelled by pause/cancel/quit
    /// (`CancellationError`) or a transport surfacing `TransferError.cancelled`
    /// — because a cancellation is never recorded as a failure; callers skip it.
    private func classifySetupError(_ error: Error) -> (DownloadFailureKind, String)? {
        if error is CancellationError { return nil }
        if let transferError = error as? TransferError {
            switch transferError {
            case .transport: return (.network, DownloadFailureKind.network.userMessage)
            case .http(let status, let snippet):
                let kind = DownloadRangePolicy.failureKind(forStatus: status)
                return (kind, snippet.isEmpty ? kind.userMessage : snippet)
            case .writeFailure: return (.diskFull, DownloadFailureKind.diskFull.userMessage)
            case .fileFailure(let kind): return (kind, kind.userMessage)
            case .invalidResponse(let detail): return (.serverError, detail)
            case .cancelled: return nil // cancellation, not a failure
            }
        }
        return (.network, DownloadFailureKind.network.userMessage)
    }

    /// Availability reconciliation mapping (Step 9 helper): the engine exposes
    /// the pure mapping so the coordinator can apply it after a reconnect.
    public static func mapEntitlementOutcome(statusCode: Int,
                                             expectedSize: Int64?,
                                             observedSize: Int64?,
                                             etagChanged: Bool) -> DownloadAvailability {
        switch statusCode {
        case 404: return .remoteRemoved
        case 403, 401: return .restricted
        case 200..<300:
            if etagChanged { return .sourceChanged }
            if let expected = expectedSize, let observed = observedSize, expected != observed {
                return .sourceChanged
            }
            return .ok
        default: return .unknown
        }
    }

    /// Applies an availability outcome to one record (reconciliation never
    /// deletes files).
    public func updateAvailability(id: String, availability: DownloadAvailability) async throws {
        guard let scope = activeScope, var record = try await store.record(id: id, scope: scope) else {
            throw DownloadError.itemNotFound(id: id)
        }
        record.availability = availability
        record.updatedAt = nowInt()
        try await store.upsert(record)
    }
}
