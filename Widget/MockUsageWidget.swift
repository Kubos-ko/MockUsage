import SwiftUI
import WidgetKit
import AppIntents

struct UsageEntry: TimelineEntry {
    let date: Date
    let accounts: [WidgetAccount]
}

struct UsageTimeline: AppIntentTimelineProvider {
    typealias Intent = UsageConfiguration
    func placeholder(in context: Context) -> UsageEntry { UsageEntry(date: .now, accounts: []) }
    func snapshot(for configuration: UsageConfiguration, in context: Context) async -> UsageEntry {
        let limit = capacity(context.family)
        let accounts = configuration.accounts(limit: limit)
        WidgetSnapshotFile.recordTimeline(capacity: limit, selection: [configuration.primaryAccountID, configuration.secondAccountID, configuration.thirdAccountID], accounts: accounts)
        return UsageEntry(date: .now, accounts: accounts)
    }
    func timeline(for configuration: UsageConfiguration, in context: Context) async -> Timeline<UsageEntry> {
        let entry = await snapshot(for: configuration, in: context)
        let staleDates = Set(entry.accounts.flatMap { $0.transitions(after: entry.date) }).sorted()
        return Timeline(entries: [entry] + staleDates.map { UsageEntry(date: $0, accounts: entry.accounts) },
                        policy: .after(Date().addingTimeInterval(900)))
    }
    private func capacity(_ family: WidgetFamily) -> Int {
        family == .systemSmall ? 1 : family == .systemMedium ? 2 : 3
    }
}

struct UsageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    var entry: UsageEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Mock Usage", systemImage: "chart.bar.xaxis").font(.system(size: family == .systemLarge ? 16 : 14, weight: .semibold))
            if entry.accounts.isEmpty {
                Text("Open Mock Usage to refresh accounts, then choose them in Edit Widget.").font(.caption).foregroundStyle(.secondary)
            } else {
                let layout = family == .systemMedium ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                layout {
                  ForEach(entry.accounts.prefix(family == .systemSmall ? 1 : family == .systemLarge ? 3 : 2)) { account in
                    accountView(account)
                  }
                }

            }
            Spacer(minLength: 0)
        }
        .containerBackground(for: .widget) {
            LinearGradient(colors: colorScheme == .dark
                ? [Color(red: 0.08, green: 0.14, blue: 0.18), Color(red: 0.12, green: 0.13, blue: 0.17), Color(red: 0.19, green: 0.14, blue: 0.12)]
                : [Color(red: 0.91, green: 0.98, blue: 0.97), Color(red: 0.96, green: 0.97, blue: 0.99), Color(red: 1.0, green: 0.95, blue: 0.90)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .widgetURL(URL(string: "mockusage://overview"))
    }

    private func accountView(_ account: WidgetAccount) -> some View {
        let dense = family == .systemLarge && entry.accounts.count == 3
        let fresh = account.fresh(at: entry.date)
        let accent: Color = fresh ? (account.snapshot?.provider == .gptmock ? .mint : .orange) : .secondary
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(account.name).font(.system(size: family == .systemLarge ? 14 : 13, weight: .semibold)).lineLimit(1)
                if dense, let window = account.window {
                    Spacer(minLength: 0)
                    percentage(window, compact: true).fixedSize()
                }
            }
            if let snapshot = account.snapshot {
                if let window = account.window {
                    if !dense { percentage(window, compact: false) }
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.secondary.opacity(0.2))
                            Capsule().fill(accent)
                                .frame(width: geometry.size.width * min(100, max(0, window.usedPercent)) / 100)
                        }
                    }.frame(height: 7).accessibilityHidden(true)
                    if family != .systemSmall {
                        Text(window.scope == "All models" ? window.title : "\(window.scope) · \(window.title)")
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if fresh, !dense, let date = window.resetDate {
                        HStack(spacing: 3) { Text("Reset in"); Text(date, style: .relative) }
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                } else {
                    Text("Quota unavailable").font(.caption).foregroundStyle(.secondary)
                }
                if fresh {
                    Text("Measured \(snapshot.capturedDate, style: .time)")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    let stamp = snapshot.capturedDate.formatted(.dateTime.day().month(.abbreviated).hour().minute())
                    Text("\(account.issue?.title ?? "Last known") · \(stamp)")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).lineLimit(dense ? 1 : 2)
                }
            } else {
                Label(account.issue?.title ?? "Waiting for data", systemImage: "exclamationmark.circle")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.orange).lineLimit(2)
                if !dense {
                    Text(account.issue == .signIn ? "Sign in inside the container." : "Open Mock Usage for details.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func percentage(_ window: UsageWindow, compact: Bool) -> some View {
        Text("\(window.usedPercent.formatted(.number.precision(.fractionLength(0...1))))%\(compact ? "" : " used")")
            .font(.system(size: !compact && family == .systemLarge ? 26 : 22, weight: .semibold, design: .rounded))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
    }

}

@main
struct MockUsageWidget: Widget {
    let kind = "MockUsageWidget"
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: UsageConfiguration.self, provider: UsageTimeline()) { UsageWidgetView(entry: $0) }
            .configurationDisplayName("Mock Usage")
            .description("Account usage from your local GPTMock and Claude containers.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
