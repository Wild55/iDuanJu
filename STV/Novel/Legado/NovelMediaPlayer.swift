import SwiftUI
import AVKit

// MARK: - Persistent Global Audiobook Engine (#121)

/// Global persistent audiobook playback engine unifying both Plugin (`audioPlay`) and Legado audiobooks.
/// Closing the full-screen player sheet keeps playback alive in the background, preserves lock-screen
/// controls (`NovelNowPlaying`), and exposes `NovelAudioMiniPlayerBar` at the root until the user
/// explicitly stops playback or another audio producer takes over via `AppAudioArbiter`.
/// High-frequency (4 Hz) playback clock isolated from `NovelAudioEngine` so periodic `elapsed`/`duration`
/// ticks ONLY re-render audiobook scrubbers instead of invalidating `RootTabView` and active tabs.
@MainActor
final class NovelAudioClock: ObservableObject {
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0
}

@MainActor
final class NovelAudioEngine: ObservableObject {
    static let shared = NovelAudioEngine()

    let clock = NovelAudioClock()

    enum Session {
        case plugin(pluginID: String, book: PluginNovelItem, chapters: [PluginNovelChapter], shelfBook: NovelBook?)
        case legado(source: LegadoSource, book: [String: String], chapters: [LegadoChapter], shelfBook: NovelBook?)

        var sessionKey: String {
            switch self {
            case let .plugin(pluginID, book, _, _):
                return "plugin|\(pluginID)|\(book.id)"
            case let .legado(source, book, _, _):
                return "legado|\(source.id)|\(book["bookUrl"] ?? book["name"] ?? "")"
            }
        }

        var bookTitle: String {
            switch self {
            case let .plugin(_, book, _, _): return book.title
            case let .legado(source, book, _, _): return book["name"] ?? source.bookSourceName
            }
        }

        var author: String {
            switch self {
            case let .plugin(_, book, _, _): return book.author
            case let .legado(_, book, _, _): return book["author"] ?? ""
            }
        }

        var coverURL: String? {
            switch self {
            case let .plugin(_, book, _, _): return book.cover.isEmpty ? nil : book.cover
            case let .legado(_, book, _, _):
                let c = book["cover"] ?? ""
                return c.isEmpty ? nil : c
            }
        }

        var chapterCount: Int {
            switch self {
            case let .plugin(_, _, chapters, _): return chapters.count
            case let .legado(_, _, chapters, _): return chapters.count
            }
        }

        func chapterTitle(at idx: Int) -> String {
            switch self {
            case let .plugin(_, book, chapters, _):
                return chapters.indices.contains(idx) ? chapters[idx].title : book.title
            case let .legado(_, _, chapters, _):
                return chapters.indices.contains(idx) ? chapters[idx].title : bookTitle
            }
        }
    }

    @Published private(set) var session: Session?
    @Published private(set) var chapterIndex: Int = 0
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var error: String?
    var elapsed: Double {
        get { clock.elapsed }
        set { clock.elapsed = newValue }
    }
    private(set) var duration: Double {
        get { clock.duration }
        set { clock.duration = newValue }
    }
    @Published private(set) var tones: [PluginNovelAudioTone] = []
    @Published var toneID: String?
    @Published var showFullPlayer: Bool = false
    @Published var miniBarDismissed: Bool = false
    @Published var isFullViewVisible: Bool = false

    var isScrubbing: Bool = false

    private var player: AVPlayer?
    private var proxyToken: String?
    private var loadTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var loadToken = UUID()
    private var endObserver: NSObjectProtocol?
    private var statusObs: NSKeyValueObservation?
    private var npToken: UUID?
    private var audioClaimed = false
    private var resolvedShelfBook: NovelBook?
    private var lastSavedAt: TimeInterval = 0

    var hasActiveSession: Bool { session != nil && !miniBarDismissed }

    var shouldShowGlobalMiniBar: Bool {
        hasActiveSession
            && !showFullPlayer
            && !isFullViewVisible
            && MusicPlayerEngine.shared.immersiveHolders.subtracting(["novelAudio"]).isEmpty
    }

    var chapterTitle: String {
        session?.chapterTitle(at: chapterIndex) ?? "—"
    }

    var bookTitle: String {
        session?.bookTitle ?? ""
    }

    var hasPrevious: Bool { chapterIndex > 0 }

    var hasNext: Bool {
        guard let session else { return false }
        return chapterIndex + 1 < session.chapterCount
    }

    var usable: Bool { player != nil && error == nil }

    private init() {
        AppAudioArbiter.shared.novelAudioHooks = .init(
            pauseForOtherTakeover: { [weak self] in
                self?.pauseForOtherTakeover()
            }
        )
    }

    // MARK: - Open / Reuse Session

    func openPlugin(
        pluginID: String,
        book: PluginNovelItem,
        chapters: [PluginNovelChapter],
        startIndex: Int,
        shelfBook: NovelBook? = nil,
        startPositionSec: Double = 0
    ) {
        let clamped = max(0, min(startIndex, max(0, chapters.count - 1)))
        let nextSession = Session.plugin(pluginID: pluginID, book: book, chapters: chapters, shelfBook: shelfBook)
        if let current = session,
           current.sessionKey == nextSession.sessionKey,
           chapterIndex == clamped,
           (player != nil || isLoading),
           error == nil {
            miniBarDismissed = false
            return
        }
        session = nextSession
        resolvedShelfBook = shelfBook
        tones = []
        toneID = nil
        chapterIndex = clamped
        miniBarDismissed = false
        loadCurrentChapter(resumeAt: startPositionSec > 1 ? startPositionSec : 0)
    }

    func openLegado(
        source: LegadoSource,
        book: [String: String],
        chapters: [LegadoChapter],
        startIndex: Int,
        shelfBook: NovelBook? = nil,
        startPositionSec: Double = 0
    ) {
        let clamped = max(0, min(startIndex, max(0, chapters.count - 1)))
        let nextSession = Session.legado(source: source, book: book, chapters: chapters, shelfBook: shelfBook)
        if let current = session,
           current.sessionKey == nextSession.sessionKey,
           chapterIndex == clamped,
           (player != nil || isLoading),
           error == nil {
            miniBarDismissed = false
            return
        }
        session = nextSession
        resolvedShelfBook = shelfBook
        tones = []
        toneID = nil
        chapterIndex = clamped
        miniBarDismissed = false
        loadCurrentChapter(resumeAt: startPositionSec > 1 ? startPositionSec : 0)
    }

    // MARK: - Transport Controls

    func togglePlayPause() {
        guard let player else {
            if session != nil && !isLoading {
                loadCurrentChapter(resumeAt: elapsed > 1 ? elapsed : 0)
            }
            return
        }
        if isPlaying {
            player.pause()
            isPlaying = false
            persistCurrentProgress(forceSync: true)
        } else {
            if duration > 0 && elapsed >= duration {
                player.seek(to: .zero)
                elapsed = 0
            }
            claimAudio()
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
            player.play()
            isPlaying = true
            startPolling()
        }
    }

    func go(to nextIndex: Int) {
        guard let session, nextIndex >= 0, nextIndex < session.chapterCount else { return }
        chapterIndex = nextIndex
        persistProgress(chapter: nextIndex, positionSec: 0, forceSync: true)
        loadCurrentChapter(resumeAt: 0)
    }

    func nextChapter() {
        if hasNext { go(to: chapterIndex + 1) }
    }

    func previousChapter() {
        if hasPrevious { go(to: chapterIndex - 1) }
    }

    func selectTone(_ id: String) {
        toneID = id
        loadCurrentChapter(resumeAt: elapsed > 1 ? elapsed : 0)
    }

    func retry() {
        guard session != nil else { return }
        loadCurrentChapter(resumeAt: elapsed > 1 ? elapsed : 0)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        elapsed = clamped
        player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        persistCurrentProgress(forceSync: false)
    }

    /// Explicitly stops audiobook playback, dismisses mini bar, and releases audio arbitration.
    func stop() {
        persistCurrentProgress(forceSync: true)
        teardownPlayer(releaseAudio: true)
        session = nil
        resolvedShelfBook = nil
        tones = []
        toneID = nil
        elapsed = 0
        duration = 0
        error = nil
        isLoading = false
        showFullPlayer = false
        miniBarDismissed = false
    }

    private func pauseForOtherTakeover() {
        player?.pause()
        isPlaying = false
        persistCurrentProgress(forceSync: true)
        if audioClaimed {
            audioClaimed = false
            MusicPlayerEngine.shared.leaveImmersive("novelAudio")
        }
        miniBarDismissed = true
    }

    // MARK: - Loading & Playback Lifecycle

    private func claimAudio() {
        if !audioClaimed {
            audioClaimed = true
            MusicPlayerEngine.shared.enterImmersive("novelAudio")
        }
        AppAudioArbiter.shared.claim(.novelAudio)
    }

    private func teardownPlayer(releaseAudio: Bool) {
        loadTask?.cancel()
        loadTask = nil
        pollTask?.cancel()
        pollTask = nil
        loadToken = UUID()
        statusObs?.invalidate()
        statusObs = nil
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
        if let npToken {
            NovelNowPlaying.shared.detach(token: npToken)
            self.npToken = nil
        }
        player?.pause()
        player = nil
        isPlaying = false
        if let proxyToken {
            LocalHLSProxy.shared.release(proxyToken)
            self.proxyToken = nil
        }
        if releaseAudio && audioClaimed {
            audioClaimed = false
            MusicPlayerEngine.shared.leaveImmersive("novelAudio")
            AppAudioArbiter.shared.release(.novelAudio)
        }
    }

    private func loadCurrentChapter(resumeAt: Double) {
        guard let session else { return }
        teardownPlayer(releaseAudio: false)
        let token = UUID()
        loadToken = token
        isLoading = true
        error = nil
        elapsed = resumeAt
        duration = 0
        let targetIndex = chapterIndex
        let selectedTone = toneID
        persistProgress(chapter: targetIndex, positionSec: resumeAt, forceSync: false)

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                switch session {
                case let .plugin(pluginID, book, chapters, _):
                    guard chapters.indices.contains(targetIndex) else {
                        throw PluginError.runtime(code: "E_PARSE", message: "章节不存在")
                    }
                    let chapter = chapters[targetIndex]
                    let provider = JSNovelProvider(pluginID: pluginID)
                    let audio = try await provider.audio(bookID: book.id, chapterID: chapter.id, toneID: selectedTone)
                    guard !Task.isCancelled, self.loadToken == token else { return }
                    guard let asset = PluginNovelAudioRequest.asset(for: audio) else {
                        throw PluginError.runtime(code: "E_PARSE", message: "音频地址无效")
                    }
                    self.tones = audio.tones
                    if audio.durationMs > 0 { self.duration = Double(audio.durationMs) / 1000.0 }
                    let item = AVPlayerItem(asset: asset)
                    // Signed CDN URLs expose no extension; the declared MIME already covers the format,
                    // and a forward buffer keeps a network wobble from stalling playback (#110).
                    item.preferredForwardBufferDuration = 12
                    let p = AVPlayer(playerItem: item)
                    p.automaticallyWaitsToMinimizeStalling = true
                    if resumeAt > 1 {
                        _ = await p.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
                    }
                    guard !Task.isCancelled, self.loadToken == token else { return }
                    self.activatePlayer(p, item: item, chapterIndex: targetIndex, resumeAt: resumeAt)

                case let .legado(source, book, chapters, _):
                    guard chapters.indices.contains(targetIndex) else {
                        throw LegadoError.rule("章节不存在")
                    }
                    let url = try await Self.resolveLegadoMediaURL(source: source, book: book, chapters: chapters, index: targetIndex)
                    let nextProxyToken = LocalHLSProxy.token(of: url.absoluteString)
                    guard !Task.isCancelled, self.loadToken == token else {
                        if let nextProxyToken { LocalHLSProxy.shared.release(nextProxyToken) }
                        return
                    }
                    self.proxyToken = nextProxyToken
                    let p = AVPlayer(url: url)
                    // Buffer ahead like the music engine so a network wobble does not stall the chapter (#110).
                    p.automaticallyWaitsToMinimizeStalling = true
                    p.currentItem?.preferredForwardBufferDuration = 12
                    if resumeAt > 1 {
                        _ = await p.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
                    }
                    guard !Task.isCancelled, self.loadToken == token else { return }
                    self.activatePlayer(p, item: p.currentItem, chapterIndex: targetIndex, resumeAt: resumeAt)
                }
            } catch {
                if !Task.isCancelled, self.loadToken == token {
                    self.error = error.localizedDescription
                }
            }
            if self.loadToken == token {
                self.isLoading = false
            }
        }
    }

    private func activatePlayer(_ p: AVPlayer, item: AVPlayerItem?, chapterIndex targetIndex: Int, resumeAt: Double) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        claimAudio()

        player = p
        statusObs = p.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] pl, _ in
            let playingNow = pl.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard let self, self.player === pl else { return }
                if self.isPlaying != playingNow {
                    self.isPlaying = playingNow
                    if !playingNow && self.elapsed > 0 {
                        self.persistCurrentProgress(forceSync: true)
                    }
                }
            }
        }

        if let item {
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let session = self.session else { return }
                    if targetIndex + 1 < session.chapterCount {
                        self.go(to: targetIndex + 1)
                    } else {
                        self.isPlaying = false
                        self.persistProgress(chapter: targetIndex, positionSec: 0, forceSync: true)
                    }
                }
            }
        }

        attachNowPlaying(p, chapterIndex: targetIndex)
        p.play()
        isPlaying = true
        persistProgress(chapter: targetIndex, positionSec: resumeAt, forceSync: false)
        startPolling()
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, let player = self.player else { break }
                let nowPlaying = player.timeControlStatus == .playing
                if nowPlaying != self.isPlaying { self.isPlaying = nowPlaying }
                if !self.isScrubbing {
                    let t = player.currentTime().seconds
                    if t.isFinite {
                        let clamped = max(0, t)
                        if abs(clamped - self.elapsed) > 0.05 { self.elapsed = clamped }
                    }
                }
                let d = player.currentItem?.duration.seconds ?? 0
                if d.isFinite, d > 0, d != self.duration { self.duration = d }
                if let itemErr = player.currentItem?.error {
                    self.error = itemErr.localizedDescription
                    self.isPlaying = false
                    break
                } else if player.currentItem?.status == .failed, self.error == nil {
                    self.error = "本章暂时无法播放"
                    self.isPlaying = false
                    break
                }
                if self.isPlaying && !self.isScrubbing {
                    let now = Date().timeIntervalSince1970
                    if now - self.lastSavedAt >= 5 {
                        self.persistCurrentProgress(forceSync: false)
                    }
                }
            }
        }
    }

    private func attachNowPlaying(_ p: AVPlayer, chapterIndex targetIndex: Int) {
        guard let session else { return }
        if let npToken { NovelNowPlaying.shared.detach(token: npToken) }
        let token = UUID()
        npToken = token
        let albumLabel: String = {
            switch session {
            case let .plugin(_, book, _, _): return book.author
            case .legado: return "有声书"
            }
        }()
        NovelNowPlaying.shared.attach(
            token: token,
            meta: .init(
                title: session.chapterTitle(at: targetIndex),
                artist: session.bookTitle,
                album: albumLabel,
                artworkURL: session.coverURL
            ),
            state: {
                let elapsed = p.currentTime().seconds
                let duration = p.currentItem?.duration.seconds ?? 0
                return (
                    elapsed.isFinite ? max(0, elapsed) : 0,
                    duration.isFinite ? max(0, duration) : 0,
                    p.timeControlStatus == .playing
                )
            },
            actions: .init(
                play: { [weak self] in
                    self?.claimAudio()
                    p.play()
                    self?.isPlaying = true
                    self?.startPolling()
                },
                pause: { [weak self] in
                    p.pause()
                    self?.isPlaying = false
                    self?.persistCurrentProgress(forceSync: true)
                },
                next: targetIndex + 1 < session.chapterCount ? { [weak self] in self?.go(to: targetIndex + 1) } : nil,
                previous: targetIndex > 0 ? { [weak self] in self?.go(to: targetIndex - 1) } : nil,
                seek: { [weak self] sec in
                    p.seek(to: CMTime(seconds: sec, preferredTimescale: 600))
                    self?.elapsed = sec
                }
            )
        )
    }

    private func ensureShelfBook() -> NovelBook? {
        if let existing = resolvedShelfBook {
            return NovelStore.shared.book(existing.id) ?? existing
        }
        guard let session else { return nil }
        switch session {
        case let .plugin(pluginID, book, chapters, _):
            guard !chapters.isEmpty else { return nil }
            let added = NovelStore.shared.addPluginBook(pluginID: pluginID, item: book, chapters: chapters)
            PluginAccountManager.shared.syncNovelShelfItemAsync(pluginID: pluginID, bookID: book.id, inShelf: true)
            resolvedShelfBook = added
            return added
        case let .legado(_, _, _, shelfBook):
            guard let shelfBook else { return nil }
            resolvedShelfBook = shelfBook
            return NovelStore.shared.book(shelfBook.id) ?? shelfBook
        }
    }

    func persistCurrentProgress(forceSync: Bool) {
        persistProgress(chapter: chapterIndex, positionSec: elapsed, forceSync: forceSync)
    }

    private func persistProgress(chapter chapterIdx: Int, positionSec: Double, forceSync: Bool) {
        guard let session, chapterIdx >= 0, chapterIdx < session.chapterCount,
              let target = ensureShelfBook() else { return }
        let cleanPos = (positionSec.isFinite && positionSec > 0) ? positionSec : 0
        NovelStore.shared.record(
            target,
            chapter: chapterIdx,
            offset: 0,
            audioPositionSec: cleanPos > 0 ? cleanPos : nil,
            forceSync: forceSync
        )
        lastSavedAt = Date().timeIntervalSince1970
    }

    static func resolveLegadoMediaURL(
        source: LegadoSource,
        book: [String: String],
        chapters: [LegadoChapter],
        index i: Int
    ) async throws -> URL {
        guard chapters.indices.contains(i) else { throw LegadoError.rule("章节不存在") }
        let chapter: LegadoChapter = { var item = chapters[i]; item.index = i; return item }()
        let next = chapters.indices.contains(i + 1) ? chapters[i + 1].url : nil
        let cancel = LegadoCancelToken()
        let media = try await withTaskCancellationHandler(
            operation: {
                try await LegadoClient.run {
                    try cancel.bind {
                        try LegadoMedia.resolve(source, chapter: chapter, book: book, nextChapterURL: next)
                    }
                }
            },
            onCancel: { cancel.cancel() }
        )
        try Task.checkCancellation()
        let local = try await LegadoClient.run { try LocalHLSProxy.shared.legadoURL(media) }
        guard !Task.isCancelled, let url = URL(string: local) else {
            if let token = LocalHLSProxy.token(of: local) { LocalHLSProxy.shared.release(token) }
            throw CancellationError()
        }
        return url
    }
}

// MARK: - Global Floating Mini Player Bar for Audiobooks

/// 54pt liquid-glass floating mini bar matching `MusicMiniPlayerBar` so users can control,
/// reopen, or explicitly stop background audiobook playback after closing the full-screen player.
private struct NovelMiniBarChromeModifier: ViewModifier {
    let embedded: Bool
    @ViewBuilder
    func body(content: Content) -> some View {
        if embedded {
            content.onGlassSurface(true)
        } else {
            content.ymDockSurface(Capsule(style: .continuous))
        }
    }
}

struct NovelAudioMiniPlayerBar: View {
    /// True when hosted inside iOS 26+ `.tabViewBottomAccessory`: skip outer glass capsule to avoid glass-on-glass.
    var embeddedInTabAccessory: Bool = false
    @ObservedObject private var engine = NovelAudioEngine.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragX: CGFloat = 0

    var body: some View {
        if let session = engine.session, !engine.miniBarDismissed {
            HStack(spacing: 10) {
                Button {
                    engine.showFullPlayer = true
                } label: {
                    HStack(spacing: 10) {
                        ZStack(alignment: .bottomTrailing) {
                            YMCoverImage(url: session.coverURL ?? "", isCircle: true)
                                .frame(width: 40, height: 40)
                                .overlay(Circle().stroke(Color.white.opacity(0.24), lineWidth: 1.2))
                            if engine.isPlaying {
                                Circle()
                                    .fill(YMTheme.lime)
                                    .frame(width: 8, height: 8)
                                    .overlay(Circle().stroke(YMTheme.base(scheme), lineWidth: 1.5))
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(engine.chapterTitle)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(YMTheme.fg(scheme))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("\(session.bookTitle) · 听书")
                                .font(.system(size: 11))
                                .foregroundStyle(YMTheme.secondary(scheme))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if engine.isLoading {
                    ProgressView().scaleEffect(0.8).tint(YMTheme.accent(scheme)).frame(width: 32, height: 32)
                } else {
                    Button { engine.togglePlayPause() } label: {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(engine.isPlaying ? "暂停听书" : "继续听书")
                }

                if engine.hasNext {
                    Button { engine.nextChapter() } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme).opacity(0.85))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("下一章")
                }

                Button {
                    withAnimation(DS.motion(.easeOut(duration: 0.2), reduce: reduceMotion)) {
                        engine.stop()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(YMTheme.secondary(scheme))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止听书")
            }
            .padding(.leading, embeddedInTabAccessory ? 10 : 8)
            .padding(.trailing, embeddedInTabAccessory ? 10 : 10)
            .frame(height: embeddedInTabAccessory ? 48 : 54)
            .modifier(NovelMiniBarChromeModifier(embedded: embeddedInTabAccessory))
            .offset(x: reduceMotion ? 0 : dragX)
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onChanged { v in
                        if v.translation.width < 0 { dragX = v.translation.width }
                    }
                    .onEnded { v in
                        if v.translation.width < -90 {
                            withAnimation(DS.motion(.easeOut(duration: 0.2), reduce: reduceMotion)) {
                                engine.stop()
                            }
                            dragX = 0
                        } else {
                            withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { dragX = 0 }
                        }
                    }
            )
        }
    }
}

// MARK: - Legado Media Player View

struct NovelMediaPlayer: View {
    let source: LegadoSource
    let chapters: [LegadoChapter]
    let startIndex: Int
    let book: [String: String]
    var shelfBook: NovelBook? = nil
    var startPositionSec: Double = 0
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var engine = NovelAudioEngine.shared
    @State private var showQueue = false

    private var title: String { book["name"] ?? source.bookSourceName }
    private var activeIndex: Int {
        if case let .legado(src, b, _, _) = engine.session,
           src.id == source.id,
           (b["bookUrl"] ?? b["name"]) == (book["bookUrl"] ?? book["name"]) {
            return engine.chapterIndex
        }
        return startIndex
    }
    private var chapterName: String {
        chapters.indices.contains(activeIndex) ? chapters[activeIndex].title : title
    }

    var body: some View {
        Group {
            if source.bookSourceType == 4 {
                let series = HGSeries(source: .legado, seriesId: source.id + "|" + (book["bookUrl"] ?? title), title: title, cover: book["cover"] ?? "", orientation: "landscape")
                let episodes = chapters.enumerated().map { HGEpisode(ep: $0.offset + 1, vid: String($0.offset), duration: 0, title: $0.element.title) }
                let detail = HGSeriesDetail(source: series.source, seriesId: series.seriesId, title: title, cover: series.cover, author: book["author"], actors: [], onlineTime: 0, totalEps: episodes.count, episodes: episodes)
                PlayerScreen(series: series, startIndex: startIndex, detail: detail, resolve: { i in
                    .direct(try await NovelAudioEngine.resolveLegadoMediaURL(source: source, book: book, chapters: chapters, index: i))
                })
            } else {
                audio
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("novel.media.player")
    }

    private var audio: some View {
        VStack(spacing: 16) {
            LiquidGlassGroup(spacing: 10) {
                HStack {
                    LiquidGlassIconButton(systemName: "chevron.down", label: "收起播放页", size: 44, onMedia: true) { dismiss() }
                    Spacer()
                    Text("有声书").dsFont(16, .semibold, relativeTo: .headline).foregroundStyle(.white)
                    Spacer()
                    HStack(spacing: 8) {
                        LiquidGlassIconButton(systemName: "stop.fill", label: "停止播放", size: 40, onMedia: true) {
                            engine.stop()
                            dismiss()
                        }
                        LiquidGlassIconButton(systemName: "list.bullet", label: "章节列表", size: 44, onMedia: true) { showQueue = true }
                    }
                }
            }
            GeometryReader { geo in
                if geo.size.width > geo.size.height {
                    HStack(spacing: 26) {
                        artwork.frame(width: min(geo.size.width * 0.40, geo.size.height * 0.90), height: min(geo.size.width * 0.40, geo.size.height * 0.90))
                        panel.frame(maxWidth: .infinity)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 22) {
                        let side = min(geo.size.width * 0.86, max(geo.size.height - 320, 160), 340)
                        artwork.frame(width: side, height: side).frame(maxWidth: .infinity, maxHeight: .infinity)
                        panel
                    }
                }
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 12)
        .background {
            ZStack {
                LinearGradient(colors: [GeneratedBookCover.clothColors(title).0, .black], startPoint: .top, endPoint: .bottom)
                if let cover = book["cover"], !cover.isEmpty { CoverBackdrop(url: cover) }
                Color.black.opacity(0.34)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showQueue) {
            DSSheet("章节列表", subtitle: "共 \(chapters.count) 章") {
                DSOptionList(options: Array(chapters.indices), selected: activeIndex, label: { chapters.indices.contains($0) ? chapters[$0].title : "" }) { i in
                    engine.go(to: i)
                    showQueue = false
                }
            }
            .dsSheetChrome()
        }
        .stvLocalColorScheme(.dark)
        .onAppear {
            engine.isFullViewVisible = true
            engine.miniBarDismissed = false
            engine.openLegado(
                source: source,
                book: book,
                chapters: chapters,
                startIndex: startIndex,
                shelfBook: shelfBook,
                startPositionSec: startPositionSec
            )
        }
        .onDisappear {
            engine.isFullViewVisible = false
            engine.persistCurrentProgress(forceSync: true)
        }
    }

    private var artwork: some View {
        BookArt(url: book["cover"], title: title, author: book["author"], maxPixelSize: CoverPixels.hero)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .background { RoundedRectangle(cornerRadius: 26, style: .continuous).fill(Color.black.shadow(.drop(color: .black.opacity(0.45), radius: 26, y: 18))).padding(1) }
    }

    /// Floating glass transport panel.
    private var panel: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(chapterName).dsFont(20, .bold, relativeTo: .title3).foregroundStyle(.white).lineLimit(2)
                Text(title).dsFont(14, relativeTo: .subheadline).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
                if let failure = engine.error {
                    Button { engine.retry() } label: { MiniButtonLabel(title: failure + " · 重试", tint: .white, ground: .white.opacity(0.16)) }.buttonStyle(PressScale()).padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            AudioScrubber(engine: engine, clock: engine.clock)
            AudioTransport(
                engine: engine,
                previous: engine.hasPrevious ? { engine.previousChapter() } : nil,
                next: engine.hasNext ? { engine.nextChapter() } : nil
            )
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 14)
        .liquidGlass(corner: 34, tone: .panel, onMedia: true)
        .onGlassSurface()
    }
}

private struct AudioScrubber: View {
    let engine: NovelAudioEngine
    @ObservedObject var clock: NovelAudioClock
    @State private var drag: Double?
    private func text(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
    var body: some View {
        VStack(spacing: 2) {
            DSSlider(
                value: Binding(get: { drag ?? min(clock.elapsed, max(clock.duration, clock.elapsed)) }, set: { drag = $0 }),
                range: 0...max(clock.duration, 1),
                step: nil,
                tint: .white,
                track: .white.opacity(0.24),
                valueLabel: { text($0) }
            ) { editing in
                engine.isScrubbing = editing
                if !editing, let target = drag {
                    engine.seek(to: target)
                    drag = nil
                }
            }
            .disabled(clock.duration <= 0).accessibilityLabel("播放进度")
            HStack {
                Text(text(drag ?? clock.elapsed)).accessibilityValue(String(format: "已播放 %.2f 秒", clock.elapsed)).accessibilityIdentifier("novel.media.status")
                Spacer()
                Text(text(clock.duration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.72))
        }
    }
}

private struct AudioTransport: View {
    @ObservedObject var engine: NovelAudioEngine
    let previous: (() -> Void)?
    let next: (() -> Void)?
    var body: some View {
        HStack(spacing: 28) {
            step("backward.end.fill", "上一章", previous)
            Button {
                engine.togglePlayPause()
            } label: {
                ZStack {
                    Circle().fill(.white).frame(width: 66, height: 66)
                    if engine.isLoading { DSSpinner(size: 26, tint: .black) }
                    else { Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 26, weight: .bold)).foregroundStyle(.black).offset(x: engine.isPlaying ? 0 : 2).compatSymbolReplace() }
                }
                .contentShape(Circle())
            }
            .buttonStyle(PressScale()).disabled(!engine.usable && !engine.isLoading).opacity(engine.usable || engine.isLoading ? 1 : 0.5)
            .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
            step("forward.end.fill", "下一章", next)
        }
    }

    private func step(_ icon: String, _ label: String, _ action: (() -> Void)?) -> some View {
        Button { action?() } label: { Image(systemName: icon).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white).frame(width: 56, height: 56).contentShape(Circle()) }
            .buttonStyle(PressScale()).disabled(action == nil).opacity(action == nil ? 0.35 : 1).accessibilityLabel(label)
    }
}

extension NovelMediaPlayer {
    /// Launches media playback from a persisted `NovelBook` on the shelf, restoring its last chapter and audio offset.
    @MainActor
    init(shelfBook: NovelBook, source: LegadoSource) {
        let chapters = shelfBook.legadoChapters
        let saved = NovelStore.shared.progress[shelfBook.id]
        let startIdx = max(0, min(saved?.chapter ?? 0, max(0, chapters.count - 1)))
        let resumeSec = (saved?.chapter == startIdx) ? (saved?.audioPositionSec ?? 0) : 0
        self.init(
            source: source,
            chapters: chapters,
            startIndex: startIdx,
            book: [
                "cover": shelfBook.coverURL ?? "",
                "name": shelfBook.title,
                "author": shelfBook.author ?? "",
                "bookUrl": shelfBook.bookURL ?? "",
            ],
            shelfBook: shelfBook,
            startPositionSec: resumeSec
        )
    }
}
