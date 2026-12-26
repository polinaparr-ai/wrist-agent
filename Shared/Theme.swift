import SwiftUI

/// Shared look for the watch and phone apps: a mint-to-violet "orb" palette.
enum Theme {
    static let mint = Color(red: 0.35, green: 0.90, blue: 0.78)
    static let blue = Color(red: 0.35, green: 0.62, blue: 1.00)
    static let violet = Color(red: 0.62, green: 0.45, blue: 1.00)
    static let amber = Color(red: 1.00, green: 0.66, blue: 0.30)
    static let coral = Color(red: 1.00, green: 0.42, blue: 0.45)

    static let accent = blue

    // Aurora: the dark look shared by the phone and the watch.
    static let night = Color(red: 0.043, green: 0.051, blue: 0.102)    // page background
    static let card = Color(red: 0.090, green: 0.102, blue: 0.180)     // raised surfaces
    static let stroke = Color(red: 0.165, green: 0.180, blue: 0.290)   // hairlines on cards
    static let ink = Color(red: 0.902, green: 0.910, blue: 1.000)      // primary text
    static let mist = Color(red: 0.533, green: 0.541, blue: 0.659)     // secondary text
    static let askColors: [Color] = [mint, blue, violet]
    static let noteColors: [Color] = [amber, coral, violet]

    static var askGradient: LinearGradient {
        LinearGradient(colors: askColors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    static var noteGradient: LinearGradient {
        LinearGradient(colors: [amber, coral], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Icon and label for a pending action or job, by its kind from the gateway.
    static func providerLabel(_ id: String) -> String {
        switch id {
        case "openai": return "OpenAI"
        case "anthropic": return "Claude"
        case "openai-compatible": return "Custom endpoint"
        default: return id
        }
    }

    static func kind(_ kind: String) -> (symbol: String, title: String) {
        switch kind {
        case "email_send": return ("envelope.fill", "Send email")
        case "code": return ("chevron.left.forwardslash.chevron.right", "Run code task")
        case "mcp_call": return ("puzzlepiece.extension.fill", "Use plugin")
        case "calendar_events", "calendar_add": return ("calendar", "Calendar")
        case "reminders_list", "reminder_add": return ("checklist", "Reminders")
        case "play_music": return ("music.note", "Music")
        case "drive_replace": return ("doc.text.fill", "Update Drive file")
        case "cloud_code": return ("cloud.fill", "Cloud coding")
        case "chat_send": return ("bubble.left.and.bubble.right.fill", "Send message")
        case "chats_read": return ("bubble.left.and.bubble.right", "Messages")
        case "titan_send": return ("envelope.fill", "Send Titan email")
        case "titan_search", "titan_read": return ("tray.full.fill", "Titan email")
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


/// The agent's character: a small swarm of glowing dots.
/// - idle: dots drift slowly (frozen when `animating` is false, to save battery)
/// - listening (`level` > 0): dots gather in and pulse with your voice
/// - thinking (`animating`): dots orbit faster and scatter outwards
/// - tool (`symbol` set): dots line up in a ring around that tool's icon
struct Swarm: View {
    var size: CGFloat
    var colors: [Color] = Theme.askColors
    var level: CGFloat = 0
    var animating = false
    var symbol: String? = nil

    var body: some View {
        TimelineView(.animation(minimumInterval: Swarm.frameInterval, paused: !animating)) { context in
            let t = animating ? context.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                Canvas { ctx, canvasSize in
                    let dots = layout(canvasSize, t)
                    if Swarm.glows && size >= 60 {
                        ctx.drawLayer { glow in
                            glow.addFilter(.blur(radius: size * 0.06))
                            for d in dots { glow.fill(Path(ellipseIn: d.rect.insetBy(dx: -d.rect.width * 0.4, dy: -d.rect.height * 0.4)), with: .color(d.color.opacity(0.6))) }
                        }
                    }
                    for d in dots { ctx.fill(Path(ellipseIn: d.rect), with: .color(d.color)) }
                }
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.3, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // The glow (a blur on every frame) is the expensive part: phone only, and only on big swarms.
    #if os(watchOS)
    private static let glows = false
    private static let frameInterval: Double = 1.0 / 15.0
    #else
    private static let glows = true
    private static let frameInterval: Double = 1.0 / 24.0
    #endif

    private struct Dot { let rect: CGRect; let color: Color }

    private func layout(_ s: CGSize, _ t: Double) -> [Dot] {
        let palette = colors.isEmpty ? Theme.askColors : colors
        let cx = Double(s.width) / 2, cy = Double(s.height) / 2
        let R = Double(min(s.width, s.height)) / 2 * 0.8
        #if os(watchOS)
        let count: Int = size < 30 ? 6 : 14
        #else
        let count: Int = size < 30 ? 7 : (size < 70 ? 18 : 28)
        #endif
        let dotScale = size < 30 ? 2.4 : 1.0
        let lvl = Double(min(max(level, 0), 1))
        let listening = lvl > 0.02
        let formed = symbol != nil
        var dots: [Dot] = []

        for i in 0..<count {
            let f = Double(i)
            let r0 = 0.3 + 0.7 * Swarm.rand(f, 1)
            let dir: Double = i % 2 == 0 ? 1 : -1
            let speed = (0.3 + Swarm.rand(f, 3) * 0.7) * dir * (listening ? 2.2 : (animating ? 1.4 : 1))
            let radius: Double
            let angle: Double
            if formed {
                radius = 0.85
                angle = f / Double(count) * 2 * .pi + t * 0.5
            } else if listening {
                radius = 0.28 + r0 * 0.3 + lvl * 0.5 * Swarm.rand(f, 4)
                angle = Swarm.rand(f, 2) * 2 * .pi + t * speed
            } else {
                radius = r0 * (animating ? 1 + 0.15 * sin(t * 2.6 + f) : 1)
                angle = Swarm.rand(f, 2) * 2 * .pi + t * speed
            }
            let px = cx + cos(angle) * radius * R, py = cy + sin(angle) * radius * R
            let r = R * (0.035 + 0.055 * Swarm.rand(f, 5)) * dotScale * (listening ? 1 + lvl * 0.6 : 1)
            let color = i % 4 == 3 ? Theme.ink : palette[i % palette.count]
            dots.append(Dot(rect: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2),
                            color: color.opacity(0.6 + 0.4 * Swarm.rand(f, 6))))
        }
        if !formed {
            let core = R * (0.13 + lvl * 0.1) * (size < 30 ? 1.6 : 1)
            dots.append(Dot(rect: CGRect(x: cx - core, y: cy - core, width: core * 2, height: core * 2),
                            color: palette[min(1, palette.count - 1)]))
        }
        return dots
    }

    /// Stable pseudo-random number in 0..<1 for dot `i`, so every dot keeps its own personality.
    private static func rand(_ i: Double, _ salt: Double) -> Double {
        let x = sin(i * 12.9898 + salt * 78.233) * 43758.5453
        return x - floor(x)
    }
}

/// Older name, kept so existing call sites keep working.
typealias Orb = Swarm

/// Dark page background with two faint colour glows.
struct AuroraBackground: View {
    var body: some View {
        ZStack {
            Theme.night
            // Soft glows drawn as gradients: same look as a blur, at a fraction of the memory.
            RadialGradient(colors: [Theme.violet.opacity(0.26), .clear], center: UnitPoint(x: 0.05, y: 0.0), startRadius: 0, endRadius: 420)
            RadialGradient(colors: [Theme.mint.opacity(0.15), .clear], center: UnitPoint(x: 0.95, y: 1.0), startRadius: 0, endRadius: 380)
        }
        .ignoresSafeArea()
    }
}

extension View {
    /// A raised Aurora card.
    func auroraCard(padding: CGFloat = 14, radius: CGFloat = 18) -> some View {
        self.padding(padding)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.stroke, lineWidth: 0.5))
    }

    #if os(iOS)
    /// Dark list styling: hides the default grey and puts the Aurora behind it.
    func auroraList() -> some View {
        self.scrollContentBackground(.hidden)
            .background(AuroraBackground())
            .toolbarBackground(Theme.night, for: .navigationBar)
    }
    #endif
}
