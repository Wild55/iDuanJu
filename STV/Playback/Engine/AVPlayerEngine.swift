import AVFoundation
import CoreImage
import AVKit
import MediaPlayer
import UIKit

/// The system player: every source shape (incl. the resource-loader AES path and CENC files), the
/// fallback when AetherEngine cannot open an episode.
@MainActor final class AVPlayerEngine: PlayerEngine, FrozenFrameProviding {
    let kind = PlayerEngineKind.avplayer
    var onFailed: ((Error?) -> Void)?
    var onEnded: (() -> Void)?
    var onSeamlessAdvance: ((Int) -> Void)?
    var onPlaybackRequested: ((Bool) -> Void)?
    private let transport = PlayerTransportObserver()

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    let player: AVQueuePlayer = {
        let p = AVQueuePlayer()
        p.actionAtItemEnd = .pause
        p.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        // Never start early into a stutter; keep filling the forward buffer while paused/stalled.
        // 1.0.45: start on first decodable data; the stall-minimising wait
        // kept the cover up over frames already decoded.
        p.automaticallyWaitsToMinimizeStalling = true // upstream cushion (user 2026-12-24)
        return p
    }()
    /// Live channels keep AVPlayer's default low-latency buffering; VOD buffers ahead (#110).
    var prefersLowLatency = false
    private let view = Surface()
    var surface: UIView { view }
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private var keepUpObservation: NSKeyValueObservation?
    /// Play intent (1.0.47): with automaticallyWaitsToMinimizeStalling=false an empty buffer self-pauses to .paused; resume event-driven when data arrives instead of 1 s polling.
    private var playIntentRate: Float?
    /// Explicit play() not yet actually playing (1.0.55): manual ▶ (and
    /// the coordinator's already-gated auto-resume poke) must resume on
    /// first data arrival, bypassing the 1.0.54 cushion hysteresis —
    /// that gate is for unattended stall recovery only. Cleared when a
    /// resume is issued, on pause() and on stop().
    private var explicitPlayPending = false
    private var queuedStatusObservation: NSKeyValueObservation?
    private var currentItemObservation: NSKeyValueObservation?
    private var readyObservation: NSKeyValueObservation?
    private var readyContinuation: CheckedContinuation<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private weak var pipController: AVPictureInPictureController?
    private var isPiPActive = false
    /// Lock-screen/background audio (1.0.64): same autonomy as PiP.
    private var backgroundAudioOnly = false
    /// 1.0.68: autonomy during the 1.2 s automatic-PiP grace after
    /// backgrounding, WITHOUT detaching the playerLayer (detach
    /// can prevent automatic PiP). Locking then immediately
    /// seeking used inline policy (waits=false, 1 s buffer,
    /// playImmediately) and the lock icon flapped; seconds later
    /// backgroundAudioOnly had activated and it did not.
    private var backgroundGraceAutonomy = false
    private var autonomous: Bool { isPiPActive || backgroundAudioOnly || backgroundGraceAutonomy }
    private var generation = 0
    private var queuedItem: AVPlayerItem?
    private var queuedIndex: Int?
    private var queuedExpectsVideo = true
    private var queuedIsHLS = false
    private var ignoreCurrentItemChange = false
    /// Position/duration of an item that ended early, frozen so the coordinator's early-end
    /// check reads the episode that ended, not the queued next item the queue advanced to.
    private var frozenEarlyEnd: (at: Double, end: Double)?
    private var audioGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    private(set) var audioTracks: [MediaTrack] = []
    private(set) var subtitleTracks: [MediaTrack] = []
    private(set) var selectedAudio: Int?
    private(set) var selectedSubtitle: Int?
    /// Coordinator's desired legible selection (1.0.57), remembered
    /// across item replacement and applied as soon as the legible
    /// group loads: selectSubtitle used to no-op before the group was
    /// known, so a synthetic rendition's DEFAULT=YES auto-selection
    /// rendered inline (double subtitles) until the next tech refresh
    /// killed it, and a user-picked embedded track could be dropped.
    private var subtitleSelectionDesired = false
    private var desiredSubtitleID: Int? = nil
    /// Decoded-frame output for the frozen-frame cache (1.0.45).
    private var videoOutput: AVPlayerItemVideoOutput?
    private weak var videoOutputItem: AVPlayerItem?
    private(set) var latestFrozenFrame: UIImage?
    private var lastFrozenCaptureAt = Date.distantPast
    private var frozenCaptureInFlight = false
    private var frozenEpoch = 0
    private let frozenCIContext = CIContext(options: [.useSoftwareRenderer: false])
    /// Frame processing (CI render + downsample + black check) runs here,
    /// never on the main thread: at ~1 fps it hitched rotation/back
    /// animations (1.0.51 rotation-lag fix).
    private let frozenQueue = DispatchQueue(label: "stv.frozen.avplayer", qos: .utility)

    init() {
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        transport.bind(player)
        transport.onRequest = { [weak self] playing in
            // Only forward native AVKit Picture-in-Picture overlay button commands; during inline playback
            // lock-screen / headset controls route through `MPRemoteCommandCenter`, so delayed `FigPlayer`
            // rate echoes from rapid seeks and episode transitions must never toggle coordinator state.
            guard let self, self.isPiPActive || self.pipController?.isPictureInPictureActive == true else { return }
            self.onPlaybackRequested?(playing)
        }
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recoverVideoSurface() }
        }
        currentItemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] queuePlayer, _ in
            let nextItem = queuePlayer.currentItem
            Task { @MainActor [weak self] in
                self?.handleCurrentItemChanged(nextItem)
            }
        }
    }

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let mediaResetObserver { NotificationCenter.default.removeObserver(mediaResetObserver) }
    }

    func supports(_ src: PlaybackCoordinator.Source) -> Bool { true }

    private func buildPreparedItem(_ src: PlaybackCoordinator.Source, stream: HGStream?, title: String) -> (item: AVPlayerItem, expectsVideo: Bool, isHLS: Bool, isLocalFile: Bool)? {
        guard let item = PlaybackCoordinator.makeItem(src, stream: stream) else { return nil }
        if case .file = src {
            item.preferredForwardBufferDuration = 0
        } else if prefersLowLatency {
            item.preferredForwardBufferDuration = 0
        } else if autonomous {
            // PiP autonomy (1.0.62, upstream semantics): in PiP the
            // system owns stall recovery, so give AVPlayer the full
            // upstream forward buffer instead of the inline fast-start
            // 1 s bar that emptied on every PiP seek/stall.
            item.preferredForwardBufferDuration = 30
        } else {
            // Start low (1.0.42, 1 s in 1.0.45): a large forward buffer
            // raised the first-frame bar after every seek/resume on a slow
            // CDN. Restored to 6 s only after playback has actually
            // advanced (`restoreForwardBufferWhenPlaying`).
            item.preferredForwardBufferDuration = 6 // cushion, seek faster (user 2026-12-24)
        }
        let itemURL: URL? = {
            switch src {
            case .file(let u), .direct(let u), .remote(let u, _): return u
            case .stream(_, let s): return URL(string: s)
            }
        }()
        let detectedContainer = itemURL.map { MediaContainer.of($0, stream: stream) } ?? MediaContainer.from(mime: stream?.format)
        let itemExpectsVideo = detectedContainer != .audio
        let itemIsHLS = detectedContainer == .hls || stream?.kind == .hls || stream?.kind == .hlsAES || (itemURL?.path.lowercased().hasSuffix(".m3u8") == true)
        let isLocalFile: Bool = { if case .file = src { return true }; return false }()
        item.nowPlayingInfo = [MPMediaItemPropertyTitle: title]
        return (item, itemExpectsVideo, itemIsHLS, isLocalFile)
    }

    private func attachItemObservers(_ item: AVPlayerItem, gen: Int) {
        attachVideoOutput(to: item)
        // Resume on data arrival (1.0.48): first playImmediately with no
        // data lands in waitingToPlayAtSpecifiedRate, not .paused, so the
        // old == .paused guard swallowed the arrival event and the first
        // frame sat still until a seek re-issued play. Accept any
        // non-playing state, and watch likelyToKeepUp as a second arrival
        // signal (bufferEmpty may have flipped during the resume seek,
        // before play intent was registered, and never fires again).
        bufferObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.generation == gen, !item.isPlaybackBufferEmpty,
                      let rate = self.playIntentRate, self.player.currentItem === item,
                      self.player.timeControlStatus != .playing else { return }
                // Stall hysteresis (1.0.54): mid-playback, bufferEmpty
                // flipping false means *some* data, not enough — resuming
                // on it re-emptied within a second and self-paused again
                // (frequent stall / auto-pause loop). Require a cushion
                // once a frame has rendered; first play / seek landing
                // (no frame at the new position yet) still starts fast.
                // The keepUp observer and the coordinator tick remain as
                // backstops if this gate never opens.
                // PiP included with a deeper cushion (1.0.63): the
                // observers used to exclude PiP entirely, so a PiP stall
                // had no engine-side recovery at all. Explicit play
                // does not bypass the cushion in PiP (flap), and the
                // resume is plain play() so waits=true semantics hold.
                self.explicitPlayPending = false
                self.transport.suppress(for: 0.25)
                if self.autonomous { self.player.play() }
                else { self.player.playImmediately(atRate: rate) }
            }
        }
        keepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.generation == gen, item.isPlaybackLikelyToKeepUp,
                      let rate = self.playIntentRate, self.player.currentItem === item,
                      self.player.timeControlStatus != .playing else { return }
                // PiP cushion gate (1.0.63): keepUp alone can fire on a
                // thin buffer; require a real lead before re-asserting.
                self.explicitPlayPending = false
                self.transport.suppress(for: 0.25)
                if self.autonomous { self.player.play() }
                else { self.player.playImmediately(atRate: rate) }
            }
        }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.generation == gen, item.status == .failed else { return }
                #if DEBUG
                let ns = item.error as NSError?
                let under = (ns?.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain) \($0.code)" } ?? "-"
                NSLog("%@", "[STV] avplayer item failed \(ns?.domain ?? "-") \(ns?.code ?? 0) under=\(under)")
                #endif
                self.onFailed?(item.error)
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                // A stalled stream can end well before the real finish; the queue would
                // silently advance to the next episode. Intercept: drop the queued item,
                // freeze where it stopped, and report a plain end so the coordinator
                // reopens this episode instead.
                let at = item.currentTime().seconds, end = item.duration.seconds
                if end.isFinite, end > 0, at.isFinite, at < end - max(10, end * 0.03) {
                    self.frozenEarlyEnd = (at, end)
                    self.clearQueuedNext()
                    self.player.pause()
                    self.onEnded?()
                    return
                }
                if let q = self.queuedItem, (self.player.currentItem === q || self.player.items().contains(q)) {
                    if self.player.currentItem === q {
                        self.promoteQueuedItem(q, notify: true)
                    }
                    return
                }
                self.onEnded?()
            }
        }
    }

    private func handleCurrentItemChanged(_ nextItem: AVPlayerItem?) {
        guard !ignoreCurrentItemChange else { return }
        guard let nextItem, let q = queuedItem, nextItem === q else { return }
        promoteQueuedItem(q, notify: true)
    }

    private func promoteQueuedItem(_ item: AVPlayerItem, notify: Bool) {
        guard let q = queuedItem, q === item, let nextIndex = queuedIndex else { return }
        queuedItem = nil
        queuedIndex = nil
        queuedStatusObservation = nil
        latestFrozenFrame = nil
        player.actionAtItemEnd = .pause
        generation += 1
        let gen = generation
        expectsVideo = queuedExpectsVideo
        isHLSItem = queuedIsHLS
        loadedStart = 0
        awaitingFirstPlay = false
        audioGroup = nil; legibleGroup = nil; audioTracks = []; subtitleTracks = []; selectedAudio = nil; selectedSubtitle = nil
        attachItemObservers(item, gen: gen)
        restoreForwardBufferWhenPlaying(gen: gen)
        Task { [weak self] in await self?.refreshTracks(item) }
        if notify {
            onSeamlessAdvance?(nextIndex)
        }
    }

    @discardableResult
    func enqueueNext(_ src: PlaybackCoordinator.Source, stream: HGStream?, index: Int, title: String) -> Bool {
        guard let currentItem = player.currentItem else { return false }
        if queuedIndex == index, let q = queuedItem, player.items().contains(q), q.status != .failed {
            player.actionAtItemEnd = .advance
            return true
        }
        clearQueuedNext()
        guard let built = buildPreparedItem(src, stream: stream, title: title) else { return false }
        guard player.canInsert(built.item, after: currentItem) else { return false }
        player.insert(built.item, after: currentItem)
        queuedItem = built.item
        queuedIndex = index
        queuedExpectsVideo = built.expectsVideo
        queuedIsHLS = built.isHLS
        player.actionAtItemEnd = .advance
        queuedStatusObservation = built.item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.queuedItem === item, item.status == .failed else { return }
                self.clearQueuedNext()
            }
        }
        return true
    }

    func clearQueuedNext() {
        queuedStatusObservation = nil
        let cur = player.currentItem
        if let q = queuedItem, q !== cur {
            player.remove(q)
        }
        for item in player.items() where item !== cur {
            player.remove(item)
        }
        queuedItem = nil
        queuedIndex = nil
        player.actionAtItemEnd = .pause
    }

    @discardableResult
    func advanceToQueuedNext(expectedIndex: Int) -> Bool {
        guard let q = queuedItem, queuedIndex == expectedIndex, q.status != .failed, player.items().contains(q) else {
            return false
        }
        ignoreCurrentItemChange = true
        player.advanceToNextItem()
        ignoreCurrentItemChange = false
        guard player.currentItem === q else {
            clearQueuedNext()
            return false
        }
        promoteQueuedItem(q, notify: false)
        return true
    }

    func load(_ src: PlaybackCoordinator.Source, stream: HGStream?, start: Double?, title: String) async throws {
        frozenEarlyEnd = nil
        generation += 1
        let gen = generation
        transport.acceptingRequests = false
        transport.expectPaused(true)
        transport.suppress(for: 0.5)
        statusObservation = nil
        cancelReadyWait()
        ignoreCurrentItemChange = true
        clearQueuedNext()
        player.currentItem?.cancelPendingSeeks()
        guard let built = buildPreparedItem(src, stream: stream, title: title) else {
            ignoreCurrentItemChange = false
            throw URLError(.badURL)
        }
        let item = built.item
        expectsVideo = built.expectsVideo
        isHLSItem = built.isHLS
        let resumeStart = start ?? 0
        let isLocalFile = built.isLocalFile
        loadedStart = resumeStart
        // First play of any network item (fresh or resume) starts on first decodable
        // data via playImmediately instead of waiting out the stall prediction.
        awaitingFirstPlay = !isLocalFile
        player.volume = 1.0
        audioGroup = nil; legibleGroup = nil; audioTracks = []; subtitleTracks = []; selectedAudio = nil; selectedSubtitle = nil
        player.replaceCurrentItem(with: item)
        ignoreCurrentItemChange = false
        attachItemObservers(item, gen: gen)
        if resumeStart > 0 {
            // Seek straight away, before readyToPlay (1.0.42): waiting for ready first
            // made AVPlayer fetch segment 0, which then competed with the resume
            // segment for the CDN. A pre-ready seek is queued by AVPlayer and loads
            // around the target instead.
            let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
            let target = CMTime(seconds: resumeStart, preferredTimescale: 600)
            if !(await item.seek(to: target, toleranceBefore: tol, toleranceAfter: tol)) {
                // Seek interrupted (slow manifest): retry once instead of silently
                // playing from 0 after a reopen/resume.
                try? await Task.sleep(for: .milliseconds(500))
                guard generation == gen else { throw CancellationError() }
                _ = await item.seek(to: target, toleranceBefore: tol, toleranceAfter: tol)
            }
        } else if isLocalFile {
            await waitForReady(item, gen: gen, timeout: 1.5)
            guard generation == gen else { throw CancellationError() }
        }
        guard generation == gen else { throw CancellationError() }
        if item.status == .failed { throw item.error ?? URLError(.cannotOpenFile) }
        restoreForwardBufferWhenPlaying(gen: gen)
        transport.suppress(for: 0.35)
        transport.acceptingRequests = true
        Task { [weak self] in await self?.refreshTracks(item) }
    }

    private func waitForReady(_ item: AVPlayerItem, gen: Int, timeout: Double) async {
        guard item.status == .unknown, generation == gen else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            readyContinuation = cont
            readyObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.generation == gen, item.status != .unknown else { return }
                    self.cancelReadyWait()
                }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self, self.generation == gen else { return }
                self.cancelReadyWait()
            }
        }
    }

    private func cancelReadyWait() {
        readyObservation = nil
        if let cont = readyContinuation {
            readyContinuation = nil
            cont.resume()
        }
    }

    /// Set by `load`: the first play of an item starts on the first decodable data instead of waiting until
    /// AVPlayer predicts it can play through (that prediction is what makes slow CDNs sit on a spinner).
    private var awaitingFirstPlay = false
    private var loadedStart = 0.0
    private var expectsVideo = true
    private var isHLSItem = false

    /// AVPlayer only supports normal A/V playback up to 2.0×; above 2.0× HLS either stalls (`canPlayFastForward == false`)
    /// or enters silent I-frame trick play (keyframe slideshow). Clamp when MPV handover is unavailable (e.g. PiP).
    private func safeAVRate(_ rate: Double) -> Float {
        guard rate > 2.0 else { return Float(rate) }
        if isHLSItem { return 2.0 }
        if let item = player.currentItem, item.status == .readyToPlay, !item.canPlayFastForward {
            return 2.0
        }
        return Float(rate)
    }

    // MARK: Frozen frame (1.0.45)

    private func attachVideoOutput(to item: AVPlayerItem) {
        guard expectsVideo else { return }
        if videoOutputItem === item, videoOutput != nil { return }
        if let old = videoOutput, let oldItem = videoOutputItem { oldItem.remove(old) }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        item.add(output)
        videoOutput = output
        videoOutputItem = item
    }

    func refreshFrozenFrameCache() {
        guard Date().timeIntervalSince(lastFrozenCaptureAt) >= 1 else { return }
        _ = captureFrozenFrameNow()
    }

    @discardableResult
    func captureFrozenFrameNow() -> UIImage? {
        guard expectsVideo, let output = videoOutput,
              let item = player.currentItem, item === videoOutputItem,
              item.status == .readyToPlay, item.presentationSize.width > 0 else {
            return latestFrozenFrame
        }
        // While buffering/paused there is no NEW pixel buffer, and host-time
        // mapping can miss; fall back to the item's current time so the
        // frame already on screen is captured (1.0.51).
        let hostTime = CACurrentMediaTime()
        let hostItemTime = output.itemTime(forHostTime: hostTime)
        let buffer = (hostItemTime.isNumeric && output.hasNewPixelBuffer(forItemTime: hostItemTime)
            ? output.copyPixelBuffer(forItemTime: hostItemTime, itemTimeForDisplay: nil) : nil)
            ?? output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil)
        guard let buffer else { return latestFrozenFrame }
        lastFrozenCaptureAt = Date()
        // Process off-main and publish back; callers get the cache (≤1 s
        // old) and the coordinator tick retries freeze until it lands.
        // Synchronous CI render + downsample of a 1080p frame on the main
        // thread every second stuttered rotation and back transitions.
        guard !frozenCaptureInFlight else { return latestFrozenFrame }
        frozenCaptureInFlight = true
        let epoch = frozenEpoch
        let context = frozenCIContext
        frozenQueue.async { [weak self] in
            let ci = CIImage(cvPixelBuffer: buffer)
            var image: UIImage?
            if let cg = context.createCGImage(ci, from: ci.extent) {
                let down = FrozenFrameImage.downsampled(UIImage(cgImage: cg))
                if !FrozenFrameImage.isNearBlack(down) { image = down }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.frozenCaptureInFlight = false
                if let image, epoch == self.frozenEpoch { self.latestFrozenFrame = image }
            }
        }
        return latestFrozenFrame
    }

    func clearFrozenFrameCache() { frozenEpoch += 1; latestFrozenFrame = nil }

    func play(rate: Double) {
        let r = safeAVRate(rate)
        playIntentRate = r
        explicitPlayPending = player.timeControlStatus != .playing
        transport.expectPaused(false)
        transport.suppress()
        player.defaultRate = r
        // Always playImmediately when not actually playing (1.0.48):
        // plain play() can settle into waiting and never start, which is
        // how first-tap sat on a still frame. awaitingFirstPlay kept for
        // state bookkeeping only.
        awaitingFirstPlay = false
        // Upstream cushion semantics: plain play() + waits=true,
        // AVPlayer parks in waiting and resumes itself.
        player.play()
    }

    /// Restore the 6 s forward buffer once the item is actually rendering; until then
    /// the low initial value keeps the first-frame bar down after load/seek/resume.
    private func restoreForwardBufferWhenPlaying(gen: Int) {
        guard !prefersLowLatency, !autonomous else { return }
        Task { @MainActor [weak self] in
            for step in 0..<240 {
                guard let self, self.generation == gen, let item = self.player.currentItem else { return }
                if item.preferredForwardBufferDuration >= 12 { return }
                // Delayed + capped (1.0.52b): raising to 12 s made
                // AVPlayer pull 2-3 segments ahead through the proxy at
                // urgent priority, competing with the prefetcher's lead
                // and churning the urgent gate every segment. 6 s (~one
                // segment, joining the chain feed) after 6 s of playback;
                // the prefetcher owns the multi-segment lead.
                // Fallback (1.0.54): a stall-heavy start/seek may never
                // advance 6 s past loadedStart, leaving the 1 s buffer
                // in place for good — every segment then empties and
                // self-pauses. Restore after ~10 s with a frame up
                // regardless of clock progress.
                if self.hasRenderedFrame,
                   self.currentTime > self.loadedStart + 6 || step >= 40 {
                    item.preferredForwardBufferDuration = 12
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func pause() {
        playIntentRate = nil
        explicitPlayPending = false
        seekResumeIntent = false
        transport.expectPaused(true)
        transport.suppress()
        player.pause()
    }

    func setRate(_ rate: Double) {
        let r = safeAVRate(rate)
        transport.suppress()
        player.defaultRate = r
        if player.rate != 0 { player.rate = r }
    }

    /// Outstanding seek ids: `isSeeking` stays true until each seek's completion
    /// fires (a cancelled seek completes with false), even though `seek` itself
    /// no longer awaits completion.
    private var outstandingSeeks: Set<Int> = []
    private var seekSerial = 0
    /// A seek issued while playing must land playing (1.0.46). Cleared by an
    /// explicit pause()/stop() so a user pause during the seek still wins.
    private var seekResumeIntent = false

    func seek(to seconds: Double) async {
        guard let item = player.currentItem, item.status != .failed else { return }
        // 1.0.75: no synchronous frozen-frame capture on seek — the live
        // surface shows the landing frame directly (user chose exact
        // landing without the frozen layer / cancel-redownload path).
        let gen = generation
        seekSerial += 1
        let serial = seekSerial
        outstandingSeeks.insert(serial)
        transport.suppress(for: 0.4)
        player.volume = 1.0
        // 1.0.75: keep the 6 s cushion during seek instead of raising the
        // forward-buffer bar to 12 s — raising it made the player wait to
        // accumulate more before rendering the landing frame.
        // awaitingFirstPlay makes the coordinator's next play() use
        // playImmediately instead of the stall-minimising wait.
        if !prefersLowLatency, !autonomous { item.preferredForwardBufferDuration = 6 }
        awaitingFirstPlay = true
        loadedStart = max(0, seconds)
        let wasPlaying = player.timeControlStatus != .paused
        if wasPlaying { seekResumeIntent = true }
        // 1.0.91 latest-wins serial: this seek is awaited to
        // completion by the coordinator loop, and a newer target
        // only replaces the coordinator's pending slot (queue depth
        // 1) instead of issuing another AVPlayer seek. The old code
        // returned immediately and cancelled only when the target
        // was >15 s from the player clock — fast-rewind targets sit
        // near the unmoving clock, so ~20 seeks queued inside
        // AVPlayer and the picture froze buffering (user video
        // 2026-12-29, -310). cancelPendingSeeks now only fires via
        // cancelInFlightSeek() when the new target is >60 s from
        // the in-flight one. playImmediately still fires before
        // completion so the player does not sit paused landing.
        // 0.75 s tolerance: frame-exact seeks force AVPlayer to fetch/decode from a precise
        // point on a slow CDN; landing within a GOP of the target starts far sooner.
        // Asymmetric tolerance (1.0.52): never land before the target —
        // landing up to 0.75 s early replayed that slice on every
        // fast-forward. After-tolerance keeps the fast start.
        // 1.0.76 user chose PiP-style landing: tolerance ±2 s lands on
        // the nearest keyframe so the picture follows the seek on cold
        // segments; landing may differ from target by a second or two.
        let tolBefore = CMTime(seconds: 2.0, preferredTimescale: 600)
        let tolAfter = CMTime(seconds: 2.0, preferredTimescale: 600)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        item.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600),
                  toleranceBefore: tolBefore, toleranceAfter: tolAfter) { [weak self] finished in
            Task { @MainActor in
                cont.resume()
                guard let self else { return }
                self.outstandingSeeks.remove(serial)
                guard finished, self.generation == gen, serial == self.seekSerial,
                      self.player.currentItem === item else { return }
                self.transport.suppress(for: 0.25)
                self.restoreForwardBufferWhenPlaying(gen: gen)
                // Resume on intent, not current status (1.0.46): after a
                // long seek stall AVPlayer may already have dropped to
                // .paused by completion time, and gating on
                // timeControlStatus left it paused for good.
                if self.seekResumeIntent || self.player.timeControlStatus != .paused {
                    self.seekResumeIntent = false
                    self.awaitingFirstPlay = false
                    if self.autonomous { self.player.play() }
                    else { self.player.playImmediately(atRate: self.player.defaultRate > 0 ? self.player.defaultRate : 1) }
                }
            }
        }
        if wasPlaying {
            // Start on the first decodable data at the target rather than waiting
            // for the seek to complete / the forward buffer to accumulate.
            awaitingFirstPlay = false
            if autonomous { player.play() }
            else { player.playImmediately(atRate: player.defaultRate > 0 ? player.defaultRate : 1) }
        }
        }
    }

    func cancelInFlightSeek() {
        player.currentItem?.cancelPendingSeeks()
    }

    func stop() {
        playIntentRate = nil
        explicitPlayPending = false
        subtitleSelectionDesired = false
        desiredSubtitleID = nil
        bufferObservation = nil
        keepUpObservation = nil
        outstandingSeeks = []
        seekSerial += 1
        seekResumeIntent = false
        transport.acceptingRequests = false
        transport.suppress(for: 0.5)
        generation += 1
        statusObservation = nil
        cancelReadyWait()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        ignoreCurrentItemChange = true
        clearQueuedNext()
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        player.removeAllItems()
        ignoreCurrentItemChange = false
    }

    var currentTime: Double {
        if let frozenEarlyEnd { return frozenEarlyEnd.at }
        return player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0
    }
    var duration: Double {
        if let frozenEarlyEnd { return frozenEarlyEnd.end }
        guard let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 else { return 0 }
        return d
    }
    var bufferedUntil: Double {
        // 1.0.70 diag: bufLead=-1756 meant this returned 0 with the
        // clock at 1756 (no loaded range containing the playhead).
        // Lead is never negative: no containing/ahead range = lead 0.
        let t = currentTime
        guard let ranges = player.currentItem?.loadedTimeRanges.map(\.timeRangeValue) else { return t }
        let ends = ranges.map { ($0.start + $0.duration).seconds }.filter { $0 >= t }
        return ends.min() ?? t
    }
    /// True when the inline AVPlayerLayer is mounted on screen and must actually display decoded video frames.
    private var requiresVisibleVideoFrame: Bool {
        expectsVideo
            && view.window != nil
            && !isPiPActive
            && pipController?.isPictureInPictureActive != true
            && view.playerLayer.player === player
    }
    var presentationSize: CGSize { player.currentItem?.presentationSize ?? .zero }
    var hasRenderedFrame: Bool {
        guard let item = player.currentItem, item.status == .readyToPlay else { return false }
        // No timeControlStatus == .playing requirement (1.0.45): a paused /
        // waiting player with a decoded frame on screen has rendered.
        if expectsVideo, item.presentationSize.width <= 0 { return false }
        if requiresVisibleVideoFrame {
            return view.playerLayer.isReadyForDisplay && item.presentationSize.width > 0
        }
        if currentTime > loadedStart + 0.05 { return true }
        return view.playerLayer.isReadyForDisplay && (!expectsVideo || item.presentationSize.width > 0)
    }
    var droppedVideoTrack: Bool {
        guard expectsVideo, let item = player.currentItem, item.status == .readyToPlay else { return false }
        guard player.timeControlStatus == .playing else { return false }
        let elapsed = currentTime - loadedStart
        if item.presentationSize.width <= 0 {
            if elapsed > 0.65 { return true }
            if elapsed > 0.35, !item.tracks.isEmpty {
                let hasEnabledVideo = item.tracks.contains { $0.isEnabled && $0.assetTrack?.mediaType == .video }
                if !hasEnabledVideo { return true }
            }
            return false
        }
        // Container metadata declared dimensions (e.g. 4K 3840x2160), yet audio keeps advancing while
        // the visible AVPlayerLayer never became ready to display a single decoded frame.
        if requiresVisibleVideoFrame, !view.playerLayer.isReadyForDisplay, elapsed > 1.2 {
            return true
        }
        return false
    }
    var isVideoSurfaceHealthy: Bool {
        guard expectsVideo, !isPiPActive, pipController?.isPictureInPictureActive != true else { return true }
        guard let item = player.currentItem, item.status == .readyToPlay, player.timeControlStatus == .playing else { return true }
        if view.window == nil { return true } // not on screen yet (PiP restore): not black screen
        if view.playerLayer.player !== player { return false }
        if item.presentationSize.width <= 0 { return false }
        if view.window != nil && (view.isHidden || view.alpha < 0.01 || !view.playerLayer.isReadyForDisplay) { return false }
        return true
    }
    func recoverVideoSurface() {
        guard !isPiPActive, pipController?.isPictureInPictureActive != true else { return }
        view.isHidden = false
        view.alpha = 1
        // Re-binding AVPlayerLayer.player forces CoreMedia's FigVideoLayer compositor to re-attach after
        // Control Center / background / PiP / media-server hiccups without disrupting audio playback.
        view.playerLayer.player = nil
        view.playerLayer.player = player
        view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        view.setNeedsLayout()
        if let item = player.currentItem, item.status == .readyToPlay {
            let now = player.currentTime()
            if now.isNumeric && now.seconds.isFinite && now.seconds > 0 {
                transport.suppress(for: 0.35)
                item.seek(to: now, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
            }
        }
    }
    var isSeeking: Bool { !outstandingSeeks.isEmpty }
    var isWaiting: Bool { player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
    var itemFailed: Bool { player.currentItem?.status == .failed }
    var isPaused: Bool { player.timeControlStatus == .paused }
    var muted: Bool { get { player.isMuted } set { player.isMuted = newValue } }
    var maxRate: Double { 3.0 }
    var fill: Bool = false {
        didSet { view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect }
    }

    // MARK: Tracks (AVMediaSelection)

    /// `displayName` is "Unknown language" (in the system's language) for tracks without one.
    private static func title(_ o: AVMediaSelectionOption, _ fallback: String) -> String {
        let tag = o.extendedLanguageTag ?? o.locale?.identifier ?? ""
        let named = o.commonMetadata.contains { $0.commonKey == .commonKeyTitle }
        return (tag.isEmpty || tag == "und") && !named ? fallback : o.displayName(with: Locale(identifier: "zh-Hans"))
    }

    private func refreshTracks(_ item: AVPlayerItem) async {
        if let g = try? await item.asset.loadMediaSelectionGroup(for: .audible) {
            audioGroup = g
            audioTracks = g.options.enumerated().map { MediaTrack(id: $0.offset, title: Self.title($0.element, "音轨 \($0.offset + 1)"), language: $0.element.extendedLanguageTag) }
            selectedAudio = item.currentMediaSelection.selectedMediaOption(in: g).flatMap { g.options.firstIndex(of: $0) }
        }
        if let g = try? await item.asset.loadMediaSelectionGroup(for: .legible) {
            legibleGroup = g
            subtitleTracks = g.options.enumerated().map { MediaTrack(id: $0.offset, title: Self.title($0.element, "字幕 \($0.offset + 1)"), language: $0.element.extendedLanguageTag) }
            if subtitleSelectionDesired {
                applyDesiredSubtitleSelection(item: item, group: g)
            } else {
                selectedSubtitle = item.currentMediaSelection.selectedMediaOption(in: g).flatMap { g.options.firstIndex(of: $0) }
            }
        }
    }

    func selectAudio(_ id: Int) {
        guard let item = player.currentItem, let g = audioGroup, g.options.indices.contains(id) else { return }
        item.select(g.options[id], in: g); selectedAudio = id
    }

    func selectSubtitle(_ id: Int?) {
        subtitleSelectionDesired = true
        desiredSubtitleID = id
        guard let item = player.currentItem, let g = legibleGroup else { return }
        applyDesiredSubtitleSelection(item: item, group: g)
    }

    /// Forget the desired selection (embedded-only source after an
    /// external-route episode): the rendition's own DEFAULT stands.
    func resetSubtitleSelectionPreference() {
        subtitleSelectionDesired = false
        desiredSubtitleID = nil
    }

    private func applyDesiredSubtitleSelection(item: AVPlayerItem, group g: AVMediaSelectionGroup) {
        if let id = desiredSubtitleID, g.options.indices.contains(id) {
            item.select(g.options[id], in: g)
            selectedSubtitle = id
        } else {
            item.select(nil, in: g)
            selectedSubtitle = nil
        }
    }

    var subtitleText: String? { nil }   // AVPlayer renders legible output itself

    func tech(stream: HGStream?) async -> PlayerTech {
        guard let item = player.currentItem else { return PlayerTech() }
        var t = await PlayerTech.read(item, stream: stream)
        t.engine = kind.short
        if audioGroup == nil, legibleGroup == nil, let item = player.currentItem { await refreshTracks(item) }
        return t
    }

    var avPlayer: AVPlayer? { player }
    var pipIdentity: ObjectIdentifier? { ObjectIdentifier(view.playerLayer) }
    func makePiPController() -> AVPictureInPictureController? {
        let controller = AVPictureInPictureController(playerLayer: view.playerLayer)
        pipController = controller
        return controller
    }
    func setPiPActive(_ active: Bool) {
        isPiPActive = active
        // PiP autonomy (1.0.62): upstream AVPlayer semantics while
        // the PiP window is up — waits to minimise stalling and a
        // 12 s forward buffer, so AVKit seeks/stalls recover by
        // themselves instead of dropping to .paused and depending
        // on coordinator re-asserts that five versions could not
        // time reliably in the background. Inline keeps the Fork
        // fast-start policy the user tested there.
        player.automaticallyWaitsToMinimizeStalling = true
        if !prefersLowLatency, let item = player.currentItem {
            item.preferredForwardBufferDuration = active ? 30 : 12
        }
        if active, playIntentRate != nil, player.timeControlStatus == .paused {
            player.play()
        }
        if !active { transport.suppress() }
    }
    func setBackgroundGraceAutonomy(_ enabled: Bool) {
        backgroundGraceAutonomy = enabled
        player.automaticallyWaitsToMinimizeStalling = true
        if !prefersLowLatency, !isPiPActive, let item = player.currentItem {
            item.preferredForwardBufferDuration = autonomous ? 30 : 12
        }
        // Layer stays attached: automatic PiP may still start.
    }
    func setBackgroundAudioOnly(_ enabled: Bool) {
        backgroundAudioOnly = enabled
        // Lock-screen seek autonomy (1.0.64): waits=true + plain
        // play, so a cold landing parks in waiting and resumes
        // itself instead of self-pausing then recovering.
        player.automaticallyWaitsToMinimizeStalling = true
        // Buffer aligns with autonomy (1.0.66): lock-screen seeks got
        // waits+plain play in 1.0.64 but kept the inline 1 s bar.
        // Guard PiP: willStart sets PiP active before clearing
        // background-audio, its 30 s must not be knocked back to 6.
        if !prefersLowLatency, !isPiPActive, let item = player.currentItem {
            item.preferredForwardBufferDuration = enabled ? 30 : 12
        }
        if enabled {
            if !isPiPActive, pipController?.isPictureInPictureActive != true,
               view.playerLayer.player != nil {
                view.playerLayer.player = nil
            }
        } else {
            if view.playerLayer.player !== player {
                view.playerLayer.player = player
            }
        }
    }
    var routeLabel: String { "AVPlayer" }
}
