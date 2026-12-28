import Foundation

/// Plex Download-Queue API models + client surface (Phase 6 Step 10/16,
/// PLAN §7.1 line 774). The queue is the **Compatible** download variant:
/// server-transcoded, bitrate-capped output — never original.
///
/// The wire shapes were **tightened against live captures** on PMS
/// 1.43.6.11212 (Phase 6 Step 16, `AMBERCLAD_LIVE_PROBE=1`; evidence in
/// `docs/phase-6/fixtures/`):
///   - create/get → `MediaContainer.DownloadQueue[0].id`
///   - add        → `MediaContainer.AddedQueueItems[{key, id}]`
///   - items      → `MediaContainer.DownloadQueueItem[{id, key, queueId,
///                  status, error?, DecisionResult{…}, TranscodeSession{…}?}]`
///   - delete     → `204`, empty body
///   - media      → **404 while the item is still processing** (not the
///                  503 + `Retry-After` the OpenAPI v1.2.5 sketch guessed);
///                  2xx once the transcoded bytes are ready.
/// Item ids are **monotonic** — the server never reuses an id after a delete.
/// A Mac-like `X-Plex-Platform` identity hits the server's decision whitelist:
/// the item lands at `status:"error"`, `error:"decisionError"`,
/// `generalDecisionCode:2004`; a whitelisted platform (Windows/iOS/Android/
/// tvOS) gets a successful decision and a live `TranscodeSession`.
///
/// Decoding stays tolerant everywhere: the provisional guesses (`id`/`ID`,
/// `Metadata`, lowercase `transcodeSession`, string `decisionResult`) are
/// still accepted, and anything unobserved this pass decodes to nil rather
/// than failing — those remain **provisional** (notably the ready-state media
/// response, which the bounded capture never reached).
///
/// Token discipline mirrors the rest of PlexKit: the bearer rides in
/// `X-Plex-Token` headers only, never in a URL, and the media request pair
/// is safe to hand to the download transport.

// MARK: - Status

/// Queue item lifecycle status. Observed on PMS 1.43.6: `deciding`,
/// `processing`, `error` at item level and `done` at queue level. `waiting`,
/// `available`, and `expired` stay plausible but were **not observed** this
/// pass (provisional). Unknown server values (and a missing status) decode to
/// `.unknown(raw:)` — callers treat that as "still working, keep polling",
/// never as a failure.
public enum PlexDownloadQueueStatus: Sendable, Equatable, Hashable {
    case deciding
    case waiting
    case processing
    case done
    case available
    case error
    case expired
    case unknown(raw: String)

    /// Tolerant parse: trims and case-folds the raw value; anything outside
    /// the known statuses becomes `.unknown` (raw preserved).
    public static func parse(_ raw: String) -> PlexDownloadQueueStatus {
        let folded = raw.trimmingCharacters(in: .whitespaces).lowercased()
        switch folded {
        case "deciding": return .deciding
        case "waiting": return .waiting
        case "processing": return .processing
        case "done": return .done
        case "available": return .available
        case "error": return .error
        case "expired": return .expired
        default: return .unknown(raw: raw)
        }
    }

    /// The item reached a final state — success (`available`/`done`) or
    /// failure (`error`/`expired`): stop polling.
    public var isTerminal: Bool {
        self == .available || self == .done || self == .error || self == .expired
    }

    /// The item is still working (including unknown statuses): keep polling.
    public var isInProgress: Bool { !isTerminal }
}

// MARK: - Decision result

/// `DownloadQueueItem.DecisionResult` — the server's delivery decision. The
/// capture shows the full trio (general / direct-play / transcode code +
/// text) for a whitelisted platform; a Mac-like identity hits the decision
/// whitelist and yields only `generalDecisionCode: 2004` ("Could not
/// construct decision request"). Codes decode tolerantly (number or string).
public struct PlexDownloadQueueDecision: Sendable, Decodable, Equatable, Hashable {
    public var generalDecisionCode: Int?
    public var generalDecisionText: String?
    public var directPlayDecisionCode: Int?
    public var directPlayDecisionText: String?
    public var transcodeDecisionCode: Int?
    public var transcodeDecisionText: String?

    private enum CodingKeys: String, CodingKey {
        case generalDecisionCode, generalDecisionText
        case directPlayDecisionCode, directPlayDecisionText
        case transcodeDecisionCode, transcodeDecisionText
    }

    public init(generalDecisionCode: Int? = nil, generalDecisionText: String? = nil,
                directPlayDecisionCode: Int? = nil, directPlayDecisionText: String? = nil,
                transcodeDecisionCode: Int? = nil, transcodeDecisionText: String? = nil) {
        self.generalDecisionCode = generalDecisionCode
        self.generalDecisionText = generalDecisionText
        self.directPlayDecisionCode = directPlayDecisionCode
        self.directPlayDecisionText = directPlayDecisionText
        self.transcodeDecisionCode = transcodeDecisionCode
        self.transcodeDecisionText = transcodeDecisionText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generalDecisionCode = tolerantInt(in: container, forKey: .generalDecisionCode)
        generalDecisionText = tolerantString(in: container, forKey: .generalDecisionText)
        directPlayDecisionCode = tolerantInt(in: container, forKey: .directPlayDecisionCode)
        directPlayDecisionText = tolerantString(in: container, forKey: .directPlayDecisionText)
        transcodeDecisionCode = tolerantInt(in: container, forKey: .transcodeDecisionCode)
        transcodeDecisionText = tolerantString(in: container, forKey: .transcodeDecisionText)
    }
}

// MARK: - Transcode session

/// `DownloadQueueItem.TranscodeSession` — the server-side transcode running
/// for the item. The Compatible variant is always transcoded; the capture
/// shows av1→h264 / opus→aac / mkv→mp4 under `context:"static"` (the offline
/// download context, distinct from "streaming"). Every field is optional and
/// type-tolerant; the whole block is absent before the decision or for a
/// direct-play item. (The full wire shape also carries hardware decode/encode
/// detail and channel counts — see `docs/phase-6/fixtures/
/// download-queue-items-processing.json`; those informational fields are not
/// surfaced here.)
public struct PlexTranscodeSession: Sendable, Decodable, Equatable, Hashable {
    public var progress: Double?
    public var size: Int64?
    public var speed: Double?
    public var complete: Bool
    public var duration: Int?
    public var remaining: Int?
    public var container: String?
    public var videoCodec: String?
    public var audioCodec: String?
    public var sourceVideoCodec: String?
    public var sourceAudioCodec: String?
    public var context: String?
    public var key: String?
    public var error: Bool
    public var throttled: Bool
    public var offlineTranscode: Bool
    public var videoDecision: String?
    public var audioDecision: String?

    private enum CodingKeys: String, CodingKey {
        case progress, size, speed, complete, duration, remaining, container
        case videoCodec, audioCodec, sourceVideoCodec, sourceAudioCodec
        case context, key, error, throttled, offlineTranscode
        case videoDecision, audioDecision
    }

    public init(progress: Double? = nil, size: Int64? = nil, speed: Double? = nil,
                complete: Bool = false, duration: Int? = nil, remaining: Int? = nil,
                container: String? = nil, videoCodec: String? = nil, audioCodec: String? = nil,
                sourceVideoCodec: String? = nil, sourceAudioCodec: String? = nil,
                context: String? = nil, key: String? = nil, error: Bool = false,
                throttled: Bool = false, offlineTranscode: Bool = false,
                videoDecision: String? = nil, audioDecision: String? = nil) {
        self.progress = progress
        self.size = size
        self.speed = speed
        self.complete = complete
        self.duration = duration
        self.remaining = remaining
        self.container = container
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.sourceVideoCodec = sourceVideoCodec
        self.sourceAudioCodec = sourceAudioCodec
        self.context = context
        self.key = key
        self.error = error
        self.throttled = throttled
        self.offlineTranscode = offlineTranscode
        self.videoDecision = videoDecision
        self.audioDecision = audioDecision
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        progress = tolerantDouble(in: container, forKey: .progress)
        size = tolerantInt64(in: container, forKey: .size)
        speed = tolerantDouble(in: container, forKey: .speed)
        complete = tolerantBool(in: container, forKey: .complete)
        duration = tolerantInt(in: container, forKey: .duration)
        remaining = tolerantInt(in: container, forKey: .remaining)
        // `self.` disambiguates the property from the local decoding container.
        self.container = tolerantString(in: container, forKey: .container)
        videoCodec = tolerantString(in: container, forKey: .videoCodec)
        audioCodec = tolerantString(in: container, forKey: .audioCodec)
        sourceVideoCodec = tolerantString(in: container, forKey: .sourceVideoCodec)
        sourceAudioCodec = tolerantString(in: container, forKey: .sourceAudioCodec)
        context = tolerantString(in: container, forKey: .context)
        key = tolerantString(in: container, forKey: .key)
        error = tolerantBool(in: container, forKey: .error)
        throttled = tolerantBool(in: container, forKey: .throttled)
        offlineTranscode = tolerantBool(in: container, forKey: .offlineTranscode)
        videoDecision = tolerantString(in: container, forKey: .videoDecision)
        audioDecision = tolerantString(in: container, forKey: .audioDecision)
    }
}

// MARK: - Item

/// One download-queue item (`MediaContainer.DownloadQueueItem`). `id` is the
/// server's **monotonic** queue-item id (never reused after a delete);
/// `libraryKey` is the library key (`/library/metadata/{ratingKey}`);
/// `queueID` ties it back to the queue. The decision and transcode blocks are
/// optional and tolerant. The engine-facing conveniences (`ratingKey`,
/// `transcodeProgress`, `transcodeSize`, `transcodeSpeed`, `transcodeComplete`,
/// `errorText`) derive from them, so the Step 11 adapter contract is unchanged.
public struct PlexDownloadQueueItem: Sendable, Decodable, Equatable, Hashable {
    public var id: String
    /// Library key, e.g. `/library/metadata/1142` (the captured `key` field).
    public var libraryKey: String?
    /// The queue this item belongs to (the captured `queueId` field).
    public var queueID: String?
    public var status: PlexDownloadQueueStatus
    /// The server's delivery decision (`DecisionResult`), when present.
    public var decision: PlexDownloadQueueDecision?
    /// The live server-side transcode (`TranscodeSession`), when present.
    public var transcodeSession: PlexTranscodeSession?
    /// Error category for failed items (the captured `error` field, e.g.
    /// `"decisionError"`); the human-readable text lives in `decision`.
    public var errorCategory: String?
    /// Provisional plain-text error/message (older guesses; tolerated).
    public var message: String?
    /// Provisional explicit ratingKey field (tolerated; the captured shape
    /// carries `key` instead).
    public var storedRatingKey: String?

    /// The item's ratingKey: an explicit field when present, else derived
    /// from `libraryKey` (`/library/metadata/1142` → `"1142"`).
    public var ratingKey: String? {
        if let explicit = storedRatingKey, !explicit.isEmpty { return explicit }
        guard let key = libraryKey else { return nil }
        let parts = key.split(separator: "/")
        if let idx = parts.firstIndex(of: "metadata"), parts.indices.contains(idx + 1) {
            return String(parts[idx + 1])
        }
        return parts.last(where: { Int($0) != nil }).map(String.init)
    }
    /// Transcode progress (raw server value; the captured fixture shows percent-scale — 3.7 — so treat the scale as provisional).
    public var transcodeProgress: Double? { transcodeSession?.progress }
    /// Bytes produced/expected by the transcoder, when reported.
    public var transcodeSize: Int64? { transcodeSession?.size }
    /// Transcode speed, raw server units.
    public var transcodeSpeed: Double? { transcodeSession?.speed }
    /// Transcoder finished flag.
    public var transcodeComplete: Bool { transcodeSession?.complete ?? false }
    /// Server error text: the decision's general text first, then a plain
    /// message/error string (provisional shapes).
    public var errorText: String? {
        if let text = decision?.generalDecisionText, !text.isEmpty { return text }
        if let msg = message, !msg.isEmpty { return msg }
        if let cat = errorCategory, !cat.isEmpty { return cat }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, status, key, queueId, error, message
        case decision = "DecisionResult"
        case transcodeSession = "TranscodeSession"
        case transcodeSessionLegacy = "transcodeSession"
        case ratingKey, ratingKeyAlt = "RatingKey"
    }

    public init(id: String = "", libraryKey: String? = nil, queueID: String? = nil,
                status: PlexDownloadQueueStatus = .unknown(raw: ""),
                decision: PlexDownloadQueueDecision? = nil,
                transcodeSession: PlexTranscodeSession? = nil,
                errorCategory: String? = nil, message: String? = nil,
                storedRatingKey: String? = nil) {
        self.id = id
        self.libraryKey = libraryKey
        self.queueID = queueID
        self.status = status
        self.decision = decision
        self.transcodeSession = transcodeSession
        self.errorCategory = errorCategory
        self.message = message
        self.storedRatingKey = storedRatingKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = tolerantString(in: container, forKey: .id) ?? ""
        let rawStatus = tolerantString(in: container, forKey: .status) ?? ""
        status = PlexDownloadQueueStatus.parse(rawStatus)
        libraryKey = tolerantString(in: container, forKey: .key)
        queueID = tolerantString(in: container, forKey: .queueId)
        errorCategory = tolerantString(in: container, forKey: .error)
        message = tolerantString(in: container, forKey: .message)
        storedRatingKey = tolerantString(in: container, forKey: .ratingKey)
            ?? tolerantString(in: container, forKey: .ratingKeyAlt)
        decision = try container.decodeIfPresent(PlexDownloadQueueDecision.self, forKey: .decision)
        // Transcode session: the captured `TranscodeSession` key first, then
        // the provisional lowercase `transcodeSession`. The block may be absent
        // entirely; every inner field is optional and type-tolerant.
        if let session = try container.decodeIfPresent(PlexTranscodeSession.self, forKey: .transcodeSession) {
            transcodeSession = session
        } else {
            transcodeSession = try container.decodeIfPresent(PlexTranscodeSession.self, forKey: .transcodeSessionLegacy)
        }
    }
}

// MARK: - Queue entry (create/get)

/// One entry of `MediaContainer.DownloadQueue` — the queue itself, as returned
/// by `POST /downloadQueue`. The captured shape nests the **queue id here**
/// (not under `ID`/`id`). The client only needs `id`; the rest is documented
/// shape. (`clientIdentifier` is the caller's own identifier echoed by the
/// server — redacted in the captured fixtures and not surfaced here.)
public struct PlexDownloadQueueEntry: Sendable, Decodable, Equatable, Hashable {
    /// The queue id (numeric or string; decoded tolerantly).
    public let id: String
    public let owner: String?
    public let itemCount: Int?
    public let status: String?

    private enum CodingKeys: String, CodingKey {
        case id, owner, itemCount, status
    }

    public init(id: String = "", owner: String? = nil, itemCount: Int? = nil, status: String? = nil) {
        self.id = id
        self.owner = owner
        self.itemCount = itemCount
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = tolerantString(in: container, forKey: .id) ?? ""
        owner = tolerantString(in: container, forKey: .owner)
        itemCount = tolerantInt(in: container, forKey: .itemCount)
        status = tolerantString(in: container, forKey: .status)
    }
}

// MARK: - Container / response

/// `MediaContainer` for the queue endpoints. Each captured PMS 1.43.6 shape
/// uses a distinct list key — `DownloadQueue` (create/get), `AddedQueueItems`
/// (add), `DownloadQueueItem` (items) — so all three are decoded, alongside
/// the provisional `id`/`ID`/`Metadata` guesses for tolerance.
public struct PlexDownloadQueueContainer: Sendable, Decodable, Equatable {
    /// `DownloadQueue` — the queue(s) from create/get.
    public let downloadQueues: [PlexDownloadQueueEntry]?
    /// `AddedQueueItems` — the items echoed by `POST …/add`.
    public let addedItems: [PlexDownloadQueueItem]?
    /// `DownloadQueueItem` — the queue's item listing.
    public let items: [PlexDownloadQueueItem]?
    // Provisional guesses, still tolerated:
    public let id: String?
    public let queueID: String?
    public let metadata: [PlexDownloadQueueItem]?

    private enum CodingKeys: String, CodingKey {
        case downloadQueues = "DownloadQueue"
        case addedItems = "AddedQueueItems"
        case items = "DownloadQueueItem"
        case id = "id"
        case queueID = "ID"
        case metadata = "Metadata"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        downloadQueues = try container.decodeIfPresent([PlexDownloadQueueEntry].self, forKey: .downloadQueues)
        addedItems = try container.decodeIfPresent([PlexDownloadQueueItem].self, forKey: .addedItems)
        items = try container.decodeIfPresent([PlexDownloadQueueItem].self, forKey: .items)
        id = tolerantString(in: container, forKey: .id)
        queueID = tolerantString(in: container, forKey: .queueID)
        metadata = try container.decodeIfPresent([PlexDownloadQueueItem].self, forKey: .metadata)
    }

    /// The queue id: `DownloadQueue[0].id` (the captured create shape) first,
    /// then the provisional `id`/`ID` keys.
    public var resolvedQueueID: String? {
        if let first = downloadQueues?.first, !first.id.isEmpty { return first.id }
        let candidates = [id, queueID].compactMap { $0 }
        return candidates.first(where: { !$0.isEmpty })
    }

    /// The item listing: `DownloadQueueItem` first, then the provisional
    /// `Metadata`, then `AddedQueueItems`.
    public var resolvedItems: [PlexDownloadQueueItem] {
        items ?? metadata ?? addedItems ?? []
    }
}

public struct PlexDownloadQueueResponse: Sendable, Decodable, Equatable {
    public let container: PlexDownloadQueueContainer
    private enum CodingKeys: String, CodingKey { case container = "MediaContainer" }

    public init(container: PlexDownloadQueueContainer) { self.container = container }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.container = try container.decode(PlexDownloadQueueContainer.self, forKey: .container)
    }
}

// MARK: - Tolerant scalar helpers

/// Decodes a scalar as a String, tolerating numeric scalars (Plex sometimes
/// sends ids/keys/progress as numbers).
fileprivate func tolerantString<K: CodingKey>(in container: KeyedDecodingContainer<K>,
                                               forKey key: K) -> String? {
    if let text = try? container.decodeIfPresent(String.self, forKey: key) { return text }
    if let number = try? container.decodeIfPresent(Int.self, forKey: key) { return String(number) }
    if let decimal = try? container.decodeIfPresent(Double.self, forKey: key) { return String(decimal) }
    return nil
}

/// Same tolerance for Int64 fields (byte sizes).
fileprivate func tolerantInt64<K: CodingKey>(in container: KeyedDecodingContainer<K>,
                                              forKey key: K) -> Int64? {
    if let number = try? container.decodeIfPresent(Int64.self, forKey: key) { return number }
    if let text = try? container.decodeIfPresent(String.self, forKey: key) { return Int64(text) }
    if let decimal = try? container.decodeIfPresent(Double.self, forKey: key) {
        return Int64(decimal.rounded(.towardZero))
    }
    return nil
}

/// Tolerance for Int fields (decision codes, counts, durations).
fileprivate func tolerantInt<K: CodingKey>(in container: KeyedDecodingContainer<K>,
                                            forKey key: K) -> Int? {
    if let number = try? container.decodeIfPresent(Int.self, forKey: key) { return number }
    if let text = try? container.decodeIfPresent(String.self, forKey: key) { return Int(text) }
    if let decimal = try? container.decodeIfPresent(Double.self, forKey: key) {
        return Int(decimal.rounded(.towardZero))
    }
    return nil
}

/// Tolerance for Double fields (progress, speed) sent as numbers or strings.
fileprivate func tolerantDouble<K: CodingKey>(in container: KeyedDecodingContainer<K>,
                                               forKey key: K) -> Double? {
    if let decimal = try? container.decodeIfPresent(Double.self, forKey: key) { return decimal }
    if let text = try? container.decodeIfPresent(String.self, forKey: key) { return Double(text) }
    if let int = try? container.decodeIfPresent(Int.self, forKey: key) { return Double(int) }
    return nil
}

/// Tolerance for Bool fields (a numeric 0/1 is accepted as false/true;
/// absent or wrong-typed decodes to false).
fileprivate func tolerantBool<K: CodingKey>(in container: KeyedDecodingContainer<K>,
                                             forKey key: K) -> Bool {
    if let flag = try? container.decode(Bool.self, forKey: key) { return flag }
    if let number = try? container.decode(Int.self, forKey: key) { return number != 0 }
    return false
}

// MARK: - Retry-After

/// `Retry-After` parsing for the media endpoint's 503 backpressure. Only the
/// integer-seconds form is accepted (the documented shape); HTTP-date and
/// garbage return nil so the caller can fall back to a default poll delay.
public enum PlexRetryAfter {
    public static func seconds(from headerValue: String?) -> Int? {
        guard let headerValue, !headerValue.isEmpty else { return nil }
        let trimmed = headerValue.trimmingCharacters(in: .whitespaces)
        guard let seconds = Int(trimmed), seconds >= 0 else { return nil }
        return seconds
    }

    public static func seconds(from response: HTTPURLResponse) -> Int? {
        seconds(from: response.value(forHTTPHeaderField: "Retry-After"))
    }
}

// MARK: - Media attempt result

/// Outcome of one media-endpoint attempt. `backpressure` carries the parsed
/// `Retry-After` when the server is still transcoding; `ready` carries the
/// fetched bytes (callers probing a few bytes keep this small — the full
/// byte fetch for the engine runs through the download transport instead).
public enum PlexDownloadQueueMediaAttempt: Sendable, Equatable {
    case ready(data: Data)
    case backpressure(retryAfterSeconds: Int?)
}

// MARK: - Client surface

extension PlexServerClient {
    /// `POST /downloadQueue` — get-or-create this client's download queue.
    /// The client identifier rides as an extra header (mirroring the timeline
    /// call). The captured shape returns the queue under
    /// `MediaContainer.DownloadQueue[0].id` (the provisional `id`/`ID` keys are
    /// still tolerated); the server also echoes the client identifier back
    /// inside that entry.
    public func downloadQueue(clientIdentifier: String) async throws -> String {
        let data = try await request(components("/downloadQueue"), method: "POST",
                                     extraHeaders: ["X-Plex-Client-Identifier": clientIdentifier])
        guard !data.isEmpty else {
            throw PlexAPIError.decoding("downloadQueue response was empty")
        }
        let response = try PlexJSON.decode(PlexDownloadQueueResponse.self, from: data)
        guard let queueID = response.container.resolvedQueueID else {
            throw PlexAPIError.decoding("downloadQueue response carried no queue id")
        }
        return queueID
    }

    /// `POST /downloadQueue/{queueId}/add?keys=<key>[&keys=…]` — enqueue
    /// library items for transcoded download. The captured shape answers
    /// `MediaContainer.AddedQueueItems[{key, id}]`; the item ids are
    /// monotonic (never reused after a delete). Falls back to a `Metadata`
    /// listing for tolerance; a bare 200 yields an empty list, not a failure.
    public func addDownloadQueueItems(queueID: String, keys: [String]) async throws -> [PlexDownloadQueueItem] {
        let query = keys.map { ("keys", $0) }
        let data = try await request(components("/downloadQueue/\(queueID)/add", query), method: "POST")
        guard !data.isEmpty else { return [] }
        let response = try PlexJSON.decode(PlexDownloadQueueResponse.self, from: data)
        return response.container.addedItems ?? response.container.metadata ?? []
    }

    /// `GET /downloadQueue/{queueId}/items` — the queue's item list. The
    /// captured shape nests items under `DownloadQueueItem` (the provisional
    /// `Metadata` guess is still tolerated).
    public func downloadQueueItems(queueID: String) async throws -> [PlexDownloadQueueItem] {
        let data = try await request(components("/downloadQueue/\(queueID)/items"))
        guard !data.isEmpty else { return [] }
        let response = try PlexJSON.decode(PlexDownloadQueueResponse.self, from: data)
        return response.container.items ?? response.container.metadata ?? []
    }

    /// `GET /downloadQueue/{queueId}/items/{itemId}` — one item's current
    /// state (status, transcode progress, error text).
    public func downloadQueueItem(queueID: String, itemID: String) async throws -> PlexDownloadQueueItem {
        let data = try await request(components("/downloadQueue/\(queueID)/items/\(itemID)"))
        guard !data.isEmpty else {
            throw PlexAPIError.decoding("downloadQueue item \(itemID) returned an empty body")
        }
        let response = try PlexJSON.decode(PlexDownloadQueueResponse.self, from: data)
        guard let item = (response.container.items ?? response.container.metadata)?.first else {
            throw PlexAPIError.decoding("downloadQueue item \(itemID) returned no metadata")
        }
        return item
    }

    /// `DELETE /downloadQueue/{queueId}/items/{itemId}` — remove the item
    /// from the server's queue (the local bytes are the caller's to clean up).
    public func deleteDownloadQueueItem(queueID: String, itemID: String) async throws {
        _ = try await request(components("/downloadQueue/\(queueID)/items/\(itemID)"), method: "DELETE")
    }

    /// `POST /downloadQueue/{queueId}/items/{itemId}/restart` — ask the
    /// server to restart a failed/expired item; the caller re-polls after.
    public func restartDownloadQueueItem(queueID: String, itemID: String) async throws {
        _ = try await request(components("/downloadQueue/\(queueID)/items/\(itemID)/restart"), method: "POST")
    }

    /// The (url, headers) pair for the item's media endpoint — the same
    /// header-only discipline as `playbackRequest(forPartKey:)`: identity
    /// headers + `X-Plex-Token` + `Accept: */*`, bearer never in the URL.
    /// This feeds the download transport's byte fetch once the item is
    /// `available`.
    public func downloadQueueMediaRequest(queueID: String, itemID: String) -> (url: URL, headers: [String: String]) {
        var headers = identity.headers(token: token)
        headers["Accept"] = "*/*"
        let path = "/downloadQueue/\(queueID)/items/\(itemID)/media"
        let url = components(path).url ?? baseURL.appendingPathComponent(path)
        return (url, headers)
    }

    /// One GET against the media endpoint, surfacing "not ready" instead of
    /// throwing. The captured PMS 1.43.6 behavior: while the item is still
    /// processing (transcoding) the endpoint answers **404** — not the 503 +
    /// `Retry-After` the OpenAPI sketch guessed — so both map to
    /// `.backpressure(retryAfterSeconds:)` and the caller keeps polling (a 404
    /// carries no hint, so the status cadence applies; a 503's `Retry-After`
    /// is honored when present). 2xx answers return the bytes (probe with a
    /// small `Range` header to keep it tiny) — the ready-state shape itself was
    /// never observed this pass and stays provisional. 401/498 map to
    /// `.tokenExpired`; other non-2xx throw the redacted HTTP error, matching
    /// the rest of the client.
    public func downloadQueueMediaAttempt(queueID: String, itemID: String,
                                           rangeHeader: String? = nil) async throws -> PlexDownloadQueueMediaAttempt {
        let (url, headers) = downloadQueueMediaRequest(queueID: queueID, itemID: itemID)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = timeoutInterval
        if let rangeHeader, !rangeHeader.isEmpty {
            urlRequest.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }
        for (key, value) in headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            throw PlexAPIError.transport(PlexRedactor.redact(String(describing: error)))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse("server")
        }
        if http.statusCode == 401 || http.statusCode == 498 {
            throw PlexAPIError.tokenExpired
        }
        if http.statusCode == 503 {
            return .backpressure(retryAfterSeconds: PlexRetryAfter.seconds(from: http))
        }
        if http.statusCode == 404 {
            // Observed on PMS 1.43.6: the media endpoint answers 404 while the
            // item is still processing (transcoding) — not the 503 + Retry-After
            // the provisional guess expected. "Not ready": keep polling on the
            // status cadence (no Retry-After hint to honor).
            return .backpressure(retryAfterSeconds: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        return .ready(data: data)
    }
}
