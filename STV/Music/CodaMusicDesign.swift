import SwiftUI
import UIKit

// MARK: - Coda × iDuanJu Fused Music Design System (Isolated strictly to STV/Music/)

enum CodaTheme {
    /// Harmonized with iDuanJu global palette: Acid Lime (#C8F542 dark) / Olive Lime (#4F6B00 light)
    /// + Heart Pink (#FF5FA8) + Deep Obsidian (#0A0A0C) / Warm Paper (#F6F5F1).
    static let accent = STVTheme.accent
    static let accentDeep = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.45, green: 0.72, blue: 0.12, alpha: 1)
            : UIColor(red: 0.22, green: 0.32, blue: 0.00, alpha: 1)
    })
    static let heart = YMTheme.heart

    static func onAccent(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.04, green: 0.04, blue: 0.05) : .white
    }

    static func accentGradient(_ s: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: s == .dark
                ? [YMTheme.lime, Color(red: 0.38, green: 0.86, blue: 0.34)]
                : [Color(red: 0.39, green: 0.54, blue: 0.02), YMTheme.limeLight],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static let heartGradient = LinearGradient(
        colors: [Color(red: 1.0, green: 0.42, blue: 0.70), Color(red: 0.84, green: 0.20, blue: 0.48)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let limeMixPalette: [Color] = [0x82DE24, 0xC8F542, 0x246212, 0x5CD65C].map(rgb)
    static let heartMixPalette: [Color] = [0xFF5FA8, 0xFF9AC7, 0xB81D66, 0xFF7EB6].map(rgb)
    static let oceanMixPalette: [Color] = [0x00A8E8, 0x5CE1E6, 0x0A4B78, 0x48CAE4].map(rgb)

    static func canvas(_ s: ColorScheme) -> Color {
        YMTheme.base(s)
    }

    static func groupedCanvas(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.055, green: 0.055, blue: 0.068) : Color(red: 0.942, green: 0.938, blue: 0.920)
    }

    static func surface(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.078, green: 0.078, blue: 0.094) : .white
    }

    static func sidebarSurface(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.078, green: 0.078, blue: 0.094) : Color(red: 0.948, green: 0.944, blue: 0.926)
    }

    static func selectionTint(_ s: ColorScheme) -> Color {
        s == .dark ? YMTheme.lime.opacity(0.14) : YMTheme.limeLight.opacity(0.10)
    }

    static func fg(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.957, green: 0.957, blue: 0.965) : Color(red: 0.078, green: 0.078, blue: 0.086)
    }

    static func secondary(_ s: ColorScheme) -> Color {
        s == .dark ? Color.white.opacity(0.60) : Color.black.opacity(0.52)
    }

    static func tertiary(_ s: ColorScheme) -> Color {
        s == .dark ? Color.white.opacity(0.38) : Color.black.opacity(0.34)
    }

    static func fill(_ s: ColorScheme) -> Color {
        s == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.055)
    }

    static func subtleFill(_ s: ColorScheme) -> Color {
        s == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.032)
    }

    static func divider(_ s: ColorScheme) -> Color {
        s == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.075)
    }

    static func primaryCTA(_ s: ColorScheme) -> Color {
        s == .dark ? YMTheme.lime : Color(red: 0.078, green: 0.078, blue: 0.086)
    }

    static func onPrimaryCTA(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.04, green: 0.04, blue: 0.05) : .white
    }

    enum Radius {
        static let rowArt: CGFloat = 10
        static let smallCard: CGFloat = 14
        static let shelfCover: CGFloat = 18
        static let tile: CGFloat = 16
        static let panel: CGFloat = CodaConcentric.outer(inner: tile, inset: 12) // 28pt = 16 + 12
        static let featured: CGFloat = CodaConcentric.outerForCircle(diameter: 32, inset: 10) // 26pt = 16 + 10
        static let sidebar: CGFloat = 24
        static let iPadBar: CGFloat = CodaConcentric.outer(inner: 12, inset: 10) // 22pt = 12 + 10
    }

    static func rgb(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }

    /// 1:1 with Coda's `MusicProviderStyle.palette`.
    static func palette(for source: MusicSourceKind) -> [Color] {
        switch source {
        case .netease: return [0xFF2600, 0xFF8A7A, 0xD4142A, 0xFFB3AE].map(rgb)
        case .qq: return [0x12B86E, 0xF5CC1B, 0x0B8F72, 0x8ED65A].map(rgb)
        case .kugou: return [0x0062FF, 0x5FB2FF, 0x0040C2, 0x8FB4FF].map(rgb)
        case .qishui: return [0x18A83A, 0x9AD03A, 0x0B5A2C, 0x22B3A0].map(rgb)
        case .navidrome, .emby, .fnos: return [0x5B5CE6, 0x9E8CFF, 0x312E91, 0x7CC6FE].map(rgb)
        case .plugin, .itunes: return limeMixPalette
        }
    }

    static func palette(forName name: String) -> [Color] {
        let lower = name.lowercased()
        if lower.contains("网易") || lower.contains("netease") || lower.contains("163") {
            return palette(for: .netease)
        }
        if lower.contains("qq") {
            return palette(for: .qq)
        }
        if lower.contains("酷狗") || lower.contains("kugou") {
            return palette(for: .kugou)
        }
        if lower.contains("汽水") || lower.contains("qishui") || lower.contains("luna") {
            return palette(for: .qishui)
        }
        if lower.contains("波点") || lower.contains("bodian") {
            return [0x05C995, 0x3FD9B4, 0x067A63, 0x7FE3C6].map(rgb)
        }
        if lower.contains("nas") || lower.contains("navidrome") || lower.contains("emby") || lower.contains("飞牛") {
            return palette(for: .navidrome)
        }
        return palette(for: .netease)
    }

    static func sourceSymbol(for source: MusicSourceKind) -> String {
        switch source {
        case .netease: return "dot.radiowaves.left.and.right"
        case .qq: return "music.note"
        case .kugou: return "waveform.circle.fill"
        case .qishui: return "sparkles"
        case .navidrome, .emby, .fnos: return "externaldrive.connected.to.line.below"
        case .plugin, .itunes: return "music.quarternote.3"
        }
    }
}

// MARK: - Concentric Continuous Corners (Apple HIG + Native iOS 26 ConcentricRectangle)

/// Enforces the exact geometric concentric-corner law across all nested Music containers:
///   R_outer = R_inner + inset   <=>   R_inner = max(minimum, R_outer - inset)
/// On iOS 26+, pairs `.containerShape(...)` with native `ConcentricRectangle` continuous squircles;
/// on iOS 16-18, falls back to the mathematically identical `.continuous` RoundedRectangle.
enum CodaConcentric {
    static func outer(inner: CGFloat, inset: CGFloat) -> CGFloat {
        inner + inset
    }

    static func inner(outer: CGFloat, inset: CGFloat, minimum: CGFloat = 6) -> CGFloat {
        max(minimum, outer - inset)
    }

    static func outerForCircle(diameter: CGFloat, inset: CGFloat) -> CGFloat {
        diameter * 0.5 + inset
    }
}

extension View {
    /// Declares a continuous rounded-rectangle container boundary so nested iOS 26 `ConcentricRectangle`
    /// children automatically share this container's exact curvature center.
    @ViewBuilder
    func codaConcentricContainer(radius: CGFloat) -> some View {
        if #available(iOS 26.0, *) {
            self.containerShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            self
        }
    }

    /// Declares a continuous capsule container boundary for nested concentric items (e.g. mini-player bar).
    @ViewBuilder
    func codaConcentricCapsuleContainer() -> some View {
        if #available(iOS 26.0, *) {
            self.containerShape(Capsule(style: .continuous))
        } else {
            self
        }
    }

    /// Clips content to native iOS 26 `ConcentricRectangle` when available, with exact continuous squircle fallback.
    @ViewBuilder
    func codaConcentricClip(fallback radius: CGFloat, isUniform: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            self.clipShape(ConcentricRectangle(corners: .concentric(minimum: .fixed(radius)), isUniform: isUniform))
        } else {
            self.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }

    /// Draws an inward hairline border matching `codaConcentricClip`.
    @ViewBuilder
    func codaConcentricBorder<S: ShapeStyle>(
        _ style: S,
        lineWidth: CGFloat = 0.6,
        fallback radius: CGFloat,
        isUniform: Bool = true
    ) -> some View {
        if #available(iOS 26.0, *) {
            let shape = ConcentricRectangle(corners: .concentric(minimum: .fixed(radius)), isUniform: isUniform)
            self.overlay(
                shape
                    .stroke(style, lineWidth: lineWidth * 2)
                    .clipShape(shape)
            )
        } else {
            self.overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(style, lineWidth: lineWidth)
            )
        }
    }
}

// MARK: - Native Liquid Glass / Clean Frosted Chrome for Coda Surfaces

private struct CodaGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let onMedia: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    shape
                        .fill(onMedia ? Color.black.opacity(0.82) : CodaTheme.surface(scheme))
                        .overlay(shape.strokeBorder(CodaTheme.divider(scheme), lineWidth: 0.7))
                        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.12), radius: 14, y: 6)
                )
        } else {
            content
                .liquidGlass(shape, tone: onMedia ? .clear : .regular, interactive: interactive, onMedia: onMedia)
                .shadow(color: .black.opacity(onMedia ? 0.24 : (scheme == .dark ? 0.36 : 0.10)), radius: 16, y: 6)
        }
    }
}

extension View {
    func codaGlassSurface<S: InsettableShape>(_ shape: S, interactive: Bool = true, onMedia: Bool = false) -> some View {
        modifier(CodaGlassSurfaceModifier(shape: shape, interactive: interactive, onMedia: onMedia))
    }

    @ViewBuilder
    func codaCompatScrollClipDisabled() -> some View {
        if #available(iOS 17.0, *) {
            self.scrollClipDisabled()
        } else {
            self
        }
    }
}

// MARK: - Coda Section Header (Clean Apple Music / Coda Typography)

struct CodaSectionHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var showChevron: Bool = false
    var onTapTitle: (() -> Void)? = nil
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.colorScheme) private var scheme

    init(
        _ title: String,
        subtitle: String? = nil,
        showChevron: Bool = false,
        onTapTitle: (() -> Void)? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.showChevron = showChevron
        self.onTapTitle = onTapTitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let onTapTitle {
                Button(action: onTapTitle) {
                    titleContent
                }
                .buttonStyle(.plain)
            } else {
                titleContent
            }
            Spacer(minLength: 8)
            trailing()
        }
    }

    private var titleContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(CodaTheme.fg(scheme))
                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(CodaTheme.accent)
                }
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(CodaTheme.secondary(scheme))
            }
        }
    }
}

// MARK: - Animated 4-Bar Equalizer Indicator (Coda PlayingIndicator: 4 bars × 2.5pt)

struct CodaPlayingEqualizer: View {
    var active: Bool = true
    var color: Color = CodaTheme.accent
    var height: CGFloat = 14
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 2.0) {
            bar(minRatio: 0.24, maxRatio: 0.88, restRatio: 0.42, duration: 0.44)
            bar(minRatio: 0.34, maxRatio: 1.00, restRatio: 0.78, duration: 0.35)
            bar(minRatio: 0.22, maxRatio: 0.76, restRatio: 0.56, duration: 0.50)
            bar(minRatio: 0.30, maxRatio: 0.94, restRatio: 0.34, duration: 0.40)
        }
        .frame(width: 16, height: height, alignment: .bottom)
        .opacity(active ? 1.0 : 0.62)
        .onAppear {
            guard active && !reduceMotion else { return }
            phase = true
        }
        .compatOnChange(of: active) { nowActive in
            phase = nowActive && !reduceMotion
        }
    }

    private func bar(minRatio: CGFloat, maxRatio: CGFloat, restRatio: CGFloat, duration: Double) -> some View {
        let ratio: CGFloat = (active && !reduceMotion)
            ? (phase ? maxRatio : minRatio)
            : restRatio
        return RoundedRectangle(cornerRadius: 1.0, style: .continuous)
            .fill(color)
            .frame(width: 2.5, height: max(3.5, height * ratio))
            .animation(
                active && !reduceMotion
                    ? .easeInOut(duration: duration).repeatForever(autoreverses: true)
                    : .easeOut(duration: 0.18),
                value: phase
            )
    }
}

// MARK: - Coda Lossless / Hi-Res Wave Quality Pill (Centered under Now Playing Scrubber)

struct CodaQualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let midY = rect.midY
        for i in 0..<3 {
            let phase = CGFloat(i) * 0.55
            let amp = rect.height * (0.28 + CGFloat(i) * 0.08)
            for step in 0...16 {
                let t = CGFloat(step) / 16.0
                let x = rect.minX + t * rect.width
                let env = sin(t * .pi)
                let y = midY + sin((t * 2.0 * .pi) + phase) * amp * env
                if step == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
            }
        }
        return p
    }
}

struct CodaQualityCapsule: View {
    let label: String
    var lossless: Bool = false
    var onDark: Bool = true

    var body: some View {
        HStack(spacing: 4) {
            if lossless {
                CodaQualityWaveMark()
                    .stroke(
                        onDark ? Color.white.opacity(0.82) : CodaTheme.accent,
                        style: StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 14, height: 10)
            }
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(onDark ? Color.white.opacity(0.76) : CodaTheme.accent)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(
            Capsule()
                .fill(onDark ? Color.white.opacity(0.08) : CodaTheme.accent.opacity(0.10))
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    onDark ? Color.white.opacity(0.28) : CodaTheme.accent.opacity(0.32),
                    lineWidth: 0.75
                )
        )
    }
}

// MARK: - Coda Flowing Gradient Background (for Hero Mix Cards)

struct CodaFlowingGradient: View {
    let palette: [Color]
    var variant: Int = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drift = false

    private func tone(_ i: Int) -> Color {
        guard !palette.isEmpty else { return CodaTheme.accent }
        return palette[i % palette.count]
    }

    var body: some View {
        let sign: CGFloat = variant.isMultiple(of: 2) ? 1 : -1
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                LinearGradient(
                    colors: [tone(1), tone(3)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                Ellipse()
                    .fill(tone(0).opacity(0.95))
                    .frame(width: w * 1.15, height: h * 0.42)
                    .blur(radius: 26)
                    .rotationEffect(.degrees(Double(24 * sign)))
                    .offset(
                        x: (drift ? 24 : -24) * sign - w * 0.14 * sign,
                        y: (drift ? -16 : 16) - h * 0.22
                    )
                Ellipse()
                    .fill(tone(2).opacity(0.88))
                    .frame(width: w * 0.92, height: h * 0.44)
                    .blur(radius: 24)
                    .rotationEffect(.degrees(Double(-18 * sign)))
                    .offset(
                        x: (drift ? -22 : 22) * sign + w * 0.16 * sign,
                        y: (drift ? 20 : -14) + h * 0.06
                    )
                Ellipse()
                    .fill(tone(3).opacity(0.82))
                    .frame(width: w * 0.78, height: h * 0.30)
                    .blur(radius: 18)
                    .offset(
                        x: (drift ? 18 : -18) * sign,
                        y: (drift ? -12 : 18) + h * 0.24
                    )
                LinearGradient(
                    stops: [
                        .init(color: tone(2).opacity(0.0), location: 0.45),
                        .init(color: tone(2).opacity(0.58), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .clipped()
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 7.2).repeatForever(autoreverses: true)) {
                    drift = true
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Coda Tall Editorial Featured Card (Mix Flowing Card OR Mirrored-Blur Cover Card)

struct CodaFeaturedCard: View {
    enum Style {
        case mix(palette: [Color], variant: Int)
        case cover(url: String, fallbackPalette: [Color])
    }

    let badgeText: String
    let badgeSymbol: String
    let headline: String
    let caption: String
    let detail: String
    let style: Style
    var width: CGFloat = 228
    var height: CGFloat = 304
    let onTap: () -> Void
    var onPlay: (() -> Void)? = nil

    private var isMix: Bool {
        if case .mix = style { return true }
        return false
    }

    private var primaryTint: Color {
        switch style {
        case .mix(let p, _): return p.indices.contains(2) ? p[2] : CodaTheme.accentDeep
        case .cover(_, let p): return p.indices.contains(2) ? p[2] : CodaTheme.accentDeep
        }
    }

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomLeading) {
                backgroundLayer

                if isMix {
                    Text(headline)
                        .font(.system(size: width >= 235 ? 38 : 32, weight: .bold))
                        .minimumScaleFactor(0.55)
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                        .frame(maxHeight: .infinity, alignment: .center)
                        .offset(y: -6)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(caption)
                        .font(.system(size: 12.5, weight: .medium))
                        .opacity(0.88)
                        .lineLimit(1)
                    if !isMix {
                        Text(headline)
                            .font(.system(size: 16.5, weight: .bold))
                            .lineLimit(1)
                    }
                    Text(detail)
                        .font(.system(size: 13))
                        .opacity(0.94)
                        .lineLimit(isMix ? 2 : 1)
                        .lineSpacing(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 5) {
                    Image(systemName: badgeSymbol)
                        .font(.system(size: 13, weight: .bold))
                    Text(badgeText)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(isMix ? 0.14 : 0.45), radius: 4)
                .padding(.top, 17)
                .padding(.leading, 16)
            }
            .overlay(alignment: .topTrailing) {
                if let onPlay {
                    // Exact concentricity: 32pt circle (R=16) + 10pt inset == 26pt outer featured radius.
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(primaryTint)
                            .offset(x: 1)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Color.white.opacity(0.94)))
                            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                    }
                    .buttonStyle(PressScale(scale: 0.92))
                    .padding(10)
                }
            }
            .foregroundStyle(.white)
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: CodaTheme.Radius.featured, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: CodaTheme.Radius.featured, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
            )
            .codaConcentricContainer(radius: CodaTheme.Radius.featured)
            .shadow(color: primaryTint.opacity(0.24), radius: 14, y: 7)
        }
        .buttonStyle(PressScale(scale: 0.975))
    }

    @ViewBuilder
    private var backgroundLayer: some View {
        switch style {
        case .mix(let palette, let variant):
            CodaFlowingGradient(palette: palette, variant: variant)
        case .cover(let url, let fallback):
            ZStack(alignment: .top) {
                LinearGradient(
                    colors: [fallback.first ?? CodaTheme.accent, primaryTint],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                if !url.isEmpty {
                    let coverH = height * 0.74
                    // Mirrored blurred continuation below artwork (Coda signature cover melt)
                    YMCoverImage(url: url, corner: 0)
                        .scaledToFill()
                        .frame(width: width, height: coverH)
                        .clipped()
                        .blur(radius: 24)
                        .scaleEffect(x: 1.35, y: -1.35)
                        .offset(y: coverH * 0.62)
                    YMCoverImage(url: url, corner: 0)
                        .scaledToFill()
                        .frame(width: width, height: coverH)
                        .clipped()
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black, location: 0.76),
                                    .init(color: .clear, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
                // Top scrim ensures white badge & play button stay legible on bright/white covers
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.46), location: 0.0),
                        .init(color: .black.opacity(0.14), location: 0.22),
                        .init(color: .clear, location: 0.36),
                        .init(color: .clear, location: 0.50),
                        .init(color: .black.opacity(0.62), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: width, height: height, alignment: .top)
            .clipped()
        }
    }
}

// MARK: - Coda Listening Mode Mood Tiles (Square Gradient Scene Grid)

struct CodaMoodTileSpec: Identifiable, Hashable {
    let id: String
    let title: String
    let symbol: String
    let hexPalette: [UInt32]
    let keyword: String

    var palette: [Color] { hexPalette.map(CodaTheme.rgb) }

    static let curated: [CodaMoodTileSpec] = [
        .init(id: "default", title: "默认漫游", symbol: "sparkles", hexPalette: [0x18A83A, 0x9AD03A, 0x0B5A2C, 0x22B3A0], keyword: ""),
        .init(id: "focus", title: "专注", symbol: "scope", hexPalette: [0x12799C, 0x55C2D6, 0x07324F, 0x2A5FB8], keyword: "纯音乐 专注"),
        .init(id: "emo", title: "深夜 EMO", symbol: "moon.stars.fill", hexPalette: [0x3A5FC0, 0x8FA3E8, 0x14204F, 0x6A4FB0], keyword: "深夜 伤感"),
        .init(id: "drive", title: "驾车", symbol: "car.fill", hexPalette: [0x2B6BFF, 0x85B8FF, 0x0B2A94, 0x6A63FF], keyword: "车载 节奏"),
        .init(id: "heal", title: "治愈", symbol: "leaf.fill", hexPalette: [0x00B596, 0x7FE8C8, 0x045E5C, 0x2FB9DE], keyword: "治愈 轻柔"),
        .init(id: "chill", title: "Chill", symbol: "cup.and.saucer.fill", hexPalette: [0xFF3F7F, 0xFF9EB8, 0xA0104F, 0xFF6F61], keyword: "Chill R&B"),
        .init(id: "sport", title: "运动燃脂", symbol: "flame.fill", hexPalette: [0xFF3B1F, 0xFF9A3D, 0x9A0A14, 0xF0386B], keyword: "运动 燃"),
        .init(id: "nostalgic", title: "怀旧经典", symbol: "music.mic", hexPalette: [0xC8662B, 0xF2B26A, 0x66280F, 0xB8452F], keyword: "经典 老歌"),
        .init(id: "sleep", title: "助眠", symbol: "bed.double.fill", hexPalette: [0x3B3FD8, 0x8F7BFF, 0x140F5E, 0x6A35D0], keyword: "助眠 轻音乐"),
        .init(id: "rain", title: "雨天", symbol: "cloud.rain.fill", hexPalette: [0x0A8BFF, 0x5FD6FF, 0x00409E, 0x1FC9C0], keyword: "雨天 民谣"),
        .init(id: "electronic", title: "电子派对", symbol: "bolt.fill", hexPalette: [0x8A2BFF, 0xFF4FD8, 0x2A0A7A, 0x2296FF], keyword: "电音 节奏"),
        .init(id: "happy", title: "开心", symbol: "sun.max.fill", hexPalette: [0xFF8A00, 0xFFCB3A, 0xB83A00, 0xFF5F3A], keyword: "轻快 开心"),
        .init(id: "ktv", title: "KTV 热唱", symbol: "music.quarternote.3", hexPalette: [0xC81F9E, 0xFF7AB8, 0x4A0A6B, 0x7A2BE0], keyword: "KTV 热门"),
        .init(id: "chinese", title: "国风韵律", symbol: "wind", hexPalette: [0xD6283A, 0xF2A65A, 0x6E0F1E, 0xC8502B], keyword: "国风 古风"),
    ]
}

struct CodaListeningModeCard: View {
    let spec: CodaMoodTileSpec
    var side: CGFloat = 104
    var flexibleWidth: Bool = false
    var isCurrent: Bool = false
    var isPlaying: Bool = false
    let onTap: () -> Void

    var body: some View {
        let p = spec.palette
        let shape = RoundedRectangle(cornerRadius: CodaTheme.Radius.tile, style: .continuous)
        Button(action: onTap) {
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [p[0], p[3]], startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle()
                    .fill(p[1].opacity(0.65))
                    .frame(width: side * 0.85, height: side * 0.85)
                    .blur(radius: 14)
                    .offset(x: side * 0.28, y: -side * 0.30)
                LinearGradient(
                    stops: [.init(color: p[2].opacity(0), location: 0.38), .init(color: p[2].opacity(0.72), location: 1.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                Image(systemName: spec.symbol)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                Text(spec.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 11)
                    .padding(.bottom, 10)
            }
            .overlay(alignment: .topTrailing) {
                if isCurrent {
                    CodaPlayingEqualizer(active: isPlaying, color: .white, height: 12)
                        .padding(11)
                }
            }
            .frame(maxWidth: flexibleWidth ? .infinity : nil)
            .frame(width: flexibleWidth ? nil : side, height: side)
            .codaConcentricClip(fallback: CodaTheme.Radius.tile)
            .codaConcentricBorder(Color.white.opacity(0.18), lineWidth: 0.5, fallback: CodaTheme.Radius.tile)
            .overlay {
                if isCurrent {
                    RoundedRectangle(cornerRadius: CodaConcentric.inner(outer: CodaTheme.Radius.tile, inset: 3), style: .continuous)
                        .strokeBorder(Color.white.opacity(0.92), lineWidth: 1.5)
                        .padding(3)
                }
            }
            .shadow(color: p[2].opacity(0.20), radius: 8, y: 4)
        }
        .buttonStyle(PressScale(scale: 0.96))
    }
}

// MARK: - Coda Fluid Now Playing Backdrop (Equatable, Cover-Tinted Atmosphere)

struct CodaFluidNowPlayingBackdrop: View, Equatable {
    let coverURL: String
    let seed: UInt64
    var dimForLyrics: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.coverURL == rhs.coverURL && lhs.seed == rhs.seed && lhs.dimForLyrics == rhs.dimForLyrics
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    private var accentOrbs: (Color, Color, Color) {
        let presets: [(UInt32, UInt32, UInt32)] = [
            (0x4A2B5F, 0x1E263D, 0x6E2C3E),
            (0x1D3B53, 0x2F1B41, 0x5C3328),
            (0x2B3A42, 0x4E2A3C, 0x1E2B3A),
            (0x5B2E2E, 0x243447, 0x3A254E),
            (0x1E4239, 0x26294A, 0x4B2B3F),
        ]
        let pick = presets[Int(seed % UInt64(presets.count))]
        return (CodaTheme.rgb(pick.0), CodaTheme.rgb(pick.1), CodaTheme.rgb(pick.2))
    }

    var body: some View {
        let orbs = accentOrbs
        GeometryReader { geo in
            let w = max(geo.size.width, 320)
            let h = max(geo.size.height, 480)
            ZStack {
                Color(red: 0.055, green: 0.055, blue: 0.075)

                // Soft cover color extraction (reduced blur radius + drawingGroup avoids multi-pass full-screen GPU stalls)
                if !coverURL.isEmpty {
                    CoverBackdrop(url: coverURL)
                        .frame(width: w * 1.35, height: h * 1.35)
                        .saturation(1.40)
                        .blur(radius: 36)
                        .scaleEffect(phase ? 1.08 : 1.02)
                        .opacity(dimForLyrics ? 0.56 : 0.72)
                        .drawingGroup()
                }

                // Ambient slowly breathing fluid light blobs rendered via RadialGradient instead of heavy live Gaussian blurs
                Circle()
                    .fill(RadialGradient(colors: [orbs.0.opacity(0.58), orbs.0.opacity(0)], center: .center, startRadius: 10, endRadius: w * 0.52))
                    .frame(width: w * 1.05, height: w * 1.05)
                    .offset(
                        x: phase ? -w * 0.22 : -w * 0.08,
                        y: phase ? -h * 0.26 : -h * 0.14
                    )

                Circle()
                    .fill(RadialGradient(colors: [orbs.1.opacity(0.52), orbs.1.opacity(0)], center: .center, startRadius: 10, endRadius: w * 0.48))
                    .frame(width: w * 0.96, height: w * 0.96)
                    .offset(
                        x: phase ? w * 0.26 : w * 0.10,
                        y: phase ? h * 0.22 : h * 0.08
                    )

                Circle()
                    .fill(RadialGradient(colors: [orbs.2.opacity(0.36), orbs.2.opacity(0)], center: .center, startRadius: 8, endRadius: w * 0.38))
                    .frame(width: w * 0.76, height: w * 0.76)
                    .offset(
                        x: phase ? w * 0.10 : -w * 0.18,
                        y: phase ? -h * 0.12 : h * 0.22
                    )

                // Dark readability scrim
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(dimForLyrics ? 0.42 : 0.26), location: 0.0),
                        .init(color: .black.opacity(dimForLyrics ? 0.52 : 0.34), location: 0.55),
                        .init(color: .black.opacity(dimForLyrics ? 0.68 : 0.56), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: w, height: h)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 14).repeatForever(autoreverses: true)) {
                phase = true
            }
        }
    }
}

// MARK: - Coda Horizontal 3D Cover Flow Stage (with Mirror Floor Reflection)

struct CodaCoverFlowStage: View {
    let tracks: [MusicTrack]
    @Binding var focusIndex: Double
    let onPlay: (MusicTrack) -> Void
    let onOpenDetail: (MusicTrack) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragDelta: CGFloat = 0
    @State private var lastTickIndex: Int = 0

    var body: some View {
        let count = tracks.count
        GeometryReader { geo in
            let side = max(132, min(geo.size.height * 0.66, geo.size.width * 0.62, 310))
            let dragStep = max(60, side * 0.42)
            let livePos = count == 0
                ? 0.0
                : max(0.0, min(Double(count - 1), focusIndex - Double(dragDelta / dragStep)))
            let centeredIdx = count == 0 ? 0 : min(count - 1, max(0, Int(livePos.rounded())))
            let lo = max(0, centeredIdx - 4)
            let hi = min(count, centeredIdx + 5)

            ZStack {
                ForEach(Array(lo..<hi), id: \.self) { idx in
                    let dist = CGFloat(Double(idx) - livePos)
                    let absDist = abs(dist)
                    let near = min(1, max(-1, dist))
                    let xOffset = (near * 0.62 + (dist - near) * 0.25) * side
                    let angle = reduceMotion ? 0.0 : Double(-near) * 62.0
                    let scale = reduceMotion ? (absDist < 0.5 ? 1.0 : 0.85) : (1.0 - abs(near) * 0.14 - max(0, absDist - 1) * 0.04)
                    let dim = min(0.55, Double(min(1, absDist) * 0.16 + max(0, absDist - 1) * 0.08))
                    let isCenter = absDist < 0.45
                    let track = tracks[idx]

                    VStack(spacing: 4) {
                        ZStack {
                            YMCoverImage(url: track.coverURL, corner: 16)
                                .frame(width: side, height: side)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Color.black.opacity(dim))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(Color.white.opacity(isCenter ? 0.22 : 0.08), lineWidth: 0.7)
                                )
                                .overlay(alignment: .topLeading) {
                                    if isCenter {
                                        HStack(spacing: 4) {
                                            Image(systemName: CodaTheme.sourceSymbol(for: track.source))
                                                .font(.system(size: 10.5, weight: .bold))
                                            Text(track.sourceDisplayLabel)
                                                .font(.system(size: 10.5, weight: .bold))
                                        }
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Capsule().fill(Color.black.opacity(0.42)))
                                        .padding(10)
                                    }
                                }
                                .overlay(alignment: .topTrailing) {
                                    if isCenter {
                                        Button {
                                            onPlay(track)
                                        } label: {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(.white)
                                                .offset(x: 1)
                                                .frame(width: 34, height: 34)
                                                .background(Circle().fill(Color.black.opacity(0.56)))
                                        }
                                        .buttonStyle(PressScale(scale: 0.92))
                                        .padding(10)
                                    }
                                }
                                .shadow(color: .black.opacity(scheme == .dark ? 0.48 : 0.22), radius: isCenter ? 22 : 10, y: isCenter ? 12 : 6)
                        }

                        // Soft floor mirror reflection (signature Coda Cover Flow)
                        YMCoverImage(url: track.coverURL, corner: 16)
                            .frame(width: side, height: side)
                            .scaleEffect(x: 1, y: -1)
                            .frame(width: side, height: side * 0.34, alignment: .top)
                            .clipped()
                            .opacity(scheme == .dark ? 0.24 : 0.20)
                            .mask(
                                LinearGradient(
                                    colors: [.black, .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .allowsHitTesting(false)
                    }
                    .rotation3DEffect(
                        .degrees(angle),
                        axis: (x: 0, y: 1, z: 0),
                        perspective: 0.48
                    )
                    .scaleEffect(scale)
                    .offset(x: xOffset, y: side * 0.10)
                    .zIndex(100.0 - Double(absDist) * 10.0)
                    .onTapGesture {
                        if isCenter {
                            onOpenDetail(track)
                        } else {
                            withAnimation(.spring(response: 0.36, dampingFraction: 0.80)) {
                                focusIndex = Double(idx)
                            }
                            DS.tick()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { v in
                        dragDelta = v.translation.width
                        let p = max(0.0, min(Double(max(0, count - 1)), focusIndex - Double(dragDelta / dragStep)))
                        let idx = Int(p.rounded())
                        if idx != lastTickIndex {
                            lastTickIndex = idx
                            DS.tick()
                        }
                    }
                    .onEnded { v in
                        let predicted = (focusIndex - Double(v.predictedEndTranslation.width / dragStep)).rounded()
                        let target = max(0.0, min(Double(max(0, count - 1)), predicted))
                        focusIndex = livePos
                        dragDelta = 0
                        withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.36, dampingFraction: 0.82)) {
                            focusIndex = target
                        }
                        lastTickIndex = Int(target)
                    }
            )
        }
    }
}
