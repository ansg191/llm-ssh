import SwiftUI

/// Colors and type from the Tern mockup (dark UI with an amber accent).
enum Theme {
    static let background = Color(hex: 0x0B0D10)
    static let surface = Color(hex: 0x15181D)
    static let surfaceRaised = Color(hex: 0x1C2026)
    static let sheet = Color(hex: 0x121519)
    static let bar = Color(hex: 0x0E1014)
    static let stat = Color(hex: 0x171A1F)

    static let border = Color(hex: 0x2A2F37)
    static let divider = Color(hex: 0x1E2228)
    static let warnBorder = Color(hex: 0x3A2F1E)
    static let dangerBorder = Color(hex: 0x5A2A2D)

    static let text = Color(hex: 0xE6E8EB)
    static let textSecondary = Color(hex: 0xB4BAC4)
    static let textMuted = Color(hex: 0x8B93A1)
    static let textFaint = Color(hex: 0x3C424C)

    static let accent = Color(hex: 0xF5B454)
    static let onAccent = Color(hex: 0x1A1408)

    static let success = Color(hex: 0x5EE0A4)
    static let successSoft = Color(hex: 0x86EFAC)
    static let successBG = Color(hex: 0x11261C)
    static let danger = Color(hex: 0xF87171)
    static let dangerSoft = Color(hex: 0xFCA5A5)
    static let dangerBG = Color(hex: 0x2A1416)
    static let warnBG = Color(hex: 0x2A2418)
    static let blue = Color(hex: 0x9DB4FF)
    static let blueBG = Color(hex: 0x1E2230)
    static let greenTileBG = Color(hex: 0x1F2A22)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

extension Font {
    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension BadgeTint {
    var foreground: Color {
        switch self {
        case .green: Theme.success
        case .amber: Theme.accent
        case .blue: Theme.blue
        }
    }

    var background: Color {
        switch self {
        case .green: Theme.greenTileBG
        case .amber: Theme.warnBG
        case .blue: Theme.blueBG
        }
    }
}

extension OutputStyle {
    var color: Color {
        switch self {
        case .normal: Theme.text
        case .secondary: Theme.textSecondary
        case .error: Theme.danger
        case .muted: Theme.textMuted
        case .success: Theme.success
        }
    }
}

// MARK: - Shared view helpers

extension View {
    /// Rounded card with a 1pt border, the basic container in the mockup.
    func card(
        radius: CGFloat = 16,
        fill: Color = Theme.surface,
        stroke: Color = Theme.border,
        dashed: Bool = false
    ) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(stroke, style: StrokeStyle(lineWidth: 1, dash: dashed ? [4, 3] : []))
            )
    }

    /// Root screens draw their own large header, so the system bar is hidden there.
    @ViewBuilder
    func hideNavigationBar() -> some View {
        #if os(iOS) || os(visionOS)
        toolbar(.hidden, for: .navigationBar)
        #else
        self
        #endif
    }

    @ViewBuilder
    func plainTextInput() -> some View {
        #if os(iOS) || os(visionOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }
}

struct SectionLabel: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 12, weight: .semibold))
            .tracking(0.96)
            .foregroundStyle(Theme.textMuted)
    }
}

/// Card whose children are separated by hairline dividers (the grouped lists on the Keys screen).
struct GroupedCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Group(subviews: content) { subviews in
            VStack(spacing: 0) {
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                    subview
                    if index < subviews.count - 1 {
                        Rectangle().fill(Theme.divider).frame(height: 1)
                    }
                }
            }
        }
        .card()
    }
}

struct TernButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, muted, destructive, reject }

    var kind: Kind = .primary
    var height: CGFloat = 44
    var radius: CGFloat = 12
    var expand = true

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        configuration.label
            .font(.system(size: 15, weight: kind == .primary ? .semibold : .medium))
            .padding(.horizontal, 12)
            .frame(maxWidth: expand ? .infinity : nil, minHeight: height)
            .foregroundStyle(foreground)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(stroke, lineWidth: kind == .primary ? 0 : 1))
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }

    private var foreground: Color {
        switch kind {
        case .primary: Theme.onAccent
        case .secondary, .muted: Theme.text
        case .destructive, .reject: Theme.danger
        }
    }

    private var fill: Color {
        switch kind {
        case .primary: Theme.accent
        case .muted: Theme.surfaceRaised
        case .secondary, .destructive, .reject: .clear
        }
    }

    private var stroke: Color {
        switch kind {
        case .primary: .clear
        case .secondary, .muted, .reject: Theme.border
        case .destructive: Theme.dangerBorder
        }
    }
}

extension ButtonStyle where Self == TernButtonStyle {
    static func tern(
        _ kind: TernButtonStyle.Kind = .primary,
        height: CGFloat = 44,
        radius: CGFloat = 12,
        expand: Bool = true
    ) -> TernButtonStyle {
        TernButtonStyle(kind: kind, height: height, radius: radius, expand: expand)
    }
}

/// Wraps children onto new lines, for the host chips on the task screen.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = arrange(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: result.width, height: result.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(maxWidth: bounds.width, subviews: subviews)
        for (index, point) in result.positions.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                proposal: .unspecified
            )
        }
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> (positions: [CGPoint], width: CGFloat, height: CGFloat) {
        var positions: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (positions, widest, y + rowHeight)
    }
}

extension AttributedString {
    /// Inline markdown where code spans are drawn in the accent color, as in the AI cards.
    static func tern(markdown: String) -> AttributedString {
        var string = (try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(markdown)
        for run in string.runs where run.inlinePresentationIntent?.contains(.code) == true {
            string[run.range].foregroundColor = Theme.accent
            string[run.range].font = .mono(12)
        }
        return string
    }
}
