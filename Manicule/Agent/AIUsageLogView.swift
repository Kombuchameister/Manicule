import SwiftUI

/// Overview of API calls and Wolfram Host runs recorded on this device, grouped by time range, provider, and feature.
struct AIUsageLogView: View {
    @State private var range: AIUsageLog.TimeRange = .last24Hours
    @State private var selectedProvider: String?
    @State private var selectedFeature: String?
    @State private var confirmingClear = false
    @Environment(\.colorScheme) private var scheme

    private var log: AIUsageLog { AIUsageLog.shared }

    private var rangeEntries: [AIUsageEntry] {
        log.entries(in: range)
    }

    private var rangeSummary: AIUsageLog.Summary {
        AIUsageLog.summarize(rangeEntries)
    }

    private var filteredEntries: [AIUsageEntry] {
        log.entries(in: range, provider: selectedProvider, feature: selectedFeature)
    }

    private var mossColor: Color {
        Color(uiColor: TextBox.Tint.moss.color(onDark: scheme == .dark))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x8) {
            overviewSection
            if !rangeSummary.byProvider.isEmpty {
                breakdownSection(
                    title: "By Provider",
                    buckets: rangeSummary.byProvider,
                    total: rangeSummary.totalCalls,
                    selected: selectedProvider
                ) { name in
                    selectedProvider = (selectedProvider == name) ? nil : name
                }
            }
            if !rangeSummary.byFeature.isEmpty {
                breakdownSection(
                    title: "By Feature",
                    buckets: rangeSummary.byFeature,
                    total: rangeSummary.totalCalls,
                    selected: selectedFeature
                ) { name in
                    selectedFeature = (selectedFeature == name) ? nil : name
                }
            }
            recentCallsSection
            clearSection
        }
        .settingsPage("API Call Log")
        .accessibilityIdentifier("settings.ai.usageLog")
    }

    private var overviewSection: some View {
        SettingsSection("Overview", note: "Shows request counts, durations and token usage recorded locally while using AI features and Wolfram.") {
            VStack(alignment: .leading, spacing: Space.x2) {
                ManiculeSegmentedPicker("Time Range", selection: $range, options: AIUsageLog.TimeRange.allCases) {
                    Text($0.title)
                }
                .accessibilityIdentifier("settings.ai.usageLog.range")
            }
            .padding(.vertical, Space.x2)
            .settingsRow()

            SettingsValueRow(title: "Total Calls", value: rangeSummary.totalCalls.formatted())
            SettingsValueRow(title: "Succeeded", value: rangeSummary.succeededCalls.formatted())
            if rangeSummary.failedCalls > 0 {
                SettingsValueRow(title: "Failed", value: rangeSummary.failedCalls.formatted())
            }
            if rangeSummary.totalTokens > 0 {
                SettingsValueRow(
                    title: "Tokens",
                    value: "\(Self.formatTokens(rangeSummary.totalTokens)) (\(Self.formatTokens(rangeSummary.totalInputTokens)) in · \(Self.formatTokens(rangeSummary.totalOutputTokens)) out)"
                )
            }
        }
    }

    private func breakdownSection(
        title: LocalizedStringKey,
        buckets: [AIUsageLog.BucketCount],
        total: Int,
        selected: String?,
        onTap: @escaping (String) -> Void
    ) -> some View {
        SettingsSection(title) {
            ForEach(buckets) { bucket in
                let isSelected = selected == bucket.name
                let fraction = total > 0 ? CGFloat(bucket.count) / CGFloat(total) : 0
                Button {
                    onTap(bucket.name)
                } label: {
                    VStack(alignment: .leading, spacing: Space.x1) {
                        HStack(spacing: Space.x2) {
                            Text(bucket.name)
                                .font(.body.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(Color.ink)
                            if isSelected {
                                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                            }
                            Spacer(minLength: Space.x2)
                            VStack(alignment: .trailing, spacing: 1) {
                                Text("\(bucket.count.formatted()) \(bucket.count == 1 ? String(localized: "call") : String(localized: "calls"))")
                                    .font(.subheadline.weight(.medium).monospacedDigit())
                                    .foregroundStyle(Color.ink)
                                if bucket.totalTokens > 0 || bucket.failed > 0 {
                                    HStack(spacing: Space.x1) {
                                        if bucket.totalTokens > 0 {
                                            Text("\(Self.formatTokens(bucket.totalTokens)) tok")
                                        }
                                        if bucket.failed > 0 {
                                            Text("· \(bucket.failed) failed")
                                                .foregroundStyle(Color.tomato)
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(Color.textSecondary)
                                }
                            }
                        }
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.well)
                                Capsule()
                                    .fill(isSelected ? Color.accentColor : Color.ink.opacity(0.32))
                                    .frame(width: max(4, proxy.size.width * fraction))
                            }
                        }
                        .frame(height: 4)
                    }
                    .settingsRow()
                    .background(isSelected ? Color.accentColor.opacity(0.06) : .clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var recentCallsSection: some View {
        SettingsSection("Recent Calls") {
            if selectedProvider != nil || selectedFeature != nil {
                HStack(spacing: Space.x2) {
                    Text(filterDescription)
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                    Spacer()
                    Button("Clear Filters") {
                        selectedProvider = nil
                        selectedFeature = nil
                    }
                    .buttonStyle(.manicule(.secondary, compact: true))
                }
                .settingsRow()
            }

            if filteredEntries.isEmpty {
                Text("No calls recorded in this time range.")
                    .font(.subheadline)
                    .foregroundStyle(Color.textSecondary)
                    .settingsRow()
            } else {
                ForEach(filteredEntries.prefix(200)) { entry in
                    entryRow(entry)
                }
            }
        }
    }

    private func entryRow(_ entry: AIUsageEntry) -> some View {
        VStack(alignment: .leading, spacing: Space.x1) {
            HStack(alignment: .firstTextBaseline, spacing: Space.x2) {
                Circle()
                    .fill(entry.outcome == .succeeded ? mossColor : Color.tomato)
                    .frame(width: 8, height: 8)
                Text(entry.feature)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.ink)
                Spacer(minLength: Space.x2)
                Text(Self.formatTimestamp(entry.timestamp))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
            }

            HStack(spacing: Space.x2) {
                Text(entry.model.isEmpty ? entry.provider : "\(entry.provider) · \(entry.model)")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Space.x2)
                HStack(spacing: Space.x2) {
                    if let total = entry.totalTokens, total > 0 {
                        Text("\(Self.formatTokens(total)) tok")
                    }
                    Text(String(format: "%.1fs", entry.durationSeconds))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.textSecondary)
            }

            if entry.outcome == .failed, let error = entry.error, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(Color.tomato)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, Space.x1)
        .settingsRow()
    }

    private var clearSection: some View {
        SettingsSection("Log Data", note: "Stored only on this device. Prompts, answers and notes are never logged.") {
            SettingsActionRow(title: "Clear API Call Log…", systemImage: "trash", role: .destructive) {
                confirmingClear = true
            }
            .disabled(log.entries.isEmpty)
            .accessibilityIdentifier("settings.ai.usageLog.clear")
            .notice("Clear the API call log?", isPresented: $confirmingClear,
                    message: Text("All recorded call counts and history will be removed from this device.")) {
                Button("Cancel", role: .cancel) {}
                Button("Clear Log", role: .destructive) {
                    log.clear()
                }
            }
        }
    }

    private var filterDescription: String {
        let parts = [selectedProvider, selectedFeature].compactMap { $0 }
        return String(localized: "Filtered by \(parts.joined(separator: " · "))")
    }

    private static func formatTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000)
        }
        return count.formatted()
    }
}
