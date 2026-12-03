import AppKit
import SwiftUI
import VeltoCore

/// Velto brand colors (Brand Identity Kit v1.0). Surfaces come from the system so the app looks native.
enum Theme {
    static let iris = Color(hex: 0x8E93F2)
    static let violet = Color(hex: 0x6259C6)
    /// The mark's upper stroke is a touch brighter than Iris in the kit's SVGs.
    static let markIris = Color(hex: 0x999CFF)
    // Status colors are the system ones, so dots read like those in Control Center and adapt to
    // Increase Contrast. The brand's semantic tokens (#E66A56 etc.) stay in the CLI and the docs.
    static let critical = Color(nsColor: .systemRed)
    static let warning = Color(nsColor: .systemOrange)
    static let success = Color(nsColor: .systemGreen)
    static let info = Color(nsColor: .systemBlue)
    static let neutral = Color(nsColor: .systemGray)

    static func color(for tone: Tone) -> Color {
        switch tone {
        case .critical: critical
        case .warning: warning
        case .info: info
        case .success: success
        case .muted: neutral
        }
    }

    static func color(for severity: Severity) -> Color {
        severity == .paused ? Color(nsColor: .systemYellow) : color(for: severity.tone)
    }
    static func color(for status: Status) -> Color { color(for: status.health.tone(worst: status.worst)) }
    static func color(for state: SourceState) -> Color { color(for: state.tone) }

    /// The full-color mark for the status item, as in the product concept. Not a template, so macOS
    /// leaves its colors alone; Iris and Violet read on both light and dark menu bars.
    static let menuBarColorImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            for (path, color) in zip(markPaths(in: rect), [NSColor(Theme.markIris), NSColor(Theme.violet)]) {
                color.setStroke()
                path.stroke()
            }
            return true
        }
        image.accessibilityDescription = "Velto"
        return image
    }()

    /// The two strokes from the kit's 64×64 artboard: M11 42 L41 12 and M31 52 L51 32, width 14, round caps.
    static func markPaths(in rect: NSRect) -> [NSBezierPath] {
        let s = rect.width / 64
        return [((11, 42), (41, 12)), ((31, 52), (51, 32))].map { a, b in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: rect.minX + a.0 * s, y: rect.minY + a.1 * s))
            path.line(to: NSPoint(x: rect.minX + b.0 * s, y: rect.minY + b.1 * s))
            path.lineWidth = 14 * s
            path.lineCapStyle = .round
            return path
        }
    }
}

/// The horizontal lockup from `Branding/velto-primary-dark.svg`: the mark and the outlined wordmark with
/// its manual spacing, cropped to the artwork (x 25…363, y 21…102 of the 420 × 132 file). The wordmark
/// takes the foreground color, so it is white on the dark sidebar.
struct VeltoLockup: View {
    static let crop = CGRect(x: 25, y: 21, width: 338, height: 81)
    private static let glyphs: [(Path, CGFloat)] = ([
        ("M403 0H731L1123 1056H817L645 534C620 451 595 367 571 284C547 367 522 451 495 534L321 1056H12Z", 126),
        ("M586 -24C842 -24 1046 122 1085 332H816C789 250 710 197 595 197C440 197 350 298 345 454H1096V533C1096 855 887 1080 576 1080C273 1080 58 849 58 527C58 206 266 -24 586 -24ZM347 642C363 774 450 856 582 856C715 856 803 774 818 642Z", 183.247),
        ("M399 1490H104V0H399Z", 241.33),
        ("M711 1056H495V1344H200V1056H18V825H200V280C200 88 307 0 539 0H711V231H598C518 231 495 254 495 326V825H711Z", 265.61),
        ("M594 -24C915 -24 1131 196 1131 527C1131 858 915 1080 594 1080C274 1080 58 858 58 527C58 196 274 -24 594 -24ZM594 215C451 215 355 331 355 527C355 724 452 841 594 841C737 841 834 724 834 527C834 331 738 215 594 215Z", 303.056),
    ] as [(String, CGFloat)]).map { (SVGPath.parse($0.0), $0.1) }

    var body: some View {
        Canvas { context, size in
            let s = size.width / Self.crop.width
            context.scaleBy(x: s, y: s)
            context.translateBy(x: -Self.crop.minX, y: -Self.crop.minY)
            var mark = context
            mark.translateBy(x: 20, y: 24)
            mark.scaleBy(x: 1.3125, y: 1.3125)
            for (a, b, color) in [(CGPoint(x: 11, y: 42), CGPoint(x: 41, y: 12), Theme.markIris),
                                  (CGPoint(x: 31, y: 52), CGPoint(x: 51, y: 32), Theme.violet)] {
                mark.stroke(Path { $0.move(to: a); $0.addLine(to: b) }, with: .color(color),
                            style: StrokeStyle(lineWidth: 14, lineCap: .round))
            }
            for (glyph, x) in Self.glyphs {
                var letter = context
                letter.translateBy(x: x, y: 99)
                letter.scaleBy(x: 0.0522461, y: -0.0522461)
                letter.fill(glyph, with: .foreground)
            }
        }
        .aspectRatio(Self.crop.width / Self.crop.height, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel("velto")
    }
}

/// The full-color mark: Iris over Violet.
struct VeltoMark: View {
    var body: some View {
        Canvas { context, size in
            let s = size.width / 64
            func stroke(_ a: CGPoint, _ b: CGPoint, _ color: Color) {
                var path = Path()
                path.move(to: CGPoint(x: a.x * s, y: a.y * s))
                path.addLine(to: CGPoint(x: b.x * s, y: b.y * s))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 14 * s, lineCap: .round))
            }
            stroke(CGPoint(x: 11, y: 42), CGPoint(x: 41, y: 12), Theme.markIris)
            stroke(CGPoint(x: 31, y: 52), CGPoint(x: 51, y: 32), Theme.violet)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

}

/// The menu panel's surface: Liquid Glass on macOS 26, the popover material before it.
struct PanelBackground: View {
    var cornerRadius: CGFloat
    /// `.withinWindow` for a panel drawn inside another window, like the overview's preview.
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            PopoverMaterial(blending: blending).clipShape(shape)
        }
        #else
        PopoverMaterial(blending: blending).clipShape(shape)
        #endif
    }
}

private struct PopoverMaterial: NSViewRepresentable {
    var blending: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = blending
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// A soft drop shadow that follows the glass while it animates. Only the outside is drawn, so the
/// translucent glass is never darkened. The window's own shadow lagged behind the animation.
struct PanelShadow: View {
    var cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape.fill(.black)
            .shadow(color: .black.opacity(0.32), radius: 14, y: 8)
            .mask {
                Rectangle().padding(-60)
                    .overlay(shape.fill(.black).blendMode(.destinationOut))
                    .compositingGroup()
            }
            .allowsHitTesting(false)
    }
}

/// Shrinks a button slightly while pressed.
struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.98

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.14), value: configuration.isPressed)
    }
}

/// SwiftUI has its own `Alert`; inside the app, the name means a firing alert.
typealias Alert = VeltoCore.Alert
