import AVFoundation
import AVKit
import MediaPlayer
import Combine
import UIKit

/// Fresh-address refresh policy (1.0.42): a dead segment token (401/403/404) or a stall
/// may re-resolve the address (plugin play() again) at the same position at most twice;
/// the ordinary path still requires the address to actually be old.
/// Stall recovery order (1.0.45): a stall first reopens on the SAME proxy
/// token (cache, partials and prefetcher survive); only an auth failure
/// (dead token) or zero bytes for the target segment may refresh the
/// address, which deletes the cache. The old order refreshed on any stall,
/// so a slow-but-alive CDN lost its cache and restarted from zero.
enum StallRecoveryPolicy {
    static let maxSameTokenReopensPerPosition = 2
    enum Action: Equatable { case sameTokenReopen, refreshAddress, fallThrough }
    static func decide(stalled: Bool, deadToken: Bool, targetBytes: Int?,
                       sameTokenReopensAtPosition: Int) -> Action {
        if deadToken { return .refreshAddress }
        guard stalled else { return .fallThrough }
        if targetBytes == 0 { return .refreshAddress }
        if sameTokenReopensAtPosition < maxSameTokenReopensPerPosition { return .sameTokenReopen }
        return .fallThrough
    }
}

enum AddressRefreshPolicy {
    static let maxRefreshesPerPosition = 2
    static func positionBucket(_ seconds: Double) -> Int { Int(max(0, seconds) / 10) }
    static func shouldRefresh(force: Bool, refreshesAtPosition: Int,
                              addressAge: TimeInterval?, openedBeforeResolve: Bool) -> Bool {
        guard refreshesAtPosition < maxRefreshesPerPosition else { return false }
        if force { return true }
        guard let addressAge else { return false }
        return openedBeforeResolve || addressAge > 60
    }
}

/// Connection-lost recovery (1.0.50): -1005 (network connection lost) /
/// -1004 (cannot connect) after a seek — loopback proxy socket or upstream
/// CDN alike — retries automatically at the same position instead of
/// spending the generic maxFailures budget: heal the proxy listener and
/// reopen on the same token/address twice, then refresh the address
/// (fresh play() token) once, with 0.5/1.5/3 s backoff. The budget is
/// per position bucket and independent of `Attempts.failures`; it is
/// cleared once playback progresses again (Controls tick), so repeated
/// fast-forwards that each recover never accumulate into the retry card.
/// Only when all three retries fail at the same spot does the failure
/// fall through to the generic ladder (other core/stream/line, then card).
enum ConnectionLostRecoveryPolicy {
    static let maxRetriesPerPosition = 3
    static let backoffSeconds: [Double] = [0.5, 1.5, 3.0]
    enum Action: Equatable { case healAndSameTokenReopen, refreshAddress, fallThrough }

    /// -1004/-1005 anywhere in the underlying-error chain, or the MPV
    /// equivalent (END_FILE -13/-17). A stale loopback route is treated
    /// the same by the caller: its socket is gone whatever the code says.
    static func isConnectionLost(_ error: Error?) -> Bool {
        if MPVPlayerEngine.Failure.isConnectionLostEquivalent(error) { return true }
        guard let ns = error as NSError? else { return false }
        if ns.domain == NSURLErrorDomain,
           ns.code == NSURLErrorCannotConnectToHost || ns.code == NSURLErrorNetworkConnectionLost {
            return true
        }
        return (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { isConnectionLost($0) } ?? false
    }

    static func action(retriesAtPosition: Int) -> Action {
        switch retriesAtPosition {
        case 0, 1: return .healAndSameTokenReopen
        case 2: return .refreshAddress
        default: return .fallThrough
        }
    }

    static func delay(retriesAtPosition: Int) -> Double {
        backoffSeconds[min(max(retriesAtPosition, 0), backoffSeconds.count - 1)]
    }
}

@MainActor
extension PlaybackCoordinator {
    // MARK: Rate

    func applyRate(_ rate: Double) {
        if isLive {
            if wantsPlayback, !interrupted, readyIndex != nil { engine.setRate(1.0) }
            return
        }
        let r = Self.nearestStep(rate)
        let clamped = min(r, engine.maxRate)
        playbackRate = clamped
        // AVPlayer only renders normal audio + full-frame video up to 2.0×; above 2.0× (`2.5×`, `3.0×`) seamlessly
        // hand over to MPV (`libmpv` + `scaletempo2` + `framedrop=vo`) when in Auto mode so locked AVPlayer stays locked.
        if clamped > 2.0, suppliedEngine == nil, engine.kind == .avplayer,
           !PlayerEngineSettings.isLocked(),
           !pipActive, !continuePiP, !backgrounded,
           let i = current, readyIndex == i,
           let src = openedSource ?? prepared[i],
           !(attempts[i]?.engines.contains(.mpv) ?? false),
           mpv?.supports(src) == true {
            let pos = max(0, seekHold?.target ?? engine.currentTime)
            if pos > 0.05 { carryPosition = (i, pos) }
            activate(i)
            return
        }
        if clamped > 2.0, suppliedEngine == nil, engine.kind == .avplayer, PlayerEngineSettings.preferred == .avplayer {
            notice = "已锁定系统播放器，部分片源最高支持 2.0×"
        }
        if wantsPlayback, !interrupted, readyIndex != nil { engine.setRate(clamped) }
    }

    func lockRate(_ rate: Double) {
        guard !isLive else { return }
        let r = Self.nearestStep(rate)
        lockedRate = r == 1.0 ? nil : r
        UserDefaults.standard.set(r, forKey: "stv.player.rate")
        applyRate(r)
    }

    func unlockRate() {
        guard !isLive else { return }
        lockedRate = nil
        UserDefaults.standard.set(1.0, forKey: "stv.player.rate")
        applyRate(1.0)
    }

    func setSleepTimer(_ mode: Int, onTriggered: ((String) -> Void)? = nil) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepMode = mode
        onSleepTriggered = onTriggered
        if mode == -1 {
            clearQueuedNextItem()
        } else if autoNext, let cur = current, readyIndex == cur {
            tryEnqueuePreparedNext(after: cur)
        }
        guard mode > 0 else { return }
        sleepTimerTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(mode * 60)) } catch { return }
            guard let self, self.sleepMode == mode else { return }
            self.sleepMode = 0
            self.sleepTimerTask = nil
            self.setPaused(true)
            self.onSleepTriggered?("定时关闭已暂停")
        }
    }

    func restoreLockedOrNormal() {
        applyRate(lockedRate ?? 1.0)
    }

    static func nearestStep(_ rate: Double) -> Double {
        rateSteps.min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 1.0
    }

    static func stepIndex(of rate: Double) -> Int {
        let r = nearestStep(rate)
        return rateSteps.firstIndex(of: r) ?? rateSteps.firstIndex(of: 1.0) ?? 0
    }

    static func formatRate(_ rate: Double) -> String {
        if rate == Double(Int(rate)) { return "\(Int(rate))x" }
        let s = String(format: "%.2f", rate)
        return s.replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression) + "x"
    }

    // MARK: Activation

    /// True when the latest episode change came from automatic next-episode advance (keeps playback chrome hidden).

    func clearQueuedNextItem() {
        queuedNextIndex = nil
        queuedNextSource = nil
        queuedNextContainer = .unknown
        engine.clearQueuedNext()
    }

    private func canEnqueueNext(after i: Int) -> Bool {
        !isLive && replay == nil && autoNext && sleepMode != -1 && wantsPlayback && episodes.indices.contains(i + 1)
    }

    func tryEnqueuePreparedNext(after i: Int, token: UUID? = nil) {
        if let token, activation != token { return }
        guard canEnqueueNext(after: i), readyIndex == i else {
            clearQueuedNextItem()
            return
        }
        let target = i + 1
        guard let src = prepared[target] else { return }
        guard engine.supports(src) else { return }
        let nextContainer: MediaContainer = {
            switch src {
            case .file(let u), .direct(let u):
                let c = MediaContainer.from(url: u)
                return c == .unknown ? .mp4 : c
            case .stream(_, let s):
                return URL(string: s).map { MediaContainer.of($0, stream: chosen[target]) } ?? .unknown
            case .remote(let u, _):
                let known = MediaContainer.of(u, stream: chosen[target])
                return known != .unknown ? known : (probed[u.absoluteString] ?? .unknown)
            }
        }()
        // Only queue into the active engine if the same engine would be chosen for `i + 1`.
        guard chooseEngine(target, src, nextContainer)?.kind == engine.kind else { return }
        let title = detail?.title ?? series.title
        let enqueueSrc: Source = engine.kind == .avplayer
            ? avPlayerSubtitleMasterSource(src, index: target) : src
        if engine.enqueueNext(enqueueSrc, stream: chosen[target], index: target, title: title) {
            queuedNextIndex = target
            queuedNextSource = src
            queuedNextContainer = nextContainer
        }
    }

    func select(_ index: Int?, autoAdvance: Bool = false) {
        guard let index, index != current, episodes.indices.contains(index) else { return }
        let prevIndex = current
        let prevDur: Double = {
            if duration > 0 { return duration }
            if let prevIndex, episodes.indices.contains(prevIndex) { return Double(episodes[prevIndex].duration) }
            return 0
        }()
        previousEpisodeDuration = max(0, prevDur)
        if replay != nil {
            replay = nil
            if let i = current { streams[i] = nil; chosen[i] = nil; prepared[i] = nil }
        }
        lastAdvanceWasAuto = autoAdvance
        lastTransitionKind = prevIndex == nil ? .initial : (autoAdvance ? .seamlessAuto : .manual)
        transitionSequence &+= 1
        // Fast path: manual swipe directly to an already-queued `i + 1` in AVQueuePlayer / MPV playlist.
        if !autoAdvance, let prevIndex, index == prevIndex + 1,
           queuedNextIndex == index, engine.advanceToQueuedNext(expectedIndex: index) {
            completeQueuedAdvance(to: index, autoAdvance: false, prevDuration: prevDur)
            return
        }
        clearQueuedNextItem()
        current = index
        wantsPlayback = true
        transportPaused = false
        activate(index)
    }

    private func completeQueuedAdvance(to nextIndex: Int, autoAdvance: Bool, prevDuration: Double) {
        guard episodes.indices.contains(nextIndex), observer != nil else { return }
        save(force: true)
        let token = UUID()
        activation = token
        seekTask?.cancel()
        seekTask = nil
        seekTaskID = nil
        pendingSeekTarget = nil
        watchdog?.cancel()
        seekWatchdog?.cancel()
        let nextSrc = queuedNextSource ?? prepared[nextIndex]
        let nextContainer = queuedNextContainer
        queuedNextIndex = nil
        queuedNextSource = nil
        queuedNextContainer = .unknown
        previousEpisodeDuration = max(0, prevDuration)
        lastAdvanceWasAuto = autoAdvance
        lastTransitionKind = autoAdvance ? .seamlessAuto : .manual
        openedSource = nextSrc
        openedContainer = nextContainer
        openedAt = Date()
        startPosition = 0
        steady = 0
        blackScreenSeconds = 0
        surfaceRecoveryAttempted = false
        nextPrepared = false
        seekHold = nil
        clockAnchor = nil
        earlyEnd = nil
        finaleEnded = false
        errors[nextIndex] = nil
        verifyTargets[nextIndex] = nil
        current = nextIndex
        readyIndex = nextIndex
        hasFirstFrame = true
        waitingForMedia = false
        wantsPlayback = true
        transportPaused = false
        clock.update { $0 = PlaybackSample(time: 0, duration: isLive ? 0 : Double(episodes[nextIndex].duration)) }
        audioOptions = []; subtitleOptions = []; audioSelected = nil; subtitleSelected = nil
        attachExternalSubtitles(for: nextIndex)
        syncPiPSubtitleSelection()
        if let nextSrc {
            thumbnails.attach(Self.thumbnailAsset(nextSrc, stream: chosen[nextIndex]))
            bindEngineLifecycleCallbacks(for: nextIndex, src: nextSrc, container: nextContainer, engine: engine, token: token)
        }
        for k in tasks.keys where k != nextIndex && k != nextIndex + 1 {
            tasks.removeValue(forKey: k)?.cancel()
        }
        for (k, tok) in prefetchTokens where k != nextIndex && k != nextIndex + 1 {
            LocalHLSProxy.shared.release(tok); prefetchTokens[k] = nil; prepared[k] = nil
        }
        for k in prepared.keys where abs(k - nextIndex) > 2 {
            prepared[k] = nil
            streams[k] = nil
            chosen[k] = nil
            resolvedAt[k] = nil
        }
        for k in firstFrames.keys where abs(k - nextIndex) > 2 {
            firstFrames[k] = nil
        }
        if engine.isPaused && wantsPlayback && !interrupted {
            play()
        } else {
            engine.setRate(effectiveRate)
        }
        if !autoAdvance {
            // Manual swipe via queued advance keeps `readyIndex` live without reloading.
            startTimer()
        }
        scheduleShortDramaPrefetch(after: nextIndex, token: token)
        if Catalog.effectiveSource(for: series.source) == .hongguo {
            let next = episodes.indices.filter { $0 > nextIndex && $0 <= nextIndex + 3 }.map { episodes[$0].vid }
            Task { await HongguoClient.shared.prefetch(vids: next) }
        }
        publishNowPlaying()
    }

    private func handleSeamlessAutoAdvance(to nextIndex: Int) {
        guard readyIndex != nil, episodes.indices.contains(nextIndex), nextIndex == (current ?? -1) + 1, observer != nil else { return }
        let prevIndex = current ?? (nextIndex - 1)
        let prevDur = max(0, duration > 0 ? duration : (episodes.indices.contains(prevIndex) ? Double(episodes[prevIndex].duration) : 0))
        // The queue advances on any item end, including a stalled stream giving up mid-episode:
        // that is not a finish, so reopen the previous episode where it stopped instead of
        // silently landing on the next one. `time` is the last tick of the previous episode.
        if !isLive, Self.endsEarly(at: time, of: prevDur) {
            earlyEnd = (prevIndex, time)
            // An early end is a connection that died (1.0.50): same
            // independent per-position retry budget as -1005, not the
            // generic failure budget.
            if let src = openedSource ?? prepared[prevIndex] {
                if time > 0.05 { carryPosition = (prevIndex, time) }
                playbackFailed(prevIndex, src: src, container: openedContainer,
                               engine: engine.kind, error: URLError(.networkConnectionLost))
            } else {
                attempts[prevIndex, default: Attempts()].failures += 1
                if attempts[prevIndex, default: Attempts()].failures > Self.maxFailures {
                    fail(prevIndex, error: URLError(.networkConnectionLost), stalled: false)
                } else {
                    carryPosition = (prevIndex, time)
                    activate(prevIndex)
                }
            }
            return
        }
        transitionSequence &+= 1
        completeQueuedAdvance(to: nextIndex, autoAdvance: true, prevDuration: prevDur)
    }

    private func bindEngineLifecycleCallbacks(for i: Int, src: Source, container: MediaContainer, engine next: PlayerEngine, token: UUID) {
        next.onFailed = { [weak self, weak next] err in
            guard let self, let next, self.activation == token, self.engine === next else { return }
            self.logPiPSeek("itemFailed code=\((err as NSError?)?.code ?? 0)")
            self.playbackFailed(i, src: src, container: container, engine: next.kind, error: err)
        }
        next.onSeamlessAdvance = { [weak self, weak next] nextIndex in
            guard let self, let next, self.activation == token, self.engine === next, self.current == i else { return }
            self.handleSeamlessAutoAdvance(to: nextIndex)
        }
        next.onEnded = { [weak self, weak next] in
            guard let self, let next, self.activation == token, self.engine === next, self.current == i else { return }
            if self.reopenAfterEarlyEnd(i, next) { return }
            if self.replay != nil {
                self.notice = "回看结束，已返回直播"
                self.backToLive()
                return
            }
            if self.isLive {
                // A live source that "ends" dropped its connection (1.0.50):
                // the connection-lost retry budget (heal/same-token/refresh
                // with backoff) owns reconnects, then the generic ladder.
                self.playbackFailed(i, src: src, container: container, engine: next.kind, error: URLError(.networkConnectionLost))
                return
            }
            if self.sleepMode == -1 {
                self.sleepMode = 0
                self.setPaused(true)
                self.onSleepTriggered?("本集已播完，定时暂停")
                return
            }
            if self.wantsPlayback, i + 1 < self.episodes.count, self.autoNext {
                self.select(i + 1, autoAdvance: true)
            } else if self.wantsPlayback, i + 1 >= self.episodes.count, self.autoNextDrama, !self.series.source.isLongVideo, self.sourceResolver == nil {
                self.setPaused(true)
                self.finaleEnded = true
            } else {
                self.setPaused(true)
            }
        }
    }

    /// Last frame of the episode being left, shown over the (cleared) video surface until the next one is
    /// ready, so switching never flashes black.
    /// Pre-decoded opening video frame (frame 0) of nearby episodes so swiping reveals real video frames
    /// (Douyin-style) instead of a drama poster cover, and bridges the ~30 ms local-file open with zero flash.
    /// The feed calls this once the swipe has settled on a ready episode.
    func releaseHeldFrame() { if heldFrame != nil { heldFrame = nil } }

    func activate(_ i: Int) {
        guard i == current, episodes.indices.contains(i), observer != nil else { return }
        // 1.0.68 funnel guard: EVERY same-episode reopen under a live
        // PiP window replaces the item and the system stops the
        // window (1.0.65 experiment: held failure = window survived;
        // 1.0.66/1.0.67 still disappeared because playbackFailed was
        // held but other reopen entrances — refreshAddress, queued
        // retries, early-end, watchdog variants — still reached
        // activate()). Hold here, at the single funnel: keep the
        // item, lease, prefetch and play intent; reopen on return
        // to the app (willEnterForeground held path). Episode
        // changes (i != openedIndex) still hand over, foreground
        // manual PiP (user tapping quality/retry in-app) still
        // reopens, and the foreground held reopen itself is exempt
        // via pipSuppressHandoverPreset.
        if pipBusy, backgrounded, openedIndex == i, !restoringPiP,
           !pipSuppressHandoverPreset {
            logPiPSeek("held=activate-funnel")
            pipHeldFailureIndex = i
            pipHeldFailurePosition = failureResumePosition(i)
            continuePiP = false
            cancelPiPRestart()
            ensurePiPSeekLease()
            setPrefetchPaused(false)
            LocalHLSProxy.shared.ensureListeningAsync()
            activateAudioSession(force: true)
            if wantsPlayback { play() }
            return
        }
        // Single owner (1.0.50): a pending connection-lost backoff retry is
        // superseded by any explicit (re)activation — manual select/retry/
        // quality or another failover path. The retry itself clears its
        // task/index before calling activate(), so it never cancels itself.
        connectionLostRetryTask?.cancel()
        connectionLostRetryTask = nil
        connectionLostRetryIndex = nil
        // Same-episode reopen funnel (1.0.44): EVERY reopen of the opened
        // episode is a recovery — keep the last frame (or poster fallback in
        // the view) plus buffering, never the black episode-load screen.
        // Previously only two call sites opted in, both gated on
        // hasFirstFrame, so black-screen-watchdog / retry / quality / line
        // reopens fell through to 正在载入分集.
        // Resume entry (继续观看/详情继续播放, 1.0.46): first open of this
        // episode but at a saved position — present as recovery (poster +
        // buffering, clock at the resume point), never black 正在载入分集 0:00.
        let resumeProgress = (!isLive && !channelList) ? LibraryStore.shared.progress(for: series) : nil
        let resumeStart: Double? = resumeProgress.flatMap { pr in
            (pr.episodeIndex == i && pr.seconds > 3 && (pr.duration <= 0 || pr.seconds < pr.duration - 5)) ? pr.seconds : nil
        }
        if !isLive, openedIndex == i {
            if heldFrame?.index != i { freezeFrame(for: i) } else { recoveringIndex = i }
        } else if resumeStart != nil {
            recoveringIndex = i
            heldFrame = nil
        } else if recoveringIndex != i {
            recoveringIndex = nil; heldFrame = nil
            // True episode change: the previous episode's frozen frame must
            // never be labelled as this episode's (poster/first-frame cover
            // is only for this first load).
            (engine as? FrozenFrameProviding)?.clearFrozenFrameCache()
        }
        openedIndex = i
        startTimer()
        save(force: true)
        let token = UUID()
        activation = token
        seekTask?.cancel()
        seekTask = nil
        seekTaskID = nil
        pendingSeekTarget = nil
        watchdog?.cancel()
        seekWatchdog?.cancel()
        hasFirstFrame = false
        waitingForMedia = wantsPlayback
        steady = 0
        blackScreenSeconds = 0
        surfaceRecoveryAttempted = false
        nextPrepared = false
        if (attempts[i]?.failures ?? 0) == 0 { openedAt = Date() }
        seekHold = nil
        clockAnchor = nil
        clearQueuedNextItem()
        readyIndex = nil
        openedSource = nil
        openedContainer = .unknown
        finaleEnded = false
        if pipBusy, !pipSuppressHandoverPreset, !restoringPiP {
            continuePiP = true
            logPiPSeek("activate-reopen")
        }
        let releasingOtherProxy = prefetchTokens.contains { isLive ? $0.key != i : ($0.key != i && $0.key != i + 1) }
        if engine.kind == .mpv, releasingOtherProxy {
            // Stop MPV before releasing a stale loopback proxy token so FFmpeg's readahead/reconnect
            // loop never hits a dead 127.0.0.1 token and emits a spurious END_FILE error during episode swipe.
            engine.stop()
        } else {
            engine.pause()
        }
        // Reopening the same episode (early-end / failover carry): keep showing where it
        // stopped instead of flashing back to 0:00 while the new item seeks there.
        let carry = (!isLive && carryPosition?.index == i) ? (carryPosition?.seconds ?? 0) : (resumeStart ?? 0)
        startPosition = carry
        let keptDuration = carry > 0.05 ? max(duration, resumeProgress?.duration ?? 0) : 0
        clock.update { $0 = PlaybackSample(time: carry, duration: isLive ? 0 : max(Double(episodes[i].duration), keptDuration)) }
        for k in tasks.keys where isLive ? k != i : (k != i && k != i + 1) {
            tasks.removeValue(forKey: k)?.cancel()
        }
        for (k, tok) in prefetchTokens where isLive ? k != i : (k != i && k != i + 1) {
            // Keep current and immediate next episode proxy routes alive for gapless handover; drop older routes.
            LocalHLSProxy.shared.release(tok); prefetchTokens[k] = nil; prepared[k] = nil
        }
        telemetry.prebuffer = nil
        telemetry.subtitle = nil
        for k in prepared.keys where abs(k - i) > 2 {
            prepared[k] = nil
            streams[k] = nil
            chosen[k] = nil
            resolvedAt[k] = nil
        }
        for k in firstFrames.keys where abs(k - i) > 2 {
            firstFrames[k] = nil
        }
        errors[i] = nil
        verifyTargets[i] = nil
        let lease = backgrounded || pipBusy ? PlaybackBackgroundLease() : nil
        Task { [self] in
            defer { lease?.end() }
            guard activation == token else { return }
            do {
                let src = try await prepare(i)
                #if DEBUG
                if let delay = ProcessInfo.processInfo.environment["STV_PLAYER_LOAD_DELAY"].flatMap(Double.init), delay > 0 {
                    try await Task.sleep(for: .seconds(delay))
                }
                if ProcessInfo.processInfo.environment["STV_PLAYER_LOAD_ERROR"] == "1" { throw URLError(.cannotOpenFile) }
                #endif
                guard activation == token else { return }
                // Transparent token refresh (1.0.66): let the proxy
                // re-resolve this stream in place when a segment auth
                // failure hits, instead of failing the item. The
                // closure only resolves; it never touches prepared /
                // chosen / readyIndex, so no reopen happens.
                if sourceResolver == nil, replay == nil, !isLive,
                   let tok = prefetchTokens[i] {
                    let series = self.series
                    let ep = episodes[i]
                    let streamID = chosen[i]?.id ?? wanted[i]
                    LocalHLSProxy.shared.setRefreshHandler(tok) {
                        let r = try await Catalog.resolve(series, ep)
                        if let e = r.err, r.streams.isEmpty {
                            throw ProviderError.upstream(e)
                        }
                        guard let s = r.streams.first(where: { $0.id == streamID })
                                ?? r.streams.first else {
                            throw ProviderError.upstream("没有可用的视频流")
                        }
                        return LocalHLSProxy.RefreshedRoute(
                            headers: s.headers,
                            inlineManifest: s.hlsManifest,
                            rootUpstream: s.url,
                            hlsKey: s.key.isEmpty ? nil
                                : Bytes.fromHex(s.key).map { Data($0) })
                    }
                }
                // a line of a dynamic source has its time for probing and opening as well
                if series.source.isDynamic { armWatchdog(i, src: src, token: token) }
                let container = await self.container(of: src, stream: chosen[i])
                guard activation == token else { return }
                openedSource = src
                openedContainer = container
                // Activate the playback audio session BEFORE initializing MPV (`ao=audiounit`) or loading/seeking
                // an AVPlayerItem at `start > 0` (e.g. resuming from Favorites/History) so audio routing is live.
                activateAudioSession()
                guard let next = chooseEngine(i, src, container) else {
                    playbackFailed(i, src: src, container: container, engine: PlayerEngineSettings.preferred, error: AVError(.formatUnsupported), stalled: false)
                    return
                }
                if let av = next as? AVPlayerEngine { av.prefersLowLatency = isLive }
                switchEngine(to: next)
                audioOptions = []; subtitleOptions = []; audioSelected = nil; subtitleSelected = nil
                attachExternalSubtitles(for: i)
                if case .file(let localURL) = src, firstFrames[i] == nil {
                    Task { [weak self] in
                        if let frame = await Self.extractFirstFrame(from: localURL) {
                            await MainActor.run {
                                guard let self, self.activation == token else { return }
                                self.firstFrames[i] = frame
                            }
                        }
                    }
                }
                thumbnails.attach(Self.thumbnailAsset(src, stream: chosen[i]))
                var start: Double?
                if !channelList, let p = LibraryStore.shared.progress(for: series), p.episodeIndex == i, p.seconds > 3,
                   p.duration <= 0 || p.seconds < p.duration - 5 { start = p.seconds }
                if !isLive, let c = carryPosition, c.index == i, c.seconds > 0.05 { start = c.seconds }
                carryPosition = nil
                startPosition = start ?? 0
                // Resuming: buffer from the resume point, not from the start of the file.
                if let start, let tok = prefetchTokens[i], chosen[i]?.kind.isProgressiveMP4 != true {
                    LocalHLSProxy.shared.setPosition(tok, start, seek: true)
                }
                let title = detail?.title ?? series.title
                bindEngineLifecycleCallbacks(for: i, src: src, container: container, engine: next, token: token)
                // Tell the core what a nameless address carries (the panel keeps comparing the untouched `chosen`).
                var opened = chosen[i]
                if case .remote(let u, _) = src, MediaContainer.of(u, stream: opened) == .unknown, let mime = container.mime { opened?.format = mime }
                if next.kind == .mpv { MPVPlayerEngine.loadTimeout = hasAlternative(i, src: src) ? (series.source.isDynamic ? patience : 10) : 25 }
                // AVPlayer gets the synthetic subtitle master (PiP
                // subtitles, 1.0.57); MPV and every fallback path keep
                // the original source. openedSource/callbacks stay on
                // the original so failover accounting is unchanged.
                let loadSrc: Source = next.kind == .avplayer
                    ? avPlayerSubtitleMasterSource(src, index: i) : src
                do {
                    try await next.load(loadSrc, stream: opened, start: start, title: title)
                } catch is CancellationError {
                    return
                } catch {
                    guard activation == token else { return }
                    var silent = false
                    if series.source.isDynamic, let f = error as? MPVPlayerEngine.Failure, case .timeout = f { silent = true }
                    playbackFailed(i, src: src, container: container, engine: next.kind, error: error, stalled: silent)
                    return
                }
                guard activation == token else { return }
                #if DEBUG
                NSLog("%@", "[STV] item prepared engine=\(next.kind.short) src=\(String(describing: src).prefix(120))")
                #endif
                next.muted = muted
                readyIndex = i
                if continuePiP { engine.setPiPActive(true) }
                refreshPiP()
                refreshMediaOptions()
                syncPiPSubtitleSelection()
                if wantsPlayback, !interrupted { play() }
                waitingForMedia = wantsPlayback && !interrupted && !next.hasRenderedFrame
                if !series.source.isDynamic { armWatchdog(i, src: src, token: token) }
                // continuePiP is NOT cleared here (1.0.63): the delayed
                // didStop from the item replacement can still arrive
                // after load, and clearing early made it read as a user
                // close. It clears on willStart/didStart, restart-loop
                // confirmation against isPictureInPictureActive, or an
                // explicit user close/return.
                if continuePiP { schedulePiPRestart() }
                scheduleShortDramaPrefetch(after: i, token: token)
                if Catalog.effectiveSource(for: series.source) == .hongguo {
                    // Warm play URLs for the next few episodes (180 s cache) so swipes resolve instantly.
                    let next = episodes.indices.filter { $0 > i && $0 <= i + 3 }.map { episodes[$0].vid }
                    Task { await HongguoClient.shared.prefetch(vids: next) }
                }
                publishNowPlaying()
            } catch {
                guard activation == token, !(error is CancellationError) else { return }
                // Resolving itself dropped the connection (1.0.50) — e.g.
                // the refresh retry's play() hit -1005: same independent
                // per-position auto-retry budget, no error card until it is
                // spent. (When this activation WAS the last retry, the
                // bucket is already at the cap and this falls through.)
                if ConnectionLostRecoveryPolicy.isConnectionLost(error) {
                    // The opening point is the resume point; the engine
                    // clock may still read the pre-seek position.
                    let resumePos = startPosition > 0.05 ? startPosition : failureResumePosition(i)
                    let bucket = AddressRefreshPolicy.positionBucket(resumePos)
                    let retries = attempts[i]?.connectionLostRetries[bucket] ?? 0
                    let action = ConnectionLostRecoveryPolicy.action(retriesAtPosition: retries)
                    if action != .fallThrough {
                        attempts[i, default: Attempts()].connectionLostRetries[bucket] = retries + 1
                        attempts[i]?.engines = []
                        scheduleConnectionLostRetry(i, src: openedSource ?? prepared[i], action: action,
                                                    delay: ConnectionLostRecoveryPolicy.delay(retriesAtPosition: retries),
                                                    bucket: bucket, attempt: retries + 1,
                                                    resumePosition: resumePos)
                        return
                    }
                }
                // Resolving failed (dead line, parser down): the same episode on another line may be fine.
                // But a plugin script timeout/memory blow-up will repeat identically on the
                // other line and burn the auto-disable watchdog quota, so do not auto-retry.
                let pluginBlowUp = (error as? PluginError).map { $0.code == "E_TIMEOUT" || $0.code == "E_MEMORY" } ?? false
                if !pluginBlowUp, error.verifyTarget == nil, switchLine(after: i) { return }
                errors[i] = (error as NSError).domain == NSURLErrorDomain ? Self.failureText(error) : error.localizedDescription
                verifyTargets[i] = error.verifyTarget
                if pipBusy {
                    continuePiP = true
                    schedulePiPRestart()
                } else {
                    cancelPiPHandover()
                }
            }
        }
    }

    // MARK: Failover

    /// Says what a source carries; reads its first bytes only when neither the source nor the URL tells.
    func container(of src: Source, stream: HGStream?) async -> MediaContainer {
        switch src {
        case .file(let u), .direct(let u):
            let c = MediaContainer.from(url: u)
            return c == .unknown ? .mp4 : c
        case .stream(_, let s): return URL(string: s).map { MediaContainer.of($0, stream: stream) } ?? .unknown
        case .remote(let u, let headers):
            let known = MediaContainer.of(u, stream: stream)
            if known != .unknown { return known }
            if let p = probed[u.absoluteString] { return p }
            let found = await MediaContainer.probe(u, headers: headers, lan: stream?.lan)
            probed[u.absoluteString] = found
            return found
        }
    }

    /// Seconds to the first frame. Short for dynamic short-drama/TVBox sources; long-video overseas CDNs get 15 s.
    var patience: Double { isLive ? 6 : (series.source.isLongVideo ? 15 : (series.source.isDynamic ? 8 : 15)) }

    /// Download-progress sample for watchdog renewal: prefetcher bytes plus the
    /// engine's buffered-until. Either growing means the stream is alive.
    func downloadProgressSample(_ i: Int) -> (bytes: Int, bufferedUntil: Double, lastByteAge: TimeInterval?, targetReceived: Int?) {
        let sample = prefetchTokens[i].flatMap { LocalHLSProxy.shared.progressSample($0) }
        return (sample?.bytes ?? 0, engine.bufferedUntil, sample?.lastByteAge, sample?.targetReceived)
    }

    /// No frame after a while: move on instead of leaving a spinner. A user pause, an
    /// interruption or background time never counts as a stall, and neither does a
    /// download that is still making progress — the watchdog renews while bytes keep
    /// arriving and only fails over on a genuine no-progress window (1.0.42).
    func armWatchdog(_ i: Int, src: Source, token: UUID) {
        watchdog?.cancel()
        let patience = startPosition > 0.05 ? max(patience, 30) : patience
        watchdog = Task { @MainActor [weak self] in
            var waited = 0.0
            var totalWaited = 0.0
            var last = self?.downloadProgressSample(i) ?? (bytes: 0, bufferedUntil: 0, lastByteAge: nil, targetReceived: nil)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.activation == token, !self.hasFirstFrame else { return }
                // PiP counts as foreground for stall recovery (1.0.57); pure background still never counts.
                guard self.wantsPlayback, !self.interrupted, !self.backgrounded, !self.pipActive, !self.continuePiP else { continue }
                let sample = self.downloadProgressSample(i)
                // Byte progress on any path (tail-resume included) renews.
                if (sample.lastByteAge.map { $0 < 2 } ?? false)
                    || sample.bytes > last.bytes || sample.bufferedUntil > last.bufferedUntil + 0.5 {
                    waited = 0
                }
                last = (bytes: max(last.bytes, sample.bytes), bufferedUntil: max(last.bufferedUntil, sample.bufferedUntil),
                        lastByteAge: sample.lastByteAge, targetReceived: sample.targetReceived)
                waited += 0.5
                totalWaited += 0.5
                guard waited >= patience || totalWaited >= 120 else { continue }
                if waited >= 30 || totalWaited >= 120 || self.hasAlternative(i, src: src) {
                    self.playbackFailed(i, src: src, container: self.openedContainer, engine: self.engine.kind, error: URLError(.timedOut), stalled: true)
                    return
                }
            }
        }
    }

    /// Seek watchdog (1.0.42): armed on every seek, not just on load. While download
    /// bytes / buffered range keep growing toward the target it renews and never
    /// interrupts; only a full no-progress window at the target fails over (stalled
    /// path, which may now refresh a dead address first).
    func armSeekWatchdog(_ i: Int, src: Source, target: Double, token: UUID) {
        seekWatchdog?.cancel()
        let patience = max(patience, 15)
        seekWatchdog = Task { @MainActor [weak self] in
            var waited = 0.0
            var totalWaited = 0.0
            var last = self?.downloadProgressSample(i) ?? (bytes: 0, bufferedUntil: 0, lastByteAge: nil, targetReceived: nil)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.activation == token else { return }
                // Arrived and playing: done. A newer seek re-arms with its own target.
                if abs(self.engine.currentTime - target) < 1.5, !self.engine.isWaiting, !self.engine.isSeeking {
                    return
                }
                // PiP counts as foreground for stall recovery (1.0.57); pure background still never counts.
                guard self.wantsPlayback, !self.interrupted, !self.backgrounded, !self.pipActive, !self.continuePiP else { continue }
                let sample = self.downloadProgressSample(i)
                // 1.0.91: only progress at/near the seek target renews.
                // Any-path bytes kept renewing while prefetch downloaded
                // elsewhere, so a stuck target buffered forever. When
                // no urgent-target sample exists (direct route), fall
                // back to any-path progress to avoid false failover.
                let targetProgress: Bool
                if let tr = sample.targetReceived, let ltr = last.targetReceived {
                    targetProgress = tr > ltr
                        || (sample.bufferedUntil > last.bufferedUntil + 0.5
                            && sample.bufferedUntil >= target - 30)
                } else {
                    targetProgress = (sample.lastByteAge.map { $0 < 2 } ?? false)
                        || sample.bytes > last.bytes
                        || sample.bufferedUntil > last.bufferedUntil + 0.5
                }
                if targetProgress { waited = 0 }
                last = (bytes: max(last.bytes, sample.bytes), bufferedUntil: max(last.bufferedUntil, sample.bufferedUntil),
                        lastByteAge: sample.lastByteAge, targetReceived: sample.targetReceived)
                waited += 0.5
                totalWaited += 0.5
                if waited >= patience || totalWaited >= 45 {
                    self.playbackFailed(i, src: src, container: self.openedContainer, engine: self.engine.kind, error: URLError(.timedOut), stalled: true)
                    return
                }
            }
        }
    }

    func hasAlternative(_ i: Int, src: Source) -> Bool {
        if canTryOtherEngine(i, src, openedContainer) { return true }
        let a = attempts[i] ?? Attempts()
        guard a.switches < Self.maxAutoSwitches else { return false }
        return nextStream(i) != nil || nextLine(i) != nil || !series.source.isDynamic && Self.canBypassProxy(src, stream: chosen[i]) && !bypassProxy.contains(i)
    }

    /// Re-resolve the address (plugin play() again → fresh token) and reopen at the
    /// same position. Ordinary path: the address is older than this opening or than a
    /// minute, so it may simply have expired. Forced path (1.0.42): a segment
    /// 401/403/404 proved the baked-in token dead, or playback stalled on it — age no
    /// longer matters, but the same position may refresh at most twice so a genuinely
    /// dead source still falls through to stream/line switching.
    func refreshAddress(_ i: Int, force: Bool = false, resumePosition: Double? = nil) -> Bool {
        guard sourceResolver == nil, replay == nil else { return false }
        if !force { guard series.source.isDynamic else { return false } }
        let pos = resumePosition ?? failureResumePosition(i)
        let bucket = AddressRefreshPolicy.positionBucket(pos)
        let refreshes = attempts[i]?.addressRefreshes[bucket] ?? 0
        let at = resolvedAt[i]
        guard AddressRefreshPolicy.shouldRefresh(
            force: force, refreshesAtPosition: refreshes,
            addressAge: at.map { Date().timeIntervalSince($0) },
            openedBeforeResolve: at.map { $0 < openedAt } ?? false) else { return false }
        attempts[i, default: Attempts()].addressRefreshes[bucket] = refreshes + 1
        if !isLive, pos > 0.05 { carryPosition = (i, pos) }
        dropAddress(i)
        attempts[i]?.engines = []
        activate(i)
        return true
    }

    /// Long-background reopen (1.0.46): unconditional fresh play() address
    /// (proxy heal happens in didBecomeActive/prepare), bypassing the
    /// per-position refresh bucket — expiry after minutes in background is
    /// expected, not a dead source. Position and playback intent preserved
    /// by activate(); frozen frame already set by the caller.
    func reopenAfterLongBackground(_ i: Int) {
        let pos = failureResumePosition(i)
        if !isLive, pos > 0.05 { carryPosition = (i, pos) }
        dropAddress(i)
        attempts[i]?.engines = []
        activate(i)
    }

    /// Forgets where an episode was found, but not which of its streams was playing.
    func dropAddress(_ i: Int) {
        if let tok = prefetchTokens.removeValue(forKey: i) {
            orphanCacheTokens[i] = tok
            LocalHLSProxy.shared.release(tok, keepCache: true)
        }
        tasks.removeValue(forKey: i)?.cancel()
        prepared[i] = nil
        resolvedAt[i] = nil
        wanted[i] = chosen[i]?.id ?? wanted[i]
        chosen[i] = nil
    }

    /// MPV reports a connection that died as the end of the file, and AVPlayer can likewise fire `ended` when a
    /// stalled stream gives up well before the real end: reopen where it stopped instead of moving on to the next
    /// episode. A file that really is shorter than it claims ends at the same place again.
    func reopenAfterEarlyEnd(_ i: Int, _ core: PlayerEngine) -> Bool {
        let at = core.currentTime, end = core.duration
        // No same-position dedupe: a reopen that stalls and ends at the same place again must
        // keep reopening instead of falling through to the next episode.
        // Bounded by the connection-lost per-position budget (1.0.50), then
        // the generic ladder/card — an early end is a died connection, so
        // it must not spend the generic maxFailures budget either.
        guard !isLive, Self.endsEarly(at: at, of: end) else { return false }
        // A seek that has not landed yet leaves the engine clock at the OLD
        // position; reopening there would undo the seek. Prefer the target.
        let resumeAt = seekHold?.target ?? at
        earlyEnd = (i, resumeAt)
        if current == i, openedIndex == i {
            if heldFrame?.index != i { freezeFrame(for: i) } else { recoveringIndex = i }
        }
        if let src = openedSource ?? prepared[i] {
            if resumeAt > 0.05 { carryPosition = (i, resumeAt) }
            playbackFailed(i, src: src, container: openedContainer,
                           engine: core.kind, error: URLError(.networkConnectionLost))
        } else {
            attempts[i, default: Attempts()].failures += 1
            if attempts[i, default: Attempts()].failures > Self.maxFailures {
                fail(i, error: URLError(.networkConnectionLost), stalled: false)
            } else {
                carryPosition = (i, resumeAt)
                activate(i)
            }
        }
        return true
    }

    nonisolated static func endsEarly(at: Double, of end: Double) -> Bool { end > 0 && at.isFinite && at < end - max(10, end * 0.03) }

    func nextStream(_ i: Int, preferLowerThan failed: HGStream? = nil) -> HGStream? {
        guard let all = streams[i], all.count > 1 else { return nil }
        let tried = attempts[i]?.streams ?? []
        let candidates = all.filter { $0 != chosen[i] && !tried.contains($0.id) }
        guard !candidates.isEmpty else { return nil }
        if let failed {
            let failedRank = PlayerEngineSettings.resolutionRank(failed)
            if failedRank > 0 {
                let lower = candidates
                    .filter { let r = PlayerEngineSettings.resolutionRank($0); return r > 0 && r < failedRank }
                    .sorted { PlayerEngineSettings.resolutionRank($0) > PlayerEngineSettings.resolutionRank($1) }
                if let bestLower = lower.first { return bestLower }
            }
        }
        return candidates.first
    }

    func nextLine(_ i: Int) -> Int? {
        guard lines.count > 1 else { return nil }
        let tried = attempts[i]?.lines ?? []
        return lines.indices.first { $0 != lineIndex && !tried.contains($0) && lines[$0].episodes.indices.contains(i) }
    }

    @discardableResult private func switchLine(after i: Int) -> Bool {
        var a = attempts[i] ?? Attempts()
        guard a.switches < Self.maxAutoSwitches, let next = nextLine(i) else { return false }
        a.switches += 1
        a.lines.insert(lineIndex)
        a.streams = []; a.engines = []
        attempts[i] = a
        notice = "「\(lines[lineIndex].name)」不可用，已切换到「\(lines[next].name)」"
        selectLine(next, automatic: true)
        return true
    }

    /// Pre-downloads and decrypts the immediate next short-drama episode to local disk, prefetches its danmaku,
    /// and pre-queues it into the active playback engine for gapless auto-advance.
    func scheduleShortDramaPrefetch(after i: Int, token: UUID) {
        mediaPrefetchTask?.cancel()
        guard !isLive else { return }
        mediaPrefetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let target = i + 1
            guard self.episodes.indices.contains(target) else { return }
            // A seek target currently owns the CDN (global urgent gate): next-episode
            // preload used to bypass urgent-exclusive entirely and compete with the
            // segment the player is waiting on. Wait for the gate (bounded, so preload
            // still happens on a pathological stall) before resolving/downloading.
            var gateWaited: TimeInterval = 0
            while LocalHLSProxy.shared.urgentGateActive, gateWaited < 30 {
                try? await Task.sleep(for: .milliseconds(500))
                gateWaited += 0.5
                guard !Task.isCancelled, self.activation == token else { return }
            }
            // Prefetch next episode's danmaku in parallel so seamless advance has comments immediately ready.
            self.prefetchDanmaku(for: target)
            if !self.series.source.isLongVideo, self.sourceResolver == nil {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, self.activation == token else { return }
                if self.chosen[target] == nil {
                    let ep = self.episodes[target]
                    let preferredId = SitePrefs.preferredStream[self.series.id]
                    let wantedId = self.wanted[target]
                    if let r = try? await Catalog.resolve(self.series, ep),
                       let best = r.streams.first(where: { $0.id == wantedId }) ?? r.streams.first(where: { $0.id == preferredId }) ?? r.streams.first {
                        guard !Task.isCancelled, self.activation == token else { return }
                        self.streams[target] = r.streams
                        self.chosen[target] = best
                        self.resolvedAt[target] = Date()
                        if let dm = r.danmaku, !dm.isEmpty {
                            self.danmakuURL[target] = dm
                            self.prefetchDanmaku(for: target)
                        }
                    }
                }
                guard !Task.isCancelled, self.activation == token, let stream = self.chosen[target] else { return }
                if stream.kind == .mp4Cenc || (stream.kind == .mp4Clear && !stream.url.hasPrefix("tdfile://") && !stream.url.hasPrefix("file://")) {
                    let vid = self.episodes[target].vid
                    if let local = try? await EpisodePlaybackLoader.playableFile(vid: vid, stream: stream, direct: self.prefersDirectSource) {
                        guard !Task.isCancelled, self.activation == token else { return }
                        if let oldTok = self.prefetchTokens.removeValue(forKey: target) {
                            LocalHLSProxy.shared.release(oldTok)
                        }
                        self.prepared[target] = .file(local)
                        self.tryEnqueuePreparedNext(after: i, token: token)
                        if self.firstFrames[target] == nil, let frame = await Self.extractFirstFrame(from: local) {
                            guard !Task.isCancelled, self.activation == token else { return }
                            self.firstFrames[target] = frame
                        }
                    }
                } else {
                    if (try? await self.prepare(target)) != nil {
                        guard !Task.isCancelled, self.activation == token else { return }
                        self.tryEnqueuePreparedNext(after: i, token: token)
                    }
                }
            } else {
                if (try? await self.prepare(target)) != nil {
                    guard !Task.isCancelled, self.activation == token else { return }
                    self.tryEnqueuePreparedNext(after: i, token: token)
                }
            }
        }
    }

    private func prefetchDanmaku(for target: Int) {
        guard DanmakuSettings.shared.enabled, episodes.indices.contains(target) else { return }
        let ep = episodes[target]
        let vid = ep.vid
        let sid = series.seriesId
        if let dmSource = danmakuURL[target], !dmSource.isEmpty {
            if let pid = series.source.pluginID, !pid.isEmpty, dmSource.hasPrefix("idj-danmaku://") {
                Task.detached(priority: .utility) {
                    _ = await PluginDanmaku.fetchPlayPayload(token: dmSource, pluginID: pid)
                }
            }
            return
        }
        if let pid = series.source.pluginID, !pid.isEmpty, PluginDanmaku.isCapable(pluginID: pid, seriesId: sid, vid: vid) {
            let lineName = lines.indices.contains(lineIndex) ? lines[lineIndex].name : ""
            let ctx = PluginDanmaku.Context(
                seriesTitle: detail?.title ?? series.title,
                episodeTitle: ep.title,
                epNumber: ep.ep,
                line: ep.page ?? lineName,
                streamURL: chosen[target]?.url ?? ""
            )
            PluginDanmaku.prefetch(pluginID: pid, seriesId: sid, vid: vid, context: ctx)
            return
        }
        if series.source == .hongguo, !vid.isEmpty, sid.allSatisfy(\.isNumber) {
            Task.detached(priority: .utility) {
                await HGDanmakuClient.shared.prefetch(seriesId: sid, vid: vid)
            }
        }
    }

    private nonisolated static func extractFirstFrame(from url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let cg = try? await gen.image(at: .zero).image else { return nil }
        return UIImage(cgImage: cg)
    }

    nonisolated static func streamHost(src: Source, stream: HGStream?) -> String {
        if let raw = stream?.url, let u = URL(string: raw), let h = u.host, !h.isEmpty, !LocalHLSProxy.isProxyHost(h) {
            return h.lowercased()
        }
        let u: URL? = {
            switch src {
            case .file: return nil
            case .direct(let u), .remote(let u, _): return u
            case .stream(_, let s): return URL(string: s)
            }
        }()
        if let h = u?.host, !h.isEmpty, !LocalHLSProxy.isProxyHost(h) { return h.lowercased() }
        return ""
    }

    private func engineOrder(for i: Int, src: Source, container: MediaContainer, preferred: PlayerEngineKind = PlayerEngineSettings.preferred) -> [PlayerEngineKind] {
        if preferred == .auto, !isLive, playbackRate > 2.0, !pipActive, !continuePiP, !backgrounded {
            return [.mpv, .avplayer]
        }
        let stream = chosen[i]
        let preferMPV = preferred == .auto && PlayerEngineSettings.shouldPreferMPVFromMemory(
            sourceKey: series.source.rawValue,
            host: Self.streamHost(src: src, stream: stream),
            stream: stream
        )
        return PlayerEngineSettings.order(container, preferred: preferred, stream: stream, preferMPV: preferMPV)
    }

    /// First core of the preferred order that takes the source and has not failed on it (see `PlayerEngineSettings.order`).
    /// Returns `nil` when the user locked a core that cannot open `src` (so failover downgrades or errors without crossing cores).
    func chooseEngine(_ i: Int, _ src: Source, _ container: MediaContainer) -> PlayerEngine? {
        if let suppliedEngine { return suppliedEngine }
        // Never hand a live PiP window to MPV (1.0.57): it has no PiP route
        // (pipIdentity == nil), so an engine switch during PiP / PiP
        // handover is exactly the window suddenly disappearing. Stay on
        // AVPlayer even if it is in the failed set — the generic failure
        // budget and the stream/line ladder still bound a truly
        // undecodable source, and the error card is the no-choice end.
        if pipBusy { return av }
        let failed = attempts[i]?.engines ?? []
        let preferred = PlayerEngineSettings.preferred
        let order = engineOrder(for: i, src: src, container: container, preferred: preferred)
        for kind in order where !failed.contains(kind) {
            if kind == .avplayer { return av }
            if let m = mpv, m.supports(src) { return m }
        }
        return preferred == .auto ? av : nil
    }

    func canTryOtherEngine(_ i: Int, _ src: Source, _ container: MediaContainer) -> Bool {
        guard suppliedEngine == nil else { return false }
        // PiP / PiP handover: the other core is MPV, which cannot keep the
        // window (1.0.57). Report no alternative so the ladder moves on to
        // address refresh / stream / line instead of switching cores.
        guard !pipActive, !continuePiP else { return false }
        let preferred = PlayerEngineSettings.preferred
        guard !PlayerEngineSettings.isLocked(preferred) else { return false }
        let failed = attempts[i]?.engines ?? []
        return engineOrder(for: i, src: src, container: container, preferred: preferred).contains { kind in
            guard !failed.contains(kind) else { return false }
            return kind == .avplayer || (mpv?.supports(src) ?? false)
        }
    }

    func switchEngine(to next: PlayerEngine) {
        if next !== engine {
            (next as? FrozenFrameProviding)?.clearFrozenFrameCache()
            engine.onFailed = nil; engine.onEnded = nil
            engine.onSeamlessAdvance = nil
            engine.onPlaybackRequested = nil
            engine.clearQueuedNext()
            engine.stop()
            engine = next
            audioSessionActive = false
        }
        engine.fill = fill
        bindTransportRequests(engine)
        if engineKind != next.kind { engineKind = next.kind }
    }

    /// Fallback ladder: the other core on the same source → a fresh address → straight from the CDN (loopback-proxied source,
    /// fresh resolve) → next stream (画质 / 播放源) → next 线路 → error with the code. When AVPlayer stalls before showing a frame,
    /// MPVKit still gets one chance on the same source before refreshing or switching lines.
    /// Where a failover/retry should resume. Before the first frame the engine clock can
    /// still read 0 (the reopen seek has not landed), so fall back to the frozen
    /// early-end position / reopen start instead of restarting from the beginning.
    func failureResumePosition(_ i: Int) -> Double {
        // An explicit carry (early-end/seamless-advance caller) is the
        // position that stopped; the engine clock may already belong to
        // the queued next episode.
        if let c = carryPosition, c.index == i, c.seconds > 0.05 { return c.seconds }
        let pos = max(0, seekHold?.target ?? engine.currentTime)
        if pos > 0.05 { return pos }
        if let e = earlyEnd, e.index == i, e.at > 0.05 { return e.at }
        return startPosition
    }

    /// Schedules one connection-lost auto-retry after its backoff (1.0.50).
    /// Position and playback intent are preserved: the frozen frame +
    /// buffering stay up (recoveringIndex, no poster), `wantsPlayback` is
    /// untouched, and activate()/refreshAddress() carry the resume point
    /// captured at the failure (a seek during the backoff still wins; the
    /// engine clock alone cannot be trusted here — before a reopen lands
    /// it still reads the pre-seek position).
    /// The proxy heal runs off the main actor — ensureListening() can
    /// block ~1 s probing a dead listener.
    func scheduleConnectionLostRetry(_ i: Int, src: Source?,
                                     action: ConnectionLostRecoveryPolicy.Action,
                                     delay: Double, bucket: Int, attempt: Int,
                                     resumePosition: Double) {
        connectionLostRetryTask?.cancel()
        connectionLostRetryIndex = i
        let token = activation
        stvDiag("connection-lost retry bucket=\(bucket) attempt=\(attempt)/\(ConnectionLostRecoveryPolicy.maxRetriesPerPosition) action=\(action) delay=\(delay)s")
        connectionLostRetryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, self.activation == token,
                  self.current == i, self.connectionLostRetryIndex == i else { return }
            if src.map(Self.isLoopback) == true || self.prefetchTokens[i] != nil {
                await Task.detached(priority: .userInitiated) {
                    _ = LocalHLSProxy.shared.ensureListening()
                }.value
                guard !Task.isCancelled, self.activation == token,
                      self.current == i, self.connectionLostRetryIndex == i else { return }
            }
            self.connectionLostRetryTask = nil
            self.connectionLostRetryIndex = nil
            // 1.0.67 audit P0: queued retry must not reopen under PiP.
            if self.pipBusy {
                self.logPiPSeek("held=connection-retry")
                self.pipHeldFailureIndex = i
                self.pipHeldFailurePosition = resumePosition
                self.continuePiP = false
                return
            }
            let pos = self.seekHold?.target ?? resumePosition
            if action == .refreshAddress, self.refreshAddress(i, force: true, resumePosition: pos) { return }
            // Heal + same-token/same-address reopen (also the fallback when
            // an address refresh is unavailable or its budget is spent):
            // prepared source, proxy route, segment cache and partials
            // survive; only a truly stale route (dead port/token) is
            // rebuilt from the same chosen stream.
            if case .direct(let u)? = src, !LocalHLSProxy.shared.isLiveProxyURL(u) {
                if let tok = self.prefetchTokens.removeValue(forKey: i) {
                    // Keep the segment cache for adoption by the rebuilt
                    // route (1.0.48 orphan mechanism), as dropAddress does.
                    self.orphanCacheTokens[i] = tok
                    LocalHLSProxy.shared.release(tok, keepCache: true)
                }
                self.prepared[i] = nil
            }
            self.attempts[i]?.engines = []
            if !self.isLive, pos > 0.05 { self.carryPosition = (i, pos) }
            self.activate(i)
        }
    }

    func playbackFailed(_ i: Int, src: Source, container: MediaContainer, engine kind: PlayerEngineKind, error: Error?, stalled: Bool = false) {
        // Preset the handover before anything can stop the window
        // (1.0.63): stall escalation / item failure / early-end reach
        // activate()'s pause + replaceCurrentItem, which makes the
        // system stop PiP — with continuePiP already set (and the lease
        // held through any connection-lost backoff) that didStop is a
        // handover to restart, not a user close.
        if pipBusy {
            continuePiP = true
            ensurePiPSeekLease()
        }
        logPiPSeek("playbackFailed pipBusy=\(pipBusy) stalled=\(stalled) code=\((error as NSError?)?.code ?? 0)")
        // Experiment 1.0.65 (E1, diagnostic — ONE variable): while the
        // PiP window is up and playback is wanted, do NOT reopen /
        // replace the item on failure. Eight versions of保窗/restart
        // machinery never separated "reopen kills the window" from
        // "system removes a buffering window / proxy supply dies";
        // the 1.0.63 OSD showed didStop only after two reopens.
        // Hold the item, heal the proxy listener, keep prefetch and
        // the lease running, re-assert play, and reopen on return
        // to the app (willEnterForeground). If the window now
        // survives buffering (even frozen longer), reopen was the
        // killer; if it still vanishes 2-3 s after the buffer
        // empties with exp=noReopen in the OSD and no activate-
        // reopen after it, the removal is system/supply side.
        if pipBusy, current == i, openedIndex == i {
            let authCode: Int = prefetchTokens[i]
                .flatMap { LocalHLSProxy.shared.segmentAuthFailure($0) }?.code ?? 0
            let bufLead: Double = engine.bufferedUntil - engine.currentTime
            logPiPSeek("exp=noReopen code=\((error as NSError?)?.code ?? 0) bufLead=\(String(format: "%.1f", bufLead)) auth=\(authCode) refresh=\(LocalHLSProxy.shared.lastRefreshDiag)")
            // No reopen means no handover (1.0.65): clear the
            // continuePiP preset above, or a user close during the
            // held failure would restart the window they just
            // closed. didStop now pauses and stays closed.
            continuePiP = false
            pipHeldFailureIndex = i
            pipHeldFailurePosition = failureResumePosition(i)
            logPiPSeek("held pos=\(String(format: "%.1f", pipHeldFailurePosition)) itemFailed=\((engine as? AVPlayerEngine)?.itemFailed ?? false)")
            ensurePiPSeekLease()
            setPrefetchPaused(false)
            LocalHLSProxy.shared.ensureListeningAsync()
            activateAudioSession(force: true)
            if wantsPlayback { play() }
            return
        }
        let hadFirstFrame = hasFirstFrame
        // Seek stall / mid-playback failover reopens the SAME episode: freeze the
        // last frame so the reopen shows it + buffering, never the black
        // episode-load screen (正在载入分集).
        if !isLive, current == i, openedIndex == i {
            if heldFrame?.index != i { freezeFrame(for: i) } else { recoveringIndex = i }
        }
        readyIndex = nil
        hasFirstFrame = false
        waitingForMedia = false
        watchdog?.cancel()
        seekWatchdog?.cancel()
        let loopback = Self.isLoopback(src)
        // Connection lost (1.0.50): -1004/-1005 (loopback proxy socket or
        // upstream CDN — the old branch only handled direct+token loopback
        // and let everything else fall into the generic ladder), the MPV
        // equivalent, or a torn-down local route. These retry on their own
        // per-position budget and never spend `failures`: previously every
        // recovered seek still counted toward maxFailures, refunded only
        // by 60 s of steady playback, so a few fast-forwards popped the
        // 「片源服务器连接失败 (-1005)」 card on a source that was fine.
        let staleLocalHLS: Bool = {
            if case .direct(let u) = src { return !LocalHLSProxy.shared.isLiveProxyURL(u) }
            return false
        }()
        let connectionLost = ConnectionLostRecoveryPolicy.isConnectionLost(error) || staleLocalHLS
        // Duplicate failure for the incident already backing off (item
        // status + load throw, ended + failed): the scheduled retry owns
        // it; do not spend another retry or touch the budgets.
        if connectionLost, connectionLostRetryTask != nil, connectionLostRetryIndex == i { return }
        var a = attempts[i] ?? Attempts()
        a.engines.insert(kind)
        if !connectionLost { a.failures += 1 }
        attempts[i] = a
        #if DEBUG
        NSLog("%@", "[STV] playback failed engine=\(kind.short) stalled=\(stalled) connectionLost=\(connectionLost) \(error?.localizedDescription ?? "-")")
        #endif
        if connectionLost {
            let resumePos = failureResumePosition(i)
            let bucket = AddressRefreshPolicy.positionBucket(resumePos)
            let retries = a.connectionLostRetries[bucket] ?? 0
            let action = ConnectionLostRecoveryPolicy.action(retriesAtPosition: retries)
            if action != .fallThrough {
                attempts[i, default: Attempts()].connectionLostRetries[bucket] = retries + 1
                // Same core may reopen: this was a dropped connection,
                // not a core that cannot play the source.
                attempts[i]?.engines = []
                scheduleConnectionLostRetry(i, src: src, action: action,
                                            delay: ConnectionLostRecoveryPolicy.delay(retriesAtPosition: retries),
                                            bucket: bucket, attempt: retries + 1,
                                            resumePosition: resumePos)
                return
            }
            // All auto-retries at this spot failed: fall through to the
            // generic ladder below (other core → refresh → bypass →
            // stream/line → card). `engines` keeps this core marked, and
            // the ladder's own budgets bound it, so it cannot loop here.
            stvDiag("connection-lost retries exhausted bucket=\(bucket), generic ladder")
        }
        // Generic budget gate, after connection-lost recovery above: its
        // independent budget is not blocked by a spent generic one.
        guard a.failures <= Self.maxFailures else { return fail(i, error: error, stalled: stalled) }
        let preferred = PlayerEngineSettings.preferred
        let locked = PlayerEngineSettings.isLocked(preferred)
        // Dead baked-in token: the proxy recorded an upstream segment 401/403/404, or
        // the player error itself says so (loopback included — the old `!loopback`
        // exclusion meant a proxied dead token never refreshed). Another core would
        // ask the same dead URL, so re-resolve first, position kept, twice per spot.
        let authFailure = prefetchTokens[i].flatMap { LocalHLSProxy.shared.segmentAuthFailure($0) }
        let deadToken = Self.sourceIsDead(error)
            || authFailure.map { Date().timeIntervalSince($0.at) < 180 } == true
        if deadToken, !isLive, refreshAddress(i, force: true) { return }
        let sourceDead = !loopback && Self.sourceIsDead(error)
        let decoderFailed = !sourceDead && Self.isDecoderFailure(error)
        let avStalledBeforeFirstFrame = stalled && kind == .avplayer && !hadFirstFrame
        if !locked, kind == .avplayer, !sourceDead, (decoderFailed || avStalledBeforeFirstFrame) {
            PlayerEngineSettings.rememberAVPlayerDecoderFailure(
                sourceKey: series.source.rawValue,
                host: Self.streamHost(src: src, stream: chosen[i]),
                stream: chosen[i]
            )
        }
        if (!stalled && !sourceDead) || avStalledBeforeFirstFrame, canTryOtherEngine(i, src, container) {
            let pos = failureResumePosition(i)
            if !isLive, pos > 0.05 { carryPosition = (i, pos) }
            activate(i)
            return
        }
        // Stall recovery (1.0.45): same-token reopen first — prepared source,
        // proxy route, segment cache and retained partials all survive.
        // Address refresh (which deletes the cache) only for auth failure
        // (handled above) or zero target bytes; after the same-token budget
        // a stall falls through to bypass/stream/line instead of refreshing.
        if stalled, !decoderFailed, !isLive {
            let pos = failureResumePosition(i)
            let bucket = AddressRefreshPolicy.positionBucket(pos)
            let reopens = attempts[i]?.sameTokenReopens[bucket] ?? 0
            let targetBytes = downloadProgressSample(i).targetReceived
            switch StallRecoveryPolicy.decide(stalled: true, deadToken: false,
                                              targetBytes: targetBytes,
                                              sameTokenReopensAtPosition: reopens) {
            case .sameTokenReopen:
                attempts[i, default: Attempts()].sameTokenReopens[bucket] = reopens + 1
                attempts[i]?.engines = []
                if pos > 0.05 { carryPosition = (i, pos) }
                stvDiag("stall same-token reopen bucket=\(bucket) attempt=\(reopens + 1) targetBytes=\(targetBytes ?? -1)")
                activate(i)
                return
            case .refreshAddress:
                if refreshAddress(i, force: true) { return }
            case .fallThrough:
                break
            }
        } else if !decoderFailed, refreshAddress(i, force: false) { return }
        // a dynamic source that is silent or gone is so without the proxy as well
        let hopeless = series.source.isDynamic && (stalled || sourceDead && hasAlternative(i, src: src))
        if !decoderFailed, !hopeless, Self.canBypassProxy(src, stream: chosen[i]), !bypassProxy.contains(i) {
            bypassProxy.insert(i)
            // If a spider/source tagged an extensionless URL as HLS but the HLS proxy failed (e.g. upstream
            // actually returned MP4/FLV), drop the stale HLS format hint so direct playback sniffs the real media.
            if var cur = chosen[i], MediaContainer.from(mime: cur.format) == .hls,
               let rawURL = URL(string: cur.url) ?? cur.url.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)),
               MediaContainer.from(url: rawURL) != .hls {
                cur.format = nil
                chosen[i] = cur
            }
            dropAddress(i)
            attempts[i]?.engines = []
            activate(i)
            return
        }
        let failedStream = chosen[i]
        if a.switches < Self.maxAutoSwitches, let next = nextStream(i, preferLowerThan: (decoderFailed || locked) ? failedStream : nil) {
            a.switches += 1
            a.engines = []
            if let c = failedStream { a.streams.insert(c.id) }
            attempts[i] = a
            let nextLabel = next.quality ?? "其他画质"
            if decoderFailed || (locked && !sourceDead && !stalled) {
                let prevLabel = failedStream?.quality ?? (PlayerEngineSettings.isHighResolution4K(failedStream) ? "4K" : "当前画质")
                notice = "\(prevLabel) 当前播放器不支持，已自动切换至 \(nextLabel)"
            } else {
                notice = "播放失败，已切换到「\(nextLabel)」"
            }
            choose(next, for: i, automatic: true)
            return
        }
        if switchLine(after: i) { return }
        fail(i, error: error, stalled: stalled, lockedDecoderMismatch: locked && suppliedEngine == nil && (decoderFailed || (!sourceDead && !stalled)))
    }

    func fail(_ i: Int, error: Error?, stalled: Bool, lockedDecoderMismatch: Bool = false) {
        activation = UUID()   // whatever is still opening does not matter any more
        clearQueuedNextItem()
        // Keep recovering/held frame under the error card (1.0.44): retry
        // reopens the same episode and must not flash the load screen.
        readyIndex = nil
        hasFirstFrame = false
        waitingForMedia = false
        // Terminal failure under a live window (1.0.63): stop() /
        // removeAllItems() takes the picture (and the window) with it.
        // Keep the last-frame item paused, keep the handover armed so
        // the restart loop brings the window back, and reveal the
        // error card only on return to the app.
        let keepPiPItem: Bool = pipBusy
        if keepPiPItem {
            engine.pause()
        } else if stalled { engine.stop() } else { engine.pause() }
        if !isLive {
            let pos = max(time, (earlyEnd?.index == i ? earlyEnd!.at : 0), startPosition)
            if pos > 0.05 { clock.update { $0.time = pos } }
        }
        let at = resolvedAt[i]
        dropAddress(i)
        // another 画质 may be picked from the list that is still there
        resolvedAt[i] = at
        wanted[i] = nil
        let message: String = lockedDecoderMismatch
            ? "当前已锁定\(PlayerEngineSettings.preferred.label)，暂不支持该画质或格式（可在设置中切回「自动」）"
            : (stalled ? "长时间没有画面，请换一个画质或线路" : Self.failureText(error))
        if keepPiPItem {
            pendingPiPError = (i, message)
            continuePiP = true
            logPiPSeek("fail=keepPiPItem")
            schedulePiPRestart()
        } else {
            errors[i] = message
            cancelPiPHandover()
        }
    }

    /// The address itself is gone (DNS, refused, offline, 401/403/404): another core would ask the same server the same question.
    /// Timeouts and generic bad-server-response (`Range: bytes=0-1` 400/416 rejections on AVPlayer) are intentionally excluded
    /// so MPVKit's FFmpeg demuxer can still attempt the same source once.
    nonisolated static func sourceIsDead(_ e: Error?) -> Bool {
        guard let ns = e as NSError? else { return false }
        let dead: Set<Int> = [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost,
                              NSURLErrorNotConnectedToInternet, NSURLErrorFileDoesNotExist,
                              NSURLErrorNoPermissionsToReadFile, NSURLErrorUserAuthenticationRequired,
                              -12660 /* HTTP 403 */, -12661 /* HTTP 401 */, -12938 /* HTTP 404 */]
        if ns.domain == NSURLErrorDomain || ns.domain == "CoreMediaErrorDomain", dead.contains(ns.code) { return true }
        return (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { sourceIsDead($0) } ?? false
    }

    /// True when the error clearly indicates video/container decode incompatibility rather than network/CDN failure.
    nonisolated static func isDecoderFailure(_ e: Error?) -> Bool {
        guard let ns = e as NSError? else { return false }
        if ns.domain == AVFoundationErrorDomain {
            let avDecodeCodes: Set<Int> = [
                AVError.decoderNotFound.rawValue,
                AVError.decoderTemporarilyUnavailable.rawValue,
                AVError.formatUnsupported.rawValue,
                AVError.fileFormatNotRecognized.rawValue,
                AVError.decodeFailed.rawValue,
                AVError.undecodableMediaData.rawValue,
            ]
            if avDecodeCodes.contains(ns.code) { return true }
        }
        if ns.domain == "CoreMediaErrorDomain" {
            let cmDecodeCodes: Set<Int> = [-12909, -12911, -12912, -12913, -12915, -12894, -12780]
            if cmDecodeCodes.contains(ns.code) { return true }
        }
        return (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { isDecoderFailure($0) } ?? false
    }

    #if DEBUG
    func simulateWatchdogStallForTesting() {
        guard let i = current, let src = openedSource ?? prepared[i] else { return }
        playbackFailed(i, src: src, container: openedContainer, engine: engine.kind, error: URLError(.timedOut), stalled: true)
    }
    #endif

    /// 重试 from the error card: start over with everything allowed again.
    func retry(_ i: Int) {
        if pendingPiPError?.index == i { pendingPiPError = nil }
        CFSolver.shared.resetCooldown()
        if let pid = series.source.pluginID { PluginVerifyHost.shared.clearCooldown(for: pid) }
        attempts[i] = nil
        bypassProxy.remove(i)
        prepared[i] = nil
        let pos = max(time, (earlyEnd?.index == i ? earlyEnd!.at : 0), startPosition)
        if !isLive, pos > 0.05 { carryPosition = (i, pos) }
        activate(i)
    }

    /// Scrub thumbnails come from a separate AVURLAsset (any core): files and progressive MP4s only.
    static func thumbnailAsset(_ src: Source, stream: HGStream?) -> AVAsset? {
        switch src {
        case .file(let u): return AVURLAsset(url: u)
        case .direct(let u):
            guard u.path.hasSuffix(".mp4") else { return nil }
            return AVURLAsset(url: u, options: mp4AssetOptions())
        case .remote:
            // Never open a competing second connection to a remote CDN MP4 (breaks single-connection rate-limited CDNs like 91Porn).
            return nil
        case .stream(let loader, let s):
            guard let u = URL(string: s), !MPVPlayerEngine.isPlaylist(u) else { return nil }
            return AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": loader.headers])
        }
    }

    /// AVPlayer-only route transform for PiP subtitles (1.0.57): when
    /// the chosen stream carries external subtitles but the playlist
    /// route has no embedded legible rendition for AVPlayer to render
    /// in the PiP window (Javrate media playlist + top-level subtitles,
    /// GetAV menu mode), hand AVPlayer the proxy's synthetic master
    /// (`master.m3u8`) wrapping the same variant playlist plus one
    /// subtitle rendition per external track. The variant still serves
    /// through the plain `p.m3u8` route, so prefetch/urgent/token
    /// behaviour is unchanged; MPV never sees this URL. Any mismatch
    /// (live, non-HLS, non-proxy, no usable subtitle URL) returns the
    /// original source — synthesis must never break playback.
    func avPlayerSubtitleMasterSource(_ src: Source, index i: Int) -> Source {
        guard !isLive, !channelList,
              let stream = chosen[i],
              stream.kind == .hls || stream.kind == .hlsAES,
              case .direct(let u) = src,
              LocalHLSProxy.isProxyHost(u.host),
              u.lastPathComponent == "p.m3u8",
              let token = LocalHLSProxy.token(of: u.absoluteString)
        else { return src }
        let subs: [HGSubtitle] = Array(stream.subtitles.filter { sub in
            guard let subURL = URL(string: sub.url),
                  subURL.scheme == "https" || subURL.scheme == "http" else { return false }
            let format: String = (sub.format ?? "").lowercased()
            let path: String = subURL.path.lowercased()
            // TTML cannot be re-emitted as WebVTT here (the host-drawn
            // parser does not support it either).
            return !format.contains("ttml") && !format.contains("dfxp")
                && !path.hasSuffix(".ttml") && !path.hasSuffix(".dfxp")
        }.prefix(4))
        guard !subs.isEmpty else { return src }
        LocalHLSProxy.shared.setPiPSubtitles(token: token, subtitles: subs)
        guard var comps = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return src }
        comps.path = "/\(token)/master.m3u8"
        var queryItems: [URLQueryItem] = comps.queryItems ?? []
        let bandwidth: Int = {
            if let bitrate = stream.bitrate, bitrate > 0 { return max(400_000, bitrate) }
            switch stream.quality?.uppercased() {
            case "4K", "2160P": return 12_000_000
            case "1080P": return 4_500_000
            case "720P": return 2_500_000
            case "480P": return 1_200_000
            case "240P": return 600_000
            default: return 2_500_000
            }
        }()
        queryItems.append(URLQueryItem(name: "bw", value: String(bandwidth)))
        if let w = stream.width, let h = stream.height, w > 0, h > 0 {
            queryItems.append(URLQueryItem(name: "res", value: "\(w)x\(h)"))
        } else {
            let resolution: String? = {
                switch stream.quality?.uppercased() {
                case "4K", "2160P": return "3840x2160"
                case "1080P": return "1920x1080"
                case "720P": return "1280x720"
                case "480P": return "854x480"
                case "240P": return "426x240"
                default: return nil
                }
            }()
            if let resolution {
                queryItems.append(URLQueryItem(name: "res", value: resolution))
            }
        }
        comps.queryItems = queryItems
        guard let masterURL = comps.url else { return src }
        return .direct(masterURL)
    }

    func prepare(_ i: Int) async throws -> Source {
        if sourceResolver == nil, replay == nil, let at = resolvedAt[i], Date().timeIntervalSince(at) > Self.addressLifetime { dropAddress(i) }
        if let source = prepared[i] {
            if case .file(let url) = source, !FileManager.default.fileExists(atPath: url.path) {
                prepared[i] = nil
            } else if case .direct(let url) = source, !LocalHLSProxy.shared.isLiveProxyURL(url) {
                prepared[i] = nil
                prefetchTokens[i] = nil
            } else { return source }
        }
        if let t = tasks[i] { return try await t.value }
        let ep = episodes[i]
        let series = self.series
        let want = chosen[i], wantedId = wanted[i]
        let preferredId = SitePrefs.preferredStream[series.id]
        let bypass = bypassProxy.contains(i)
        let task = Task<Source, Error> { [weak self] in
            if let resolve = self?.sourceResolver {
                let source = try await resolve(i)
                if case .direct(let url) = source, let token = LocalHLSProxy.token(of: url.absoluteString) {
                    guard !Task.isCancelled, let self else { LocalHLSProxy.shared.release(token); throw CancellationError() }
                    if let old = self.prefetchTokens[i], old != token { LocalHLSProxy.shared.release(old) }
                    self.prefetchTokens[i] = token
                }
                return source
            }
            var stream = want
            if stream == nil {
                let r: HGResolvedVideo
                do {
                    r = try await Catalog.resolve(series, ep)
                } catch {
                    if ep.vid.hasPrefix("v1_") {
                        await MainActor.run { Catalog.invalidate(seriesID: series.id) }
                    }
                    throw error
                }
                if let e = r.err, r.streams.isEmpty { throw ProviderError.upstream(e) }
                guard let best = r.streams.first(where: { $0.id == wantedId }) ?? r.streams.first(where: { $0.id == preferredId }) ?? r.streams.first else { throw ProviderError.upstream("没有可用的视频流") }
                try Task.checkCancellation()
                self?.streams[i] = r.streams
                self?.chosen[i] = best
                self?.resolvedAt[i] = Date()
                if let dm = r.danmaku, !dm.isEmpty { self?.danmakuURL[i] = dm }
                stream = best
            }
            guard let s = stream else { throw ProviderError.upstream("没有可用的视频流") }
            switch s.kind {
            case .mp4Cenc:
                // Already decrypted on disk → play the file. Otherwise stream-decrypt through the proxy; the
                // whole-file download + decrypt is only the fallback (not streamable, or streaming failed once).
                if let f = EpisodePlaybackLoader.cachedFile(vid: ep.vid, stream: s) { return .file(f) }
                if !bypass, let src = await self?.cencStream(s, index: i) { return src }
                return .file(try await EpisodePlaybackLoader.playableFile(vid: ep.vid, stream: s, direct: self?.prefersDirectSource ?? false))
            case .mp4Clear where s.url.hasPrefix("tdfile://"):
                // TDLib video: plain progressive file from the loopback proxy, downloaded window by window.
                guard let ref = TDFileRef(s.url) else { throw ProviderError.invalid(s.url) }
                let source = try await TDLibService.shared.streamSource()
                guard let src = await self?.tdStream(ref, source: source, budget: BufferSettings.budget(for: series.source), index: i) else {
                    throw ProviderError.upstream("本地播放代理启动失败")
                }
                return src
            case .mp4Clear where s.url.hasPrefix("file://"):
                // Downloaded (offline) Telegram video.
                guard let u = URL(string: s.url) else { throw ProviderError.upstream("文件地址无效") }
                return .file(u)
            case .mp4Clear where bypass || Catalog.effectiveSource(for: series.source).pluginID != nil:
                // Direct-declared plugins route progressive MP4 through loopback proxy (budget=0, direct=true)
                // so AVPlayer/MPV bypasses system HTTP/SOCKS proxy; other plugin MP4s play directly.
                if !bypass, self?.prefersDirectSource == true,
                   let p = LocalHLSProxy.shared.mp4URL(s.url, headers: s.headers, budget: 0, direct: true),
                   let pu = URL(string: p) {
                    if let tok = LocalHLSProxy.token(of: p) {
                        if let old = self?.prefetchTokens[i], old != tok { LocalHLSProxy.shared.release(old) }
                        self?.prefetchTokens[i] = tok
                    }
                    return .direct(pu)
                }
                guard let u = URL(string: s.url) else { throw ProviderError.invalid(s.url) }
                return .remote(u, s.headers)
            case .mp4Clear, .hls, .hlsAES:
                if s.kind == .mp4Clear, !series.source.isLongVideo,
                   let f = EpisodePlaybackLoader.cachedFile(vid: ep.vid, stream: s) {
                    return .file(f)
                }
                let budget = (bypass || (self?.isLive == true)) ? 0 : BufferSettings.budget(for: series.source)
                if budget > 0, let proxied = await self?.prebuffered(s, budget: budget, index: i) { return proxied }
                if !bypass, s.kind == .hls || s.kind == .hlsAES {
                    // Route HLS (clear & AES-128) through the loopback HTTP proxy so AVPlayer plays a standard
                    // http://127.0.0.1 playlist (avoiding iOS 16 AVAssetResourceLoaderDelegate + custom-scheme crashes)
                    // and MPVKit can also play encrypted HLS with custom headers.
                    if LocalHLSProxy.token(of: s.url) != nil, let u = URL(string: s.url) {
                        if LocalHLSProxy.shared.isLiveProxyURL(u) { return .direct(u) }
                        if let rawUpstream = LocalHLSProxy.upstreamURL(of: s.url),
                           let rebound = LocalHLSProxy.shared.playlistURL(rawUpstream, headers: s.headers, strip: true, budget: 0, hlsKey: s.key.isEmpty ? nil : Bytes.fromHex(s.key).map { Data($0) }, inlineManifest: s.hlsManifest, direct: self?.prefersDirectSource ?? false),
                           let ru = URL(string: rebound) {
                            if let tok = LocalHLSProxy.token(of: rebound) {
                                if let old = self?.prefetchTokens[i], old != tok { LocalHLSProxy.shared.release(old) }
                                self?.prefetchTokens[i] = tok
                            }
                            return .direct(ru)
                        }
                    }
                    let keyData = s.key.isEmpty ? nil : Bytes.fromHex(s.key).map { Data($0) }
                    if let p = LocalHLSProxy.shared.playlistURL(s.url, headers: s.headers, strip: false, budget: 0, hlsKey: keyData, inlineManifest: s.hlsManifest, direct: self?.prefersDirectSource ?? false),
                       let u = URL(string: p) {
                        if let tok = LocalHLSProxy.token(of: p) {
                            if let old = self?.prefetchTokens[i], old != tok { LocalHLSProxy.shared.release(old) }
                            self?.prefetchTokens[i] = tok
                        }
                        return .direct(u)
                    }
                }
                return .stream(HLSPlayback(headers: s.headers, keyHex: s.key), s.url)
            }
        }
        tasks[i] = task
        defer { if tasks[i] == task { tasks[i] = nil } }
        let src = try await task.value
        guard tasks[i] == task, !task.isCancelled else { throw CancellationError() }
        prepared[i] = src
        return src
    }

    private var prefersDirectSource: Bool {
        let eff = Catalog.effectiveSource(for: series.source)
        if eff == .hongguo { return true }
        if let pid = eff.pluginID {
            return PluginStore.snapshot(pid)?.manifest.prefersDirect == true
        }
        return false
    }

    /// Long-video sources go through the loopback proxy so segments / MP4 ranges come from the byte
    /// pre-buffer. AES-128 streams with an out-of-band key keep the resource-loader path.
    func prebuffered(_ s: HGStream, budget: Int, index i: Int) -> Source? {
        if let tok = LocalHLSProxy.token(of: s.url) {           // SupJav: already proxied
            LocalHLSProxy.shared.enablePrefetch(tok, budget: budget)
            if let old = prefetchTokens[i], old != tok { LocalHLSProxy.shared.release(old) }
            prefetchTokens[i] = tok
            return nil
        }
        let proxied: String?
        let direct = prefersDirectSource
        let keyData = s.key.isEmpty ? nil : Bytes.fromHex(s.key).map { Data($0) }
        switch s.kind {
        case .hls: proxied = LocalHLSProxy.shared.playlistURL(s.url, headers: s.headers, strip: false, budget: budget, inlineManifest: s.hlsManifest, direct: direct)
        case .hlsAES: proxied = LocalHLSProxy.shared.playlistURL(s.url, headers: s.headers, strip: false, budget: budget, hlsKey: keyData, inlineManifest: s.hlsManifest, direct: direct)
        case .mp4Clear: proxied = LocalHLSProxy.shared.mp4URL(s.url, headers: s.headers, budget: budget, direct: direct)
        default: proxied = nil
        }
        guard let proxied, let u = URL(string: proxied), let tok = LocalHLSProxy.token(of: proxied) else { return nil }
        if let old = prefetchTokens[i], old != tok { LocalHLSProxy.shared.release(old) }
        prefetchTokens[i] = tok
        return .direct(u)
    }

    /// 红果 CENC MP4 served decrypted by the loopback proxy while it downloads (nil: not streamable).
    func cencStream(_ s: HGStream, index i: Int) async -> Source? {
        guard let proxied = LocalHLSProxy.shared.cencMP4URL(s.url, headers: s.headers, key: s.key, budget: Self.cencBudget, direct: prefersDirectSource),
              let u = URL(string: proxied), let tok = LocalHLSProxy.token(of: proxied) else { return nil }
        do {
            try await LocalHLSProxy.shared.prepareCENC(proxied)
        } catch {
            #if DEBUG
            NSLog("%@", "[STV] cenc stream unavailable → full download: \(error.localizedDescription)")
            #endif
            LocalHLSProxy.shared.release(tok)
            return nil
        }
        if let old = prefetchTokens[i], old != tok { LocalHLSProxy.shared.release(old) }
        prefetchTokens[i] = tok
        return .direct(u)
    }

    /// Read-ahead for a streamed 红果 episode (a 1080p episode is roughly 5–40 MB).
    static let cencBudget = 64 * 1_048_576

    func tdStream(_ ref: TDFileRef, source: TDFileStreamSource, budget: Int, index i: Int) -> Source? {
        guard let proxied = LocalHLSProxy.shared.tdURL(ref, budget: budget, source: source),
              let u = URL(string: proxied), let tok = LocalHLSProxy.token(of: proxied) else { return nil }
        if let old = prefetchTokens[i], old != tok { LocalHLSProxy.shared.release(old) }
        prefetchTokens[i] = tok
        return .direct(u)
    }

    func choose(_ s: HGStream, for i: Int, automatic: Bool = false) {
        guard chosen[i] != s else { return }
        if !automatic { attempts[i] = nil }
        if queuedNextIndex == i { clearQueuedNextItem() }
        if let tok = prefetchTokens.removeValue(forKey: i) {
            orphanCacheTokens[i] = tok
            LocalHLSProxy.shared.release(tok, keepCache: true)
        }
        tasks.removeValue(forKey: i)?.cancel()
        chosen[i] = s; prepared[i] = nil
        if current == i { activate(i) }
    }

}
