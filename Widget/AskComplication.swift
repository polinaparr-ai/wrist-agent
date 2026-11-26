import WidgetKit
import SwiftUI

// Watch-face complication: one tap opens Wrist Agent and starts listening.

struct AskEntry: TimelineEntry { let date: Date }

struct AskProvider: TimelineProvider {
    func placeholder(in context: Context) -> AskEntry { AskEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (AskEntry) -> Void) { completion(AskEntry(date: Date())) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<AskEntry>) -> Void) {
        completion(Timeline(entries: [AskEntry(date: Date())], policy: .never))
    }
}

struct AskComplicationView: View {
    var symbol = "sparkles"
    var short = "Ask"
    var title = "Ask agent"
    var subtitle = "Tap to ask"
    @Environment(\.widgetFamily) private var family
    var body: some View {
        switch family {
        case .accessoryCorner:
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .semibold))
                .widgetLabel(short)
        case .accessoryInline:
            Label(title, systemImage: symbol)
        case .accessoryRectangular:
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.title2)
                VStack(alignment: .leading) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: symbol).font(.system(size: 22, weight: .semibold))
            }
        }
    }
}

@main
struct WristAgentComplications: WidgetBundle {
    var body: some Widget {
        AskComplication()
        NoteComplication()
        HomeComplication()
    }
}

struct AskComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WristAgentAsk", provider: AskProvider()) { _ in
            AskComplicationView()
                .containerBackground(.clear, for: .widget)
                .widgetURL(URL(string: "wristagent://ask"))
        }
        .configurationDisplayName("Ask agent")
        .description("Opens Wrist Agent and starts listening.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct NoteComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WristAgentNote", provider: AskProvider()) { _ in
            AskComplicationView(symbol: "mic.fill", short: "Note", title: "Make a note", subtitle: "Tap to record")
                .containerBackground(.clear, for: .widget)
                .widgetURL(URL(string: "wristagent://note"))
        }
        .configurationDisplayName("Make a note")
        .description("Opens Wrist Agent and starts recording a note.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

/// Opens the app on its home screen so you can choose Ask or Note.
struct HomeComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WristAgentHome", provider: AskProvider()) { _ in
            AskComplicationView(symbol: "applewatch.radiowaves.left.and.right", short: "Agent", title: "Wrist Agent", subtitle: "Ask or note")
                .containerBackground(.clear, for: .widget)
                .widgetURL(URL(string: "wristagent://home"))
        }
        .configurationDisplayName("Wrist Agent")
        .description("Opens Wrist Agent so you can choose Ask or Note.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}
