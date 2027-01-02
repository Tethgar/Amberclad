import Foundation
import PlexKit

/// File-name and relative-path construction for downloads (Phase 6 PLAN §4).
///
/// Layout under a root (app container `Application Support/Amberclad/Downloads`
/// or a user-selected security-scoped folder):
///
/// - final file:   `<root>/<Title (Year)> [<ratingKey>] - <profile>.<container>`
/// - partial file: `<root>/Amberclad/.partial/<downloadID>.part`
/// - artwork:      `<root>/Amberclad/artwork/<downloadID>-poster.jpg` /
///                 `<downloadID>-backdrop.jpg`
///
/// All builders return paths **relative to their root**; the engine resolves
/// them against the root URL and holds security-scoped access around writes.
/// Partial files are named by download id (unique per row) so concurrent
/// downloads of the same item/variant pair never collide.
public enum DownloadPaths {
    /// Strips path separators/control characters and Finder-hostile leading/
    /// trailing dots and spaces. Empty input stays empty (callers fall back).
    public static func sanitizeComponent(_ value: String) -> String {
        // Replace illegal characters with a space, then trim.
        let replaced = value.replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\\", with: " ")
            .replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        // Trim whitespace and leading/trailing dots (Finder hides such names).
        var trimmed = replaced.trimmingCharacters(in: .whitespaces)
        while trimmed.hasPrefix(".") { trimmed = String(trimmed.dropFirst()) }
        while trimmed.hasSuffix(".") { trimmed = String(trimmed.dropLast()) }
        return trimmed.trimmingCharacters(in: .whitespaces)
    }

    /// `<Title (Year)> [<ratingKey>] - <profile>` plus a ` (Part i of n)`
    /// suffix for multi-part items, with `.<container>` appended when known.
    /// A missing title falls back to the ratingKey so names stay unique.
    /// Stable identity of the selected media version and part. Numeric Plex
    /// ids are preferred; index fallbacks still prevent cross-version collisions
    /// when a server omits ids.
    public static func versionIdentity(item: PlexMetadata, mediaIndex: Int, partIndex: Int) -> String {
        let media = item.media?.indices.contains(mediaIndex) == true
            ? item.media?[mediaIndex] : nil
        let part = media?.parts?.indices.contains(partIndex) == true
            ? media?.parts?[partIndex] : nil
        // Out-of-range indices must not accidentally identify the first
        // version/part; the index fallback keeps those records distinct too.
        let mediaID = media?.id.map(String.init) ?? "index-\(mediaIndex)"
        let partID = part?.id.map(String.init) ?? "index-\(partIndex)"
        return "m\(mediaID)-p\(partID)"
    }

    public static func fileName(title: String?, year: Int?, ratingKey: String,
                                profileLabel: String, container: String?,
                                partIndex: Int, partCount: Int,
                                versionID: String? = nil) -> String {
        let safeTitle = sanitizeComponent(title ?? "").isEmpty ? ratingKey : sanitizeComponent(title ?? "")
        var name = safeTitle
        if let year, year > 0 { name += " (\(year))" }
        name += " [\(sanitizeComponent(ratingKey))]"
        if let versionID, !versionID.isEmpty {
            name += " [v\(sanitizeComponent(versionID))]"
        }
        let safeProfile = sanitizeComponent(profileLabel).isEmpty ? "Original" : sanitizeComponent(profileLabel)
        name += " - \(safeProfile)"
        if partCount > 1 {
            name += " (Part \(min(partCount, max(partIndex + 1, 1))) of \(partCount))"
        }
        let safeContainer = sanitizeComponent(container ?? "").lowercased()
        if !safeContainer.isEmpty { name += ".\(safeContainer)" }
        return name
    }

    /// Root-relative final media file path for one record.
    public static func mediaRelativePath(title: String?, year: Int?, ratingKey: String,
                                         profileLabel: String, container: String?,
                                         partIndex: Int, partCount: Int,
                                         versionID: String? = nil) -> String {
        fileName(title: title, year: year, ratingKey: ratingKey,
                 profileLabel: profileLabel, container: container,
                 partIndex: partIndex, partCount: partCount, versionID: versionID)
    }

    /// Root-relative `.part` path, named by download id.
    public static func partialRelativePath(id: String) -> String {
        "Amberclad/.partial/\(sanitizeComponent(id)).part"
    }

    /// Root-relative artwork path. `kind` picks poster vs backdrop.
    public enum ArtworkKind: String, Sendable, Equatable, Hashable {
        case poster
        case backdrop
    }

    public static func artworkRelativePath(id: String, kind: ArtworkKind) -> String {
        "Amberclad/artwork/\(sanitizeComponent(id))-\(kind.rawValue).jpg"
    }

    /// Resolves a root-relative path against the root directory URL.
    public static func resolve(_ root: URL, relativePath: String) -> URL {
        root.appendingPathComponent(relativePath, isDirectory: false)
    }

    /// The directory that must exist before a partial file can be written.
    public static func partialDirectory(_ root: URL) -> URL {
        root.appendingPathComponent("Amberclad/.partial", isDirectory: true)
    }

    /// The directory that must exist before artwork can be written.
    public static func artworkDirectory(_ root: URL) -> URL {
        root.appendingPathComponent("Amberclad/artwork", isDirectory: true)
    }
}
