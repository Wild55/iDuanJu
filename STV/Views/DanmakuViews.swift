import SwiftUI
import AVFoundation
import UIKit

/// Persisted danmaku preferences synced across iOS & Android:
/// area (1/4 · 1/3 · 半屏 · 3/4 · 全屏), opacity, fontScale (60%–240%), 7-step speed, avoidSubtitle, merge, likesPriority, blockColor, blockWords.
@MainActor
final class DanmakuSettings: ObservableObject {
    static let shared = DanmakuSettings()

    enum Speed: String, CaseIterable, Identifiable {
        case ultraSlow, verySlow, slow, medium, fast, veryFast, turbo
        var id: String { rawValue }
        var label: String {
            switch self {
            case .ultraSlow: "超慢"
            case .verySlow: "极慢"
            case .slow: "较慢"
            case .medium: "适中"
            case .fast: "较快"
            case .veryFast: "极快"
            case .turbo: "飞速"
            }
        }
        /// Seconds to cross the screen.
        var duration: Double {
            switch self {
            case .ultraSlow: 16.0
            case .verySlow: 12.5
            case .slow: 10.5
            case .medium: 8.5
            case .fast: 6.5
            case .veryFast: 5.0
            case .turbo: 3.8
            }
        }
        var durationLabel: String {
            duration.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0fs", duration)
                : String(format: "%.1fs", duration)
        }
    }

    static let minFontScale: Double = 0.60
    static let maxFontScale: Double = 2.40
    static let fontScalePresets: [(label: String, scale: Double)] = [
        ("小", 0.80),
        ("标准", 1.00),
        ("大", 1.30),
        ("特大", 1.65),
        ("超大", 2.00),
        ("巨幕", 2.40),
    ]

    /// Legacy discrete size enum kept for backward compatibility.
    enum Size: String, CaseIterable, Identifiable {
        case small, medium, large
        var id: String { rawValue }
        var label: String { switch self { case .small: "小"; case .medium: "中"; case .large: "大" } }
        var scale: Double { switch self { case .small: 0.875; case .medium: 1.0; case .large: 1.1875 } }
    }

    /// How much of the screen (below the top bar / cutout) danmaku lanes may use.
    enum Area: String, CaseIterable, Identifiable {
        case quarter, third, half, most, full
        var id: String { rawValue }
        var label: String {
            switch self {
            case .quarter: "1/4"
            case .third: "1/3"
            case .half: "半屏"
            case .most: "3/4"
            case .full: "全屏"
            }
        }
        var areaLabel: String {
            switch self {
            case .quarter: "1/4屏"
            case .third: "1/3屏"
            case .half: "半屏"
            case .most: "3/4屏"
            case .full: "全屏"
            }
        }
        var fraction: CGFloat {
            switch self {
            case .quarter: 0.25
            case .third: 0.34
            case .half: 0.50
            case .most: 0.75
            case .full: 1.00
            }
        }
    }

    static let baseFontPoints: CGFloat = 16

    @Published var enabled = true { didSet { save() } }
    @Published var area: Area = .third { didSet { save() } }
    @Published var avoidSubtitle = true { didSet { save() } }
    @Published var merge = true { didSet { save() } }
    @Published var likesPriority = true { didSet { save() } }
    @Published var blockColor = false { didSet { save() } }
    @Published var opacity = 0.85 { didSet { save() } }
    @Published var fontScale = 1.0 { didSet { save() } }
    @Published var speed: Speed = .medium { didSet { save() } }
    @Published var blockWords: [String] = [] { didSet { save() } }
    /// Live status of the current episode (not persisted).
    @Published var status = ""

    var fontPoints: CGFloat { Self.baseFontPoints * CGFloat(min(Self.maxFontScale, max(Self.minFontScale, fontScale))) }
    var summary: String { "\(area.areaLabel) · \(Int(fontPoints.rounded()))pt · \(speed.label)" }

    private var suppressSave = false
    private let d = UserDefaults.standard

    private init() {
        reloadFromDefaults()
    }

    /// 重新读取已保存的设置（备份恢复 / WebDAV 同步之后调用），期间不回写，避免内存旧值整组覆盖新值。
    func reloadFromDefaults() {
        suppressSave = true
        defer { suppressSave = false }
        enabled = d.object(forKey: "stv.dm.enabled") as? Bool ?? true
        area = Area(rawValue: d.string(forKey: "stv.dm.area") ?? "") ?? .third
        avoidSubtitle = d.object(forKey: "stv.dm.avoidSubtitle") as? Bool ?? true
        merge = d.object(forKey: "stv.dm.merge") as? Bool ?? true
        likesPriority = d.object(forKey: "stv.dm.likes") as? Bool ?? true
        blockColor = d.object(forKey: "stv.dm.blockColor") as? Bool ?? false
        opacity = min(1.0, max(0.20, d.object(forKey: "stv.dm.opacity") as? Double ?? 0.85))
        if let savedScale = d.object(forKey: "stv.dm.fontScale") as? Double {
            fontScale = min(Self.maxFontScale, max(Self.minFontScale, savedScale))
        } else if let legacySize = Size(rawValue: d.string(forKey: "stv.dm.size") ?? "") {
            fontScale = legacySize.scale
        } else {
            fontScale = 1.0
        }
        speed = Speed(rawValue: d.string(forKey: "stv.dm.speed") ?? "") ?? .medium
        let rawWords = d.string(forKey: "stv.dm.blockWords") ?? ""
        blockWords = Self.parseWords(rawWords)
    }

    private static func parseWords(_ raw: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted { out.append(trimmed) }
        }
        return out
    }

    @discardableResult
    func addBlockWord(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !blockWords.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return false }
        blockWords.append(trimmed)
        return true
    }

    func removeBlockWord(_ word: String) {
        blockWords.removeAll { $0 == word }
    }

    func resetDefaults() {
        suppressSave = true
        area = .third
        avoidSubtitle = true
        merge = true
        likesPriority = true
        blockColor = false
        opacity = 0.85
        fontScale = 1.0
        speed = .medium
        blockWords = []
        suppressSave = false
        save()
    }

    private func save() {
        guard !suppressSave else { return }
        d.set(enabled, forKey: "stv.dm.enabled")
        d.set(area.rawValue, forKey: "stv.dm.area")
        d.set(avoidSubtitle, forKey: "stv.dm.avoidSubtitle")
        d.set(merge, forKey: "stv.dm.merge")
        d.set(likesPriority, forKey: "stv.dm.likes")
        d.set(blockColor, forKey: "stv.dm.blockColor")
        d.set(opacity, forKey: "stv.dm.opacity")
        d.set(fontScale, forKey: "stv.dm.fontScale")
        d.set(speed.rawValue, forKey: "stv.dm.speed")
        if blockWords.isEmpty {
            d.removeObject(forKey: "stv.dm.blockWords")
        } else {
            d.set(blockWords.joined(separator: "\n"), forKey: "stv.dm.blockWords")
        }
    }
}

/// Screen-relative danmaku lane region (synced with Android `DanmakuOverlay`).
enum DanmakuRegion {
    struct Region: Equatable { var top: CGFloat; var rows: Int; var bottomLimit: CGFloat }

    static func compute(
        screen: CGSize,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        landscape: Bool,
        showTech: Bool,
        area: CGFloat,
        laneHeight: CGFloat,
        avoidSubtitle: Bool = true,
        maxRows: Int = 40
    ) -> Region {
        let lh = max(1, laneHeight)
        let top: CGFloat = landscape ? 16 : (safeTop + 48)
        let availableH = max(0, screen.height - top)
        let subtitleGuard: CGFloat = avoidSubtitle ? max(screen.height * 0.18, 72) : 0
        let baseBottom: CGFloat = min(landscape ? 96 : 210, screen.height * 0.08)
        let bottomReserve = avoidSubtitle ? max(subtitleGuard, baseBottom) : baseBottom
        let usableH = max(lh, availableH - bottomReserve)
        let capRows = max(1, min(maxRows, Int(usableH / lh)))
        let targetH = max(lh, min(usableH, availableH * area))
        let rows = max(1, min(capRows, Int(targetH / lh)))
        let bottomLimit = max(top + lh, screen.height - bottomReserve)
        return Region(top: top, rows: rows, bottomLimit: bottomLimit)
    }
}

/// Lane scheduler (port of hongguo-open-player prioritizeDanmakuItems): collision-free tracks,
/// higher-liked comments evict lower-liked blockers when every lane is busy.
/// Supports continuous virtual stage offsets and trailing lane tail carry-over across seamless episode advances.
enum DanmakuLayout {
    struct LaneTail: Equatable, Sendable {
        let startTime: Double
        let width: CGFloat
    }

    struct Placed: Identifiable, Sendable {
        let item: HGDanmaku
        let text: String
        let badge: String
        let lane: Int
        let width: CGFloat
        /// Monotonic virtual stage entry time (`timeOffset + item.time`).
        let stageTime: Double
        var id: String { String(format: "%.3f|", stageTime) + item.id }
    }

    static func estimateWidth(_ s: String, font: CGFloat) -> CGFloat {
        var w: CGFloat = 8
        for u in s.unicodeScalars {
            if u.value >= 0x20 && u.value <= 0x7E { w += font * 0.56 }
            else if u.properties.isEmojiPresentation || u.value >= 0x1F000 { w += font * 1.15 }
            else if u.value == 0xFE0F || u.value == 0x200D || (0x20E3 == u.value) { continue }
            else { w += font }
        }
        return w
    }

    static func requiredGap(_ wp: CGFloat, _ wn: CGFloat, screen: CGFloat, duration: Double) -> Double {
        max(duration * Double(wp + 12) / Double(screen + wp), duration * Double(wn + 12) / Double(screen + wn))
    }

    static func layout(
        _ items: [HGDanmaku],
        rows: Int,
        screen: CGFloat,
        font: CGFloat,
        duration: Double,
        likesPriority: Bool,
        timeOffset: Double = 0,
        initialLaneTails: [LaneTail?] = []
    ) -> [Placed] {
        let rows = max(1, rows)
        struct C { let item: HGDanmaku; let text: String; let badge: String; let width: CGFloat; let stageTime: Double; let idx: Int }
        var cs: [C] = items.enumerated().map { i, it in
            let text = DanmakuText.display(it.text)
            let badge = it.count > 1 ? "×\(it.count)" : ""
            let w = estimateWidth(text, font: font) + (badge.isEmpty ? 0 : estimateWidth(badge, font: font * 0.8) + 6)
            return C(item: it, text: text, badge: badge, width: w, stageTime: timeOffset + it.time, idx: i)
        }
        cs.sort { a, b in
            if a.stageTime != b.stageTime { return a.stageTime < b.stageTime }
            if a.item.likes != b.item.likes { return a.item.likes > b.item.likes }
            return a.idx < b.idx
        }
        var tracks = [[C]](repeating: [], count: rows)
        for c in cs {
            var free = -1
            var bestSlack = Double.infinity
            for k in 0..<rows {
                if let prev = tracks[k].last {
                    let gap = requiredGap(prev.width, c.width, screen: screen, duration: duration)
                    if c.stageTime >= prev.stageTime + gap {
                        let slack = c.stageTime - (prev.stageTime + gap)
                        if slack < bestSlack { bestSlack = slack; free = k }
                    }
                } else if k < initialLaneTails.count, let tail = initialLaneTails[k] {
                    let gap = requiredGap(tail.width, c.width, screen: screen, duration: duration)
                    if c.stageTime >= tail.startTime + gap {
                        let slack = c.stageTime - (tail.startTime + gap)
                        if slack < bestSlack { bestSlack = slack; free = k }
                    }
                } else {
                    free = k
                    break
                }
            }
            if free >= 0 { tracks[free].append(c); continue }
            guard likesPriority, c.item.likes + c.item.count > 1 else { continue }
            let score = c.item.likes + c.item.count - 1
            var best = -1, minScore = score, maxBlock = -Double.infinity
            for k in 0..<rows {
                guard let inc = tracks[k].last else { continue }
                let incScore = inc.item.likes + inc.item.count - 1
                if incScore >= score { continue }
                if tracks[k].count >= 2 {
                    let before = tracks[k][tracks[k].count - 2]
                    if c.stageTime < before.stageTime + requiredGap(before.width, c.width, screen: screen, duration: duration) { continue }
                } else if k < initialLaneTails.count, let tail = initialLaneTails[k] {
                    if c.stageTime < tail.startTime + requiredGap(tail.width, c.width, screen: screen, duration: duration) { continue }
                }
                let block = inc.stageTime + requiredGap(inc.width, c.width, screen: screen, duration: duration) - c.stageTime
                if incScore < minScore || (incScore == minScore && block > maxBlock) { minScore = incScore; maxBlock = block; best = k }
            }
            if best >= 0 { tracks[best].removeLast(); tracks[best].append(c) }
        }
        var out: [Placed] = []
        for k in 0..<rows {
            for c in tracks[k] {
                out.append(Placed(item: c.item, text: c.text, badge: c.badge, lane: k, width: c.width, stageTime: c.stageTime))
            }
        }
        return out.sorted { $0.stageTime < $1.stageTime }
    }
}

/// Pure continuous virtual stage timeline & lane tail carry-over math (unit-tested).
enum DanmakuVirtualStageMath {
    struct LiveEntry: Equatable, Sendable {
        let lane: Int
        let stageStartTime: Double
        let width: CGFloat
        let duration: Double
    }

    static func nextStageOffset(
        currentOffset: Double,
        lastRenderedStageTime: Double,
        previousEpisodeDuration: Double
    ) -> Double {
        let prevDur = max(0, previousEpisodeDuration)
        let renderedDelta = lastRenderedStageTime - currentOffset
        // Guard against a 1-frame wrap where AVQueuePlayer/MPV resets playhead to ~0.01s before transitionSequence increments.
        if prevDur > 3.0 && renderedDelta < min(1.0, prevDur * 0.25) {
            return currentOffset + prevDur
        }
        if renderedDelta > 0.001 {
            return lastRenderedStageTime
        }
        return currentOffset + prevDur
    }

    static func trailingLaneTails(
        active: [LiveEntry],
        rows: Int,
        atStageTime: Double
    ) -> [DanmakuLayout.LaneTail?] {
        var tails = [DanmakuLayout.LaneTail?](repeating: nil, count: max(1, rows))
        for entry in active {
            guard entry.lane >= 0, entry.lane < tails.count else { continue }
            guard atStageTime >= entry.stageStartTime, atStageTime < entry.stageStartTime + entry.duration else { continue }
            if let cur = tails[entry.lane] {
                if entry.stageStartTime > cur.startTime {
                    tails[entry.lane] = DanmakuLayout.LaneTail(startTime: entry.stageStartTime, width: entry.width)
                }
            } else {
                tails[entry.lane] = DanmakuLayout.LaneTail(startTime: entry.stageStartTime, width: entry.width)
            }
        }
        return tails
    }
}

/// Combines source notices (e.g. pagination truncation) with layout placement counts so neither hides the other.
enum DanmakuStatusFormatter {
    static func format(
        rawCount: Int,
        mergedCount: Int,
        placedCount: Int,
        merge: Bool,
        notice: String
    ) -> String {
        let trimmed = notice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawCount > 0 else { return trimmed }
        if !trimmed.isEmpty {
            return merge
                ? "\(trimmed) · 合并后 \(mergedCount) 条 · 上屏 \(placedCount) 条"
                : "\(trimmed) · 上屏 \(placedCount) 条"
        }
        return merge
            ? "本集 \(rawCount) 条 · 合并后 \(mergedCount) 条 · 上屏 \(placedCount) 条"
            : "本集 \(rawCount) 条 · 上屏 \(placedCount) 条"
    }
}

@MainActor
private final class DanmakuLoadGuard {
    var token: Int = 0
}

private struct DanmakuPreviewSample {
    let text: String
    let uiColor: UIColor
    let colorKey: UInt32
    let phaseOffset: Double
}

private let previewSamples: [DanmakuPreviewSample] = [
    .init(text: "前方高能！名场面来了", uiColor: .white, colorKey: 0xFFFFFF, phaseOffset: 0.14),
    .init(text: "这段演技太绝了", uiColor: .white, colorKey: 0xFFFFFF, phaseOffset: 0.34),
    .init(text: "彩色弹幕效果预览", uiColor: UIColor(red: 1.0, green: 0.784, blue: 0.341, alpha: 1), colorKey: 0xFFC857, phaseOffset: 0.52),
    .init(text: "节奏好紧凑根本停不下来", uiColor: .white, colorKey: 0xFFFFFF, phaseOffset: 0.70),
    .init(text: "字号与透明度实时预览", uiColor: .white, colorKey: 0xFFFFFF, phaseOffset: 0.86),
]

/// Scrolling bullet-comment layer synced to playback time, with live preview & area guide when `previewActive` is true.
/// Backed by a native `CADisplayLink` (ProMotion 60/120Hz) + pooled `CALayer` + pre-rasterized `CGImage` sprite cache
/// so active scrolling does zero SwiftUI diffing and zero per-frame CoreText shaping.
struct DanmakuOverlay: View {
    let co: PlaybackCoordinator
    let seriesId: String
    let vid: String
    /// 弹幕 file delivered by the source (TVBox); nil = 红果 comments.
    var source: String? = nil
    /// Plugin that owns this series; its `danmaku` export is asked for comments.
    var pluginID: String? = nil
    var pluginContext: PluginDanmaku.Context = .init()
    var landscape = false
    /// Screen-space y of lane 0 (the overlay itself covers the whole screen).
    var laneTop: CGFloat = 96
    /// Lane count already bounded by area / bottom controls / subtitle guard.
    var laneCount: Int = 4
    var previewActive: Bool = false
    /// Explicit pause signal from parent player state (paused / buffering / PiP).
    var playbackPaused: Bool = false

    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var settings = DanmakuSettings.shared
    @State private var raw: [HGDanmaku] = []
    @State private var rawVersion = 0
    @State private var placed: [DanmakuLayout.Placed] = []
    @State private var placedStageOffset: Double = 0
    @State private var placedTransitionSeq: Int = -1
    @State private var parsedColors: [UIColor] = []
    @State private var colorKeys: [UInt32] = []
    @State private var layoutGeneration = 0
    @State private var key = ""
    @State private var layoutTask: Task<Void, Never>?
    @State private var stageBridge = DanmakuStageBridge()
    @State private var loadGuard = DanmakuLoadGuard()
    @State private var episodeStageOffset: Double = 0
    @State private var episodeLaneTails: [DanmakuLayout.LaneTail?] = []
    @State private var lastTransitionSeq: Int = -1
    @State private var currentLoadNotice = ""
    @State private var lastMergedCount = 0

    var body: some View {
        let shouldPause = !previewActive && (playbackPaused || scenePhase != .active)
        GeometryReader { geo in
            let size = geo.size
            DanmakuStageRepresentable(
                co: co,
                bridge: stageBridge,
                placed: placed,
                placedStageOffset: placedStageOffset,
                placedTransitionSeq: placedTransitionSeq,
                parsedColors: parsedColors,
                colorKeys: colorKeys,
                layoutGeneration: layoutGeneration,
                fontPoints: font,
                laneTop: topInset,
                laneHeight: laneHeight,
                rows: rows,
                duration: settings.speed.duration,
                opacity: settings.opacity,
                blockColor: settings.blockColor,
                previewActive: previewActive,
                areaLabel: settings.area.areaLabel,
                paused: shouldPause
            )
            .onAppear { scheduleRelayout(size, layoutKey(size)) }
            .compatOnChange(of: layoutKey(size)) { k in scheduleRelayout(size, k) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: "\(vid)|\(source ?? "")|\(co.transitionSequence)") { await load() }
        .onDisappear { layoutTask?.cancel(); layoutTask = nil }
    }

    private var font: CGFloat { settings.fontPoints }
    private var laneHeight: CGFloat { font * 1.55 }
    private var topInset: CGFloat { laneTop }
    private var rows: Int { max(1, laneCount) }
    static func laneHeight(_ s: DanmakuSettings) -> CGFloat { s.fontPoints * 1.55 }

    private func layoutKey(_ size: CGSize) -> String {
        "\(vid)|\(source ?? "")|\(co.transitionSequence)|\(rawVersion)|\(Int((episodeStageOffset * 10).rounded()))|\(raw.count)|\(Int(size.width))|\(rows)|\(settings.speed.rawValue)|\(Int((settings.fontScale * 100).rounded()))|\(settings.merge)|\(settings.likesPriority)|\(settings.blockWords.joined(separator: "\u{1F}"))"
    }

    private func scheduleRelayout(_ size: CGSize, _ k: String) {
        guard size.width > 0, k != key else { return }
        key = k
        layoutTask?.cancel()
        layoutTask = nil

        let items = raw
        let timeOffset = episodeStageOffset
        let targetSeq = co.transitionSequence
        if items.isEmpty {
            placed = []
            placedStageOffset = timeOffset
            placedTransitionSeq = targetSeq
            lastMergedCount = 0
            parsedColors = []
            colorKeys = []
            layoutGeneration &+= 1
            return
        }

        let words = settings.blockWords
        let merge = settings.merge
        let likesPriority = settings.likesPriority
        let targetRows = rows
        let screenW = size.width
        let targetFont = font
        let targetDur = settings.speed.duration
        let tails = episodeLaneTails

        // Small lists lay out instantaneously; large episodes run off MainActor so slider drags never drop frames.
        if items.count <= 300 {
            let result = Self.computeLayout(
                items: items,
                words: words,
                merge: merge,
                rows: targetRows,
                screen: screenW,
                font: targetFont,
                duration: targetDur,
                likesPriority: likesPriority,
                timeOffset: timeOffset,
                initialLaneTails: tails
            )
            applyLayout(result, rawCount: items.count, merge: merge, stageOffset: timeOffset, transitionSeq: targetSeq)
            return
        }

        layoutTask = Task.detached(priority: .userInitiated) {
            let result = Self.computeLayout(
                items: items,
                words: words,
                merge: merge,
                rows: targetRows,
                screen: screenW,
                font: targetFont,
                duration: targetDur,
                likesPriority: likesPriority,
                timeOffset: timeOffset,
                initialLaneTails: tails
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard key == k else { return }
                applyLayout(result, rawCount: items.count, merge: merge, stageOffset: timeOffset, transitionSeq: targetSeq)
            }
        }
    }

    private nonisolated static func computeLayout(
        items: [HGDanmaku],
        words: [String],
        merge: Bool,
        rows: Int,
        screen: CGFloat,
        font: CGFloat,
        duration: Double,
        likesPriority: Bool,
        timeOffset: Double,
        initialLaneTails: [DanmakuLayout.LaneTail?]
    ) -> (placed: [DanmakuLayout.Placed], colorHex: [UInt32], mergedCount: Int) {
        let filtered: [HGDanmaku]
        if words.isEmpty {
            filtered = items
        } else {
            filtered = items.filter { item in
                let display = DanmakuText.display(item.text)
                return !words.contains { kw in
                    item.text.localizedCaseInsensitiveContains(kw) || display.localizedCaseInsensitiveContains(kw)
                }
            }
        }
        let src = merge ? DanmakuMerger.merge(filtered) : filtered
        let nextPlaced = DanmakuLayout.layout(
            src,
            rows: rows,
            screen: screen,
            font: font,
            duration: duration,
            likesPriority: likesPriority,
            timeOffset: timeOffset,
            initialLaneTails: initialLaneTails
        )
        let keys = nextPlaced.map { parseHexRGB($0.item.color) }
        return (nextPlaced, keys, src.count)
    }

    private func applyLayout(
        _ result: (placed: [DanmakuLayout.Placed], colorHex: [UInt32], mergedCount: Int),
        rawCount: Int,
        merge: Bool,
        stageOffset: Double,
        transitionSeq: Int
    ) {
        placed = result.placed
        placedStageOffset = stageOffset
        placedTransitionSeq = transitionSeq
        lastMergedCount = result.mergedCount
        colorKeys = result.colorHex
        layoutGeneration &+= 1
        parsedColors = result.colorHex.map { rgb in
            if rgb == 0xFFFFFF { return .white }
            return UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        }
        if rawCount > 0 {
            settings.status = DanmakuStatusFormatter.format(
                rawCount: rawCount,
                mergedCount: result.mergedCount,
                placedCount: result.placed.count,
                merge: merge,
                notice: currentLoadNotice
            )
        }
    }

    private nonisolated static func parseHexRGB(_ hex: String) -> UInt32 {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return 0xFFFFFF }
        return v
    }

    private func load() async {
        layoutTask?.cancel(); layoutTask = nil
        loadGuard.token &+= 1
        let loadToken = loadGuard.token
        let seq = co.transitionSequence
        let kind = co.lastTransitionKind
        if seq != lastTransitionSeq {
            lastTransitionSeq = seq
            if kind == .seamlessAuto {
                let handoff = stageBridge.ensureTransitionHandled(
                    seq: seq,
                    kind: kind,
                    previousDuration: co.previousEpisodeDuration,
                    rows: rows
                )
                episodeStageOffset = handoff.stageOffset
                episodeLaneTails = handoff.laneTails
            } else {
                _ = stageBridge.ensureTransitionHandled(
                    seq: seq,
                    kind: kind,
                    previousDuration: 0,
                    rows: rows
                )
                episodeStageOffset = 0
                episodeLaneTails = []
            }
        }

        // Keep carryover in-flight layers alive during seamless auto-advance; only reset `raw`/`placed` for the new episode.
        raw = []
        rawVersion &+= 1
        placed = []
        placedStageOffset = episodeStageOffset
        placedTransitionSeq = seq
        lastMergedCount = 0
        currentLoadNotice = ""
        parsedColors = []
        colorKeys = []
        layoutGeneration &+= 1
        key = ""
        let r: HGDanmakuResult
        if let source {
            settings.status = "弹幕加载中…"
            if let pluginID, !pluginID.isEmpty, source.hasPrefix("idj-danmaku://") {
                r = await PluginDanmaku.fetchPlayPayload(token: source, pluginID: pluginID)
            } else {
                r = await DanmakuFile.fetch(source, lan: co.streamLan)
            }
        } else if let pluginID, !pluginID.isEmpty {
            guard !vid.isEmpty, !seriesId.isEmpty else { return }
            settings.status = "弹幕加载中…"
            r = await PluginDanmaku.fetch(pluginID: pluginID, seriesId: seriesId, vid: vid, context: pluginContext)
        } else {
            guard !vid.isEmpty, seriesId.allSatisfy(\.isNumber) else { return }
            if let cached = await HGDanmakuClient.shared.cached(seriesId: seriesId, vid: vid) {
                guard !Task.isCancelled, loadGuard.token == loadToken else { return }
                currentLoadNotice = cached.notice
                raw = cached.items
                rawVersion &+= 1
                settings.status = cached.items.isEmpty ? cached.notice : (cached.notice.isEmpty ? "本集 \(cached.items.count) 条" : cached.notice)
            } else {
                settings.status = "弹幕加载中…"
            }
            let targetSeq = seq
            r = await HGDanmakuClient.shared.fetch(seriesId: seriesId, vid: vid) { partial in
                Task { @MainActor in
                    guard self.loadGuard.token == loadToken, self.co.transitionSequence == targetSeq, !partial.items.isEmpty else { return }
                    if self.raw.count < partial.items.count {
                        self.raw = partial.items
                        self.rawVersion &+= 1
                    }
                }
            }
        }
        guard !Task.isCancelled, loadGuard.token == loadToken else { return }
        currentLoadNotice = r.notice
        if raw != r.items {
            raw = r.items
            rawVersion &+= 1
            settings.status = r.items.isEmpty ? r.notice : (r.notice.isEmpty ? "本集 \(r.items.count) 条" : r.notice)
        } else if r.items.isEmpty {
            settings.status = r.notice
        } else if placed.isEmpty {
            // Defensive guarantee: if `raw` is non-empty yet no layout ran yet, bump `rawVersion` to force relayout.
            rawVersion &+= 1
            settings.status = r.notice.isEmpty ? "本集 \(r.items.count) 条" : r.notice
        } else {
            settings.status = DanmakuStatusFormatter.format(
                rawCount: r.items.count,
                mergedCount: lastMergedCount,
                placedCount: placed.count,
                merge: settings.merge,
                notice: r.notice
            )
        }
    }
}

/// Coordinates continuous stage-offset handoff and lane tail snapshots between `DanmakuOverlay` and `DanmakuStageView`.
@MainActor
private final class DanmakuStageBridge {
    weak var stageView: DanmakuStageView?

    func ensureTransitionHandled(
        seq: Int,
        kind: PlaybackCoordinator.EpisodeTransitionKind,
        previousDuration: Double,
        rows: Int
    ) -> (stageOffset: Double, laneTails: [DanmakuLayout.LaneTail?]) {
        guard let stageView else { return (0, []) }
        return stageView.handleEpisodeTransition(seq: seq, kind: kind, previousDuration: previousDuration, rows: rows)
    }
}

/// Bridges SwiftUI `DanmakuOverlay` to `DanmakuStageView` (CADisplayLink + pooled CALayers + CGImage sprite cache).
private struct DanmakuStageRepresentable: UIViewRepresentable {
    let co: PlaybackCoordinator
    let bridge: DanmakuStageBridge
    let placed: [DanmakuLayout.Placed]
    let placedStageOffset: Double
    let placedTransitionSeq: Int
    let parsedColors: [UIColor]
    let colorKeys: [UInt32]
    let layoutGeneration: Int
    let fontPoints: CGFloat
    let laneTop: CGFloat
    let laneHeight: CGFloat
    let rows: Int
    let duration: Double
    let opacity: Double
    let blockColor: Bool
    let previewActive: Bool
    let areaLabel: String
    let paused: Bool

    func makeUIView(context: Context) -> DanmakuStageView {
        let view = DanmakuStageView()
        bridge.stageView = view
        view.configure(
            co: co,
            placed: placed,
            placedStageOffset: placedStageOffset,
            placedTransitionSeq: placedTransitionSeq,
            parsedColors: parsedColors,
            colorKeys: colorKeys,
            layoutGeneration: layoutGeneration,
            fontPoints: fontPoints,
            laneTop: laneTop,
            laneHeight: laneHeight,
            rows: rows,
            duration: duration,
            opacity: opacity,
            blockColor: blockColor,
            previewActive: previewActive,
            areaLabel: areaLabel,
            paused: paused
        )
        return view
    }

    func updateUIView(_ uiView: DanmakuStageView, context: Context) {
        bridge.stageView = uiView
        uiView.configure(
            co: co,
            placed: placed,
            placedStageOffset: placedStageOffset,
            placedTransitionSeq: placedTransitionSeq,
            parsedColors: parsedColors,
            colorKeys: colorKeys,
            layoutGeneration: layoutGeneration,
            fontPoints: fontPoints,
            laneTop: laneTop,
            laneHeight: laneHeight,
            rows: rows,
            duration: duration,
            opacity: opacity,
            blockColor: blockColor,
            previewActive: previewActive,
            areaLabel: areaLabel,
            paused: paused
        )
    }

    static func dismantleUIView(_ uiView: DanmakuStageView, coordinator: ()) {
        uiView.teardown()
    }
}

/// High-FPS CoreAnimation danmaku stage.
/// Renders each comment string ONCE into a `@scale` CGImage sprite (text + crisp dark shadow + optional ×N badge)
/// and animates pooled CALayers on the CoreAnimation render server at 60/120Hz ProMotion.
@MainActor
private final class DanmakuStageView: UIView {
    private struct SpriteKey: Hashable {
        let text: String
        let badge: String
        let bold: Bool
        let colorKey: UInt32
    }

    private struct Sprite {
        let image: CGImage
        let size: CGSize
    }

    private static let maxSprites = 220
    private static let badgeWarmColor = UIColor(STVTheme.accentWarm)
    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
        "path": NSNull(),
    ]

    private weak var co: PlaybackCoordinator?
    private var placed: [DanmakuLayout.Placed] = []
    private var placedStageOffset: Double = 0
    private var placedTransitionSeq: Int = -1
    private var parsedColors: [UIColor] = []
    private var colorKeys: [UInt32] = []
    private var layoutGeneration: Int = -1
    private var fontPoints: CGFloat = 16
    private var laneTop: CGFloat = 96
    private var laneHeight: CGFloat = 24.8
    private var rows: Int = 4
    private var duration: Double = 8.5
    private var opacity: Double = 0.85
    private var blockColor: Bool = false
    private var previewActive: Bool = false
    private var areaLabel: String = "1/3屏"
    private var paused: Bool = true
    private var appActive: Bool = true

    private struct ActiveLayerEntry {
        let layer: CALayer
        let stageStartTime: Double
        let lane: Int
        let width: CGFloat
        let duration: Double
    }

    private let previewBgLayer = CALayer()
    private let contentLayer = CALayer()
    private let previewDashLayer = CAShapeLayer()
    private let previewPillLayer = CALayer()

    private var activeLayers: [String: ActiveLayerEntry] = [:]
    private var carryoverEntries: [ActiveLayerEntry] = []
    private var previewLayers: [CALayer] = []
    private var layerPool: [CALayer] = []
    private var stageOffset: Double = 0
    private var lastRenderedStageTime: Double = 0
    private var lastHandledTransitionSeq: Int = -1
    private var cachedTransitionHandoff: (seq: Int, stageOffset: Double, laneTails: [DanmakuLayout.LaneTail?])?

    private var spriteCache: [SpriteKey: Sprite] = [:]
    private var spriteOrder: [SpriteKey] = []
    private var cachedFontBucket: Int = -1
    private var cachedScale: CGFloat = 0
    private var cachedPillLabel: String = ""

    private var displayLink: CADisplayLink?
    private var previewPhase: Double = 0
    private var lastPreviewTs: CFTimeInterval = 0
    private var observers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.masksToBounds = true

        previewBgLayer.actions = Self.disabledActions
        previewBgLayer.backgroundColor = UIColor.white.withAlphaComponent(0.06).cgColor
        previewBgLayer.isHidden = true
        layer.addSublayer(previewBgLayer)

        contentLayer.actions = Self.disabledActions
        layer.addSublayer(contentLayer)

        previewDashLayer.actions = Self.disabledActions
        previewDashLayer.strokeColor = UIColor.white.withAlphaComponent(0.45).cgColor
        previewDashLayer.fillColor = nil
        previewDashLayer.lineWidth = 1.2
        previewDashLayer.lineDashPattern = [6, 4]
        previewDashLayer.isHidden = true
        layer.addSublayer(previewDashLayer)

        previewPillLayer.actions = Self.disabledActions
        previewPillLayer.anchorPoint = .zero
        previewPillLayer.isHidden = true
        layer.addSublayer(previewPillLayer)

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appActive = true
                self?.syncDisplayLinkState()
                self?.renderFrame(nowTimestamp: CACurrentMediaTime())
            }
        })
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appActive = false
                self?.syncDisplayLinkState()
            }
        })
        observers.append(nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearSpriteCache()
            }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            ensureDisplayLink()
            syncDisplayLinkState()
            renderFrame(nowTimestamp: CACurrentMediaTime())
        } else {
            displayLink?.isPaused = true
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = bounds
        CATransaction.commit()
        renderFrame(nowTimestamp: CACurrentMediaTime())
    }

    func teardown() {
        displayLink?.invalidate()
        displayLink = nil
        for obs in observers { NotificationCenter.default.removeObserver(obs) }
        observers.removeAll()
        recycleAllActiveLayers()
        recycleAllCarryoverLayers()
        clearPreviewLayers()
        clearSpriteCache()
    }

    @discardableResult
    func handleEpisodeTransition(
        seq: Int,
        kind: PlaybackCoordinator.EpisodeTransitionKind,
        previousDuration: Double,
        rows: Int
    ) -> (stageOffset: Double, laneTails: [DanmakuLayout.LaneTail?]) {
        if let cached = cachedTransitionHandoff, cached.seq == seq {
            return (cached.stageOffset, cached.laneTails)
        }
        if lastHandledTransitionSeq == -1 {
            lastHandledTransitionSeq = seq
            stageOffset = 0
            lastRenderedStageTime = 0
            cachedTransitionHandoff = (seq, 0, [])
            return (0, [])
        }
        lastHandledTransitionSeq = seq
        if kind == .seamlessAuto {
            let nextOffset = DanmakuVirtualStageMath.nextStageOffset(
                currentOffset: stageOffset,
                lastRenderedStageTime: lastRenderedStageTime,
                previousEpisodeDuration: previousDuration
            )
            // Keep all in-flight ep N layers gliding off-screen naturally instead of recycling them.
            for (_, entry) in activeLayers {
                carryoverEntries.append(entry)
            }
            activeLayers.removeAll(keepingCapacity: true)
            let liveForTails = carryoverEntries.map {
                DanmakuVirtualStageMath.LiveEntry(
                    lane: $0.lane,
                    stageStartTime: $0.stageStartTime,
                    width: $0.width,
                    duration: $0.duration
                )
            }
            let tails = DanmakuVirtualStageMath.trailingLaneTails(
                active: liveForTails,
                rows: max(1, rows),
                atStageTime: nextOffset
            )
            stageOffset = nextOffset
            lastRenderedStageTime = nextOffset
            if placedTransitionSeq != seq { placed = [] }
            cachedTransitionHandoff = (seq, nextOffset, tails)
            return (nextOffset, tails)
        } else {
            recycleAllActiveLayers()
            recycleAllCarryoverLayers()
            stageOffset = 0
            lastRenderedStageTime = 0
            if placedTransitionSeq != seq { placed = [] }
            cachedTransitionHandoff = (seq, 0, [])
            return (0, [])
        }
    }

    private func syncTransitionIfNeeded(co: PlaybackCoordinator) {
        if co.transitionSequence != lastHandledTransitionSeq {
            _ = handleEpisodeTransition(
                seq: co.transitionSequence,
                kind: co.lastTransitionKind,
                previousDuration: co.previousEpisodeDuration,
                rows: rows
            )
        }
    }

    func configure(
        co: PlaybackCoordinator,
        placed: [DanmakuLayout.Placed],
        placedStageOffset: Double,
        placedTransitionSeq: Int,
        parsedColors: [UIColor],
        colorKeys: [UInt32],
        layoutGeneration: Int,
        fontPoints: CGFloat,
        laneTop: CGFloat,
        laneHeight: CGFloat,
        rows: Int,
        duration: Double,
        opacity: Double,
        blockColor: Bool,
        previewActive: Bool,
        areaLabel: String,
        paused: Bool
    ) {
        self.co = co
        self.rows = max(1, rows)
        // Process any coordinator episode transition BEFORE applying the freshly configured `placed`
        // so `handleEpisodeTransition` never wipes a layout that already belongs to the new sequence.
        syncTransitionIfNeeded(co: co)

        let placedChanged = self.layoutGeneration != layoutGeneration
        let fontBucket = Int((fontPoints * 2).rounded())
        let scale = window?.screen.scale ?? traitCollection.displayScale.nonZeroOrDefault
        let styleInvalidated = fontBucket != cachedFontBucket || abs(scale - cachedScale) > 0.01 || self.blockColor != blockColor

        self.placed = placed
        self.placedStageOffset = placedStageOffset
        self.placedTransitionSeq = placedTransitionSeq
        self.parsedColors = parsedColors
        self.colorKeys = colorKeys
        self.layoutGeneration = layoutGeneration
        self.fontPoints = fontPoints
        self.laneTop = laneTop
        self.laneHeight = laneHeight
        self.duration = max(1.0, duration)
        self.opacity = opacity
        self.blockColor = blockColor
        self.previewActive = previewActive
        self.areaLabel = areaLabel
        self.paused = paused

        if styleInvalidated {
            cachedFontBucket = fontBucket
            cachedScale = scale
            clearSpriteCache()
            recycleAllActiveLayers()
            recycleAllCarryoverLayers()
            clearPreviewLayers()
        } else if placedChanged {
            // Preserve in-flight layers whose IDs remain in the updated layout (e.g. progressive page-1 -> full list),
            // and migrate any still-visible active layers to carryover so nothing blinks off mid-flight.
            let nextIDs = Set(placed.map(\.id))
            let currentStageTime = lastRenderedStageTime
            var remaining: [String: ActiveLayerEntry] = [:]
            for (id, entry) in activeLayers {
                if nextIDs.contains(id) {
                    remaining[id] = entry
                } else if currentStageTime >= entry.stageStartTime && currentStageTime < entry.stageStartTime + entry.duration {
                    carryoverEntries.append(entry)
                } else {
                    entry.layer.contents = nil
                    recycleLayer(entry.layer)
                }
            }
            activeLayers = remaining
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.opacity = Float(min(1.0, max(0.0, opacity)))
        CATransaction.commit()

        ensureDisplayLink()
        syncDisplayLinkState()
        renderFrame(nowTimestamp: CACurrentMediaTime())
    }

    private func ensureDisplayLink() {
        guard displayLink == nil, window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func syncDisplayLinkState() {
        guard let link = displayLink else { return }
        let shouldRun = window != nil && appActive && (previewActive || (!paused && (!placed.isEmpty || !carryoverEntries.isEmpty)))
        let nextPaused = !shouldRun
        if link.isPaused != nextPaused {
            link.isPaused = nextPaused
            if !nextPaused {
                lastPreviewTs = CACurrentMediaTime()
            }
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        renderFrame(nowTimestamp: link.timestamp)
    }

    private func renderFrame(nowTimestamp: CFTimeInterval) {
        let W = bounds.width
        let H = bounds.height
        guard W > 1, H > 1 else { return }

        let scale = window?.screen.scale ?? traitCollection.displayScale.nonZeroOrDefault
        if abs(scale - cachedScale) > 0.01 {
            cachedScale = scale
            clearSpriteCache()
            recycleAllActiveLayers()
            recycleAllCarryoverLayers()
            clearPreviewLayers()
        }

        // Handle coordinator episode transitions immediately on the CADisplayLink tick before computing `stageTime`
        // so seamless auto-advances never see a 1-frame playhead wrap to 0 before SwiftUI updates.
        if let co {
            syncTransitionIfNeeded(co: co)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // Only read `co.playhead` once the active episode is mounted with a live frame (or audio-only).
        // During non-queued auto-advance (`onEnded -> activate`), `engine.currentTime` still holds the
        // previous episode's end timestamp; adding `stageOffset + prevEnd` would double-advance `lastRenderedStageTime`.
        let rawPlayhead: Double? = {
            guard let co, co.readyIndex != nil, (co.hasFirstFrame || co.openedContainer == .audio) else { return nil }
            let raw = co.playhead
            return raw.isFinite ? raw : nil
        }()
        let stageTime: Double? = {
            guard let rawPlayhead else { return nil }
            let s = stageOffset + rawPlayhead
            lastRenderedStageTime = s
            return s
        }()

        // 1a) In-flight carryover layers from the previous episode gliding off naturally after seamless auto-advance.
        if let stageTime, !carryoverEntries.isEmpty {
            var kept: [ActiveLayerEntry] = []
            kept.reserveCapacity(carryoverEntries.count)
            for entry in carryoverEntries {
                let elapsed = stageTime - entry.stageStartTime
                if elapsed >= 0, elapsed < entry.duration, entry.lane < rows {
                    let spriteW = entry.layer.bounds.width
                    let spriteH = entry.layer.bounds.height
                    let travelW = max(entry.width, spriteW)
                    let x = W - CGFloat(elapsed / entry.duration) * (W + travelW)
                    let centerY = laneTop + laneHeight * 0.5 + CGFloat(entry.lane) * laneHeight
                    entry.layer.position = CGPoint(x: x, y: centerY - spriteH * 0.5)
                    kept.append(entry)
                } else {
                    entry.layer.contents = nil
                    recycleLayer(entry.layer)
                }
            }
            carryoverEntries = kept
        }

        // 1b) Active episode danmaku comments.
        // Look up comments in `placedStageOffset + rawPlayhead` (the exact timeline `placed` was laid out against)
        // so even if `stageOffset` and `episodeStageOffset` ever diverge across a transition, active comments never vanish.
        let activeStageTime: Double? = rawPlayhead.map { placedStageOffset + $0 }
        let placedMatchesCurrent = co.map { placedTransitionSeq < 0 || placedTransitionSeq == $0.transitionSequence } ?? true
        var seenIDs = Set<String>()
        if let stageTime = activeStageTime, placedMatchesCurrent, !placed.isEmpty {
            let dur = duration
            var lo = 0, hi = placed.count
            while lo < hi {
                let m = (lo + hi) >> 1
                if placed[m].stageTime < stageTime - dur { lo = m + 1 } else { hi = m }
            }
            var i = lo
            while i < placed.count {
                let idx = i
                let p = placed[idx]
                if p.stageTime > stageTime { break }
                i += 1
                let elapsed = stageTime - p.stageTime
                guard elapsed >= 0, elapsed < dur, p.lane < rows else { continue }

                let merged = p.item.count > 1
                let bold = merged || p.item.likes >= 50
                let colorKey: UInt32 = blockColor ? 0xFFFFFF : (idx < colorKeys.count ? colorKeys[idx] : 0xFFFFFF)
                let uiColor: UIColor = blockColor ? .white : (idx < parsedColors.count ? parsedColors[idx] : .white)

                let entryID = p.id
                let layer: CALayer
                let spriteW: CGFloat
                let spriteH: CGFloat
                if let existing = activeLayers[entryID] {
                    layer = existing.layer
                    spriteW = layer.bounds.width
                    spriteH = layer.bounds.height
                } else {
                    let sprite = spriteFor(text: p.text, badge: p.badge, bold: bold, colorKey: colorKey, color: uiColor, scale: scale)
                    layer = borrowLayer()
                    layer.contentsScale = scale
                    layer.contents = sprite.image
                    layer.bounds = CGRect(origin: .zero, size: sprite.size)
                    layer.isHidden = false
                    spriteW = sprite.size.width
                    spriteH = sprite.size.height
                    activeLayers[entryID] = ActiveLayerEntry(
                        layer: layer,
                        stageStartTime: p.stageTime,
                        lane: p.lane,
                        width: max(p.width, spriteW),
                        duration: dur
                    )
                }

                let travelW = max(p.width, spriteW)
                let x = W - CGFloat(elapsed / dur) * (W + travelW)
                let centerY = laneTop + laneHeight * 0.5 + CGFloat(p.lane) * laneHeight
                layer.position = CGPoint(x: x, y: centerY - spriteH * 0.5)
                seenIDs.insert(entryID)
            }
        }

        // Recycle any comment layers that have scrolled off-screen or outside current time window (e.g. after seek).
        if activeLayers.count != seenIDs.count {
            let stale = activeLayers.keys.filter { !seenIDs.contains($0) }
            for entryID in stale {
                if let entry = activeLayers.removeValue(forKey: entryID) {
                    recycleLayer(entry.layer)
                }
            }
        }

        // 2) Live preview overlay & sample comments (when danmaku settings sheet is open)
        if previewActive {
            let dt = lastPreviewTs > 0 ? min(0.1, max(0, nowTimestamp - lastPreviewTs)) : 0
            lastPreviewTs = nowTimestamp
            previewPhase = (previewPhase + dt / duration).truncatingRemainder(dividingBy: 1.0)

            let areaH = CGFloat(rows) * laneHeight
            let areaBottomY = laneTop + areaH

            previewBgLayer.isHidden = false
            previewBgLayer.frame = CGRect(x: 0, y: laneTop, width: W, height: areaH)

            let dashPath = UIBezierPath()
            dashPath.move(to: CGPoint(x: 0, y: areaBottomY))
            dashPath.addLine(to: CGPoint(x: W, y: areaBottomY))
            previewDashLayer.path = dashPath.cgPath
            previewDashLayer.frame = bounds
            previewDashLayer.isHidden = false

            updatePreviewPill(width: W, height: H, areaBottomY: areaBottomY, scale: scale)
            updatePreviewSamples(width: W, scale: scale)
        } else {
            lastPreviewTs = 0
            if !previewBgLayer.isHidden { previewBgLayer.isHidden = true }
            if !previewDashLayer.isHidden { previewDashLayer.isHidden = true }
            if !previewPillLayer.isHidden { previewPillLayer.isHidden = true }
            if !previewLayers.isEmpty { clearPreviewLayers() }
        }
    }

    private func updatePreviewSamples(width W: CGFloat, scale: CGFloat) {
        let previewLanes = [
            0,
            min(rows - 1, max(0, rows / 4)),
            min(rows - 1, max(0, rows / 2)),
            min(rows - 1, max(0, (3 * rows) / 4)),
            max(0, rows - 1),
        ]
        while previewLayers.count < previewSamples.count {
            let layer = borrowLayer()
            previewLayers.append(layer)
        }
        for (idx, sample) in previewSamples.enumerated() {
            let layer = previewLayers[idx]
            let colorKey: UInt32 = blockColor ? 0xFFFFFF : sample.colorKey
            let color: UIColor = blockColor ? .white : sample.uiColor
            let sprite = spriteFor(text: sample.text, badge: "", bold: false, colorKey: colorKey, color: color, scale: scale)
            if layer.contents == nil || layer.bounds.size != sprite.size {
                layer.contentsScale = scale
                layer.contents = sprite.image
                layer.bounds = CGRect(origin: .zero, size: sprite.size)
            }
            layer.isHidden = false
            let progress = CGFloat((previewPhase + sample.phaseOffset).truncatingRemainder(dividingBy: 1.0))
            let x = W - progress * (W + sprite.size.width)
            let centerY = laneTop + laneHeight * 0.5 + CGFloat(previewLanes[idx]) * laneHeight
            layer.position = CGPoint(x: x, y: centerY - sprite.size.height * 0.5)
        }
    }

    private func updatePreviewPill(width W: CGFloat, height H: CGFloat, areaBottomY: CGFloat, scale: CGFloat) {
        let guideStr = "弹幕显示区域 · \(areaLabel)"
        if cachedPillLabel != guideStr || previewPillLayer.contents == nil {
            cachedPillLabel = guideStr
            let pill = renderGuidePill(guideStr, scale: scale)
            previewPillLayer.contentsScale = scale
            previewPillLayer.contents = pill.image
            previewPillLayer.bounds = CGRect(origin: .zero, size: pill.size)
        }
        let pillW = previewPillLayer.bounds.width
        let pillH = previewPillLayer.bounds.height
        let pillX = (W - pillW) * 0.5
        let maxPillY = max(laneTop + 2, H - pillH - 4)
        let pillY = min(maxPillY, max(laneTop + 2, areaBottomY - pillH * 0.5))
        previewPillLayer.position = CGPoint(x: pillX, y: pillY)
        previewPillLayer.isHidden = false
    }

    private func borrowLayer() -> CALayer {
        if let reused = layerPool.popLast() {
            return reused
        }
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.anchorPoint = .zero
        layer.isOpaque = false
        layer.allowsEdgeAntialiasing = false
        layer.isHidden = true
        contentLayer.addSublayer(layer)
        return layer
    }

    private func recycleLayer(_ layer: CALayer) {
        layer.isHidden = true
        if layerPool.count < 96 {
            layerPool.append(layer)
        } else {
            layer.contents = nil
            layer.removeFromSuperlayer()
        }
    }

    private func recycleAllActiveLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (_, entry) in activeLayers {
            entry.layer.contents = nil
            recycleLayer(entry.layer)
        }
        activeLayers.removeAll(keepingCapacity: true)
        CATransaction.commit()
    }

    private func recycleAllCarryoverLayers() {
        guard !carryoverEntries.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for entry in carryoverEntries {
            entry.layer.contents = nil
            recycleLayer(entry.layer)
        }
        carryoverEntries.removeAll(keepingCapacity: true)
        CATransaction.commit()
    }

    private func clearPreviewLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in previewLayers {
            layer.contents = nil
            recycleLayer(layer)
        }
        previewLayers.removeAll(keepingCapacity: true)
        CATransaction.commit()
    }

    private func clearSpriteCache() {
        spriteCache.removeAll(keepingCapacity: true)
        spriteOrder.removeAll(keepingCapacity: true)
    }

    private func spriteFor(
        text: String,
        badge: String,
        bold: Bool,
        colorKey: UInt32,
        color: UIColor,
        scale: CGFloat
    ) -> Sprite {
        let key = SpriteKey(text: text, badge: badge, bold: bold, colorKey: colorKey)
        if let hit = spriteCache[key] {
            return hit
        }

        let mainFont = UIFont.systemFont(ofSize: fontPoints, weight: bold ? .bold : .semibold)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.84)
        shadow.shadowOffset = CGSize(width: 0.9, height: 0.9)
        shadow.shadowBlurRadius = max(1.2, fontPoints * 0.08)

        let mainAttrs: [NSAttributedString.Key: Any] = [
            .font: mainFont,
            .foregroundColor: color,
            .shadow: shadow,
        ]
        let mainStr = NSAttributedString(string: text, attributes: mainAttrs)
        let mainSize = mainStr.size()

        var badgeStr: NSAttributedString?
        var badgeSize: CGSize = .zero
        let badgeGap: CGFloat = badge.isEmpty ? 0 : 4
        if !badge.isEmpty {
            let badgeFont = UIFont.systemFont(ofSize: fontPoints * 0.8, weight: .heavy)
            let bAttrs: [NSAttributedString.Key: Any] = [
                .font: badgeFont,
                .foregroundColor: Self.badgeWarmColor,
                .shadow: shadow,
            ]
            let bs = NSAttributedString(string: badge, attributes: bAttrs)
            badgeStr = bs
            badgeSize = bs.size()
        }

        let pad: CGFloat = max(2, ceil(fontPoints * 0.12))
        let totalW = ceil(mainSize.width + badgeGap + badgeSize.width + pad * 2)
        let totalH = ceil(max(mainSize.height, badgeSize.height) + pad * 2)
        let renderSize = CGSize(width: max(2, totalW), height: max(2, totalH))

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let renderer = UIGraphicsImageRenderer(size: renderSize, format: fmt)
        let uiImage = renderer.image { _ in
            let mainY = (renderSize.height - mainSize.height) * 0.5
            mainStr.draw(at: CGPoint(x: pad, y: mainY))
            if let badgeStr {
                let badgeY = (renderSize.height - badgeSize.height) * 0.5
                badgeStr.draw(at: CGPoint(x: pad + mainSize.width + badgeGap, y: badgeY))
            }
        }

        let sprite = Sprite(image: uiImage.cgImage!, size: renderSize)
        if spriteOrder.count >= Self.maxSprites, let evicted = spriteOrder.first {
            spriteOrder.removeFirst()
            spriteCache.removeValue(forKey: evicted)
        }
        spriteCache[key] = sprite
        spriteOrder.append(key)
        return sprite
    }

    private func renderGuidePill(_ text: String, scale: CGFloat) -> Sprite {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: UIColor.white.withAlphaComponent(0.92),
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        let padH: CGFloat = 10, padV: CGFloat = 4
        let size = CGSize(width: ceil(textSize.width + padH * 2), height: ceil(textSize.height + padV * 2))

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: fmt)
        let img = renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.4, dy: 0.4)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.5)
            UIColor(red: 0.078, green: 0.086, blue: 0.106, alpha: 0.78).setFill()
            path.fill()
            UIColor.white.withAlphaComponent(0.35).setStroke()
            path.lineWidth = 0.8
            path.stroke()
            attrStr.draw(at: CGPoint(x: (size.width - textSize.width) * 0.5, y: (size.height - textSize.height) * 0.5))
        }
        return Sprite(image: img.cgImage!, size: size)
    }
}

private extension CGFloat {
    var nonZeroOrDefault: CGFloat { self > 0 ? self : 2.0 }
}

/// Comments from an idj1 third-party or official plugin:
/// 1. `export default { danmaku(arg) }` (matching the Hongguo plugin contract `{ items: [{ time, text, color?, mode?, likes? }], truncated? }`,
///    plus Bilibili/DanDanPlay/DPlayer arrays, `{ xml: "..." }` strings, or `{ url, headers? }` delegated files).
/// 2. `play()` returning `danmaku` as a URL string, `{ url, headers? }`, `{ xml }`, `{ items: [...] }`, or inline array.
enum PluginDanmaku {
    static let maxItems = 12_000

    struct Context: Equatable, Sendable {
        var seriesTitle: String = ""
        var episodeTitle: String = ""
        var epNumber: Int = 1
        var line: String = ""
        var streamURL: String = ""
    }

    private enum PlayPayload: Sendable {
        case parsed(HGDanmakuResult)
        case remote(url: String, headers: [String: String])
    }

    nonisolated(unsafe) private static var playPayloads: [String: PlayPayload] = [:]
    nonisolated(unsafe) private static var fetchedCache: [String: (Date, HGDanmakuResult)] = [:]
    nonisolated(unsafe) private static var pendingFetches: [String: Task<HGDanmakuResult, Never>] = [:]
    nonisolated private static let payloadLock = NSLock()

    private static func cacheKey(_ pluginID: String, _ seriesId: String, _ vid: String) -> String {
        "\(pluginID)|\(seriesId)|\(vid)"
    }

    nonisolated static func isCapable(pluginID: String, seriesId: String = "", vid: String = "") -> Bool {
        if PluginRuntime.supportsDanmaku(pluginID) { return true }
        if !seriesId.isEmpty && !vid.isEmpty {
            payloadLock.lock()
            let hasCached = playPayloads[cacheKey(pluginID, seriesId, vid)] != nil
            payloadLock.unlock()
            if hasCached { return true }
        }
        return false
    }

    /// Captures `play().danmaku` in any supported third-party shape and returns either a plain URL or an `idj-danmaku://` token.
    nonisolated static func capturePlayDanmaku(
        raw: Any?,
        pluginID: String,
        seriesId: String,
        vid: String,
        rec: InstalledPlugin
    ) -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        let key = cacheKey(pluginID, seriesId, vid)
        let token = "idj-danmaku://\(key)"
        let policy = DomainPolicy(rec.manifest.httpDomains + rec.manifest.mediaDomains + rec.extraDomains)
        let defaultUA = rec.learnedUA ?? PluginHostContext.defaultUA

        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
                guard let u = checkedPluginURL(trimmed, policy: policy) else {
                    PluginLog.add(pluginID, "✕ 丢弃未授权的弹幕地址 \(trimmed.prefix(60))")
                    return nil
                }
                storePayload(key, .remote(url: u, headers: ["User-Agent": defaultUA]))
                return token
            }
            let parsed = parseAnyPayload(trimmed)
            guard !parsed.items.isEmpty else { return nil }
            storePayload(key, .parsed(parsed))
            return token
        }

        if let dict = raw as? [String: Any] {
            let urlStr = PluginOut.url(dict["url"])
            if !urlStr.isEmpty {
                guard let u = checkedPluginURL(urlStr, policy: policy) else {
                    PluginLog.add(pluginID, "✕ 丢弃未授权的弹幕地址 \(urlStr.prefix(60))")
                    return nil
                }
                var h = PluginOut.headers(dict["headers"])
                if h["User-Agent"] == nil { h["User-Agent"] = defaultUA }
                storePayload(key, .remote(url: u, headers: h))
                return token
            }
        }

        let parsed = parseAnyPayload(raw)
        guard !parsed.items.isEmpty else { return nil }
        storePayload(key, .parsed(parsed))
        return token
    }

    private nonisolated static func storePayload(_ key: String, _ p: PlayPayload) {
        payloadLock.lock()
        if playPayloads.count > 64 { playPayloads.removeAll() }
        playPayloads[key] = p
        payloadLock.unlock()
    }

    static func fetchPlayPayload(token: String, pluginID: String) async -> HGDanmakuResult {
        let key = String(token.dropFirst("idj-danmaku://".count))
        payloadLock.lock()
        let entry = playPayloads[key]
        payloadLock.unlock()
        guard let entry else { return HGDanmakuResult(items: [], error: "弹幕缓存已过期") }
        switch entry {
        case .parsed(let res):
            return res
        case .remote(let url, let headers):
            return await fetchPluginURL(pluginID: pluginID, urlString: url, headers: headers)
        }
    }

    static func prefetch(pluginID: String, seriesId: String, vid: String, context: Context = .init()) {
        guard !pluginID.isEmpty, !vid.isEmpty, !seriesId.isEmpty else { return }
        let key = cacheKey(pluginID, seriesId, vid)
        payloadLock.lock()
        let freshHit = fetchedCache[key].map { Date().timeIntervalSince($0.0) < ($0.1.error.isEmpty ? 300 : 15) } ?? false
        let alreadyPending = pendingFetches[key] != nil
        payloadLock.unlock()
        guard !freshHit, !alreadyPending else { return }
        Task.detached(priority: .utility) {
            _ = await fetch(pluginID: pluginID, seriesId: seriesId, vid: vid, context: context)
        }
    }

    static func fetch(pluginID: String, seriesId: String, vid: String, context: Context = .init()) async -> HGDanmakuResult {
        let key = cacheKey(pluginID, seriesId, vid)
        payloadLock.lock()
        if let (at, hit) = fetchedCache[key], Date().timeIntervalSince(at) < (hit.error.isEmpty ? 300 : 15) {
            payloadLock.unlock()
            return hit
        }
        if let existing = pendingFetches[key] {
            payloadLock.unlock()
            return await existing.value
        }
        let task = Task<HGDanmakuResult, Never> {
            await fetchUncached(pluginID: pluginID, seriesId: seriesId, vid: vid, context: context)
        }
        pendingFetches[key] = task
        payloadLock.unlock()

        let result = await task.value
        payloadLock.lock()
        if pendingFetches[key] == task { pendingFetches[key] = nil }
        fetchedCache[key] = (Date(), result)
        if fetchedCache.count > 64, let oldest = fetchedCache.min(by: { $0.value.0 < $1.value.0 })?.key {
            fetchedCache[oldest] = nil
        }
        payloadLock.unlock()
        return result
    }

    private static func fetchUncached(pluginID: String, seriesId: String, vid: String, context: Context = .init()) async -> HGDanmakuResult {
        let inst = try? await PluginRuntime.instance(pluginID)
        let supported = PluginRuntime.supportsDanmaku(pluginID) || inst?.exported.contains("danmaku") == true
        guard supported else {
            return HGDanmakuResult(items: [], error: "当前片源不支持弹幕")
        }
        let args: [String: Any] = [
            "episodeKey": vid,
            "episodeId": vid,
            "seriesId": seriesId,
            "id": seriesId,
            "line": context.line,
            "title": context.seriesTitle,
            "episodeName": context.episodeTitle,
            "ep": context.epNumber,
            "url": context.streamURL,
            "from": 0,
            "to": 0,
        ]
        do {
            let raw = try await PluginRuntime.call(pluginID, "danmaku", args, timeout: 27, countWatchdog: false)
            if let s = raw as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.hasPrefix("https://") || t.hasPrefix("http://") {
                    guard let rec = PluginStore.snapshot(pluginID) else { return HGDanmakuResult(items: [], error: "插件未安装") }
                    let policy = DomainPolicy(rec.manifest.httpDomains + rec.manifest.mediaDomains + rec.extraDomains)
                    guard let u = checkedPluginURL(t, policy: policy) else {
                        return HGDanmakuResult(items: [], error: "弹幕地址未在插件 permissions.http / media 白名单中")
                    }
                    return await fetchPluginURL(pluginID: pluginID, urlString: u, headers: ["User-Agent": rec.learnedUA ?? PluginHostContext.defaultUA])
                }
                return parseAnyPayload(t)
            }
            if let dict = raw as? [String: Any] {
                let uStr = PluginOut.url(dict["url"])
                if !uStr.isEmpty, dict["items"] == nil {
                    guard let rec = PluginStore.snapshot(pluginID) else { return HGDanmakuResult(items: [], error: "插件未安装") }
                    let policy = DomainPolicy(rec.manifest.httpDomains + rec.manifest.mediaDomains + rec.extraDomains)
                    guard let u = checkedPluginURL(uStr, policy: policy) else {
                        return HGDanmakuResult(items: [], error: "弹幕地址未在插件 permissions.http / media 白名单中")
                    }
                    var h = PluginOut.headers(dict["headers"])
                    if h["User-Agent"] == nil { h["User-Agent"] = rec.learnedUA ?? PluginHostContext.defaultUA }
                    return await fetchPluginURL(pluginID: pluginID, urlString: u, headers: h)
                }
            }
            return parseAnyPayload(raw)
        } catch {
            let message = (error as? PluginError)?.errorDescription ?? error.localizedDescription
            return HGDanmakuResult(items: [], error: "弹幕加载失败：\(message)")
        }
    }

    private nonisolated static func checkedPluginURL(_ raw: String, policy: DomainPolicy) -> String? {
        guard let url = URL(string: raw),
              url.scheme == "https",
              let host = url.host,
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              !NetGuard.isIPLiteral(host),
              policy.allows(host) else { return nil }
        return raw
    }

    private static func fetchPluginURL(pluginID: String, urlString: String, headers: [String: String]) async -> HGDanmakuResult {
        guard let url = URL(string: urlString), let host = url.host else {
            return HGDanmakuResult(items: [], error: "弹幕地址无效")
        }
        let blocked = await Task.detached { NetGuard.resolvesToBlocked(host) }.value
        if blocked { return HGDanmakuResult(items: [], error: "弹幕地址解析到内网，已拦截") }
        do {
            var req = URLRequest(url: url, timeoutInterval: 15)
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let cookies = PluginRuntime.jar(pluginID).cookies(for: url)
            for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) where req.value(forHTTPHeaderField: k) == nil {
                req.setValue(v, forHTTPHeaderField: k)
            }
            let data = try await SegmentFeed.fetch(req, limit: 16 << 20, lan: false).data
            let all = await Task.detached(priority: .userInitiated) { DanmakuFile.parse(data) }.value
            return HGDanmakuResult(items: Array(all.prefix(maxItems)), truncated: all.count > maxItems)
        } catch {
            return HGDanmakuResult(items: [], error: "弹幕加载失败：\(error.localizedDescription)")
        }
    }

    /// Parses Hongguo-style `{ items: [{ time, text, color?, mode?, likes? }], truncated? }`,
    /// XML/JSON strings `{ xml }` / `{ raw }`, or DPlayer / DanDanPlay / Bilibili arrays.
    nonisolated static func parseAnyPayload(_ raw: Any) -> HGDanmakuResult {
        if let str = raw as? String {
            let all = DanmakuFile.parse(Data(str.utf8))
            return HGDanmakuResult(items: Array(all.prefix(maxItems)), truncated: all.count > maxItems)
        }
        if let dict = raw as? [String: Any], let xml = (dict["xml"] ?? dict["raw"]) as? String, !xml.isEmpty {
            let all = DanmakuFile.parse(Data(xml.utf8))
            return HGDanmakuResult(items: Array(all.prefix(maxItems)), truncated: all.count > maxItems)
        }
        let dict = raw as? [String: Any]
        let listAny: [Any] = {
            if let arr = raw as? [Any] { return arr }
            if let d = dict {
                for k in ["items", "danmaku", "danmuku", "data", "comments"] {
                    if let arr = d[k] as? [Any] { return arr }
                }
            }
            return []
        }()
        var items: [HGDanmaku] = []
        var seen = Set<String>()
        for entry in listAny.prefix(maxItems * 2) {
            guard let parsed = parseItem(entry) else { continue }
            let dedup = String(format: "%.3f|", parsed.time) + parsed.text
            guard seen.insert(dedup).inserted else { continue }
            items.append(parsed)
            if items.count >= maxItems { break }
        }
        items.sort { $0.time < $1.time }
        let truncated = (dict?["truncated"] as? Bool ?? false) || listAny.count > maxItems
        return HGDanmakuResult(items: items, truncated: truncated)
    }

    private nonisolated static func parseItem(_ entry: Any) -> HGDanmaku? {
        // DPlayer / ArtPlayer tuple: [time, mode, color, uid, text]
        if let arr = entry as? [Any], arr.count >= 5 {
            guard let t = doubleVal(arr[0]), t.isFinite, t >= 0, t <= 604_800 else { return nil }
            let txt = PluginOut.s(arr[4], max: 200)
            guard !txt.isEmpty else { return nil }
            return HGDanmaku(time: t, text: txt, likes: 0, color: normalizeColor(arr[2]), mode: normalizeMode(arr[1]))
        }
        guard let row = entry as? [String: Any] else { return nil }
        // Bilibili (`time,mode,size,color,ts,…`) or DanDanPlay (`time,mode,color,uid`)
        if let p = row["p"] as? String {
            let rawText = PluginOut.s(row["m"] ?? row["text"] ?? row["c"], max: 200)
            guard !rawText.isEmpty else { return nil }
            let fields = p.split(separator: ",", omittingEmptySubsequences: false)
            guard let first = fields.first, let t = Double(first), t.isFinite, t >= 0, t <= 604_800 else { return nil }
            let modeVal: Any? = fields.count > 1 ? String(fields[1]) : nil
            let colorInt: Int? = {
                if fields.count >= 5 { return Int(fields[3]) }
                if fields.count == 4, let f2 = Int(fields[2]), f2 <= 64, let f3 = Int(fields[3]), f3 > 64 { return f3 }
                return fields.count > 2 ? Int(fields[2]) : nil
            }()
            return HGDanmaku(time: t, text: rawText, likes: max(0, intVal(row["likes"]) ?? 0),
                             color: colorInt.map { String(format: "#%06X", max(0, min(0xFFFFFF, $0))) } ?? normalizeColor(row["color"]),
                             mode: normalizeMode(modeVal ?? row["mode"]))
        }
        // Standard Hongguo / idj1 item: `{ time (sec) | progress (ms), text | content, color?, mode?, likes? }`
        let text = PluginOut.s(row["text"] ?? row["content"] ?? row["m"], max: 200)
        guard !text.isEmpty else { return nil }
        let time: Double
        if let t = doubleVal(row["time"]) {
            time = t
        } else if let ms = doubleVal(row["progress"]) {
            time = ms / 1000.0
        } else {
            return nil
        }
        guard time.isFinite, time >= 0, time <= 604_800 else { return nil }
        let likes = max(0, intVal(row["likes"]) ?? 0)
        return HGDanmaku(time: time, text: text, likes: likes, color: normalizeColor(row["color"]), mode: normalizeMode(row["mode"]))
    }

    private nonisolated static func doubleVal(_ raw: Any?) -> Double? {
        guard let v = raw else { return nil }
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let f = v as? Float { return Double(f) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private nonisolated static func intVal(_ raw: Any?) -> Int? {
        guard let v = raw else { return nil }
        if let i = v as? Int { return i }
        if let d = v as? Double, d.isFinite { return Int(d) }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private nonisolated static func normalizeColor(_ raw: Any?) -> String {
        if let i = intVal(raw) {
            return String(format: "#%06X", max(0, min(0xFFFFFF, i)))
        }
        let s = PluginOut.s(raw, max: 16).trimmingCharacters(in: .whitespaces)
        if s.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil { return s.uppercased() }
        if s.range(of: "^[0-9A-Fa-f]{6}$", options: .regularExpression) != nil { return "#" + s.uppercased() }
        return "#FFFFFF"
    }

    private nonisolated static func normalizeMode(_ raw: Any?) -> HGDanmaku.Mode {
        if let i = intVal(raw) {
            switch i {
            case 5: return .top
            case 4: return .bottom
            default: return .scroll
            }
        }
        switch PluginOut.s(raw, max: 12).lowercased() {
        case "top", "5": return .top
        case "bottom", "4": return .bottom
        default: return .scroll
        }
    }
}

extension Color {
    init?(hex: String) {
        var s = hex; if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// Translucent Liquid Glass danmaku settings panel (synced 1:1 with Android `DanmakuSettingsSheet`).
struct DanmakuSettingsSheet: View {
    @ObservedObject var settings = DanmakuSettings.shared
    var available = true
    var onDismiss: (() -> Void)? = nil
    var onReset: (() -> Void)? = nil

    @State private var wordDraft = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 8) {
                Text("弹幕设置")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    settings.resetDefaults()
                    wordDraft = ""
                    onReset?()
                } label: {
                    Text("重置")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.10), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
                }
                .buttonStyle(PressScale())

                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(PressScale())
                    .accessibilityLabel("关闭")
                }
            }

            if !available {
                Text("当前片源不支持弹幕")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.6))
            }

            // Filter chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterChip("防挡字幕", selected: settings.avoidSubtitle) {
                        UISelectionFeedbackGenerator().selectionChanged()
                        settings.avoidSubtitle.toggle()
                    }
                    filterChip("合并重复", selected: settings.merge) {
                        UISelectionFeedbackGenerator().selectionChanged()
                        settings.merge.toggle()
                    }
                    filterChip("高赞优先", selected: settings.likesPriority) {
                        UISelectionFeedbackGenerator().selectionChanged()
                        settings.likesPriority.toggle()
                    }
                    filterChip("屏蔽彩色", selected: settings.blockColor) {
                        UISelectionFeedbackGenerator().selectionChanged()
                        settings.blockColor.toggle()
                    }
                }
            }

            // Display area (5 steps)
            VStack(alignment: .leading, spacing: 8) {
                sectionRow("显示区域", value: settings.area.areaLabel, color: STVTheme.accent)
                HStack(spacing: 6) {
                    ForEach(DanmakuSettings.Area.allCases) { item in
                        let on = settings.area == item
                        Button {
                            if !on {
                                UISelectionFeedbackGenerator().selectionChanged()
                                settings.area = item
                            }
                        } label: {
                            Text(item.label)
                                .font(.system(size: 12, weight: on ? .semibold : .regular))
                                .foregroundStyle(on ? STVTheme.accent : .white.opacity(0.84))
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)
                                .background(
                                    on ? STVTheme.accent.opacity(0.18) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(on ? STVTheme.accent.opacity(0.58) : Color.white.opacity(0.12), lineWidth: 0.8)
                                )
                        }
                        .buttonStyle(PressScale())
                    }
                }
            }

            // Opacity continuous slider
            VStack(alignment: .leading, spacing: 6) {
                sectionRow("不透明度", value: "\(Int((settings.opacity * 100).rounded()))%", color: STVTheme.accent)
                Slider(value: $settings.opacity, in: 0.20...1.00)
                    .tint(STVTheme.accent)
            }

            // Font scale continuous slider + quick presets (up to 240% / 38pt for iPad & TV casting)
            VStack(alignment: .leading, spacing: 8) {
                sectionRow(
                    "弹幕字号",
                    value: "\(Int((settings.fontScale * 100).rounded()))% · \(Int(settings.fontPoints.rounded()))pt",
                    color: STVTheme.accent
                )
                Slider(value: $settings.fontScale, in: DanmakuSettings.minFontScale...DanmakuSettings.maxFontScale)
                    .tint(STVTheme.accent)
                HStack(spacing: 6) {
                    ForEach(DanmakuSettings.fontScalePresets, id: \.label) { preset in
                        let on = abs(settings.fontScale - preset.scale) < 0.05
                        Button {
                            UISelectionFeedbackGenerator().selectionChanged()
                            settings.fontScale = preset.scale
                        } label: {
                            Text(preset.label)
                                .font(.system(size: 11.5, weight: on ? .semibold : .regular))
                                .foregroundStyle(on ? STVTheme.accent : .white.opacity(0.84))
                                .frame(maxWidth: .infinity)
                                .frame(height: 30)
                                .background(
                                    on ? STVTheme.accent.opacity(0.18) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(on ? STVTheme.accent.opacity(0.58) : Color.white.opacity(0.12), lineWidth: 0.8)
                                )
                        }
                        .buttonStyle(PressScale())
                    }
                }
            }

            // Speed (7 steps: 超慢 16s … 飞速 3.8s)
            VStack(alignment: .leading, spacing: 8) {
                sectionRow("弹幕速度", value: "\(settings.speed.label) · \(settings.speed.durationLabel)", color: STVTheme.accent)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 6)], spacing: 6) {
                    ForEach(DanmakuSettings.Speed.allCases) { item in
                        let on = settings.speed == item
                        Button {
                            if !on {
                                UISelectionFeedbackGenerator().selectionChanged()
                                settings.speed = item
                            }
                        } label: {
                            Text(item.label)
                                .font(.system(size: 12, weight: on ? .semibold : .regular))
                                .foregroundStyle(on ? STVTheme.accent : .white.opacity(0.84))
                                .frame(maxWidth: .infinity)
                                .frame(height: 32)
                                .background(
                                    on ? STVTheme.accent.opacity(0.18) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(on ? STVTheme.accent.opacity(0.58) : Color.white.opacity(0.12), lineWidth: 0.8)
                                )
                        }
                        .buttonStyle(PressScale())
                    }
                }
            }

            // Block words
            VStack(alignment: .leading, spacing: 8) {
                sectionRow(
                    "弹幕屏蔽词",
                    value: settings.blockWords.isEmpty ? "未添加" : "\(settings.blockWords.count) 个",
                    color: settings.blockWords.isEmpty ? .white.opacity(0.45) : STVTheme.accent
                )
                HStack(spacing: 8) {
                    TextField("", text: $wordDraft, prompt: Text("输入屏蔽关键词…").foregroundColor(.white.opacity(0.40)))
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .tint(STVTheme.accent)
                        .focused($inputFocused)
                        .submitLabel(.done)
                        .onSubmit { submitWord() }
                        .padding(.horizontal, 12)
                        .frame(height: 38)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))

                    let canAdd = !wordDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button { submitWord() } label: {
                        Text("添加")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(canAdd ? STVTheme.accent : .white.opacity(0.35))
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                            .background(
                                canAdd ? STVTheme.accent.opacity(0.18) : Color.white.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(canAdd ? STVTheme.accent.opacity(0.55) : Color.white.opacity(0.10), lineWidth: 0.8)
                            )
                    }
                    .disabled(!canAdd)
                    .buttonStyle(PressScale())
                }

                if settings.blockWords.isEmpty {
                    Text("添加后将自动过滤包含该词的弹幕（不区分大小写）")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.42))
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(settings.blockWords, id: \.self) { word in
                                Button {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    settings.removeBlockWord(word)
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(word)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.90))
                                            .lineLimit(1)
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white.opacity(0.58))
                                    }
                                    .padding(.leading, 11)
                                    .padding(.trailing, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.10), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                                }
                                .buttonStyle(PressScale())
                            }
                        }
                    }
                }
            }

            if !settings.status.isEmpty {
                Text(settings.status)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.48))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .environment(\.colorScheme, .dark)
    }

    private func submitWord() {
        if settings.addBlockWord(wordDraft) {
            UISelectionFeedbackGenerator().selectionChanged()
            wordDraft = ""
            inputFocused = false
        }
    }

    private func sectionRow(_ title: String, value: String, color: Color) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
            Spacer()
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
        }
    }

    private func filterChip(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(STVTheme.accent)
                }
                Text(label)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? STVTheme.accent : .white.opacity(0.84))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? STVTheme.accent.opacity(0.18) : Color.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? STVTheme.accent.opacity(0.55) : Color.white.opacity(0.12), lineWidth: 0.8))
        }
        .buttonStyle(PressScale())
    }
}
