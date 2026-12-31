import SwiftUI
import PlexKit

/// Step 3 (library filters, user-approved #6): the server-driven filter
/// popover for a library section. Fields come from
/// `GET /library/sections/{id}/filters` (the lab Movies section exposes 28,
/// TV shows 15); value fields lazily load their candidate values from the
/// field's `key` route the first time they expand. Booleans toggle; value
/// fields multi-select — one field's tokens comma-join as a union while
/// different fields AND (probe-verified 2026-12-31). The built-in
/// Duplicates row is probe-verified separately and offered for movie/show
/// sections only.
struct LibraryFilterPopover: View {
    let fields: [PlexLibraryFilterField]
    @Binding var selections: [String: PlexLibraryFilterSupport.Selection]
    @Binding var duplicates: Bool
    let allowsDuplicates: Bool
    var onClearAll: () -> Void = {}

    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var expanded: Set<String> = []
    @State private var valuesByField: [String: [PlexLibraryFilterValue]] = [:]
    @State private var loadingFields: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if allowsDuplicates {
                        booleanRow(title: "Duplicates",
                                   isOn: Binding(get: { duplicates },
                                                 set: { duplicates = $0 }),
                                   help: "Show only titles that appear more than once")
                    }
                    ForEach(fields) { field in
                        if field.isBoolean {
                            booleanRow(title: field.title ?? field.filter,
                                       isOn: Binding(
                                           get: { selections[field.filter]?.enabled ?? false },
                                           set: { setBoolean(field, enabled: $0) }),
                                       help: field.title ?? field.filter)
                        } else {
                            valueFieldRow(field)
                        }
                    }
                    if fields.isEmpty && !allowsDuplicates {
                        Text("No filter fields for this section.")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textTertiary)
                            .padding(.vertical, 8)
                    }
                }
                .padding(10)
            }
            .frame(maxHeight: 380)
        }
        .frame(width: 280)
    }

    private var header: some View {
        HStack {
            Text("Filters")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
            Spacer()
            Button("Clear All") {
                onClearAll()
                expanded.removeAll()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(theme.textSecondary)
            .disabled(selections.isEmpty && !duplicates)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: - Rows

    private func booleanRow(title: String, isOn: Binding<Bool>, help: String) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.textPrimary)
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 3)
        .help(help)
    }

    @ViewBuilder
    private func valueFieldRow(_ field: PlexLibraryFilterField) -> some View {
        let selected = selections[field.filter]?.tokens ?? []
        VStack(alignment: .leading, spacing: 4) {
            Button {
                toggleExpanded(field)
            } label: {
                HStack(spacing: 6) {
                    Text(field.title ?? field.filter)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.textPrimary)
                    if !selected.isEmpty {
                        Text("\(selected.count)")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(theme.chipSelectedText)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule(style: .continuous).fill(theme.accent))
                    }
                    Spacer()
                    Image(systemName: expanded.contains(field.filter) ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 3)

            if expanded.contains(field.filter) {
                valueList(field, selected: selected)
            }
        }
    }

    @ViewBuilder
    private func valueList(_ field: PlexLibraryFilterField, selected: [String]) -> some View {
        if let values = valuesByField[field.filter] {
            if values.isEmpty {
                Text("No values on this server.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textTertiary)
                    .padding(.vertical, 4)
                    .padding(.leading, 4)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        // Keyed by position: duplicate tag tokens within one
                        // field must not collide as SwiftUI identities.
                        ForEach(values.indices, id: \.self) { index in
                            let value = values[index]
                            checkRow(title: value.title ?? value.applyToken,
                                     checked: selected.contains(value.applyToken)) {
                                toggleToken(value.applyToken, field: field)
                            }
                        }
                    }
                }
                .frame(maxHeight: 170)
                .padding(.leading, 2)
            }
        } else {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading values…")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textTertiary)
            }
            .padding(.vertical, 4)
            .padding(.leading, 4)
        }
    }

    private func checkRow(title: String, checked: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                    .foregroundStyle(checked ? theme.accent : theme.textTertiary)
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 2.5)
            .padding(.horizontal, 4)
        }
        .buttonStyle(.plain)
    }

    // MARK: - State

    private func toggleExpanded(_ field: PlexLibraryFilterField) {
        if expanded.contains(field.filter) {
            expanded.remove(field.filter)
        } else {
            expanded.insert(field.filter)
            Task { await loadValuesIfNeeded(field) }
        }
    }

    private func setBoolean(_ field: PlexLibraryFilterField, enabled: Bool) {
        if enabled {
            selections[field.filter] =
                PlexLibraryFilterSupport.Selection(boolean: field, enabled: true)
        } else {
            selections[field.filter] = nil
        }
    }

    private func toggleToken(_ token: String, field: PlexLibraryFilterField) {
        var tokens = selections[field.filter]?.tokens ?? []
        if let index = tokens.firstIndex(of: token) {
            tokens.remove(at: index)
        } else {
            tokens.append(token)
        }
        if tokens.isEmpty {
            selections[field.filter] = nil
        } else {
            selections[field.filter] =
                PlexLibraryFilterSupport.Selection(values: field, tokens: tokens)
        }
    }

    /// Lazy per-field value load (the field `key` route). A missing key or a
    /// failed load caches an empty list — the row shows "No values on this
    /// server." instead of retry-storming.
    private func loadValuesIfNeeded(_ field: PlexLibraryFilterField) async {
        guard let key = field.key else {
            valuesByField[field.filter] = []
            return
        }
        guard valuesByField[field.filter] == nil,
              !loadingFields.contains(field.filter) else { return }
        loadingFields.insert(field.filter)
        defer { loadingFields.remove(field.filter) }
        let values = try? await app.serverRequest {
            try await $0.libraryFilterValues(fieldKey: key)
        }
        valuesByField[field.filter] = values ?? []
    }
}