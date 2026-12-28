import Foundation
import PlexKit

// MARK: - Compatible-variant lifecycle (Phase 6 Step 11, PLAN §7)

/// The engine's `/downloadQueue` driver. A Compatible row enqueues like an
/// original (same snapshot/paths/labels — `variant.label` says "Compatible
/// (transcoded)", never original), then the pump routes it through the queue
/// cycle instead of the part resolver: ensure the scope's queue id (persisted
/// in `download_queue_state`), associate the item (persisted on the row's
/// `queue_item_id`), poll until the server says ready, and fetch the bytes
/// through the *same* transfer machinery — Content-Length validation via the
/// range policy, final byte count + SHA-256 at completion, atomic `.part`
/// rename. Queue failures are manual-retry only; cancel DELETEs the item and
/// retry restarts it. DV Profile 5 is blocked client-side before any request.
extension DownloadEngine {
    /// Queues one item as a Compatible (server-transcoded) download. Dolby
    /// Vision Profile 5 items are rejected up front — Plex cannot transcode
    /// them, and the block fires before any queue request is issued.
    public func enqueueCompatible(item: PlexMetadata, mediaIndex: Int = 0, partIndex: Int = 0,
                                  serverName: String? = nil,
                                  policy: DownloadWatchPolicy = DownloadWatchPolicy()) async throws -> DownloadRecord {
        guard let scope = activeScope else {
            throw DownloadError.storeFailure("engine is not activated")
        }
        // DV P5 block — before any queue client call (PLAN §7 Step 11).
        guard !CompatibleQueuePolicy.isBlockedDolbyVisionProfile5(item, mediaIndex: mediaIndex,
                                                                  partIndex: partIndex) else {
            throw DownloadError.queueFailure(
                "Dolby Vision Profile 5 cannot be transcoded. Download the Original instead.")
        }
        // Duplicate guard: the unique index is (server, user, ratingKey,
        // media, part, variant), so an existing compatible row for the tuple
        // blocks a re-enqueue.
        let existing = try await store.records(scope: scope, ratingKey: item.ratingKey)
        if existing.contains(where: {
            $0.mediaIndex == mediaIndex && $0.partIndex == partIndex && $0.variant == .compatible
        }) {
            throw DownloadError.invalidTransition(status: .queued,
                                                  attempted: "enqueue a duplicate of an existing download")
        }

        let snapshot = DownloadSnapshot(item: item, mediaIndex: mediaIndex, partIndex: partIndex,
                                        profile: DownloadVariant.compatible.label, serverName: serverName,
                                        policy: policy, capturedAt: nowInt(), serverID: scope.serverID)
        let id = UUID().uuidString
        let rootKind = defaultRootKind
        let relativePath = DownloadPaths.mediaRelativePath(
            title: item.title, year: item.year, ratingKey: item.ratingKey,
            profileLabel: DownloadVariant.compatible.label, container: snapshot.container,
            partIndex: partIndex, partCount: snapshot.partCount)
        let tempRelativePath = DownloadPaths.partialRelativePath(id: id)
        let posterPath = DownloadPaths.artworkRelativePath(id: id, kind: .poster)
        let backdropPath = DownloadPaths.artworkRelativePath(id: id, kind: .backdrop)

        // The transcode output size is unknown until the server reports it:
        // `partSize` stays nil (no admission pre-check on an unknown total).
        // The fetch sets it from the item's transcode size / the media
        // request, and the range policy validates Content-Length against it.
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
                                    variant: .compatible, mediaIndex: mediaIndex, partIndex: partIndex,
                                    partCount: snapshot.partCount,
                                    partKey: snapshot.resolvedPartKey,
                                    partSize: nil,
                                    container: snapshot.container,
                                    profileLabel: DownloadVariant.compatible.label,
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

    // MARK: - Queue cycle

    /// One poll cycle for a due Compatible row. Runs inside `pump`'s
    /// isolation but awaits queue-client calls (the actor reenters at await
    /// points), so every write re-reads the row and requires it to still be
    /// `.queued` — a pause/cancel landing mid-cycle simply stops the cycle.
    func runCompatibleCycle(_ record: DownloadRecord) async {
        // One cycle per row at a time (see `inFlightCycles`): the claim is
        // synchronous under actor isolation, so an overlapping pump bails
        // instead of double-polling the item.
        guard inFlightCycles.insert(record.id).inserted else { return }
        defer { inFlightCycles.remove(record.id) }
        guard let scope = activeScope else { return }
        guard let client = compatibleQueueClient else {
            // Compatible was requested but no queue client is installed (the
            // store subsystem degraded, say): surface an actionable failure —
            // never silently fall back to original bytes.
            await applyQueueFailure(record, kind: .serverError,
                                    message: "Compatible downloads are unavailable right now.")
            return
        }

        // 1. Queue id: the scope's persisted id, else get-or-create + persist.
        let queueID: String
        if let state = await queueStateOrNil(scope: scope), !state.queueID.isEmpty {
            queueID = state.queueID
        } else {
            do {
                queueID = try await client.ensureQueue()
            } catch {
                await applyQueueFailure(record, kind: .network,
                                        message: "Could not reach the download queue.")
                return
            }
            try? await store.setQueueState(DownloadQueueState(queueID: queueID,
                                                              updatedAt: nowInt()), scope: scope)
        }

        // 2. Item association: persisted on the row; add when missing. The
        //    association is persisted immediately — a failure or a later
        //    restart needs the item id even if the row never reaches a fetch.
        var itemID = record.queueItemID
        if itemID == nil || itemID!.isEmpty {
            do {
                itemID = try await client.addItem(queueID: queueID, ratingKey: record.ratingKey)
            } catch {
                await applyQueueFailure(record, kind: .network,
                                        message: "Could not add the item to the download queue.")
                return
            }
            if var associated = await freshQueuedRecord(record.id, scope: scope) {
                associated.queueItemID = itemID
                associated.updatedAt = nowInt()
                try? await store.upsert(associated)
            }
        }

        // 3. Poll the item's state. A gone item (the server dropped it) is
        //    re-added once, then polling continues.
        let state: CompatibleQueueItemState
        do {
            state = try await client.itemState(queueID: queueID, itemID: itemID!)
        } catch {
            do {
                itemID = try await client.addItem(queueID: queueID, ratingKey: record.ratingKey)
            } catch {
                await applyQueueFailure(record, kind: .network,
                                        message: "Could not reach the download queue.")
                return
            }
            if var requeued = await freshQueuedRecord(record.id, scope: scope) {
                requeued.queueItemID = itemID
                requeued.queueStatus = CompatibleQueuePolicy.queueStatusLabel(.waiting)
                requeued.queuePollAfter = nowInt()
                requeued.updatedAt = nowInt()
                try? await store.upsert(requeued)
            }
            scheduleRepump(after: CompatibleQueuePolicy.minPollInterval)
            return
        }

        // 4. Terminal statuses fail the row with the server's text. Queue
        //    failures are manual-retry only (no automatic backoff loop):
        //    retry restarts the item server-side, then polling resumes.
        if CompatibleQueuePolicy.mapStatus(state.status) == .failed {
            let kind: DownloadFailureKind = state.status == .expired ? .restricted : .serverError
            await applyQueueFailure(record, kind: kind,
                                    message: state.errorText ?? kind.userMessage,
                                    serverText: state.errorText)
            return
        }

        // 5. Not terminal: probe the media request (a one-byte range through
        //    the app adapter; 503 = still transcoding).
        let media: CompatibleMediaRequest
        do {
            media = try await client.mediaRequest(queueID: queueID, itemID: itemID!)
        } catch {
            await applyQueueFailure(record, kind: .network,
                                    message: "Could not reach the download queue.")
            return
        }

        switch media {
        case .backpressure(let retryAfter):
            // Still transcoding: wait the server's hint (clamped by the
            // policy) and poll again; without a hint, the status's cadence.
            // The row stays `.queued` — not a failure — and `queuePollAfter`
            // gates the next pump.
            let delay = retryAfter.flatMap {
                CompatibleQueuePolicy.retryDelay(statusCode: 503, retryAfterSeconds: $0)
            } ?? CompatibleQueuePolicy.pollInterval(for: state.status)
            if var waiting = await freshQueuedRecord(record.id, scope: scope) {
                waiting.queueItemID = itemID
                waiting.queueStatus = CompatibleQueuePolicy.queueStatusLabel(state.status)
                waiting.queuePollAfter = nowInt() + Int(delay)
                waiting.updatedAt = nowInt()
                try? await store.upsert(waiting)
            }
            scheduleRepump(after: delay)
        case .ready(let url, let headers, let expectedSize):
            await startCompatibleFetch(record, itemID: itemID!, state: state,
                                       url: url, headers: headers, expectedSize: expectedSize)
        }
    }

    // MARK: - Byte fetch (same machinery as original transfers)

    /// Starts the byte fetch for a ready Compatible item: the media request's
    /// URL/headers go through the regular transport → `.part` sink → range
    /// policy → validate → SHA-256 → atomic rename path, so integrity and
    /// recovery behave exactly as for originals.
    private func startCompatibleFetch(_ record: DownloadRecord, itemID: String,
                                      state: CompatibleQueueItemState,
                                      url: URL, headers: [String: String],
                                      expectedSize: Int64?) async {
        guard let scope = activeScope, let root = rootProvider(record.rootKind) else {
            await applyQueueFailure(record, kind: .permissionDenied,
                                    message: DownloadFailureKind.permissionDenied.userMessage)
            return
        }
        // Re-read: a pause/cancel may have landed during the queue polls.
        guard var fresh = await freshQueuedRecord(record.id, scope: scope) else { return }
        let partURL = DownloadPaths.resolve(root,
                                            relativePath: fresh.tempRelativePath ?? DownloadPaths.partialRelativePath(id: fresh.id))
        let finalURL = fresh.relativePath.map { DownloadPaths.resolve(root, relativePath: $0) }
        let resumeOffset = fileSystem.size(at: partURL) ?? 0

        // Expected total: the media request's size wins, else the item's
        // transcode size. The range policy validates Content-Length against
        // this; finalizeCompleted validates the final byte count.
        let expected = expectedSize ?? state.size
        if let expected, let available = fileSystem.freeCapacity(at: root) {
            let remaining = max(0, expected - resumeOffset)
            if !DownloadSpacePolicy.isSufficient(remainingBytes: remaining, availableBytes: available) {
                var full = fresh
                full.status = .failed
                full.failureKind = .diskFull
                full.errorMessage = DownloadFailureKind.diskFull.userMessage
                full.updatedAt = nowInt()
                try? await store.upsert(full)
                return
            }
        }

        var fetchHeaders = headers
        if resumeOffset > 0 {
            fetchHeaders["Range"] = "bytes=\(resumeOffset)-"
            if let etag = fresh.etag { fetchHeaders["If-Range"] = etag }
        }

        fresh.queueItemID = itemID
        if let expected { fresh.partSize = expected }
        fresh.queueStatus = CompatibleQueuePolicy.queueStatusLabel(state.status)
        fresh.status = .downloading
        fresh.startedAt = nowInt()
        fresh.failureKind = nil
        fresh.errorMessage = nil
        fresh.nextAttemptAt = nil
        fresh.updatedAt = nowInt()
        try? await store.upsert(fresh)

        do {
            try fileSystem.ensureDirectory(at: DownloadPaths.partialDirectory(root))
        } catch {
            var denied = fresh
            denied.status = .failed
            denied.failureKind = .permissionDenied
            denied.errorMessage = DownloadFailureKind.permissionDenied.userMessage
            denied.updatedAt = nowInt()
            try? await store.upsert(denied)
            return
        }

        // Bind an immutable id for the @Sendable sink/task closures (the
        // engine's own pattern: closures capture a `let`, never a `var`).
        let recordID = fresh.id
        let sink = PartTransferSink(fileSystem: fileSystem, partURL: partURL,
                                    expectedTotal: fresh.partSize, resumeOffset: resumeOffset,
                                    onValidators: { etag, lastModified in
                                        await self.persistValidators(recordID: recordID,
                                                                     etag: etag, lastModified: lastModified)
                                    })
        let request = DownloadHTTPRequest(url: url, headers: fetchHeaders)
        beginTransfer(recordID: recordID, httpRequest: request, sink: sink,
                      partURL: partURL, finalURL: finalURL, root: root)
    }

    // MARK: - Queue-cycle helpers

    /// A queue-level failure: the row fails with the server's text when the
    /// server sent one. `nextAttemptAt` stays nil so the pump never loops on
    /// a dead item — the user's retry restarts the item server-side.
    private func applyQueueFailure(_ record: DownloadRecord, kind: DownloadFailureKind,
                                   message: String, serverText: String? = nil) async {
        guard let scope = activeScope else { return }
        // Re-read: a pause/cancel may have landed while the cycle awaited
        // the queue client. Only a still-`.queued` row fails here.
        guard var failed = await freshQueuedRecord(record.id, scope: scope) else { return }
        failed.attempts += 1
        failed.status = .failed
        failed.failureKind = kind
        failed.errorMessage = message
        failed.serverErrorText = serverText
        failed.nextAttemptAt = nil
        failed.updatedAt = nowInt()
        if !kind.isTransient {
            try? fileSystem.removeIfExists(at: partURL(for: record))
        }
        try? await store.upsert(failed)
    }

    /// The scope's persisted queue state, nil when absent or unreadable.
    private func queueStateOrNil(scope: DownloadScope) async -> DownloadQueueState? {
        return try? await store.queueState(scope: scope)
    }

    /// The row re-read fresh from the store, only while it is still
    /// `.queued` (a pause/cancel/retry landing mid-cycle stops this cycle's
    /// writes).
    private func freshQueuedRecord(_ id: String, scope: DownloadScope) async -> DownloadRecord? {
        guard let record = try? await store.record(id: id, scope: scope),
              record.status == .queued else { return nil }
        return record
    }

    /// Schedules a pump after `delay` — the same idiom as the transient-
    /// failure retry; the injected sleeper/clock drive the wait in tests.
    private func scheduleRepump(after delay: TimeInterval) {
        Task {
            try? await self.sleep(delay)
            await self.pump()
        }
    }
}
