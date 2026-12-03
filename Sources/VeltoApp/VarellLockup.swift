import SwiftUI

/// The Varell wordmark, as on varell.co (the portfolio's `components/varell-lockup.tsx` glyphs), without the
/// symbol. Drawn in its 310 × 52 box: the caps are 46 units tall, and the R's leg drops to 52.
struct VarellWordmark: View {
    static let url = URL(string: "https://varell.co")!
    static let box = CGSize(width: 310, height: 52)
    static let capHeight: CGFloat = 46

    private static let glyphs = [
        "M0 0 H8.9 L34.7 40.4 L60 0 H69 L39.8 46 H29.8 Z",
        "M58 46 L87.1 0 H95 L125.7 46 H116.7 L91.1 7.3 L66.6 46 Z",
        "M115 0 H151.6 C163.2 0 168.2 6.0 168.2 15.2 C168.2 24.3 163.1 29.7 152.2 30.9 L170.0 52 H161.0 L142 29 H135.2 L130.0 23 H150.8 C158.1 23 160.9 20.4 160.9 15.2 C160.9 9.6 157.9 7 150.8 7 H119.6 Z",
        "M180 0 H219.1 V7 H187.8 V20 H215.8 V26.6 H187.8 V39.4 H219.1 V46 H180 Z",
        "M231 0 H239 V39.4 H266 V46 H231 Z",
        "M275 0 H283 V39.4 H310 V46 H275 Z",
    ].map(SVGPath.parse)

    var body: some View {
        Canvas { context, size in
            let s = size.height / Self.box.height
            context.scaleBy(x: s, y: s)
            for glyph in Self.glyphs { context.fill(glyph, with: .foreground) }
        }
        .aspectRatio(Self.box.width / Self.box.height, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel("Varell")
    }
}

/// "by VARELL": the wordmark's caps match the text's cap height and sit on its baseline. Opens varell.co.
struct VarellEndorsement: View {
    var size: CGFloat = 11
    @State private var hovered = false

    var body: some View {
        let cap = NSFont.systemFont(ofSize: size).capHeight
        Link(destination: VarellWordmark.url) {
            HStack(alignment: .firstTextBaseline, spacing: size * 0.4) {
                Text("by").font(.system(size: size))
                VarellWordmark()
                    .frame(height: cap * VarellWordmark.box.height / VarellWordmark.capHeight)
                    .alignmentGuide(.firstTextBaseline) { $0.height * VarellWordmark.capHeight / VarellWordmark.box.height }
            }
            .foregroundStyle(Glass.muted.opacity(hovered ? 0.95 : 0.6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Glass.easeOut(0.12), value: hovered)
        .help("varell.co")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("By Varell, opens varell.co")
    }
}

/// Just enough SVG path syntax for the lockup: absolute M, L, H, V, C and Z.
enum SVGPath {
    static func parse(_ d: String) -> Path {
        var path = Path()
        var tokens = tokenize(d)[...]
        var current = CGPoint.zero
        var command: Character = "M"
        func number() -> CGFloat {
            guard case .number(let value)? = tokens.popFirst() else { return 0 }
            return value
        }
        func point() -> CGPoint { let x = number(); return CGPoint(x: x, y: number()) }
        while let token = tokens.first {
            if case .command(let c) = token { command = c; tokens.removeFirst() }
            switch command {
            case "M": current = point(); path.move(to: current); command = "L"
            case "L": current = point(); path.addLine(to: current)
            case "H": current.x = number(); path.addLine(to: current)
            case "V": current.y = number(); path.addLine(to: current)
            case "C":
                let c1 = point(), c2 = point()
                current = point()
                path.addCurve(to: current, control1: c1, control2: c2)
            case "Z": path.closeSubpath()
            default: tokens.removeFirst()
            }
            if command == "Z", case .number? = tokens.first { tokens.removeFirst() }
        }
        return path
    }

    enum Token: Equatable { case command(Character), number(CGFloat) }

    static func tokenize(_ d: String) -> [Token] {
        var tokens: [Token] = []
        var digits = ""
        func flush() { if let value = Double(digits) { tokens.append(.number(CGFloat(value))) }; digits = "" }
        for char in d {
            if char.isLetter { flush(); tokens.append(.command(char)) }
            else if char.isNumber || char == "." || (char == "-" && digits.isEmpty) { digits.append(char) }
            else if char == "-" { flush(); digits = "-" }
            else { flush() }
        }
        flush()
        return tokens
    }
}
