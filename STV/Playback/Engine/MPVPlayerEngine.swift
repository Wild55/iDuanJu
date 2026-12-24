import AVFoundation
import AVKit
import Libmpv
import QuartzCore
import UIKit

/// Metal-backed video host for libmpv (`vo=gpu-next` + `gpu-api=vulkan` via MoltenVK).
/// Enables EDR/HDR output so libplacebo + libdovi can drive Dolby Vision and HDR10 natively on iOS 16+.
final class MPVMetalLayer: CAMetalLayer {
    // MoltenVK briefly writes 1×1 while completing an old presentation. Do not let that
    // transient size become the drawable used by MPV.
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            guard newValue.width > 1, newValue.height > 1 else { return }
            super.drawableSize = newValue
        }
    }

    // Disable implicit CoreAnimation bounds/position animations during rotation so the frame
    // never lags or jumps from the bottom-left corner.
    override func action(forKey event: String) -> CAAction? {
        if event == "bounds" || event == "position" || event == "frame" || event == "drawableSize" || event == "contents" {
            return NSNull()
        }
        return super.action(forKey: event)
    }
}

final class MPVMetalView: UIView {
    override class var layerClass: AnyClass { MPVMetalLayer.self }

    var metalLayer: MPVMetalLayer { layer as! MPVMetalLayer }
    var onResize: (() -> Void)?
    private var reportedDrawableSize = CGSize.zero
    var hasValidDrawableSize: Bool { reportedDrawableSize.width > 1 && reportedDrawableSize.height > 1 }
    var currentDrawableSize: CGSize { reportedDrawableSize }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        contentMode = .scaleAspectFit
        metalLayer.contentsScale = UIScreen.main.scale
        metalLayer.contentsGravity = .resizeAspect
        metalLayer.wantsExtendedDynamicRangeContent = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setFill(_ fill: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentMode = fill ? .scaleAspectFill : .scaleAspectFit
        metalLayer.contentsGravity = fill ? .resizeAspectFill : .resizeAspect
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard size.width > 1, size.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = size
        CATransaction.commit()
        guard size != reportedDrawableSize else { return }
        reportedDrawableSize = size
        onResize?()
    }
}

/// MPVKit (`libmpv` + `FFmpeg` + `libdovi` + `libplacebo` + `libass`, LGPL, iOS 15+) playback core.
/// Handles Dolby Vision (Profile 5/7/8 via libdovi + gpu-next), HDR10/HLG, DTS/DTS-HD/TrueHD/AC3/E-AC3
/// software decoding, ASS subtitles, custom HTTP headers/cookies, and local loopback proxies (including `/tg/`).
@MainActor final class MPVPlayerEngine: PlayerEngine, FrozenFrameProviding {
    let kind = PlayerEngineKind.mpv
    var onFailed: ((Error?) -> Void)?
    var onEnded: (() -> Void)?
    var onSeamlessAdvance: ((Int) -> Void)?
    var onPlaybackRequested: ((Bool) -> Void)?

    /// Opening budget. The coordinator shortens it when there is somewhere else to go (another line or quality).
    static var loadTimeout: TimeInterval = 25

    private let hostView = MPVMetalView()
    var surface: UIView { hostView }

    private var mpv: OpaquePointer?
    private let eventQueue = DispatchQueue(label: "stv.mpv.events", qos: .userInitiated)
    private var shuttingDown = false
    private var mounted = false
    private var generation = 0
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var lastURL: URL?
    private var currentIsHLS = false
    private var queuedIndex: Int?
    private var queuedURL: URL?
    private var refitTask: Task<Void, Never>?
    private var pendingVideoRefit = false
    private var voNeedsInitialRefit = true
    private var refitMaskUntil: CFTimeInterval = 0
    private static let videoQueueKey = DispatchSpecificKey<Void>()
    private let videoQueue: DispatchQueue = {
        let q = DispatchQueue(label: "stv.mpv.video", qos: .userInitiated)
        q.setSpecific(key: MPVPlayerEngine.videoQueueKey, value: ())
        return q
    }()
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var suspendedForBackground = false
    private var savedVidForBackground = "auto"
    private var resumeAfterBackground = false
    private var detectedHDR = false
    private(set) var latestFrozenFrame: UIImage?
    private var lastFrozenCaptureAt = Date.distantPast
    private var frozenCaptureInFlight = false
    private var frozenEpoch = 0

    private func syncEDR() {
        if hostView.metalLayer.wantsExtendedDynamicRangeContent != detectedHDR {
            hostView.metalLayer.wantsExtendedDynamicRangeContent = detectedHDR
        }
    }

    /// Playback state written straight from the mpv event thread. `time-pos` and `demuxer-cache-time` change on every
    /// frame; hopping each change onto the main actor flooded the main queue while playing.
    private final class State: @unchecked Sendable {
        struct Values {
            var time = 0.0, duration = 0.0, buffered = 0.0, startTime = 0.0
            var size = CGSize.zero
            var pausedForCache = false, coreIdle = true, playbackStarted = false, eofReached = false, paused = true, userPaused = true
            var seeking = false, seekTarget = 0.0, seekStartedAt: CFTimeInterval = 0
            var backgroundSuspended = false
            /// Bumped by `load`: late events of the previous file must not overwrite the new file's state.
            var accepting = true
            var awaitingStartFile = false
            var activeEntryID: Int64 = 0
            var minEntryID: Int64 = 0
            var expectedPlaylistPos: Int64 = 0
            var queuedPlaylistPos: Int64 = -1
            var queuedEntryIndex: Int? = nil
            var seekCount = 0
            var pausedForCacheTransitions = 0
        }
        private let lock = NSLock()
        private var v = Values()
        func read<T>(_ f: (Values) -> T) -> T { lock.lock(); defer { lock.unlock() }; return f(v) }
        @discardableResult func write<T>(_ f: (inout Values) -> T) -> T { lock.lock(); defer { lock.unlock() }; return f(&v) }
    }
    private let state = State()
    private var cachedTime: Double { get { state.read { $0.time } } set { state.write { $0.time = newValue } } }
    private var cachedDuration: Double { get { state.read { $0.duration } } set { state.write { $0.duration = newValue } } }
    private var cachedBuffered: Double { get { state.read { $0.buffered } } set { state.write { $0.buffered = newValue } } }
    private var cachedSize: CGSize { get { state.read { $0.size } } set { state.write { $0.size = newValue } } }
    private var cachedPaused: Bool { get { state.read { $0.paused } } set { state.write { $0.paused = newValue } } }
    private var cachedAudioTracks: [MediaTrack] = []
    private var cachedSubtitleTracks: [MediaTrack] = []
    private var cachedAudioID: Int?
    private var cachedSubtitleID: Int?
    private var isMuted = false

    enum Failure: LocalizedError {
        case initFailed, unsupported, timeout, engine(String)
        var errorDescription: String? {
            switch self {
            case .initFailed: return "MPVKit 初始化失败"
            case .unsupported: return "MPVKit 不支持此片源"
            case .timeout: return "MPVKit 打开超时"
            case .engine(let m): return m
            }
        }

        /// MPV's equivalent of AVPlayer -1004/-1005 (1.0.50): a connection
        /// that dies mid-open/mid-play surfaces as END_FILE error -13
        /// (MPV_ERROR_LOADING_FAILED), and a truncated/RST body as -17
        /// (MPV_ERROR_UNKNOWN_FORMAT, cf. LocalHLSProxy graceful-FIN note).
        /// `handleEndFile` appends the mpv code as a trailing "(code)".
        /// A connection that dies cleanly is END_FILE EOF instead, which
        /// the coordinator already routes as an early end. Other engine
        /// messages (init/command failures) never match.
        static func isConnectionLostEquivalent(_ error: Error?) -> Bool {
            guard let failure = error as? Failure, case .engine(let message) = failure,
                  message.hasSuffix(")"), let open = message.lastIndex(of: "("),
                  let code = Int32(String(message[message.index(after: open)..<message.index(before: message.endIndex)]))
            else { return false }
            return code == -13 || code == -17
        }
    }

    init() throws {
        guard let handle = mpv_create() else { throw Failure.initFailed }
        mpv = handle
        configureOptions(handle)
        let status = mpv_initialize(handle)
        guard status >= 0 else {
            mpv_terminate_destroy(handle)
            mpv = nil
            throw Failure.engine("mpv_initialize 失败 (\(status))")
        }
        observeCoreProperties(handle)
        hostView.onResize = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.mounted {
                    self.voNeedsInitialRefit = false
                    self.scheduleVideoRefit()
                } else {
                    self.pendingVideoRefit = true
                }
            }
        }
        observeAppLifecycle()
        startEventLoop()
    }

    deinit {
        shuttingDown = true
        refitTask?.cancel()
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        if DispatchQueue.getSpecific(key: Self.videoQueueKey) == nil {
            videoQueue.sync {}
        }
        if let handle = mpv {
            mpv = nil
            // Keep MPVMetalView / CAMetalLayer (`wid` unretained pointer) alive until `mpv_terminate_destroy`
            // finishes tearing down MoltenVK's VkSurfaceKHR, then release UIView on the main thread.
            let keepSurfaceAlive = hostView
            mpv_wakeup(handle)
            eventQueue.async {
                mpv_terminate_destroy(handle)
                DispatchQueue.main.async { _ = keepSurfaceAlive }
            }
        }
    }

    func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        generation += 1
        hostView.onResize = nil
        refitTask?.cancel()
        refitTask = nil
        suspendedForBackground = false
        resumeAfterBackground = false
        mounted = false
        if let cont = loadContinuation {
            loadContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        lifecycleObservers.removeAll()
        guard let handle = mpv else { return }
        mpv = nil
        let keepSurfaceAlive = hostView
        videoQueue.sync {}
        var pauseFlag: Int32 = 1
        _ = mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &pauseFlag)
        _ = mpv_set_property_string(handle, "vid", "no")
        _ = mpv_set_property_string(handle, "vo", "null")
        _ = Self.runCommandAsync(handle, ["stop"])
        mpv_wakeup(handle)
        eventQueue.async {
            mpv_terminate_destroy(handle)
            DispatchQueue.main.async { _ = keepSurfaceAlive }
        }
    }

    private func observeAppLifecycle() {
        let nc = NotificationCenter.default
        lifecycleObservers.append(
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleDidEnterBackground() }
            }
        )
        lifecycleObservers.append(
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restoreFromBackgroundIfNeeded() }
            }
        )
        lifecycleObservers.append(
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restoreFromBackgroundIfNeeded() }
            }
        )
    }

    private func handleDidEnterBackground() {
        guard !shuttingDown, !suspendedForBackground, let handle = mpv else { return }
        refitTask?.cancel()
        suspendedForBackground = true
        state.write { $0.backgroundSuspended = true }
        resumeAfterBackground = mounted && !state.read({ $0.paused || $0.userPaused })
        let currentVid = getStringProperty("vid") ?? "auto"
        savedVidForBackground = (currentVid == "no" || currentVid.isEmpty) ? "auto" : currentVid
        // Tear down MoltenVK/Metal VO synchronously on `videoQueue` before iOS revokes background GPU access,
        // preventing any queued `scheduleVideoRefit` from re-enabling Metal in background (permanent black screen).
        let teardownBlock = {
            var pauseFlag: Int32 = 1
            _ = mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &pauseFlag)
            _ = mpv_set_property_string(handle, "vid", "no")
        }
        if DispatchQueue.getSpecific(key: Self.videoQueueKey) != nil {
            teardownBlock()
        } else {
            videoQueue.sync(execute: teardownBlock)
        }
    }

    private func restoreFromBackgroundIfNeeded() {
        guard !shuttingDown, let handle = mpv else { return }
        if !suspendedForBackground {
            // Defensive recovery: if `vid` ever got stuck on `"no"` while active in foreground, restore it.
            if mounted, getStringProperty("vid") == "no" {
                recoverVideoSurface()
            }
            return
        }
        suspendedForBackground = false
        state.write { $0.backgroundSuspended = false }
        let restoreVid = savedVidForBackground == "no" ? "auto" : savedVidForBackground
        let isMounted = mounted
        let shouldResume = isMounted && (resumeAfterBackground || !state.read({ $0.paused || $0.userPaused }))
        let seekPos: Double? = (isMounted && cachedDuration > 0) ? max(0, cachedTime) : nil
        if isMounted {
            hostView.setNeedsLayout()
            hostView.layoutIfNeeded()
        }
        videoQueue.async { [weak self] in
            guard let self, !self.shuttingDown, !self.state.read({ $0.backgroundSuspended }) else { return }
            // Force VO rebuild (1.0.52c): willEnterForeground already set
            // vid=auto before the app was active; if MoltenVK failed to
            // build its swapchain in that window, repeating the same
            // value is a no-op and the picture stays frozen while the
            // audio clock/subtitles advance. Toggle no -> restoreVid on
            // the video queue so the VO is genuinely recreated.
            _ = mpv_set_property_string(handle, "vid", "no")
            guard !self.shuttingDown, !self.state.read({ $0.backgroundSuspended }) else { return }
            _ = mpv_set_property_string(handle, "vid", restoreVid)
            // No restore seek (1.0.48): seeking to the current position
            // flushed MPV's demuxer cache, so every foreground return
            // rebuffered from cold even when the route was still alive.
            // Long-background expiry is the coordinator's reopen path.
            _ = seekPos
            if shouldResume {
                var flag: Int32 = 0
                _ = mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
            }
        }
    }

    private func configureOptions(_ handle: OpaquePointer) {
        let setOpt: (String, String) -> Void = { key, value in
            _ = mpv_set_option_string(handle, key, value)
        }
        // Pass CAMetalLayer pointer as `wid` for MoltenVK + libplacebo gpu-next rendering.
        var layerPtr = Unmanaged.passUnretained(hostView.metalLayer).toOpaque()
        _ = mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerPtr)

        setOpt("vo", "gpu-next")
        setOpt("gpu-api", "vulkan")
        setOpt("gpu-context", "moltenvk")
        setOpt("hwdec", "videotoolbox")
        setOpt("hwdec-codecs", "all")
        // Enable native HDR / Dolby Vision colorspace hint (libdovi parses Profile 5/7/8 RPU).
        setOpt("target-colorspace-hint", "yes")
        setOpt("tone-mapping", "auto")
        // Audio: AudioUnit output with FFmpeg decoding DTS / DTS-HD / TrueHD / AC3 / E-AC3.
        // Pin `video-sync=audio` + `autosync=30` + `audio-stream-silence=yes` to prevent cumulative A/V drift
        // across multi-hour playback, AudioUnit jitter, or HLS segment discontinuities.
        setOpt("ao", "audiounit")
        setOpt("audio-channels", "auto-safe")
        setOpt("audio-pitch-correction", "yes")
        setOpt("video-sync", "audio")
        setOpt("autosync", "30")
        setOpt("audio-stream-silence", "yes")
        setOpt("framedrop", "vo")
        setOpt("keep-open", "yes")
        setOpt("prefetch-playlist", "no")
        setOpt("pause", "yes")
        setOpt("sub-auto", "fuzzy")
        setOpt("demuxer-max-bytes", "64MiB")
        setOpt("demuxer-max-back-bytes", "16MiB")
        setOpt("demuxer-seekable-cache", "yes")
        // Start as soon as there is something to show (user: MPV buffering
        // waits far longer than AVPlayer): short probe, no initial cache
        // pause, resume on 0.2 s cached, modest readahead so post-seek
        // bandwidth goes to the target segment first, keyframe seeks.
        setOpt("demuxer-lavf-analyzeduration", "2")
        setOpt("demuxer-lavf-o", "allowed_extensions=ALL")
        setOpt("cache-pause-initial", "no")
        setOpt("cache-pause-wait", "0.2")
        setOpt("demuxer-readahead-secs", "6")
        setOpt("hr-seek", "no")
        setOpt("stream-buffer-size", "1MiB")
        // Frozen-frame cache (1.0.45): screenshot-to-file at ~1 fps.
        setOpt("screenshot-format", "jpg")
        setOpt("screenshot-jpeg-quality", "70")
        setOpt("hls-bitrate", "max")
        // 30 s: the loopback relay may spend up to its 20 s head deadline retrying a
        // segment head with zero bytes reaching MPV; the old 10 s timeout made MPV
        // reconnect the same segment mid-retry and loop (1.0.42).
        setOpt("network-timeout", "30")
        setOpt("stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=3")
        #if DEBUG
        setOpt("terminal", "no")
        #endif
    }

    private func observeCoreProperties(_ handle: OpaquePointer) {
        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "demuxer-cache-time", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 5, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 6, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 7, "dwidth", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 8, "dheight", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 9, "aid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 10, "sid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 11, "core-idle", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 12, "playlist-pos", MPV_FORMAT_INT64)
    }

    private func startEventLoop() {
        guard let handle = mpv else { return }
        let state = self.state
        eventQueue.async { [weak self] in
            while true {
                guard let eventPtr = mpv_wait_event(handle, -1) else { continue }
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE {
                    guard let self, !self.shuttingDown else { break }
                    continue
                }
                if event.event_id == MPV_EVENT_SHUTDOWN { break }
                guard let self, !self.shuttingDown else { break }

                switch event.event_id {
                case MPV_EVENT_START_FILE:
                    let start = event.data.assumingMemoryBound(to: mpv_event_start_file.self).pointee
                    state.write {
                        if start.playlist_entry_id > $0.minEntryID || ($0.queuedEntryIndex != nil && start.playlist_entry_id > $0.activeEntryID) {
                            $0.awaitingStartFile = false
                            $0.activeEntryID = start.playlist_entry_id
                        }
                    }

                case MPV_EVENT_FILE_LOADED:
                    // Enable event acceptance synchronously on `eventQueue` so `MPV_EVENT_PLAYBACK_RESTART` and
                    // initial `time-pos` arriving microseconds later (e.g. local CENC proxy / cached MP4) are not dropped
                    // before `@MainActor` runs `handleFileLoaded()`.
                    let relevant = state.write { v -> Bool in
                        guard !v.awaitingStartFile, v.activeEntryID >= 0 else { return false }
                        v.accepting = true
                        return true
                    }
                    guard relevant else { continue }
                    Task { @MainActor [weak self] in self?.handleFileLoaded() }

                case MPV_EVENT_PLAYBACK_RESTART:
                    state.write {
                        if $0.accepting {
                            $0.playbackStarted = true
                            $0.seeking = false
                        }
                    }

                case MPV_EVENT_SEEK:
                    state.write { if $0.accepting { $0.seekCount += 1 } }

                case MPV_EVENT_END_FILE:
                    let end = event.data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                    let reason = end.reason
                    let errCode = end.error
                    let entryID = end.playlist_entry_id
                    let relevant = state.read { v -> Bool in
                        if reason == MPV_END_FILE_REASON_EOF && v.queuedEntryIndex != nil { return false }
                        return !v.awaitingStartFile && v.activeEntryID > 0 && entryID == v.activeEntryID
                    }
                    guard relevant else { continue }
                    Task { @MainActor [weak self] in self?.handleEndFile(reason: reason, error: errCode, entryID: entryID) }

                case MPV_EVENT_PROPERTY_CHANGE:
                    let prop = event.data.assumingMemoryBound(to: mpv_event_property.self).pointee
                    let tag = event.reply_userdata
                    if prop.format == MPV_FORMAT_DOUBLE, let p = prop.data {
                        Self.storeDouble(tag, p.assumingMemoryBound(to: Double.self).pointee, in: state)
                    } else if prop.format == MPV_FORMAT_FLAG, let p = prop.data {
                        let val = p.assumingMemoryBound(to: Int32.self).pointee != 0
                        if Self.storeFlag(tag, val, in: state) {
                            Task { @MainActor [weak self] in self?.handleEOF() }
                        }
                    } else if prop.format == MPV_FORMAT_INT64, let p = prop.data {
                        let val = p.assumingMemoryBound(to: Int64.self).pointee
                        if tag == 12 {
                            let advancedIndex = state.write { v -> Int? in
                                guard v.accepting, let nextIdx = v.queuedEntryIndex, val == v.queuedPlaylistPos else { return nil }
                                v.expectedPlaylistPos = val
                                v.queuedEntryIndex = nil
                                v.queuedPlaylistPos = -1
                                v.time = 0
                                v.startTime = 0
                                v.eofReached = false
                                v.playbackStarted = true
                                return nextIdx
                            }
                            if let nextIdx = advancedIndex {
                                Task { @MainActor [weak self] in self?.handleSeamlessPlaylistAdvance(to: nextIdx) }
                            }
                        } else if !Self.storeInt(tag, val, in: state) {
                            Task { @MainActor [weak self] in self?.handleTrackProp(tag, val) }
                        }
                    }

                default:
                    break
                }
            }
        }
    }

    private func handleFileLoaded() {
        // Do not clear waiting here: FILE_LOADED fires as soon as playlist metadata / duration is parsed,
        // before the first video frame is actually decoded and output (core-idle -> false / PLAYBACK_RESTART).
        state.write { $0.accepting = true }
        refreshTrackLists()
        if let cont = loadContinuation {
            loadContinuation = nil
            cont.resume()
        }
    }

    private func handleEndFile(reason: mpv_end_file_reason, error: Int32, entryID: Int64) {
        let stillCurrent = state.read { !$0.awaitingStartFile && $0.activeEntryID == entryID }
        guard stillCurrent else { return }
        if reason == MPV_END_FILE_REASON_ERROR {
            let msg = String(cString: mpv_error_string(error))
            if let cont = loadContinuation {
                loadContinuation = nil
                cont.resume(throwing: Failure.engine("MPV 播放错误：\(msg) (\(error))"))
            } else if mounted {
                mounted = false
                onFailed?(Failure.engine("MPV 播放中断：\(msg) (\(error))"))
            }
        } else if reason == MPV_END_FILE_REASON_EOF, mounted {
            onEnded?()
        }
    }

    nonisolated private static func storeDouble(_ tag: UInt64, _ val: Double, in state: State) {
        state.write { v in
            switch tag {
            case 1:
                if v.accepting {
                    let clamped = max(0, val)
                    if v.seeking {
                        let elapsed = CACurrentMediaTime() - v.seekStartedAt
                        if abs(clamped - v.seekTarget) <= 1.5 || elapsed > 8.0 {
                            v.time = clamped
                            v.seeking = false
                        }
                    } else {
                        v.time = clamped
                    }
                    if !v.paused && !v.coreIdle && clamped > v.startTime + 0.05 {
                        v.playbackStarted = true
                    }
                }
            case 2:
                if val > 0 { v.duration = val }
            case 3: v.buffered = max(0, val)
            default: break
            }
        }
    }

    /// True when the file reached its end (the only flag the main actor has to act on).
    nonisolated private static func storeFlag(_ tag: UInt64, _ val: Bool, in state: State) -> Bool {
        if tag == 6 {
            state.write { $0.eofReached = val }
            return val
        }
        state.write { v in
            switch tag {
            case 4:
                if v.pausedForCache != val && v.accepting { v.pausedForCacheTransitions += 1 }
                v.pausedForCache = val
            case 5: v.paused = val
            case 11:
                v.coreIdle = val
                if !val && !v.paused && v.accepting { v.playbackStarted = true }
            default: break
            }
        }
        return false
    }

    /// False for properties the main actor owns (track selection).
    nonisolated private static func storeInt(_ tag: UInt64, _ val: Int64, in state: State) -> Bool {
        guard tag == 7 || tag == 8 else { return false }
        state.write { v in
            if tag == 7 { v.size.width = CGFloat(max(0, val)) } else { v.size.height = CGFloat(max(0, val)) }
        }
        return true
    }

    private func handleEOF() {
        guard mounted, state.read({ $0.queuedEntryIndex == nil }) else { return }
        onEnded?()
    }

    private func handleSeamlessPlaylistAdvance(to nextIndex: Int) {
        guard mounted else { return }
        if let u = queuedURL { lastURL = u }
        queuedIndex = nil
        queuedURL = nil
        refreshTrackLists()
        onSeamlessAdvance?(nextIndex)
    }

    @discardableResult
    func enqueueNext(_ src: PlaybackCoordinator.Source, stream: HGStream?, index: Int, title: String) -> Bool {
        guard mpv != nil, mounted else { return false }
        guard case .url(let u, let rawHeaders, _) = Self.input(for: src), rawHeaders.isEmpty else { return false }
        if queuedIndex == index, queuedURL == u { return true }
        clearQueuedNext()
        let target = u.isFileURL ? u.path : u.absoluteString
        let nextPos = state.write { v -> Int64 in
            let p = v.expectedPlaylistPos + 1
            v.queuedEntryIndex = index
            v.queuedPlaylistPos = p
            return p
        }
        _ = nextPos
        queuedIndex = index
        queuedURL = u
        let rc = commandAsync(["loadfile", target, "append"])
        if rc < 0 {
            queuedIndex = nil
            queuedURL = nil
            state.write { $0.queuedEntryIndex = nil; $0.queuedPlaylistPos = -1 }
            return false
        }
        return true
    }

    func clearQueuedNext() {
        let hadQueue = queuedIndex != nil || state.read { $0.queuedEntryIndex != nil }
        queuedIndex = nil
        queuedURL = nil
        let removePos = state.write { v -> Int64 in
            let p = v.expectedPlaylistPos + 1
            v.queuedEntryIndex = nil
            v.queuedPlaylistPos = -1
            return p
        }
        if hadQueue, mpv != nil {
            commandAsync(["playlist-remove", String(removePos)])
        }
    }

    @discardableResult
    func advanceToQueuedNext(expectedIndex: Int) -> Bool {
        guard mpv != nil, mounted, queuedIndex == expectedIndex else { return false }
        if let u = queuedURL { lastURL = u }
        queuedIndex = nil
        queuedURL = nil
        state.write { v in
            v.expectedPlaylistPos += 1
            v.queuedEntryIndex = nil
            v.queuedPlaylistPos = -1
            v.time = 0
            v.startTime = 0
            v.eofReached = false
            v.playbackStarted = true
        }
        commandAsync(["playlist-next", "force"])
        return true
    }

    private func handleTrackProp(_ tag: UInt64, _ val: Int64) {
        switch tag {
        case 9: cachedAudioID = val > 0 ? Int(val) : nil
        case 10: cachedSubtitleID = val > 0 ? Int(val) : nil
        default: break
        }
    }

    // MARK: Source mapping

    enum Input { case url(URL, headers: [String: String], hls: Bool) }

    nonisolated static func input(for src: PlaybackCoordinator.Source) -> Input? {
        switch src {
        case .file(let u): return .url(u, headers: [:], hls: false)
        case .remote(let u, let h): return .url(u, headers: h, hls: isPlaylist(u))
        case .direct(let u): return .url(u, headers: [:], hls: isPlaylist(u))
        case .stream(let loader, let s):
            // A playlist behind the resource loader (out-of-band key / headers on every request) stays on AVPlayer.
            guard let u = URL(string: s), !isPlaylist(u), loader.keyHex.isEmpty else { return nil }
            return .url(u, headers: loader.headers, hls: false)
        }
    }

    nonisolated static func isPlaylist(_ u: URL) -> Bool {
        let p = u.path.lowercased()
        return p.hasSuffix(".m3u8") || p.hasSuffix("p.m3u8") || p.contains("/m3u8/")
    }

    func supports(_ src: PlaybackCoordinator.Source) -> Bool { Self.input(for: src) != nil }

    nonisolated static func headers(_ h: [String: String], for url: URL) -> [String: String] {
        var out: [String: String] = [:]
        var seenLower: Set<String> = []
        for (k, v) in h {
            let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmedKey.lowercased()
            guard !trimmedKey.isEmpty,
                  lower != "host", lower != "content-length", lower != "accept-encoding", lower != "connection" else { continue }
            let canonical: String = switch lower {
            case "user-agent": "User-Agent"
            case "referer", "referrer": "Referer"
            case "cookie": "Cookie"
            default: trimmedKey
            }
            out[canonical] = v
            seenLower.insert(lower)
        }
        if url.scheme?.hasPrefix("http") == true, !seenLower.contains("cookie"), !LocalHLSProxy.isProxyHost(url.host),
           let cookies = HTTPCookieStorage.shared.cookies(for: url), !cookies.isEmpty {
            out.merge(HTTPCookie.requestHeaderFields(with: cookies)) { a, _ in a }
        }
        if !seenLower.contains("user-agent"), !LocalHLSProxy.isProxyHost(url.host), url.scheme?.hasPrefix("http") == true {
            out["User-Agent"] = SiteHTTP.userAgent
        }
        return out
    }

    /// `http-header-fields` is a comma-separated list: commas inside a value are escaped.
    nonisolated static func headerFields(_ h: [String: String]) -> String {
        h.filter {
            let l = $0.key.lowercased()
            return l != "user-agent" && l != "referer" && l != "referrer"
        }.sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)".replacingOccurrences(of: ",", with: "\\,") }.joined(separator: ",")
    }

    func load(_ src: PlaybackCoordinator.Source, stream: HGStream?, start: Double?, title: String) async throws {
        guard let handle = mpv else { throw Failure.initFailed }
        guard case .url(let u, let rawHeaders, let isHLS) = Self.input(for: src) else { throw Failure.unsupported }
        currentIsHLS = isHLS
        #if DEBUG
        if ProcessInfo.processInfo.environment["STV_MPV_FAIL"] == "1" || ProcessInfo.processInfo.environment["STV_AETHER_FAIL"] == "1" {
            throw Failure.engine("forced (STV_MPV_FAIL)")
        }
        #endif

        generation += 1
        let gen = generation
        mounted = false
        queuedIndex = nil
        queuedURL = nil
        refitMaskUntil = 0
        state.write { v in
            v.pausedForCache = false
            v.coreIdle = true
            v.playbackStarted = false
            v.eofReached = false
            v.paused = true
            v.seeking = false
            v.seekTarget = 0
            v.seekStartedAt = 0
            v.startTime = start ?? 0
            v.time = start ?? 0
            v.duration = 0
            v.buffered = 0
            v.size = .zero
            v.accepting = false
            v.expectedPlaylistPos = 0
            v.queuedPlaylistPos = -1
            v.queuedEntryIndex = nil
        }
        cachedAudioTracks = []
        cachedSubtitleTracks = []
        detectedHDR = false
        syncEDR()
        lastURL = u

        let merged = Self.headers(rawHeaders, for: u)
        _ = mpv_set_property_string(handle, "user-agent", merged["User-Agent"] ?? SiteHTTP.userAgent)
        _ = mpv_set_property_string(handle, "referrer", merged["Referer"] ?? "")
        _ = mpv_set_property_string(handle, "http-header-fields", Self.headerFields(merged))
        _ = mpv_set_property_string(handle, "start", (start ?? 0) > 0 ? String(format: "%.3f", start ?? 0) : "none")
        _ = mpv_set_property_string(handle, "aid", "auto")
        var vol: Double = 100
        _ = mpv_set_property(handle, "volume", MPV_FORMAT_DOUBLE, &vol)
        var muteFlag: Int32 = isMuted ? 1 : 0
        _ = mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &muteFlag)
        _ = mpv_set_property_string(handle, "pause", "yes")
        // Always ensure video track is enabled on load (never inherit a stale `vid="no"` from background teardown/stop).
        let isBg = UIApplication.shared.applicationState == .background
        if !isBg {
            suspendedForBackground = false
            resumeAfterBackground = false
            state.write { $0.backgroundSuspended = false }
            _ = mpv_set_property_string(handle, "vid", "auto")
        }

        var timedOut = false
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.loadTimeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            timedOut = true
            if let cont = self.loadContinuation {
                self.loadContinuation = nil
                cont.resume(throwing: Failure.timeout)
            }
            self.commandAsync(["stop"])
        }
        defer { timer.cancel() }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if let prev = self.loadContinuation {
                self.loadContinuation = nil
                prev.resume(throwing: CancellationError())
            }
            self.loadContinuation = cont
            let target = u.isFileURL ? u.path : u.absoluteString
            let prevPlaylistID = Int64(self.getIntProperty("playlist/0/id") ?? 0)
            self.state.write {
                $0.accepting = false
                $0.awaitingStartFile = true
                $0.minEntryID = max($0.minEntryID, max($0.activeEntryID, prevPlaylistID))
            }
            let rc = self.command(["loadfile", target, "replace"])
            if rc < 0, let pending = self.loadContinuation {
                self.loadContinuation = nil
                self.state.write { $0.awaitingStartFile = false }
                pending.resume(throwing: Failure.engine("MPV 加载命令失败 (\(rc))"))
            }
        }

        if timedOut { throw Failure.timeout }
        guard generation == gen else { throw CancellationError() }
        mounted = true
        refreshTrackLists()
        if pendingVideoRefit || (voNeedsInitialRefit && hostView.hasValidDrawableSize) {
            voNeedsInitialRefit = false
            if drawableNeedsRefit() {
                scheduleVideoRefit()
            } else {
                pendingVideoRefit = false
            }
        }
    }

    @discardableResult private func command(_ args: [String]) -> Int32 {
        guard let handle = mpv else { return -1 }
        return Self.runCommand(handle, args)
    }

    @discardableResult private func commandAsync(_ args: [String]) -> Int32 {
        guard let handle = mpv else { return -1 }
        return Self.runCommandAsync(handle, args)
    }

    @discardableResult nonisolated private static func runCommand(_ handle: OpaquePointer, _ args: [String]) -> Int32 {
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }
        var constArgs: [UnsafePointer<CChar>?] = cArgs.map { UnsafePointer($0) }
        return constArgs.withUnsafeMutableBufferPointer { buf in
            mpv_command(handle, buf.baseAddress)
        }
    }

    @discardableResult nonisolated private static func runCommandAsync(_ handle: OpaquePointer, _ args: [String]) -> Int32 {
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }
        var constArgs: [UnsafePointer<CChar>?] = cArgs.map { UnsafePointer($0) }
        return constArgs.withUnsafeMutableBufferPointer { buf in
            mpv_command_async(handle, 0, buf.baseAddress)
        }
    }

    func play(rate: Double) {
        guard let handle = mpv else { return }
        setRate(rate)
        if suspendedForBackground {
            resumeAfterBackground = true
            state.write { $0.paused = false; $0.userPaused = false }
            restoreFromBackgroundIfNeeded()
            return
        }
        // If at EOF, seek to 0 before resuming.
        var eof: Int32 = 0
        if mpv_get_property(handle, "eof-reached", MPV_FORMAT_FLAG, &eof) >= 0, eof != 0 {
            command(["seek", "0", "absolute"])
        }
        var flag: Int32 = 0
        _ = mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
        state.write { $0.paused = false; $0.eofReached = false }
    }

    func pause() {
        guard let handle = mpv else { return }
        resumeAfterBackground = false
        var flag: Int32 = 1
        _ = mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
        state.write { $0.paused = true; $0.userPaused = true }
    }

    func setRate(_ rate: Double) {
        guard let handle = mpv else { return }
        var speed = max(0.25, min(rate, maxRate))
        _ = mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &speed)
    }

    // MARK: Frozen frame (1.0.45)

    func refreshFrozenFrameCache() {
        guard Date().timeIntervalSince(lastFrozenCaptureAt) >= 1 else { return }
        _ = captureFrozenFrameNow()
    }

    /// Triggers an async screenshot-to-file and returns the current cache
    /// (at most ~1 s old while playing). A black/failed screenshot never
    /// replaces a good cached frame.
    @discardableResult
    func captureFrozenFrameNow() -> UIImage? {
        guard mpv != nil, mounted, !suspendedForBackground, !frozenCaptureInFlight,
              state.read({ $0.accepting && $0.playbackStarted }) else {
            return latestFrozenFrame
        }
        frozenCaptureInFlight = true
        let epoch = frozenEpoch
        lastFrozenCaptureAt = Date()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stv-frozen-\(UUID().uuidString).jpg")
        commandAsync(["screenshot-to-file", url.path, "video"])
        // Decode + downsample off-main: doing it in this MainActor task
        // every second hitched rotation/back animations (1.0.51 fix).
        let engine = self
        Task.detached(priority: .utility) {
            var image: UIImage?
            // Poll briefly for the file; screenshot is async in libmpv.
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if let data = try? Data(contentsOf: url), data.count > 1024,
                   let raw = UIImage(data: data) {
                    let down = FrozenFrameImage.downsampled(raw)
                    if !FrozenFrameImage.isNearBlack(down) { image = down }
                    break
                }
            }
            try? FileManager.default.removeItem(at: url)
            let captured = image
            await MainActor.run {
                engine.frozenCaptureInFlight = false
                if !engine.shuttingDown, epoch == engine.frozenEpoch, let captured { engine.latestFrozenFrame = captured }
            }
        }
        return latestFrozenFrame
    }

    func clearFrozenFrameCache() { frozenEpoch += 1; latestFrozenFrame = nil }

    func seek(to seconds: Double) async {
        _ = captureFrozenFrameNow()
        let clamped = max(0, seconds)
        let now = CACurrentMediaTime()
        state.write {
            $0.seeking = true
            $0.seekTarget = clamped
            $0.seekStartedAt = now
            $0.time = clamped
            $0.eofReached = false
        }
        // Keyframe seek for every container (like AVPlayer tolerance):
        // exact seek waits for bytes up to the precise target point inside
        // the segment before showing anything. Land on the keyframe, show
        // picture first. Async so repeated fast-forwards never queue
        // behind a sync mpv_command.
        // Exact landing when the target is already buffered (1.0.52):
        // keyframe landing replayed up to a GOP on every +10 s. Cold
        // long seeks keep keyframes for fast first picture.
        let mode = clamped <= bufferedUntil + 0.5 ? "absolute+exact" : "absolute+keyframes"
        commandAsync(["seek", String(format: "%.3f", clamped), mode])
        // A seek issued while playing must land playing (1.0.46): cache
        // pause around a long seek stall could leave `pause` set when the
        // target segment arrived. Re-assert unpaused; a user-paused seek
        // (cachedPaused) stays paused.
        if !cachedPaused, let handle = mpv {
            var flag: Int32 = 0
            _ = mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    func stop() {
        generation += 1
        refitTask?.cancel()
        refitMaskUntil = 0
        let wasSuspended = suspendedForBackground
        suspendedForBackground = false
        resumeAfterBackground = false
        mounted = false
        queuedIndex = nil
        queuedURL = nil
        state.write {
            $0.accepting = false
            $0.awaitingStartFile = false
            $0.seeking = false
            $0.seekTarget = 0
            $0.seekStartedAt = 0
            $0.backgroundSuspended = false
            $0.minEntryID = max($0.minEntryID, $0.activeEntryID)
            $0.activeEntryID = -1
            $0.expectedPlaylistPos = 0
            $0.queuedPlaylistPos = -1
            $0.queuedEntryIndex = nil
        }
        if let cont = loadContinuation {
            loadContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        commandAsync(["stop"])
        if wasSuspended, UIApplication.shared.applicationState != .background, let handle = mpv {
            _ = mpv_set_property_string(handle, "vid", "auto")
        }
    }

    private func drawableNeedsRefit() -> Bool {
        let target = hostView.currentDrawableSize
        guard target.width > 1, target.height > 1 else { return false }
        guard let osdW = getIntProperty("osd-width"), let osdH = getIntProperty("osd-height"), osdW > 0, osdH > 0 else {
            return true
        }
        return abs(CGFloat(osdW) - target.width) > 2 || abs(CGFloat(osdH) - target.height) > 2
    }

    /// MPVKit's MoltenVK context reads the Metal drawable size when the video output is built.
    /// A rotation changes the layer but does not send MPV a resize event. Keep `contentsGravity`
    /// centred during the rotation animation, then quickly rebuild the VO once the layout settles,
    /// preserving the active `vid` track and guarding against teardown races.
    private func scheduleVideoRefit() {
        guard !suspendedForBackground else { return }
        guard mounted else {
            pendingVideoRefit = true
            return
        }
        pendingVideoRefit = false
        refitTask?.cancel()
        refitTask = Task { @MainActor [weak self] in
            // Wait out the rotation animation (~0.3–0.5 s) before toggling
            // vid: rebuilding the VO at 200 ms landed mid-animation and
            // stuttered the landscape/portrait switch. contentsGravity
            // keeps the picture centred meanwhile (1.0.51 fix).
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled, let self, !self.shuttingDown, !self.suspendedForBackground else { return }
            guard self.mounted else {
                self.pendingVideoRefit = true
                return
            }
            guard self.drawableNeedsRefit() else { return }
            guard let handle = self.mpv else { return }
            let wasPlaying = self.state.read { $0.playbackStarted && !$0.paused && !$0.pausedForCache }
            if wasPlaying {
                self.refitMaskUntil = CACurrentMediaTime() + 1.2
            }
            let activeVid = self.getStringProperty("vid") ?? "auto"
            self.videoQueue.async { [weak self] in
                guard let self, !self.shuttingDown, !self.state.read({ $0.backgroundSuspended }) else { return }
                _ = mpv_set_property_string(handle, "vid", "no")
                guard !self.shuttingDown, !self.state.read({ $0.backgroundSuspended }) else { return }
                _ = mpv_set_property_string(handle, "vid", activeVid == "no" ? "auto" : activeVid)
            }
        }
    }

    var isVideoSurfaceHealthy: Bool {
        guard !suspendedForBackground, mounted, hostView.window != nil else { return true }
        let active = state.read { v in
            v.accepting && v.playbackStarted && !v.paused && !v.pausedForCache && !v.coreIdle && !v.eofReached
        }
        guard active else { return true }
        if getStringProperty("vid") == "no" { return false }
        if cachedSize.width <= 0 || !hostView.hasValidDrawableSize { return false }
        return true
    }

    func recoverVideoSurface() {
        guard !shuttingDown, !suspendedForBackground, mounted, let handle = mpv else { return }
        hostView.isHidden = false
        hostView.alpha = 1
        hostView.setNeedsLayout()
        hostView.layoutIfNeeded()
        refitMaskUntil = CACurrentMediaTime() + 1.2
        let seekPos: Double? = cachedDuration > 0 ? max(0, cachedTime) : nil
        videoQueue.async { [weak self] in
            guard let self, !self.shuttingDown, !self.state.read({ $0.backgroundSuspended }) else { return }
            _ = mpv_set_property_string(handle, "vid", "no")
            guard !self.shuttingDown, !self.state.read({ $0.backgroundSuspended }) else { return }
            _ = mpv_set_property_string(handle, "vid", "auto")
            if let seekPos {
                Self.runCommand(handle, ["seek", String(format: "%.3f", seekPos), "absolute+keyframes"])
            }
        }
    }

    var currentTime: Double { cachedTime }
    var duration: Double { cachedDuration }
    var bufferedUntil: Double { max(cachedTime, cachedBuffered) }
    var presentationSize: CGSize { cachedSize }
    #if DEBUG
    var debugSeekCount: Int { state.read { $0.seekCount } }
    var debugPausedForCacheTransitions: Int { state.read { $0.pausedForCacheTransitions } }
    var debugOutputSize: CGSize {
        CGSize(width: getIntProperty("osd-width") ?? 0, height: getIntProperty("osd-height") ?? 0)
    }
    #endif
    var isSeeking: Bool {
        let now = CACurrentMediaTime()
        return state.read { $0.seeking && (now - $0.seekStartedAt < 8.0) }
    }
    var isWaiting: Bool {
        let masked = CACurrentMediaTime() < refitMaskUntil
        return state.read { v in
            if v.paused || v.eofReached { return false }
            if v.pausedForCache { return true }
            if masked && v.playbackStarted { return false }
            return v.coreIdle || !v.playbackStarted
        }
    }
    var hasRenderedFrame: Bool {
        state.read { v in
            // No !pausedForCache requirement (1.0.45): a frame already on
            // screen counts even while MPV is cache-paused over it.
            guard v.accepting else { return false }
            if v.playbackStarted && !v.coreIdle { return true }
            return v.time > v.startTime + 0.08 && !v.coreIdle
        }
    }
    var isPaused: Bool { cachedPaused }
    var maxRate: Double { 3.0 }

    var muted: Bool {
        get { isMuted }
        set {
            guard newValue != isMuted, let handle = mpv else { return }
            isMuted = newValue
            var flag: Int32 = newValue ? 1 : 0
            _ = mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &flag)
        }
    }

    var fill: Bool = false {
        didSet {
            hostView.setFill(fill)
            guard let handle = mpv else { return }
            var panscan: Double = fill ? 1.0 : 0.0
            _ = mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &panscan)
        }
    }

    // MARK: Tracks

    private func getStringProperty(_ name: String) -> String? {
        guard let handle = mpv, let ptr = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(ptr) }
        let s = String(cString: ptr)
        return s.isEmpty ? nil : s
    }

    private func getDoubleProperty(_ name: String) -> Double? {
        guard let handle = mpv else { return nil }
        var v: Double = 0
        return mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &v) >= 0 ? v : nil
    }

    private func getIntProperty(_ name: String) -> Int? {
        guard let handle = mpv else { return nil }
        var v: Int64 = 0
        return mpv_get_property(handle, name, MPV_FORMAT_INT64, &v) >= 0 ? Int(v) : nil
    }

    private func refreshTrackLists() {
        let count = getIntProperty("track-list/count") ?? 0
        var audios: [MediaTrack] = []
        var subs: [MediaTrack] = []
        for idx in 0..<count {
            let prefix = "track-list/\(idx)"
            guard let type = getStringProperty("\(prefix)/type"),
                  let trackID = getIntProperty("\(prefix)/id") else { continue }
            let title = getStringProperty("\(prefix)/title") ?? ""
            let lang = getStringProperty("\(prefix)/lang")
            let codec = getStringProperty("\(prefix)/codec")
            let channels = getIntProperty("\(prefix)/demux-channel-count") ?? 0
            let selected = getStringProperty("\(prefix)/selected") == "yes"
            if type == "audio" {
                let label = MediaTrack.title(name: title, language: lang, codec: codec, channels: channels, index: audios.count)
                audios.append(MediaTrack(id: trackID, title: label, language: lang))
                if selected { cachedAudioID = trackID }
            } else if type == "sub" {
                let label = MediaTrack.title(name: title, language: lang, codec: nil, channels: 0, index: subs.count)
                subs.append(MediaTrack(id: trackID, title: label, language: lang))
                if selected { cachedSubtitleID = trackID }
            }
        }
        cachedAudioTracks = audios
        cachedSubtitleTracks = subs
    }

    var audioTracks: [MediaTrack] { cachedAudioTracks }
    var selectedAudio: Int? { cachedAudioID }
    var subtitleTracks: [MediaTrack] { cachedSubtitleTracks }
    var selectedSubtitle: Int? { cachedSubtitleID }

    func selectAudio(_ id: Int) {
        guard let handle = mpv else { return }
        var val = Int64(id)
        _ = mpv_set_property(handle, "aid", MPV_FORMAT_INT64, &val)
        cachedAudioID = id
    }

    func selectSubtitle(_ id: Int?) {
        guard let handle = mpv else { return }
        if let id {
            var val = Int64(id)
            _ = mpv_set_property(handle, "sid", MPV_FORMAT_INT64, &val)
            cachedSubtitleID = id
        } else {
            _ = mpv_set_property_string(handle, "sid", "no")
            cachedSubtitleID = nil
        }
    }

    /// libmpv renders internal & ASS subtitles directly onto the Metal/libplacebo canvas.
    var subtitleText: String? { nil }

    // MARK: Tech

    nonisolated static func codecLabel(_ c: String?) -> String {
        switch c?.lowercased() {
        case "h264": return "H.264"
        case "hevc", "h265": return "HEVC"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        case "vp8": return "VP8"
        case "mpeg4": return "MPEG-4"
        case "mpeg2video": return "MPEG-2"
        case nil, "": return ""
        case let x?: return x.uppercased()
        }
    }

    func tech(stream: HGStream?) async -> PlayerTech {
        var t = PlayerTech()
        let size = presentationSize
        if size.width > 0 { t.resolution = PlayerTech.resolutionLabel(size) }
        let codec = Self.codecLabel(getStringProperty("video-codec"))
        if !codec.isEmpty { t.codec = codec }
        if let fps = getDoubleProperty("estimated-vf-fps") ?? getDoubleProperty("container-fps"), fps > 0 {
            t.fps = Int(fps.rounded())
        }
        let primaries = getStringProperty("video-params/primaries")?.lowercased() ?? ""
        let gamma = getStringProperty("video-params/gamma")?.lowercased() ?? ""
        let sigPeak = getDoubleProperty("video-params/sig-peak") ?? 1.0
        if primaries.contains("bt.2020") || gamma.contains("pq") || gamma.contains("hlg") || sigPeak > 1.5 {
            t.hdr = true
            t.bitDepth = 10
        }
        if detectedHDR != t.hdr {
            detectedHDR = t.hdr
            syncEDR()
        }
        if let br = getDoubleProperty("video-bitrate"), br > 0 {
            t.bitrate = br / 1_000_000
        } else if let b = stream?.bitrate, b > 0 {
            t.bitrate = Double(b) / 1_000_000
        } else if let s = stream?.size, s > 0, duration > 0 {
            t.bitrate = Double(s) * 8 / duration / 1_000_000
        }
        let audioCodec = getStringProperty("audio-codec-name") ?? ""
        let channels = getIntProperty("audio-params/channel-count") ?? 0
        if !audioCodec.isEmpty {
            t.audio = PlayerTech.audioName(codec: audioCodec, channels: channels)
        }
        t.engine = kind.short
        return t
    }

    var avPlayer: AVPlayer? { nil }
    var pipIdentity: ObjectIdentifier? { nil }
    func makePiPController() -> AVPictureInPictureController? { nil }
    func setPiPActive(_ active: Bool) {}
    func setBackgroundAudioOnly(_ enabled: Bool) {
        guard let handle = mpv else { return }
        // While suspended for background, VO restore is owned solely by
        // restoreFromBackgroundIfNeeded (1.0.52c): setting vid=auto from
        // willEnterForeground, before the app is active, could build a
        // dead swapchain that later same-value writes never retry.
        if !enabled, suspendedForBackground { return }
        _ = mpv_set_property_string(handle, "vid", enabled ? "no" : "auto")
    }

    var routeLabel: String {
        let hw = getStringProperty("hwdec-current") ?? "sw"
        return "MPV · \(hw)"
    }
}
