import WidgetKit
import SwiftUI
import AppIntents

@main
struct ManiculeWidgetBundle: WidgetBundle {
    var body: some Widget {
        ContinueWritingWidget()
        WritingWeekWidget()
        TodayPageWidget()
        QuickNoteWidget()
        QuickNoteControl()
        TodayPageControl()
    }
}

// MARK: Controls

/// A button for Control Center, the Lock Screen or the Action button: a new note, ready to write.
struct QuickNoteControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.freyphilipp.Manicule.control.quicknote") {
            ControlWidgetButton(action: QuickNoteControlIntent()) {
                Label("Quick Note", systemImage: "square.and.pencil")
            }
        }
        .displayName("Quick Note")
        .description("Starts a new note in Manicule, ready to write.")
    }
}

struct TodayPageControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.freyphilipp.Manicule.control.today") {
            ControlWidgetButton(action: TodayPageControlIntent()) {
                Label("Today's Page", systemImage: "calendar")
            }
        }
        .displayName("Today's Page")
        .description("Opens today's page in your daily journal.")
    }
}

struct ManiculeEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let cover: UIImage?

    static let sample = ManiculeEntry(
        date: .now,
        snapshot: WidgetSnapshot(notebook: .init(id: UUID(), title: "Cell Biology", page: 12, pageCount: 34, clothHex: 0x3D5A40),
                                 pagesByDay: Dictionary(uniqueKeysWithValues: [0, 1, 3].compactMap { offset in
                                     Calendar.current.date(byAdding: .day, value: -offset, to: .now).map { (WidgetSnapshot.dayKey(for: $0), 2 + offset) }
                                 }),
                                 journalWrittenDay: WidgetSnapshot.dayKey(for: .now)),
        cover: nil)
}

/// Reads what the app last wrote. The timeline turns over at midnight so the week and the date stay right.
struct ManiculeProvider: TimelineProvider {
    func placeholder(in context: Context) -> ManiculeEntry { .sample }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (ManiculeEntry) -> Void) {
        completion(context.isPreview ? .sample : entry(at: .now))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<ManiculeEntry>) -> Void) {
        let now = Date.now, calendar = Calendar.current
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86_400)
        completion(Timeline(entries: [entry(at: now), entry(at: midnight)], policy: .after(midnight)))
    }

    private func entry(at date: Date) -> ManiculeEntry {
        let cover = WidgetSnapshot.directory.flatMap { UIImage(contentsOfFile: $0.appending(path: WidgetSnapshot.coverFile).path(percentEncoded: false)) }
        return ManiculeEntry(date: date, snapshot: WidgetSnapshot.read() ?? WidgetSnapshot(), cover: cover)
    }
}

// MARK: Widgets

struct ContinueWritingWidget: Widget {
    var body: some WidgetConfiguration {
        snapshotWidget(kind: "ContinueWriting", name: "Continue Writing", description: "The notebook you last wrote in, open at your page.",
                       families: [.systemSmall, .systemMedium]) { ContinueWritingView(entry: $0) }
    }
}

struct WritingWeekWidget: Widget {
    var body: some WidgetConfiguration {
        snapshotWidget(kind: "WritingWeek", name: "This Week", description: "The days you wrote this week, from your writing history.",
                       families: [.systemSmall, .accessoryRectangular]) { WritingWeekView(entry: $0) }
    }
}

struct TodayPageWidget: Widget {
    var body: some WidgetConfiguration {
        snapshotWidget(kind: "TodayPage", name: "Today's Page", description: "Opens today's page in your daily journal.",
                       families: [.systemSmall, .accessoryCircular, .accessoryInline]) { TodayPageView(entry: $0) }
    }
}

struct QuickNoteWidget: Widget {
    var body: some WidgetConfiguration {
        snapshotWidget(kind: "QuickNote", name: "Quick Note", description: "Starts a new note in Manicule, ready to write.",
                       families: [.systemSmall, .accessoryCircular, .accessoryInline]) { _ in QuickNoteView() }
    }
}

/// A widget drawn from what the app last wrote, on the widgets' paper.
@MainActor
private func snapshotWidget<Content: View>(kind: String, name: LocalizedStringKey, description: LocalizedStringKey, families: [WidgetFamily],
                                           content: @escaping (ManiculeEntry) -> Content) -> some WidgetConfiguration {
    StaticConfiguration(kind: kind, provider: ManiculeProvider()) { entry in
        content(entry).containerBackground(Color.widgetPaper, for: .widget)
    }
    .configurationDisplayName(name)
    .description(description)
    .supportedFamilies(families)
}

// MARK: Views

struct QuickNoteView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "square.and.pencil").font(.title2).widgetAccentable()
                }
            case .accessoryInline:
                Label("Quick Note", systemImage: "square.and.pencil")
            default:
                PromptTile(title: "Quick Note", caption: "A new note, ready to write.", iconFont: .title)
            }
        }
        .widgetURL(URL(string: "manicule://quicknote"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Quick Note"))
    }
}

struct ContinueWritingView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ManiculeEntry

    var body: some View {
        if let notebook = entry.snapshot.notebook {
            Group {
                if family == .systemMedium { medium(notebook) } else { small(notebook) }
            }
            .widgetURL(URL(string: "manicule://notebook/\(notebook.id.uuidString)"))
        } else {
            PromptTile(title: "Start a notebook", caption: "Tap to write a quick note.", iconFont: .title2)
                .widgetURL(URL(string: "manicule://quicknote"))
        }
    }

    private func small(_ notebook: WidgetSnapshot.Notebook) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            WidgetCover(image: entry.cover, clothHex: notebook.clothHex).frame(height: 72)
            Spacer(minLength: 0)
            Text(notebook.title).font(.system(.subheadline, design: .serif).weight(.semibold)).foregroundStyle(Color.widgetInk).lineLimit(2)
                .privacySensitive()
            Text("Page \(notebook.page) of \(notebook.pageCount)").widgetMeta()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func medium(_ notebook: WidgetSnapshot.Notebook) -> some View {
        HStack(alignment: .top, spacing: 14) {
            WidgetCover(image: entry.cover, clothHex: notebook.clothHex)
            VStack(alignment: .leading, spacing: 3) {
                Text("Continue writing").widgetMeta(.widgetAccent).widgetAccentable()
                Text(notebook.title).font(.system(.title3, design: .serif).weight(.semibold)).foregroundStyle(Color.widgetInk).lineLimit(2)
                    .privacySensitive()
                Text("Page \(notebook.page) of \(notebook.pageCount)").widgetMeta()
                Spacer(minLength: 4)
                WeekStrip(days: entry.snapshot.week(containing: entry.date))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct WritingWeekView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ManiculeEntry

    var body: some View {
        let days = entry.snapshot.week(containing: entry.date)
        let pages = days.reduce(0) { $0 + $1.pages }, written = days.count { $0.pages > 0 }
        let run = entry.snapshot.run(endingAt: entry.date)
        Group {
            if family == .accessoryRectangular {
                VStack(alignment: .leading, spacing: 2) {
                    Text("This week").font(.headline).widgetAccentable()
                    Text("\(pages) pages")
                    Text("\(written) days").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("This week").widgetMeta()
                    Text(pages, format: .number).font(.system(size: 40, weight: .semibold, design: .serif)).foregroundStyle(Color.widgetInk)
                        .minimumScaleFactor(0.6).lineLimit(1)
                    Text(String(localized: "widget.pagesCaption", defaultValue: "\(pages) pages")).font(.caption).foregroundStyle(Color.widgetSecondary)
                    Spacer(minLength: 2)
                    WeekStrip(days: days)
                    if run > 1 { Text("\(run) days in a row").widgetMeta() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .widgetURL(URL(string: "manicule://continue"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("This week: \(pages) pages on \(written) days"))
    }
}

struct TodayPageView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ManiculeEntry

    var body: some View {
        let written = entry.snapshot.journalIsWritten(on: entry.date)
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 0) {
                        Image(systemName: "pencil.line").font(.caption)
                        Text(entry.date, format: .dateTime.day()).font(.system(.title3, design: .serif).weight(.semibold))
                    }
                    .widgetAccentable()
                }
            case .accessoryInline:
                Label("Write today's page", systemImage: "pencil.line")
            default:
                VStack(alignment: .leading, spacing: 0) {
                    Text(entry.date, format: .dateTime.weekday(.wide)).widgetMeta(.widgetAccent).widgetAccentable()
                    Text(entry.date, format: .dateTime.day()).font(.system(size: 46, weight: .semibold, design: .serif)).foregroundStyle(Color.widgetInk)
                    Text(entry.date, format: .dateTime.month(.wide)).font(.system(.subheadline, design: .serif)).foregroundStyle(Color.widgetInk)
                    Spacer(minLength: 4)
                    Label(written ? "Written today" : "Write today's page", systemImage: written ? "checkmark" : "pencil.line")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.widgetSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .widgetURL(URL(string: "manicule://today"))
    }
}

/// The notebook's cover as the app drew it, or its cloth colour until one has been written. A blank board on a locked iPad.
struct WidgetCover: View {
    let image: UIImage?
    let clothHex: UInt32
    @Environment(\.redactionReasons) private var redaction

    var body: some View {
        Group {
            if redaction.contains(.privacy) {
                RoundedRectangle(cornerRadius: 3).fill(Color.widgetInk.opacity(0.12))
            } else if let image {
                Image(uiImage: image).resizable().widgetAccentedRenderingMode(.fullColor)
            } else {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(hex: clothHex))
                    .overlay(alignment: .leading) { Rectangle().fill(.black.opacity(0.18)).frame(width: 5) }
            }
        }
        .aspectRatio(3 / 4, contentMode: .fit)
        .privacySensitive()
        .accessibilityHidden(true)
    }
}

/// Seven leaves, one a day: filled when something was written, underlined for today.
struct WeekStrip: View {
    let days: [WidgetSnapshot.Day]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(days, id: \.date) { day in
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(day.pages > 0 ? Color.widgetInk : Color.widgetInk.opacity(0.12))
                        .frame(height: 14)
                        .widgetAccentable(day.pages > 0)
                    Text(day.date, format: .dateTime.weekday(.narrow))
                        .font(.system(size: 8, weight: day.isToday ? .heavy : .medium))
                        .foregroundStyle(day.isToday ? Color.widgetInk : Color.widgetSecondary)
                }
                .frame(maxWidth: 16)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A pencil over a title and a line under it: what a small widget shows when it asks for something to be written.
struct PromptTile: View {
    let title: LocalizedStringKey
    let caption: LocalizedStringKey
    let iconFont: Font

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: "square.and.pencil").font(iconFont).foregroundStyle(Color.widgetAccent).widgetAccentable()
            Spacer(minLength: 0)
            Text(title).font(.system(.headline, design: .serif)).foregroundStyle(Color.widgetInk)
            Text(caption).font(.caption).foregroundStyle(Color.widgetSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

extension View {
    func widgetMeta(_ color: Color = .widgetSecondary) -> some View {
        font(.system(.caption2, weight: .semibold).smallCaps()).tracking(0.5).foregroundStyle(color)
    }
}

extension Color {
    init(hex: UInt32) {
        let rgba = ManiculeRGBA(hex: hex)
        self.init(red: rgba.r, green: rgba.g, blue: rgba.b)
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light) })
    }

    static let widgetPaper = adaptive(light: 0xF1EDE4, dark: 0x181613)
    static let widgetInk = adaptive(light: 0x1B2230, dark: 0xECE6DA)
    static let widgetSecondary = adaptive(light: 0x5A6070, dark: 0xA8A194)
    static let widgetAccent = adaptive(light: 0x2747B8, dark: 0x8FA8FF)
}
