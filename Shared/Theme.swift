import SwiftUI

/// Shared look for the watch and phone apps: a mint-to-violet "orb" palette.
enum Theme {
    static let mint = Color(red: 0.35, green: 0.90, blue: 0.78)
    static let blue = Color(red: 0.35, green: 0.62, blue: 1.00)
    static let violet = Color(red: 0.62, green: 0.45, blue: 1.00)
    static let amber = Color(red: 1.00, green: 0.66, blue: 0.30)
    static let coral = Color(red: 1.00, green: 0.42, blue: 0.45)

    static let accent = blue
    static let askColors: [Color] = [mint, blue, violet]
    static let noteColors: [Color] = [amber, coral, violet]

    static var askGradient: LinearGradient {
        LinearGradient(colors: askColors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    static var noteGradient: LinearGradient {
        LinearGradient(colors: [amber, coral], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Icon and label for a pending action or job, by its kind from the gateway.
    static func kind(_ kind: String) -> (symbol: String, title: String) {
        switch kind {
        case "email_send": return ("envelope.fill", "Send email")
        case "code": return ("chevron.left.forwardslash.chevron.right", "Run code task")
        case "mcp_call": return ("puzzlepiece.extension.fill", "Use plugin")
        case "calendar_events", "calendar_add": return ("calendar", "Calendar")
        case "reminders_list", "reminder_add": return ("checklist", "Reminders")
        case "play_music": return ("music.note", "Music")
        default: return ("bolt.fill", "Action")
        }
    }

    static func statusColor(_ status: String) -> Color {
        switch status {
        case "done": return .green
        case "failed": return .red
        case "running", "queued": return amber
        case "awaiting_confirmation": return blue
        default: return .secondary
        }
    }
}

/// A glowing orb. Reacts to `level` (0...1, e.g. microphone volume) and
/// slowly swirls while `animating`.
struct Orb: View {
    var size: CGFloat
    var colors: [Color] = Theme.askColors
    var level: CGFloat = 0
    var animating = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animating)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let breathe: CGFloat = animating ? CGFloat(0.035 * sin(t * 2.4)) : 0
            let spin: Double = animating ? t * 50 : 0
            ZStack {
                Circle()
                    .fill(AngularGradient(colors: colors + [colors[0]], center: .center, angle: .degrees(spin)))
                    .blur(radius: size * 0.14)
                    .opacity(0.75)
                    .scaleEffect(1.05 + level * 0.35)
                Circle()
                    .fill(AngularGradient(colors: colors + [colors[0]], center: .center, angle: .degrees(-spin * 0.6)))
                Circle()
                    .fill(RadialGradient(colors: [Color.white.opacity(0.45), Color.white.opacity(0)],
                                         center: UnitPoint(x: 0.32, y: 0.28), startRadius: 0, endRadius: size * 0.55))
                Circle()
                    .strokeBorder(Color.white.opacity(0.3), lineWidth: 1)
            }
            .frame(width: size, height: size)
            .scaleEffect(1 + breathe + level * 0.12)
            .animation(.easeOut(duration: 0.12), value: level)
        }
    }
}
