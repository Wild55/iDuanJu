import AVFoundation
import AVKit
import MediaPlayer
import Combine
import UIKit

/// True frozen frame (1.0.45): each engine caches the latest decoded frame
/// while playing (AVPlayerItemVideoOutput / MPV screenshot, ~1 fps,
/// downsampled), so seek / pause / reopen / buffering can show the actual
/// paused picture. The old `snapshot(surface)` captured the compositor
/// surface, which is black for AVPlayerLayer/Metal — the black check then
/// discarded it and the view fell back to the episode poster.
@MainActor
protocol FrozenFrameProviding: AnyObject {
    var latestFrozenFrame: UIImage? { get }
    /// Throttled (~1 fps) cache refresh; called from the coordinator tick.
    func refreshFrozenFrameCache()
    /// Best frame available right now (fresh capture if cheap, else cache).
    func captureFrozenFrameNow() -> UIImage?
    func clearFrozenFrameCache()
}

enum FrozenFrameImage {
    static let maxDimension: CGFloat = 960
    /// Downsample for memory: a 4K frame held full-size is ~33 MB.
    static func downsampled(_ image: UIImage) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
    /// Mean-luminance black check over the whole frame (the old 1x1 centre
    /// pixel discarded legitimately dark scenes and accepted black frames
    /// with a bright centre). Threshold is near-zero: only a truly black
    /// capture (compositor/VO failure) is rejected.
    static func isNearBlack(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let w = 16, h = 16
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2])
        }
        return Double(sum) / Double(w * h * 3) < 1.5
    }
}

/// Drives every player in the app (short drama, long video, TVBox 点播 / 直播, video books): one playback core at a time
/// (picked per media, the other one as fallback: see `PlayerEngineSettings.order`), per-episode prepared sources,
/// automatic failover across cores / streams / lines, neighbour preloading, resume and local progress persistence.
@MainActor
final class PlaybackCoordinator: NSObject, @preconcurrency AVPictureInPictureControllerDelegate, ObservableObject {
    /// `.remote`: upstream MP4 played by AVFoundation directly (proxy fallback).
    enum Source { case file(URL), stream(HLSPlayback, String), direct(URL), remote(URL, [String: String]) }

    static func mp4AssetOptions(headers: [String: String] = [:]) -> [String: Any]? {
        var o: [String: Any] = [:]
        if #available(iOS 17.0, *) { o[AVURLAssetOverrideMIMETypeKey] = "video/mp4" }
        if !headers.isEmpty { o["AVURLAssetHTTPHeaderFieldsKey"] = headers }
        return o.isEmpty ? nil : o
    }

    /// AVPlayerItem for a source. Progressive MP4s get an explicit out-of-band MIME type so AVFoundation
    /// never has to guess the container from an extensionless / query-string URL.
    static func makeItem(_ src: Source, stream: HGStream? = nil) -> AVPlayerItem? {
        let item: AVPlayerItem?
        switch src {
        case .file(let u): item = AVPlayerItem(url: u)
        case .direct(let u):
            let mp4 = u.path.hasSuffix(".mp4") || u.path.hasPrefix("/tg/")
            item = AVPlayerItem(asset: AVURLAsset(url: u, options: mp4 ? mp4AssetOptions() : nil))
        case .remote(let u, let headers):
            var o: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            // The MIME override must match the media: forcing "video/mp4" on a playlist made every HLS address fail here.
            let container = MediaContainer.of(u, stream: stream)
            if #available(iOS 17.0, *), let mime = container.mime, container != .hls || MediaContainer.from(url: u) != .hls {
                o[AVURLAssetOverrideMIMETypeKey] = mime
            }
            item = AVPlayerItem(asset: AVURLAsset(url: u, options: o.isEmpty ? nil : o))
        case .stream(let loader, let url):
            item = loader.makeAsset(url: url).map { AVPlayerItem(asset: $0) }
        }
        item?.audioTimePitchAlgorithm = .timeDomain
        return item
    }

    /// A loopback-proxied item that failed gets one retry straight from the CDN (fresh resolve → fresh token).
    static func canBypassProxy(_ src: Source?, stream: HGStream?) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["STV_NO_FALLBACK"] == "1" { return false }
        #endif
        guard case .direct(let u)? = src, LocalHLSProxy.isProxyHost(u.host), let stream else { return false }
        return !stream.url.hasPrefix("tdfile://") && !stream.url.hasPrefix("file://") && LocalHLSProxy.token(of: stream.url) == nil
    }

    /// True when the source points to a local loopback server (`127.0.0.1` / `localhost`).
    static func isLoopback(_ src: Source) -> Bool {
        let host: String? = {
            switch src {
            case .direct(let u), .remote(let u, _): return u.host?.lowercased()
            case .stream(_, let s): return URL(string: s)?.host?.lowercased()
            case .file: return nil
            }
        }()
        return LocalHLSProxy.isProxyHost(host)
    }

    /// User-facing failure text with the AVFoundation code (so a device report pins the cause).
    static func failureText(_ e: Error?) -> String {
        guard let e else { return "播放失败，请重试" }
        if let mpvErr = e as? MPVPlayerEngine.Failure {
            return mpvErr.localizedDescription
        }
        let ns = e as NSError
        let under = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { " / \($0.code)" } ?? ""
        if let plain = plainText(ns) {
            return "\(plain)（\(ns.code)\(under)）"
        }
        if ns.code == 0 && under.isEmpty {
            return ns.localizedDescription
        }
        return "\(ns.localizedDescription)（\(ns.code)\(under)）"
    }

    /// The system's wording follows the device language and is often just "The operation couldn't be completed".
    static func plainText(_ ns: NSError) -> String? {
        let source = ns.domain == NSURLErrorDomain ? ns : (ns.userInfo[NSUnderlyingErrorKey] as? NSError) ?? ns
        switch (source.domain, source.code) {
        case (NSURLErrorDomain, NSURLErrorTimedOut): return "连接超时"
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet): return "没有网络连接"
        case (NSURLErrorDomain, NSURLErrorCannotFindHost), (NSURLErrorDomain, NSURLErrorDNSLookupFailed): return "找不到片源服务器"
        case (NSURLErrorDomain, NSURLErrorCannotConnectToHost), (NSURLErrorDomain, NSURLErrorNetworkConnectionLost): return "片源服务器连接失败"
        case (NSURLErrorDomain, NSURLErrorFileDoesNotExist), ("CoreMediaErrorDomain", -12938): return "片源已失效"
        case (NSURLErrorDomain, NSURLErrorNoPermissionsToReadFile), ("CoreMediaErrorDomain", -12660): return "片源拒绝访问"
        case (NSURLErrorDomain, NSURLErrorCannotOpenFile), (AVFoundationErrorDomain, AVError.Code.fileFormatNotRecognized.rawValue): return "无法打开这个片源"
        case (NSURLErrorDomain, NSURLErrorSecureConnectionFailed), (NSURLErrorDomain, NSURLErrorServerCertificateUntrusted): return "片源证书无效"
        case (NSURLErrorDomain, _): return "网络请求失败"
        case (AVFoundationErrorDomain, AVError.Code.decodeFailed.rawValue), (AVFoundationErrorDomain, AVError.Code.decoderNotFound.rawValue): return "设备无法解码这个片源"
        case (AVFoundationErrorDomain, _): return "系统播放器无法播放这个片源"
        default: return nil
        }
    }

    static let rateSteps: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    let series: HGSeries
    @Published var detail: HGSeriesDetail?
    @Published var current: Int?
    @Published var readyIndex: Int?
    @Published var errors: [Int: String] = [:]
    /// Set when an episode failed on a Cloudflare interstitial (player shows 去验证).
    @Published var verifyTargets: [Int: VerifyTarget] = [:]
    @Published var streams: [Int: [HGStream]] = [:]
    @Published var chosen: [Int: HGStream] = [:]
    /// 4 Hz state: observed only by the views that draw it (see `PlaybackClock`).
    let clock = PlaybackClock()
    let telemetry = PlaybackTelemetry()
    var time: Double { clock.sample.time }
    var duration: Double { clock.sample.duration }
    var castURL: URL? {
        guard let i = current, let src = openedSource ?? prepared[i] else { return nil }
        switch src { case .direct(let u), .remote(let u, _), .file(let u): return u; case .stream: return nil }
    }
    var bufferedUntil: Double { clock.sample.bufferedUntil }
    /// User intent survives buffering, episode replacement and system interruptions.
    @Published var wantsPlayback = true
    @Published var transportPaused = false
    // 1.0.47: paused UI follows user intent, not engine self-pause on empty buffer (transportPaused), which flashed ▶ at first frame.
    var paused: Bool { !wantsPlayback || interrupted || current.flatMap { errors[$0] } != nil }
    /// Active playback rate (persisted across sessions; 1.0 default). Locked rate persists after speed-gesture ends.
    @Published var playbackRate: Double = {
        let saved = UserDefaults.standard.double(forKey: "stv.player.rate")
        return saved > 0 ? PlaybackCoordinator.nearestStep(saved) : 1.0
    }()
    /// Non-nil when user locked a non-1x rate via speed gesture or speed panel.
    @Published var lockedRate: Double? = {
        let saved = UserDefaults.standard.double(forKey: "stv.player.rate")
        let r = saved > 0 ? PlaybackCoordinator.nearestStep(saved) : 1.0
        return r == 1.0 ? nil : r
    }()
    /// 0 = off, -1 = pause after current episode, >0 = countdown minutes.
    @Published var sleepMode: Int = 0
    var sleepTimerTask: Task<Void, Never>?
    var mediaPrefetchTask: Task<Void, Never>?
    var onSleepTriggered: ((String) -> Void)?
    @Published var pipPossible = false
    /// Design v3 chrome: rendered video size, audio / subtitle options, auto-advance.
    @Published var videoSize: CGSize = .zero
    /// Full readout lives in `telemetry.tech`; these two change rarely and drive chrome.
    var tech: PlayerTech? { telemetry.tech }
    @Published var resolutionLabel = ""
    @Published var nativeHDR = false
    @Published var audioOptions: [MediaTrack] = []
    @Published var subtitleOptions: [MediaTrack] = []
    @Published var audioSelected: Int?
    @Published var subtitleSelected: Int?
    /// External subtitles of the current stream (drawn by the host, listed after the embedded tracks).
    var externalSubtitles = ExternalSubtitles()
    var externalSubtitlesDisabled = false
    /// User's subtitle route choice (1.0.57): the menu lists BOTH the
    /// host-drawn external track （外挂） and the embedded/synthesized
    /// legible rendition （内嵌， system-rendered, the only one that can
    /// show in PiP). nil = automatic, which defaults to the external
    /// track; 1.0.66 user asked default embedded, so the initial /
    /// teardown value is .embedded (menu still offers external/off,
    /// no embedded track falls back to external without changing
    /// the preference). PiP then temporarily flips to the
    /// embedded duplicate and back. `.embedded` renders system
    /// subtitles inline too; `.off` silences both routes. Kept across
    /// episode switch / reopen / PiP entry-exit within the session.
    enum SubtitleRoutePreference { case external, embedded, off }
    var subtitleRoutePreference: SubtitleRoutePreference? = .embedded
    /// Language of the track the user picked, so the same language is
    /// re-matched on the next episode instead of track indexes.
    var preferredSubtitleLanguage: String? = nil
    /// Core playing the current episode (the view mounts its surface).
    @Published var engineKind: PlayerEngineKind = .avplayer
    @Published var muted = false
    @Published var autoNext: Bool = UserDefaults.standard.object(forKey: "stv.player.autoNext") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoNext, forKey: "stv.player.autoNext")
            if !autoNext {
                clearQueuedNextItem()
            } else if let cur = current, readyIndex == cur {
                tryEnqueuePreparedNext(after: cur)
            }
        }
    }
    /// 播完连刷推荐: auto-recommend and continue into the next drama after the finale ends.
    @Published var autoNextDrama: Bool = UserDefaults.standard.object(forKey: "stv.player.autoNextDrama") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoNextDrama, forKey: "stv.player.autoNextDrama") }
    }
    /// True once the final episode finished playing with `autoNextDrama` enabled (triggers countdown card).
    @Published var finaleEnded = false
    func clearFinale() { if finaleEnded { finaleEnded = false } }
    let thumbnails = PlayerThumbnailer()
    /// 播放线路 (multi-line titles). `episodes` is the chosen line's list.
    @Published var lineIndex = 0
    var lines: [HGPlayLine] { detail?.lines ?? [] }
    /// `episodes` are live channels (explicitly flagged on `detail` or originating from a `type: "live"` plugin).
    var channelList: Bool { detail?.isLive == true || series.source.isLivePlugin }
    /// 回看: the finished programme being played instead of the live signal.
    @Published var replay: LiveProgram?
    /// Live signal on screen: no timeline, no speed.
    var isLive: Bool { channelList && replay == nil }
    /// Effective playback rate sent to the core: live streams always run at 1.0× without clobbering VOD speed preference.
    var effectiveRate: Double { isLive ? 1.0 : min(playbackRate, engine.maxRate) }
    /// Short non-blocking message (automatic failover); the page shows it as an OSD.
    @Published var notice: String?
    /// 弹幕 address delivered by the source for an episode (TVBox).
    @Published var danmakuURL: [Int: String] = [:]
    /// LAN policy of the stream on screen, for what comes with it.
    var streamLan: Bool? { current.flatMap { chosen[$0]?.lan } }
    #if DEBUG
    /// Screenshot hook: frozen drag fraction (STV_SCRUB_DEMO), shared by whichever bar instance is on screen.
    @Published var scrubDemo: Double?
    #endif
    var lastTech = Date.distantPast
    var prefetchTokens: [Int: String] = [:] {
        didSet {
            // Adopt the previous route's segment cache into the new route
            // (1.0.48): a reopen after long background used to delete every
            // buffered segment and re-download cold.
            for (i, tok) in prefetchTokens {
                if let orphan = orphanCacheTokens[i], orphan != tok {
                    orphanCacheTokens[i] = nil
                    LocalHLSProxy.shared.adoptCache(from: orphan, to: tok)
                }
            }
        }
    }
    /// Released route tokens whose segment cache awaits adoption by the
    /// replacement route for the same episode.
    var orphanCacheTokens: [Int: String] = [:]
    /// Episodes whose proxied playback failed once → played straight from the CDN.
    var bypassProxy: Set<Int> = []
    var lastPrefetchPoll = Date.distantPast

    let av: AVPlayerEngine
    var mpvInstance: MPVPlayerEngine?
    var mpvInitAttempted = false
    var mpv: MPVPlayerEngine? {
        if !mpvInitAttempted {
            mpvInitAttempted = true
            do { mpvInstance = try MPVPlayerEngine() } catch {
                #if DEBUG
                NSLog("%@", "[STV] MPVKit unavailable: \(error)")
                #endif
            }
        }
        return mpvInstance
    }
    var engine: PlayerEngine
    /// What has already been tried for an episode. Reset when the user picks something by hand.
    struct Attempts {
        var engines: Set<PlayerEngineKind> = []
        var streams: Set<String> = []
        var lines: Set<Int> = []
        var switches = 0
        /// Every failure counts, so a source that plays a frame and dies again cannot loop between cores forever.
        var failures = 0
        /// Fresh-address refreshes per position bucket (10 s): a dead token gets a
        /// re-resolve, but the same spot may not loop refreshing forever (1.0.42).
        var addressRefreshes: [Int: Int] = [:]
        /// Same-token stall reopens per position bucket (1.0.45): a stall
        /// first reopens on the same proxy token/cache; only auth failure
        /// or zero target bytes may refresh the address (deleting cache).
        var sameTokenReopens: [Int: Int] = [:]
        /// Connection-lost (-1004/-1005 and the MPV equivalent) retries per
        /// position bucket (1.0.50). Independent of `failures`: a seek whose
        /// connection drops and recovers must not spend the generic
        /// maxFailures budget, which only steady 60 s playback refunded —
        /// a few fast-forwards exhausted it and popped the retry card.
        /// Cleared once playback demonstrably progresses again (Controls tick).
        var connectionLostRetries: [Int: Int] = [:]
    }
    static let maxFailures = 6
    var attempts: [Int: Attempts] = [:]
    static let maxAutoSwitches = 3
    /// Container found by reading the first bytes of an address that does not say what it is.
    var probed: [String: MediaContainer] = [:]
    var openedSource: Source?
    var openedContainer: MediaContainer = .unknown
    var watchdog: Task<Void, Never>?
    /// Seek watchdog: re-armed on every seek, renews while bytes keep arriving.
    var seekWatchdog: Task<Void, Never>?
    /// Pending connection-lost auto-retry (1.0.50 backoff). Single owner:
    /// any activate() (manual select/retry/quality, another failover) or
    /// teardown cancels it, and a duplicate failure for the same incident
    /// while it is pending does not spend another retry.
    var connectionLostRetryTask: Task<Void, Never>?
    var connectionLostRetryIndex: Int?
    /// True once the current item has actually rendered a frame or begun advancing playback
    /// (not merely loaded playlist metadata / duration).
    @Published var hasFirstFrame = false
    var startPosition = 0.0
    /// Position to keep when the same episode is reopened from another 线路.
    var carryPosition: (index: Int, seconds: Double)?
    /// When the streams of an episode were resolved: addresses of dynamic sources expire.
    var resolvedAt: [Int: Date] = [:]
    static let addressLifetime: TimeInterval = 180
    /// When the current episode was opened (automatic retries not counted).
    var openedAt = Date.distantPast
    /// Stream to pick again after a fresh resolve.
    var wanted: [Int: String] = [:]
    /// Seconds played without a stall since the item opened.
    var steady = 0.0
    /// Consecutive seconds where audio/clock kept advancing while the inline video surface reported unhealthy (black screen).
    var blackScreenSeconds = 0.0
    var surfaceRecoveryAttempted = false
    /// Frozen-picture watchdog (1.0.52c): armed on foreground return.
    /// Clock/subtitles advancing while the decoded-frame sample does not
    /// change means the surface/VO died in background — health checks
    /// only see isReadyForDisplay/vid level, never frame progress.
    var surfaceWatchUntil = 0.0
    var frozenSampleHash: Int?
    var frozenSampleAt = 0.0
    var frozenClockAtSample = 0.0
    var frozenRecoveries = 0
    /// Where a file stopped long before its end.
    var earlyEnd: (index: Int, at: Double)?
    var nextPrepared = false
    /// A seek in flight: ticks keep showing the target until the core settles there, so the knob never snaps back to 0.
    var seekHold: (target: Double, until: CFTimeInterval, hardUntil: CFTimeInterval)?
    /// Seek landing picture pending (1.0.74): while set, the stall
    /// frozen-frame overlay must not re-arm with the pre-seek frame —
    /// that covered the landing frame in-app (PiP, which has no
    /// overlay, followed the seek fine). Cleared once the clock is at
    /// the target and not waiting.
    var seekPictureTarget: Double?
    var seekPreviewUntil: CFTimeInterval = 0
    @Published var diagText: String = ""
    /// Seek loop: a newer seek supersedes (cancels) the in-flight one so the
    /// latest target is issued immediately, not after the old seek completes.
    var seekTask: Task<Void, Never>?
    var seekTaskID: UUID?
    /// Seconds the engine has sat stopped while playback is wanted (1.0.46
    /// auto-resume debounce in tick()).
    var autoResumeStoppedSeconds = 0.0
    var pendingSeekTarget: Double?
    /// Target of the seek currently in flight (1.0.91 latest-wins:
    /// a newer target only replaces pendingSeekTarget, unless it is
    /// >60 s away, when the in-flight seek is cancelled outright).
    var inFlightSeekTarget: Double?
    /// Debounced ±10 s seek accumulation (1.0.89); stored here, not in the Controls extension.
    var pendingSeekBy: Double = 0
    var pendingSeekTask: Task<Void, Never>?
    /// 1.0.90 gesture seek merging: base captured at first tap and
    /// last target actually issued (intermediate seek past 15 s).
    var pendingSeekBase: Double?
    var lastIssuedSeekTarget: Double?
    /// Debounced scrub warm-up (1.0.43): drag target segment pre-download.
    var scrubWarmTask: Task<Void, Never>?
    var pipIdentity: ObjectIdentifier?
    var timer: Timer?
    var sharedCommandsRegistered = false
    /// Aspect fill (view toggle) applied to whichever core is mounted.
    var fill = false { didSet { engine.fill = fill } }
    /// Current playhead of the active core (danmaku clock).
    /// The core's clock only moves ~5×/s (Aether publishes at ~10 Hz), so drawing straight from it makes
    /// scrolling comments step. Between core ticks this extrapolates with wall time at the playback rate;
    /// a jump (seek, stall, new episode) re-anchors immediately, small drift is pulled in gently.
    var playhead: Double {
        let raw = engine.currentTime, now = CACurrentMediaTime()
        if let hold = seekHold {
            let inFlight = seekTask != nil || pendingSeekTarget != nil || engine.isSeeking || engine.isWaiting
            // No hard-expiry snap-back while the engine is still seeking/waiting (see tick()).
            if inFlight || (now <= hold.until && abs(raw - hold.target) >= 1.5) {
                clockAnchor = (hold.target, now, raw)
                return hold.target
            }
        }
        let stalled = paused || waitingForMedia || !hasFirstFrame || readyIndex == nil || engine.isWaiting || engine.isPaused
        let rate = stalled ? 0 : effectiveRate
        guard let a = clockAnchor else { clockAnchor = (raw, now, raw); return raw }
        if raw != a.raw {
            var est = a.time + (now - a.at) * rate
            // New core sample: snap if far off, otherwise ease towards it so motion stays continuous.
            if abs(raw - est) > 0.35 { est = raw } else { est += (raw - est) * 0.25 }
            clockAnchor = (est, now, raw)
            return est
        }
        if rate == 0 {
            clockAnchor = (a.time, now, raw)
            return a.time
        }
        // Hold gentle lead <= +0.35s while awaiting the next core sample instead of snapping back on a 0.6s sawtooth.
        return min(raw + 0.35, a.time + (now - a.at) * rate)
    }
    var clockAnchor: (time: Double, at: CFTimeInterval, raw: Double)?
    var prepared: [Int: Source] = [:]
    var tasks: [Int: Task<Source, Error>] = [:]
    var observer: Any?
    var endObserver: NSObjectProtocol?
    var teardownCompleted = false
    /// 1.0.75: leaving the player page while PiP is up (back to detail)
    /// must keep PiP playing normally instead of tearing the engine down
    /// under the live window (grey spinner). The coordinator is retained
    /// here until PiP stops, then teardown runs for real.
    static var retainedForPiP: PlaybackCoordinator?
    var teardownDeferredForPiP = false
    /// 1.0.92 owner epoch: every delayed teardown carries the epoch
    /// at schedule time; reclaim/restore bumps it, so a stale timer
    /// can never kill a coordinator a page has taken over again
    /// (repeated PiP restore froze the app).
    private(set) var ownerEpoch = 0
    /// 1.0.93 ownership identity + restore window: epoch only says
    /// a teardown is old, not that nobody holds the coordinator.
    private(set) var ownerID = UUID()
    private(set) var restoreHeld = false
    var restoreHoldTask: Task<Void, Never>?
    /// 1.0.93 Now Playing single timeline anchor (wall, position).
    var npAnchor: (wall: CFTimeInterval, position: Double)?
    var npAnchorFrozen = false
    var remoteSkipCounter = 0
    var artworkImage: UIImage?
    var artworkURLString = ""
    /// 1.0.93 cast bridge: view installs while DLNA casting so
    /// lock-screen commands drive the TV, not the phone.
    struct CastRemote {
        var isCasting: () -> Bool
        var isPaused: () -> Bool
        var position: () -> Double
        var play: () -> Void
        var pause: () -> Void
        var seekBy: (Double) -> Void
        var seekTo: (Double) -> Void
        var next: () -> Void
        var previous: () -> Void
        var hasNext: () -> Bool
        var hasPrevious: () -> Bool
    }
    var castRemote: CastRemote?
    var castActive: Bool { castRemote?.isCasting() == true }
    /// 1.0.92 remote (lock-screen/headset) logical seek target:
    /// accumulates ±10 taps, never falls back to the lagging engine
    /// clock while a seek is in flight or within the settle grace.
    var remoteLogicalTarget: Double?
    var remoteLogicalSettleUntil: CFTimeInterval = 0
    var lastSave = Date.distantPast
    var activation = UUID()
    var pip: AVPictureInPictureController?
    var pipObservation: NSKeyValueObservation?
    var itemObservation: NSKeyValueObservation?
    var statusObservation: NSKeyValueObservation?
    @Published var waitingForMedia = false
    var audioObservers: [NSObjectProtocol] = []
    @Published var pipActive = false
    @Published var pipError: String?
    @Published var restoringPiP = false
    /// Short post-PiP-stop grace window so a late AVKit `rate = 0` notification right after restore cannot pause playback.
    var pipRestoreGraceUntil: Date = .distantPast
    /// True if `didEnterBackground()` auto-paused before an automatic PiP start callback arrived.
    var pausedByBackground = false
    var backgrounded = false
    @Published var interrupted = false
    var recoverInterruptedTransport = false
    var audioSessionActive = false
    /// Active coordinators currently owning the shared `AVAudioSession` so an exiting player's `onDisappear`
    /// teardown cannot deactivate the session out from under a newly mounted player.
    static var activeAudioOwners: Set<ObjectIdentifier> = []
    var continuePiP = false
    var lastPiPProxyProbeAt: Double = 0
    /// System-truth PiP liveness (1.0.63): our flags can lag AVKit
    /// (willStart/didStart missed or delayed, window stopped by the
    /// system during a reopen), so every handover decision reads this
    /// instead of pipActive alone.
    var pipBusy: Bool { pipActive || continuePiP || pip?.isPictureInPictureActive == true }
    /// Start attempts of the running PiP restart loop (1.0.63), stored
    /// so failedToStart can reset the budget instead of the loop
    /// silently exhausting it on rejected starts.
    var pipRestartStartAttempts = 0
    /// Terminal error reached while PiP was up (1.0.63): the last-frame
    /// item stays paused in the window and the error card is only
    /// revealed on return to the app.
    var pendingPiPError: (index: Int, message: String)?
    /// Experiment 1.0.65 (E1, diagnostic): episode whose failure was
    /// held instead of reopened while PiP was up. Reopened on return
    /// to the app; nil in normal operation.
    var pipHeldFailureIndex: Int?
    /// Position captured when the failure was held (1.0.66): the
    /// failed item's clock falls to 0, so recomputing on foreground
    /// return restarted from the beginning.
    var pipHeldFailurePosition: Double = 0
    /// Bounded retry loop that restarts PiP after a reopen killed the window (1.0.57).
    var pipRestartTask: Task<Void, Never>?
    var pipRestartGeneration = 0
    /// Deferred background policy while automatic PiP may still be starting (1.0.57).
    /// Upstream 1.0.39 (#163) names this the background PiP grace task; Fork keeps its
    /// longer 1.2 s window (upstream 450 ms) — device-proven against the auto-PiP race.
    var backgroundPiPGraceTask: Task<Void, Never>?
    var backgroundPiPGraceDuration: Duration = .milliseconds(1200)
    /// PiP pause disambiguation (1.0.58): AVKit's ±10 / scrub seek can
    /// drop AVPlayer.rate to 0 mid-seek, which the transport observer
    /// reports exactly like the PiP pause button. Applying it at once
    /// flipped wantsPlayback off and stopped prefetch, so the seek
    /// landed paused and never resumed. The pause is confirmed after a
    /// short window instead: a position jump in the window means it was
    /// a seek, no jump means the user really paused.
    /// Seek-echo grace (1.0.59): AVKit's PiP ±10 / scrub seek sets rate 0
    /// at seek start AND can report rate 0 again at seek completion,
    /// after the coordinator/adopted seekHold has already cleared on
    /// landing. A rate-0 report inside this window is that echo, not
    /// the pause button, and must never flip wantsPlayback — the flip
    /// also paused prefetch and cleared continuePiP, so the landed
    /// seek stayed paused forever and a buffering seek lost every
    /// recovery path until the system took the window away.
    var pipSeekEchoGraceUntil: CFTimeInterval = 0
    /// When a PiP rate-0 report was applied as the pause button
    /// (1.0.65): the transport observer only forwards explicit
    /// setRateCalled, so a stall self-pause never reports here and
    /// buffering/waiting is NOT seek evidence — the pause applies at
    /// once, buffer empty or not (user rejected pause-ignored).
    /// The one ambiguity left is a cold AVKit seek whose rate-0
    /// arrives before the clock jumps: if an external-seek jump is
    /// adopted within 6 s of this stamp, it was that seek and
    /// adoptExternalSeek restores wanted playback. No jump, the
    /// pause stands. Cleared by any explicit setPaused.
    var pipRate0PauseAt: CFTimeInterval = 0
    /// Last external (AVKit direct) seek adopted by the tick detector,
    /// for de-duplicating a remote skip/scrub command for the SAME tap
    /// arriving after the direct seek already moved the clock (1.0.59):
    /// without this the handler seeked a second ±10 from the adopted
    /// target. Direction is the signed clock jump.
    var lastAdoptedExternalSeek: (target: Double, direction: Double, at: CFTimeInterval)?
    /// Background assertion held while PiP playback is wanted but not
    /// actually playing (1.0.60): PiP runs backgrounded, and once a
    /// seek drops rate to 0 / the buffer empties, no audio is rendering,
    /// so iOS may suspend the app within seconds — freezing the tick
    /// timer, the pause-confirmation polling and the in-process
    /// LocalHLSProxy segment feed all at once. That is the one state
    /// every 1.0.57-1.0.59 recovery path depended on running: the seek
    /// landed paused forever, or buffered with a dead proxy until the
    /// system removed the window. The lease keeps the process runnable
    /// through the seek/stall until playback is actually advancing
    /// again (released in tick / setPaused(true) / teardown).
    var pipSeekLease: PlaybackBackgroundLease?
    /// Last time a PiP rate-0 report was auto-resumed instead of read
    /// as the pause button (1.0.61). A second rate-0 report shortly
    /// after an auto-resume is the user re-pausing and IS honoured —
    /// see schedulePiPPauseConfirm for the trade-off.
    var pipLastAutoResumeAt: CFTimeInterval = 0
    /// Ring of recent PiP seek events (1.0.61 diagnostic): rate-0
    /// reports, adoptions, confirm outcomes, auto-resumes. Surfaced
    /// as an OSD when returning from PiP so a screenshot can settle
    /// which path a failed seek took, instead of another guess.
    var pipSeekEvents: [String] = []
    var pipDiagLoaded = false
    var pipStallLogged = false
    var pipSuppressHandoverPreset = false
    var pipLastPokeAt: CFTimeInterval = 0
    var pipLeaseRenewTask: Task<Void, Never>?
    func logPiPSeek(_ event: String) {
        // 1.0.67: no OSD popup on return (user rejected it). Ring
        // widened to 64 and persisted so a disappearance event is
        // not evicted by the restore cycle (4 events x2 filled the
        // old 8-line OSD exactly) and survives relaunch for later
        // retrieval from defaults key stv.pipDiagLog.
        if !pipDiagLoaded {
            pipDiagLoaded = true
            pipSeekEvents = UserDefaults.standard.stringArray(forKey: "stv.pipDiagLog") ?? []
        }
        let stamp = String(format: "%.1f", engine.currentTime)
        pipSeekEvents.append("\(event)@\(stamp)")
        if pipSeekEvents.count > 64 { pipSeekEvents.removeFirst(pipSeekEvents.count - 64) }
        UserDefaults.standard.set(pipSeekEvents, forKey: "stv.pipDiagLog")
        NSLog("%@", "[STV] pip-seek \(event) t=\(stamp) wants=\(wantsPlayback)")
    }
    /// Episode index sampled by the previous tick, so an external-seek
    /// clock jump is never read across an episode change (1.0.58).
    var lastTickReadyIndex: Int?
    let suppliedEngine: PlayerEngine?
    let sourceResolver: ((Int) async throws -> Source)?
    var lastAdvanceWasAuto = false
    enum EpisodeTransitionKind: Equatable {
        case initial
        case manual
        case seamlessAuto
    }
    /// Monotonic counter incremented on every episode change so DanmakuStageView distinguishes
    /// seamless auto-advance (`ep N -> ep N+1`) from manual swipe / jump.
    @Published var transitionSequence: Int = 0
    var lastTransitionKind: EpisodeTransitionKind = .initial
    /// Duration (seconds) of the episode that just completed before a seamless auto-advance.
    var previousEpisodeDuration: Double = 0
    var splitBrainPlayTicks = 0
    var lastExplicitPauseAt: CFTimeInterval = 0
    var queuedNextIndex: Int?
    var queuedNextSource: Source?
    var queuedNextContainer: MediaContainer = .unknown
    @Published var heldFrame: (image: UIImage, index: Int)?
    /// Last known-good decoded frame of the opened episode (1.0.52b),
    /// refreshed while playing and NEVER cleared by a seek: capture after
    /// a seek/stall is often empty (engine cache cleared on seek, async
    /// screenshot, no new pixel buffer while buffering), and with no
    /// fallback the buffering overlay had nothing to show but black.
    /// Only ever shown while waiting/recovering, so it cannot jump the
    /// picture back once live playback resumes.
    var lastGoodFrame: (image: UIImage, index: Int)?
    /// Consecutive ticks of stable playing (clock advancing, not waiting):
    /// held/recovering clear only after this, not on one transient
    /// !waiting sample mid-stall (1.0.52b black-buffering leak).
    var stablePlayingTicks = 0
    var lastTickTime: Double = -1
    /// Same episode being reopened after a seek stall / failover: the view keeps
    /// the last frame plus a buffering spinner instead of the episode-load screen.
    @Published var recoveringIndex: Int?
    /// Episode most recently opened by activate(); a reopen of this same index
    /// is a recovery (keep frame + buffering), never an episode load.
    var openedIndex: Int?
    /// Freeze the current picture for episode `i` from the engine's decoded
    /// frame cache (never the compositor surface snapshot, 1.0.45).
    func freezeFrame(for i: Int, recovering: Bool = true) {
        if let img = (engine as? FrozenFrameProviding)?.captureFrozenFrameNow() {
            heldFrame = (img, i)
            lastGoodFrame = (img, i)
        } else if heldFrame?.index != i, let last = lastGoodFrame, last.index == i {
            // Capture empty (seek cleared the engine cache / async capture
            // not landed): fall back to the last good frame of this episode
            // instead of buffering over black (1.0.52b).
            heldFrame = last
        }
        stablePlayingTicks = 0
        // Ordinary seek (1.0.52): do not mark recovering — that made the
        // pre-seek frame cover the live picture unconditionally until the
        // next tick, so every fast-forward looked like it jumped back.
        // The overlay still shows while genuinely waiting.
        if recovering { recoveringIndex = i }
    }
    var backgroundedAt: Date?
    var midStallSeconds = 0.0
    /// Total mid-playback waiting this episode segment, byte progress or not:
    /// the absolute cap behind the byte-renewed stall watchdog (1.0.45).
    var midStallTotalSeconds = 0.0
    var midStallSample: (bytes: Int, bufferedUntil: Double, time: Double)?
    var frozenClockSeconds = 0.0
    var frozenClockPos = -1.0
    var explicitPlayAt = 0.0
    @Published var firstFrames: [Int: UIImage] = [:]

    init(series: HGSeries, engine: PlayerEngine? = nil, resolve: ((Int) async throws -> Source)? = nil) {
        self.series = series
        self.suppliedEngine = engine
        self.sourceResolver = resolve
        let a = AVPlayerEngine()
        self.av = a
        if let engine {
            self.engine = engine
            self.engineKind = engine.kind
        } else if PlayerEngineSettings.preferred == .mpv, let m = try? MPVPlayerEngine() {
            self.mpvInitAttempted = true
            self.mpvInstance = m
            self.engine = m
            self.engineKind = .mpv
        } else {
            self.engine = a
            self.engineKind = .avplayer
        }
        super.init()
    }

    func start() {
        guard observer == nil else { return }
        // A new player supersedes a PiP-retained coordinator from a
        // previous page: stop the old one so two streams never play.
        if let retained = Self.retainedForPiP, retained !== self {
            retained.teardown(force: true)
        }
        teardownCompleted = false
        // Do not create MPNowPlayingSession for AVPlayer: on iOS 16.1 its deallocation leaves
        // a stale KVO observance on the player, which can trap in AVPlayer's later rate callback.
        // Shared remote commands and MPNowPlayingInfoCenter.default() serve both engines.
        #if DEBUG
        // UI tests: an interruption that never ends (STV_FAKE_INTERRUPT=<seconds after start>).
        if let s = ProcessInfo.processInfo.environment["STV_FAKE_INTERRUPT"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in
                self?.engine.pause()
                NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            }
        }
        #endif
        let center = NotificationCenter.default
        audioObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.handleInterruption(note) }
        })
        audioObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.pipBusy, self.wantsPlayback { self.logPiPSeek("route=keep") } else { self.setPaused(true) }
                }
            }
        })
        audioObservers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.audioSessionActive = false }
        })
        bindTransportRequests(engine)
        observer = NSObject()
        startTimer()
        registerSharedCommands()
    }

    func startTimer() {
        guard !teardownCompleted, timer == nil else { return }
        // One clock for both cores (AVPlayer periodic observers do not exist on MPV).
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func pauseTimer() {
        timer?.invalidate()
        timer = nil
    }

    func setPrefetchPaused(_ paused: Bool) {
        for tok in prefetchTokens.values {
            LocalHLSProxy.shared.setPaused(tok, paused)
        }
    }

    /// Lock-screen / headset commands for either playback core.
    func registerSharedCommands() {
        guard !sharedCommandsRegistered else { return }
        sharedCommandsRegistered = true
        let c = MPRemoteCommandCenter.shared()
        // 1.0.93: remove before add — a re-register after teardown
        // must never stack handlers (one tap, multiple seeks).
        [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand,
         c.skipForwardCommand, c.skipBackwardCommand,
         c.changePlaybackPositionCommand,
         c.nextTrackCommand, c.previousTrackCommand].forEach { $0.removeTarget(self) }
        c.playCommand.addTarget(self, action: #selector(remotePlay))
        c.pauseCommand.addTarget(self, action: #selector(remotePause))
        c.togglePlayPauseCommand.addTarget(self, action: #selector(remoteToggle))
        // Skip / scrub commands (1.0.58): lock-screen, headset and (where
        // AVKit routes them here) PiP ±10 + progress-bar seeks must land
        // in the coordinator seek path — seekHold, urgent target-segment
        // prefetch, seek watchdog and the post-seek play re-assert —
        // instead of seeking AVPlayer directly with none of that. Seeks
        // AVKit still issues straight to the player are adopted by the
        // tick jump detector / pause confirmation in Controls.
        // Skip / scrub stay registered (1.0.62, user rejected losing
        // lock-screen ±10): lock screen / headset have no other seek
        // route. While PiP is active AVKit seeks AVPlayer directly,
        // so the commands are disabled then (see
        // updateRemoteSkipCommandsEnabled) to avoid a second
        // coordinator seek cancelling the target segment download.
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.addTarget(self, action: #selector(remoteSkipForward))
        c.skipBackwardCommand.addTarget(self, action: #selector(remoteSkipBackward))
        c.changePlaybackPositionCommand.addTarget(self, action: #selector(remoteChangePosition))
        c.nextTrackCommand.addTarget(self, action: #selector(remoteNextTrack))
        c.previousTrackCommand.addTarget(self, action: #selector(remotePreviousTrack))
        logPiPSeek("remote register skipInterval fwd=\(c.skipForwardCommand.preferredIntervals) back=\(c.skipBackwardCommand.preferredIntervals)")
        updateRemoteSkipCommandsEnabled()
    }

    /// Remote skip/scrub are enabled only while PiP is not active
    /// (1.0.62): PiP ±10/scrub are AVKit-direct seeks adopted by the
    /// tick detector, and a parallel remote-command seek could
    /// double-seek. Lock screen / headset (PiP inactive) keep ±10
    /// and scrub through the coordinator seek path. Called at every
    /// PiP state change so the disabled state never sticks.
    func updateRemoteSkipCommandsEnabled() {
        guard sharedCommandsRegistered else { return }
        // 1.0.93: never disable during restore window (that also
        // killed lock-screen ±10 after restore).
        let pipBusy = !restoreHeld && (pipActive || continuePiP || pip?.isPictureInPictureActive == true)
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.isEnabled = true
        c.pauseCommand.isEnabled = true
        c.togglePlayPauseCommand.isEnabled = true
        c.skipForwardCommand.isEnabled = !pipBusy
        c.skipBackwardCommand.isEnabled = !pipBusy
        c.changePlaybackPositionCommand.isEnabled = !pipBusy
        // next/previous only while casting (music owns them otherwise).
        c.nextTrackCommand.isEnabled = castActive && (castRemote?.hasNext() ?? false)
        c.previousTrackCommand.isEnabled = castActive && (castRemote?.hasPrevious() ?? false)
    }

    /// 1.0.93 single-timeline elapsed: anchor advances at rate,
    /// seek in flight freezes it, calibration slew-limits toward
    /// the real clock and never pulls back.
    func nowPlayingElapsed() -> Double {
        let now = CACurrentMediaTime()
        let cast = castActive
        let pausedNow = cast ? (castRemote?.isPaused() ?? true) : (engine.isPaused || !wantsPlayback)
        let rate = pausedNow ? 0.0 : effectiveRate
        guard let a = npAnchor else {
            let p = cast ? (castRemote?.position() ?? 0) : engine.currentTime
            npAnchor = (now, p); return p
        }
        var pos = a.position + (npAnchorFrozen ? 0 : (now - a.wall) * rate)
        if !npAnchorFrozen {
            let real = cast ? (castRemote?.position() ?? pos) : engine.currentTime
            let drift = real - pos
            if drift > 0.4 {
                // Behind: slew 1.0-1.5x worth per publish tick, cap step.
                pos += min(drift, drift > 3 ? 0.5 : 0.15)
            }
            // Ahead (drift<0): wait, never pull back.
            npAnchor = (now, pos)
        }
        return max(0, pos)
    }
    func anchorNowPlaying(to position: Double, freeze: Bool = false) {
        npAnchor = (CACurrentMediaTime(), max(0, position))
        npAnchorFrozen = freeze
    }
    func loadArtworkIfNeeded() {
        let urlStr = detail?.cover ?? series.cover
        guard !urlStr.isEmpty, urlStr != artworkURLString, let url = URL(string: urlStr) else { return }
        artworkURLString = urlStr
        Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let img = UIImage(data: data) else { return }
            await MainActor.run { self?.artworkImage = img; self?.publishNowPlaying() }
        }
    }

    func publishNowPlaying() {
        guard AppAudioArbiter.shared.canClearNowPlaying(for: .video), let i = readyIndex, episodes.indices.contains(i) else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: isLive ? episodes[i].title : (detail?.title ?? series.title),
            MPMediaItemPropertyAlbumTitle: isLive ? series.source.label : (series.source.isLongVideo ? series.source.label : "第\(episodes[i].ep)集"),
            // Actual engine state, not intent (1.0.62): reporting
            // rate=1 while the player sat paused/waiting in PiP
            // made system surfaces disagree with the window.
            // Lock-screen seek (1.0.64): while a coordinator seek is
            // in flight and playback is wanted, report intent, not
            // the transient self-pause at the landing — the actual
            // state pinned a pause icon on the lock screen for up
            // to the 2 s publish throttle. PiP keeps actual state.
            MPNowPlayingInfoPropertyPlaybackRate: castActive ? ((castRemote?.isPaused() ?? true) ? 0.0 : effectiveRate) : ((wantsPlayback && seekHold != nil && !pipBusy) ? effectiveRate : (engine.isPaused ? 0.0 : effectiveRate)),
        ]
        loadArtworkIfNeeded()
        if let img = artworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().playbackState =
            castActive ? ((castRemote?.isPaused() ?? true) ? .paused : .playing) : ((wantsPlayback && seekHold != nil && !pipBusy) ? .playing : (engine.isPaused ? .paused : (engine.isWaiting ? .interrupted : .playing)))
        if isLive {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        } else {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            // 1.0.93: single anchor timeline (see nowPlayingElapsed).
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = nowPlayingElapsed()
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func activateAudioSession(force: Bool = false) {
        Self.activeAudioOwners.insert(ObjectIdentifier(self))
        AppAudioArbiter.shared.videoHooks = AppAudioArbiter.VideoHooks(pauseForMusicTakeover: { [weak self] in
            self?.setPaused(true)
        })
        AppAudioArbiter.shared.claim(.video)
        guard force || !audioSessionActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            audioSessionActive = true
        } catch {
            // Best-effort; playback still works without background continuity.
        }
    }

    /// Player page is back on screen for a PiP-retained coordinator.
    func reclaimFromPiPRetention() {
        bumpOwner("reclaim")
        teardownDeferredForPiP = false
        if Self.retainedForPiP === self { Self.retainedForPiP = nil }
        registerSharedCommands()
        updateRemoteSkipCommandsEnabled()
    }

    func bumpOwner(_ reason: String) {
        ownerEpoch &+= 1
        ownerID = UUID()
        logPiPSeek("owner bump \(ownerEpoch) \(reason)")
    }
    func beginRestoreHold(_ reason: String) {
        restoreHeld = true
        restoreHoldTask?.cancel()
        logPiPSeek("restoreHold begin \(reason)")
        restoreHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.restoreHeld else { return }
            if self.engine.hasRenderedFrame {
                self.endRestoreHold("firstFrame-late")
            } else {
                self.logPiPSeek("restoreTimeout layer not bound")
                self.endRestoreHold("timeout")
            }
        }
    }
    func endRestoreHold(_ reason: String) {
        guard restoreHeld else { return }
        restoreHeld = false
        restoreHoldTask?.cancel(); restoreHoldTask = nil
        logPiPSeek("restoreHold end \(reason)")
        updateRemoteSkipCommandsEnabled()
    }
    /// 1.0.93 ownership gate: nil = may teardown, else veto reason.
    func mayTeardown(capturedOwner: UUID? = nil) -> String? {
        if PiPRestoreCenter.shared.pending === self { return "pending" }
        if PiPRestoreCenter.shared.presented === self { return "presented" }
        if restoreHeld { return "restoreHold" }
        if let capturedOwner, capturedOwner != ownerID { return "ownerMoved" }
        return nil
    }

    /// Only route for delayed teardown (1.0.92): if ownership moved
    /// (reclaim/restore) since scheduling, the teardown is stale.
    func scheduleTeardown(_ reason: String, after: TimeInterval = 0.45, force: Bool = false) {
        // Judge at schedule AND after sleep (1.0.93): state changes
        // inside the delay; judging only at queue time judged nothing.
        if let veto = mayTeardown() {
            logPiPSeek("teardown veto \(reason) reason=\(veto) epoch=\(ownerEpoch)")
            return
        }
        let token = ownerEpoch
        let captured = ownerID
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            guard token == self.ownerEpoch else {
                self.logPiPSeek("teardown stale \(reason) epoch=\(token)/\(self.ownerEpoch)")
                return
            }
            if let veto = self.mayTeardown(capturedOwner: captured) {
                self.logPiPSeek("teardown veto-late \(reason) reason=\(veto)")
                return
            }
            self.logPiPSeek("teardown exec \(reason) epoch=\(self.ownerEpoch)")
            self.teardown(force: force)
        }
    }

    /// 1.0.92 restore consistency, one diag line (nine checks).
    func checkRestoreConsistency() {
        logPiPSeek("restoreCheck pipActive=\(pipActive) pipDelegateNil=\(pip?.delegate == nil) deferred=\(teardownDeferredForPiP) retainedNil=\(Self.retainedForPiP == nil) current=\(current ?? -1) ready=\(readyIndex ?? -1) commands=\(sharedCommandsRegistered) restoring=\(restoringPiP) observer=\(observer != nil) epoch=\(ownerEpoch) restoreHeld=\(restoreHeld) presentedSelf=\(PiPRestoreCenter.shared.presented === self) castTokens=\(prefetchTokens.count)")
    }

    func teardown(force: Bool = false) {
        guard !teardownCompleted else { return }
        // 1.0.93: direct teardown also passes the ownership gate;
        // force only bypasses the PiP-active deferral below, never
        // a live restore/presented holder. Close-tap path clears
        // restoreHeld first (handlePiPDidStop non-restoring).
        if let veto = mayTeardown() {
            logPiPSeek("teardown veto-direct reason=\(veto)")
            if !force { teardownDeferredForPiP = true; Self.retainedForPiP = self; save(force: true) }
            return
        }
        if !force, pip?.isPictureInPictureActive == true || pipActive || continuePiP {
            teardownDeferredForPiP = true
            Self.retainedForPiP = self
            save(force: true)
            return
        }
        teardownDeferredForPiP = false
        if Self.retainedForPiP === self { Self.retainedForPiP = nil }
        teardownCompleted = true
        activation = UUID()
        seekTask?.cancel()
        seekTask = nil
        seekTaskID = nil
        pendingSeekTarget = nil
        remoteLogicalTarget = nil
        castRemote = nil
        npAnchor = nil; npAnchorFrozen = false
        scrubWarmTask?.cancel()
        scrubWarmTask = nil
        watchdog?.cancel()
        watchdog = nil
        seekWatchdog?.cancel()
        seekWatchdog = nil
        connectionLostRetryTask?.cancel()
        connectionLostRetryTask = nil
        connectionLostRetryIndex = nil
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        mediaPrefetchTask?.cancel()
        mediaPrefetchTask = nil
        pipRestartTask?.cancel()
        pipRestartTask = nil
        backgroundPiPGraceTask?.cancel()
        backgroundPiPGraceTask = nil
        pipSeekEchoGraceUntil = 0
        pipRate0PauseAt = 0
        lastAdoptedExternalSeek = nil
        pipLeaseRenewTask?.cancel()
        pipLeaseRenewTask = nil
        pipSeekLease?.end()
        pipSeekLease = nil
        sleepMode = 0
        onSleepTriggered = nil
        save(force: true)
        pip?.delegate = nil
        pipObservation = nil
        statusObservation = nil
        itemObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        audioObservers.forEach(NotificationCenter.default.removeObserver)
        audioObservers.removeAll()
        timer?.invalidate(); timer = nil
        observer = nil
        engine.onPlaybackRequested = nil
        engine.onSeamlessAdvance = nil
        clearQueuedNextItem()
        suppliedEngine?.stop()
        av.stop()
        mpvInstance?.shutdown()
        mpvInstance = nil
        if sharedCommandsRegistered {
            let c = MPRemoteCommandCenter.shared()
            [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand,
             c.skipForwardCommand, c.skipBackwardCommand, c.changePlaybackPositionCommand,
             c.nextTrackCommand, c.previousTrackCommand].forEach { $0.removeTarget(self) }
            sharedCommandsRegistered = false
            // Never leave skip/scrub disabled behind (1.0.62): the
            // next coordinator re-registers and re-syncs, but a
            // PiP-disabled state must not outlive this player.
            c.skipForwardCommand.isEnabled = true
            c.skipBackwardCommand.isEnabled = true
            c.changePlaybackPositionCommand.isEnabled = true
            if AppAudioArbiter.shared.canClearNowPlaying(for: .video) {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            }
        }
        if pip?.isPictureInPictureActive == true {
            pip?.stopPictureInPicture()
        }
        pip = nil
        pipIdentity = nil
        pipActive = false
        pipPossible = false
        readyIndex = nil
        openedSource = nil
        openedContainer = .unknown
        hasFirstFrame = false
        waitingForMedia = false
        current = nil
        finaleEnded = false
        backgrounded = false
        interrupted = false
        recoverInterruptedTransport = false
        continuePiP = false
        pendingPiPError = nil
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        prefetchTokens.values.forEach { LocalHLSProxy.shared.release($0) }
        prefetchTokens.removeAll()
        prepared.removeAll()
        firstFrames.removeAll()
        thumbnails.attach(nil)
        telemetry.prebuffer = nil
        externalSubtitles.clear()
        externalSubtitlesDisabled = false
        subtitleRoutePreference = .embedded
        preferredSubtitleLanguage = nil
        LibraryStore.shared.flush()
        let removedOwner = Self.activeAudioOwners.remove(ObjectIdentifier(self)) != nil
        if removedOwner && Self.activeAudioOwners.isEmpty {
            AppAudioArbiter.shared.release(.video)
        }
        if audioSessionActive {
            if Self.activeAudioOwners.isEmpty && AppAudioArbiter.shared.activeOwner == .none {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            audioSessionActive = false
        }
    }

    var episodes: [HGEpisode] {
        guard let d = detail else { return [] }
        return d.lines.indices.contains(lineIndex) ? d.lines[lineIndex].episodes : d.episodes
    }

    /// Index of the line to open first: the one picked on the detail page / last time, else the default.
    func adoptPreferredLine() {
        guard lines.count > 1 else { return }
        let want = PlayLinePrefs.preferred(series)
        if let want, let i = lines.firstIndex(where: { $0.id == want || $0.name == want }) { lineIndex = i; return }
        // `detail.episodes` is the default line.
        if let i = lines.firstIndex(where: { $0.episodes == detail?.episodes }) { lineIndex = i }
    }

    /// 回看: plays a finished programme of the current channel (with a normal timeline).
    func playReplay(_ p: LiveProgram, video: HGResolvedVideo) {
        guard channelList, let i = current, let first = video.streams.first else { notice = "这个频道不支持回看"; return }
        replay = p
        attempts[i] = nil
        reopen(i, streams: video.streams, chosen: first)
        notice = "回看：\(p.title)"
    }

    func backToLive() {
        guard replay != nil, let i = current else { return }
        replay = nil
        attempts[i] = nil
        reopen(i, streams: nil, chosen: nil)
    }

    func reopen(_ i: Int, streams list: [HGStream]?, chosen stream: HGStream?) {
        clearQueuedNextItem()
        if let tok = prefetchTokens.removeValue(forKey: i) { LocalHLSProxy.shared.release(tok) }
        tasks.removeValue(forKey: i)?.cancel()
        prepared[i] = nil
        resolvedAt[i] = nil
        wanted[i] = nil
        streams[i] = list
        chosen[i] = stream
        readyIndex = nil
        hasFirstFrame = false
        wantsPlayback = true
        activate(i)
    }

    /// Switches 线路, keeping the episode (by position, or by title when the lists differ) and the playhead.
    func selectLine(_ index: Int, automatic: Bool = false) {
        guard lines.indices.contains(index), index != lineIndex || automatic else { return }
        let old = episodes
        let i = current ?? 0
        save(force: true)
        let target = lines[index].episodes
        guard !target.isEmpty else { return }
        var next = min(i, target.count - 1)
        if old.indices.contains(i), target.count != old.count,
           let same = target.firstIndex(where: { $0.title == old[i].title }) { next = same }
        if !automatic {
            attempts.removeAll()
            PlayLinePrefs.set(lines[index].id, for: series)
        }
        clearQueuedNextItem()
        if hasFirstFrame, !isLive { carryPosition = (next, seekHold?.target ?? engine.currentTime) }
        readyIndex = nil
        hasFirstFrame = false
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        prefetchTokens.values.forEach { LocalHLSProxy.shared.release($0) }
        prefetchTokens.removeAll()
        prepared.removeAll(); streams.removeAll(); chosen.removeAll(); errors.removeAll(); verifyTargets.removeAll()
        firstFrames.removeAll(); danmakuURL.removeAll(); resolvedAt.removeAll(); wanted.removeAll()
        bypassProxy.removeAll()
        lineIndex = index
        if next != i { attempts[next] = attempts.removeValue(forKey: i) }
        current = next
        wantsPlayback = true
        activate(next)
    }

}
