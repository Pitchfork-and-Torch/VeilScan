import SwiftUI

/// Colors and shapes of the forensic-lamp look: the slate and teal of the app icon,
/// with amber for anything that needs attention.
enum Theme {
    static let slate = Color(red: 23 / 255, green: 33 / 255, blue: 40 / 255)
    static let ink = Color(red: 11 / 255, green: 17 / 255, blue: 22 / 255)
    static let teal = Color(red: 143 / 255, green: 211 / 255, blue: 214 / 255)
    static let scanLine = Color(red: 244 / 255, green: 247 / 255, blue: 246 / 255)
    static let attention = Color(red: 240 / 255, green: 146 / 255, blue: 84 / 255)
    static let calm = Color(red: 112 / 255, green: 214 / 255, blue: 170 / 255)
    static let failure = Color(red: 236 / 255, green: 110 / 255, blue: 96 / 255)
    static let muted = Color.white.opacity(0.58)
    static let faint = Color.white.opacity(0.36)
    static let cardFill = Color.white.opacity(0.055)
    static let cardStroke = Color.white.opacity(0.09)
    static let corner: CGFloat = 16

    enum Tone {
        case attention
        case calm
        case muted
        case failure

        var color: Color {
            switch self {
            case .attention: return Theme.attention
            case .calm: return Theme.calm
            case .muted: return Theme.muted
            case .failure: return Theme.failure
            }
        }
    }

    static func tone(forStatus status: String) -> Tone {
        switch status {
        case "flags", "findings": return .attention
        case "empty": return .calm
        case "failed": return .failure
        default: return .muted
        }
    }
}

/// The dark bench with a pool of lamp light falling from the top edge.
struct LampBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Theme.slate, Theme.ink], startPoint: .top, endPoint: .bottom)
            RadialGradient(
                colors: [Theme.teal.opacity(0.20), Theme.teal.opacity(0.05), .clear],
                center: UnitPoint(x: 0.5, y: -0.08),
                startRadius: 10,
                endRadius: 560
            )
        }
        .ignoresSafeArea()
    }
}

/// The VeilScan mark: a lens ring, the veil band crossing it, and the scan line.
struct MarkView: View {
    var size: CGFloat = 40

    var body: some View {
        Canvas { context, canvasSize in
            let side = min(canvasSize.width, canvasSize.height)
            let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            let radius = side * 0.40
            let lens = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            let band = side * 0.17

            var veil = Path()
            veil.move(to: CGPoint(x: center.x - radius * 1.15, y: center.y - band * 0.15))
            veil.addLine(to: CGPoint(x: center.x + radius * 1.15, y: center.y - radius * 0.55))
            veil.addLine(to: CGPoint(x: center.x + radius * 1.15, y: center.y - radius * 0.55 + band))
            veil.addLine(to: CGPoint(x: center.x - radius * 1.15, y: center.y - band * 0.15 + band))
            veil.closeSubpath()

            context.drawLayer { layer in
                layer.clip(to: Path(ellipseIn: lens))
                layer.fill(veil, with: .color(Theme.teal.opacity(0.86)))
            }
            context.stroke(Path(ellipseIn: lens), with: .color(Theme.teal), lineWidth: max(1.5, side * 0.06))

            var line = Path()
            let y = center.y + radius * 0.22
            line.move(to: CGPoint(x: center.x - radius * 0.62, y: y))
            line.addLine(to: CGPoint(x: center.x + radius * 0.62, y: y))
            context.stroke(
                line, with: .color(Theme.scanLine.opacity(0.92)),
                style: StrokeStyle(lineWidth: max(1, side * 0.035), lineCap: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct Card: ViewModifier {
    var tint: Color?
    var padding: CGFloat = 14

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                    .fill(tint.map { $0.opacity(0.12) } ?? Theme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                    .strokeBorder(tint.map { $0.opacity(0.38) } ?? Theme.cardStroke, lineWidth: 1)
            )
    }
}

extension View {
    func card(tint: Color? = nil, padding: CGFloat = 14) -> some View {
        modifier(Card(tint: tint, padding: padding))
    }
}

/// Small spaced capitals above a group of controls or results.
struct SectionLabel: View {
    var text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .tracking(1.4)
            .foregroundStyle(Theme.faint)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A short capsule tag such as HIT, INFO, or a file status.
struct Tag: View {
    var text: String
    var color: Color

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.bold))
            .tracking(0.6)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.16)))
    }
}

/// Score from 0 to 1 as a bar, with an optional threshold tick.
struct ScoreBar: View {
    var value: Double
    var threshold: Double?
    var color: Color
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.09))
                Capsule()
                    .fill(color)
                    .frame(width: max(height, width * CGFloat(min(max(value, 0), 1))))
                if let threshold {
                    Rectangle()
                        .fill(Theme.scanLine.opacity(0.9))
                        .frame(width: 2, height: height + 8)
                        .offset(x: width * CGFloat(min(max(threshold, 0), 1)) - 1)
                }
            }
            .frame(height: height + 8)
        }
        .frame(height: height + 8)
        .accessibilityHidden(true)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .foregroundStyle(enabled ? Theme.ink : Theme.faint)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(enabled ? Theme.teal : Color.white.opacity(0.08))
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var color: Color = Theme.teal

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .foregroundStyle(enabled ? color : Theme.faint)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.12 : 0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            )
    }
}
