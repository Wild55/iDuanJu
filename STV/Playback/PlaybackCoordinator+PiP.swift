import AVFoundation
import AVKit
import MediaPlayer
import Combine
import UIKit

/// 1.0.90: PiP restore hand-off. The coordinator is passed
/// explicitly to the app layer (observed by STVApp) instead of a
/// NotificationCenter post + retainedForPiP static lookup, which
/// lost the presentation on device (window closed, no player page).
/// completion(true) fires only after the cover actually appears;
/// 1.5 s without appearance completes false so the system keeps
/// the PiP window instead of closing it into nothing.
@MainActor
final class PiPRestoreCenter: ObservableObject {
    static let shared = PiPRestoreCenter()
    @Published var pending: PlaybackCoordinator?
    /// 1.0.92: cover on screen; pending clears on appearance so a
    /// stale pending can never be read by the next restore.
    @Published var presented: PlaybackCoordinator?
    private var completion: ((Bool) -> Void)?
    private var timeoutTask: Task<Void, Never>?

    func request(_ co: PlaybackCoordinator, completion: @escaping (Bool) -> Void) {
        // 1.0.93: presented -> pending only after a real close.
        if presented === co { co.logPiPSeek("restorePresent alreadyPresented"); completion(true); return }
        co.beginRestoreHold("request")
        co.logPiPSeek("pip restore present req pip=\(co.pip != nil) deferred=\(co.teardownDeferredForPiP)")
        self.completion = completion
        pending = co
        co.logPiPSeek("restorePresent set=true")
        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self, weak co] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled, self.completion != nil else { return }
            co?.logPiPSeek("restoreCover timeout completion=false onAppearNever")
            co?.endRestoreHold("presentTimeout")
            let c = self.completion; self.completion = nil; self.pending = nil
            c?(false)
        }
    }

    func coverAppeared(_ co: PlaybackCoordinator) {
        co.logPiPSeek("pip restore onAppear epoch=\(co.ownerEpoch) pending=\(pending != nil) presented=\(presented != nil) ready=\(co.engine.hasRenderedFrame) deferred=\(co.teardownDeferredForPiP) retainedSelf=\(PlaybackCoordinator.retainedForPiP === co) current=\(co.current ?? -1)")
        if co.engine.hasRenderedFrame { co.endRestoreHold("firstFrame") }
        timeoutTask?.cancel(); timeoutTask = nil
        presented = co
        if pending === co { pending = nil }
        co.bumpOwner("restoreCover")
        co.registerSharedCommands()
        co.updateRemoteSkipCommandsEnabled()
        co.checkRestoreConsistency()
        let c = completion; completion = nil
        c?(true)
    }
}

@MainActor
extension PlaybackCoordinator {
    // MARK: PiP

    /// (Re)build the PiP controller when the active core's picture route changes.
    func refreshPiP() {
        let id = engine.pipIdentity
        if id == pipIdentity, pip != nil {
            // Same playerLayer (1.0.57): a reopen replaces the item under
            // the SAME layer, so identity never changes and the old early
            // return meant a window the system stopped during the load was
            // never restarted — isPictureInPicturePossible staying true
            // fires no KVO, and flipping during the load was dropped by
            // the readyIndex guard. Drive the restart explicitly.
            if continuePiP { schedulePiPRestart() }
            return
        }
        guard !pipActive, pip?.isPictureInPictureActive != true else {
            // Identity changed under a live window: never swap or
            // release the controller now, but mark the handover so
            // didStop rebuilds and restarts instead of treating it as
            // a user close (1.0.63: system truth, not just our flag).
            continuePiP = true
            schedulePiPRestart()
            updateRemoteSkipCommandsEnabled()
            return
        }
        pipIdentity = id
        pipObservation = nil
        pip?.delegate = nil
        pip = nil
        pipPossible = false
        guard id != nil, AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = engine.makePiPController() else {
            // A handover in flight keeps retrying via the bounded loop
            // (1.0.63); only a non-handover failure abandons cleanly.
            if continuePiP { schedulePiPRestart() } else { cancelPiPHandover() }
            return
        }
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pip = controller
        if continuePiP { schedulePiPRestart() }
        pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            Task { @MainActor in
                guard self?.pip === controller else { return }
                self?.pipPossible = controller.isPictureInPicturePossible
                // A possible-flip is only one of several restart signals
                // (1.0.57); the bounded loop also covers no-flip and
                // flip-during-load, so just (re)arm it here.
                if let self, self.continuePiP, controller.isPictureInPicturePossible {
                    self.schedulePiPRestart()
                }
            }
        }
    }

    func togglePiP() {
        guard let pip else { return }
        if pip.isPictureInPictureActive {
            if restoreHeld { logPiPSeek("pip stop veto restoreHold"); return }
            continuePiP = false
            cancelPiPRestart()
            restoringPiP = true
            pipActive = false
            pip.stopPictureInPicture()
            // Window still closing (isPictureInPictureActive): sync
            // keeps skip/scrub disabled until didStop re-enables.
            updateRemoteSkipCommandsEnabled()
        } else if pip.isPictureInPicturePossible {
            restoringPiP = false
            pip.startPictureInPicture()
        }
    }

    func cancelPiPRestart() {
        pipRestartGeneration += 1
        pipRestartTask?.cancel()
        pipRestartTask = nil
    }

    /// Restart PiP after a reopen / episode change stopped the window
    /// (1.0.57). Polls instead of relying on an
    /// isPictureInPicturePossible flip: the flip may never come (same
    /// playerLayer, possible stayed true) or may have fired while
    /// readyIndex was still nil during the load. Bounded: at most 3 start
    /// attempts, 60 s of ready-but-not-started time (load time excluded,
    /// 180 s total cap), then the handover is abandoned cleanly.
    /// Only runs while continuePiP is set, which only a live window at
    /// activate() time sets — a user close after a successful restart
    /// has continuePiP == false and still pauses (handlePiPDidStop).
    func schedulePiPRestart() {
        // Restart ring deleted (user 2026-12-24): one refresh attempt;
        // reopening/retrying under a live window killed PiP.
        refreshPiP()
    }
    func cancelPiPHandover() {
        defer { updateRemoteSkipCommandsEnabled() }
        cancelPiPRestart()
        guard continuePiP else { return }
        continuePiP = false
        engine.setPiPActive(false)
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        handlePiPWillStart()
    }

    func handlePiPWillStart() {
        logPiPSeek("willStart")
        restoringPiP = false
        pipRestoreGraceUntil = .distantPast
        pipActive = true
        continuePiP = false
        cancelPiPRestart()
        backgroundPiPGraceTask?.cancel()
        backgroundPiPGraceTask = nil
        engine.setPiPActive(true)
        // Undo a background policy that ran before this callback (1.0.57):
        // background-audio-only detached the playerLayer and prefetch was
        // paused, so the window started over a dead surface / starved
        // segments and stalled out.
        engine.setBackgroundAudioOnly(false)
        (engine as? AVPlayerEngine)?.setBackgroundGraceAutonomy(false)
        setPrefetchPaused(false)
        activateAudioSession(force: true)
        ensurePiPSeekLease()
        syncPiPSubtitleSelection()
        if pausedByBackground {
            pausedByBackground = false
            setPaused(false)
        } else {
            resumeIfRequested()
        }
        updateRemoteSkipCommandsEnabled()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pip else { return }
        handlePiPFailedToStart(error)
    }

    /// Upstream 1.0.39 (#163): a failed auto-PiP start in background runs the
    /// background fallback at once instead of waiting out the grace window.
    /// Fork's handover-restart path (continuePiP) keeps its bounded retry.
    func handlePiPFailedToStart(_ error: Error? = nil) {
        defer { updateRemoteSkipCommandsEnabled() }
        backgroundPiPGraceTask?.cancel()
        backgroundPiPGraceTask = nil
        pipActive = false
        restoringPiP = false
        if continuePiP {
            // Handover restart rejected (1.0.57): keep continuePiP and the
            // renderer alive; the bounded restart loop retries instead
            // of the window simply never coming back. The rejected start
            // does not spend the attempt budget (1.0.63).
            logPiPSeek("restart=failedToStart")
            schedulePiPRestart()
            return
        }
        engine.setPiPActive(false)
        continuePiP = false
        if backgrounded {
            applyBackgroundPolicy(autoPiPGraceExpired: true)
        } else if let error {
            pipError = error.localizedDescription
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        logPiPSeek("didStart")
        // Sync against system truth (1.0.63): willStart normally did
        // this, but a missed/delayed willStart left pipActive down
        // while the window was up and every PiP guard misread.
        if !pipActive || continuePiP {
            pipActive = true
            continuePiP = false
            cancelPiPRestart()
            engine.setPiPActive(true)
            logPiPSeek("didStart=sync")
            updateRemoteSkipCommandsEnabled()
        }
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        // 1.0.67: willStop was unlogged — a system removal during a
        // stall left no trace before didStop. Record state here:
        // restoring=true means return-to-app, wants+waiting/empty
        // buffer means stall removal, healthy+wants means close tap.
        logPiPSeek("willStop continue=\(continuePiP) restoring=\(restoringPiP) wants=\(wantsPlayback) waiting=\(engine.isWaiting) bufLead=\(String(format: "%.1f", engine.bufferedUntil - engine.currentTime))")
        if !continuePiP { pipActive = false }
        updateRemoteSkipCommandsEnabled()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        handlePiPRestoreUI(matchesController: controller === pip, completion: completion)
    }

    @discardableResult
    func handlePiPRestoreUI(matchesController: Bool = true) -> Bool {
        var result = false
        handlePiPRestoreUI(matchesController: matchesController) { result = $0 }
        return result || teardownDeferredForPiP
    }

    func handlePiPRestoreUI(matchesController: Bool = true, completion: @escaping (Bool) -> Void) {
        logPiPSeek("restoreUI match=\(matchesController) coordinatorNil=false retainedNil=\(Self.retainedForPiP == nil) deferred=\(teardownDeferredForPiP) wants=\(wantsPlayback) rate0PauseAge=\(pipRate0PauseAt > 0 ? String(format: "%.1f", CACurrentMediaTime() - pipRate0PauseAt) : "-")")
        guard matchesController else { completion(false); return }
        restoringPiP = true
        pipActive = false
        beginRestoreHold("restoreUI")
        if teardownDeferredForPiP {
            bumpOwner("restoreRequest")
            // Player page was left (browsing detail): hand this
            // coordinator explicitly to the app layer to present;
            // completion fires from the cover's onAppear (1.0.90).
            PiPRestoreCenter.shared.request(self, completion: completion)
            return
        }
        if engine.hasRenderedFrame { endRestoreHold("firstFrame-inline") }
        completion(observer != nil)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        handlePiPDidStop()
    }

    func handlePiPDidStop() {
        defer { updateRemoteSkipCommandsEnabled() }
        logPiPSeek("didStop continue=\(continuePiP) restoring=\(restoringPiP) wants=\(wantsPlayback) waiting=\(engine.isWaiting) bufLead=\(String(format: "%.1f", engine.bufferedUntil - engine.currentTime)) possible=\(pip?.isPictureInPicturePossible ?? false)")
        // 1.0.69: the persisted diag ring had no retrieval path, so a
        // disappearance left no usable evidence. Copy it to the
        // pasteboard when a wanted-playback window stops stalled or
        // restoring; the user can paste it straight into chat.
        if wantsPlayback, restoringPiP || engine.isWaiting || engine.bufferedUntil - engine.currentTime < 1.0 {
            UIPasteboard.general.string = pipSeekEvents.suffix(32).joined(separator: "\n")
        }
        let wasRestoring = restoringPiP
        pipActive = false
        restoringPiP = false
        // 1.0.75: player page already left and teardown was deferred to
        // keep this window playing; PiP has now stopped for real (close
        // tap / restore with no page to restore to), so finish teardown.
        if teardownDeferredForPiP, !continuePiP {
            // 1.0.92: same finish as the non-deferred path — the old
            // early return skipped setPiPActive(false)/resume, leaving
            // engine PiP state stuck depending on callback order.
            engine.setPiPActive(false)
            syncPiPSubtitleSelection()
            if wasRestoring {
                if wantsPlayback {
                    pipRestoreGraceUntil = Date().addingTimeInterval(0.35)
                    resumeIfRequested()
                }
                // Give the cover a moment to reclaim; epoch gate makes
                // this stale the instant reclaim/restore bumps owner.
                scheduleTeardown("didStopDeferred", after: 1.5, force: true)
            } else {
                endRestoreHold("closeTap")
                teardown(force: true)
            }
            return
        }
        clockAnchor = nil
        // A software source or fallback can replace the PiP content during an episode load.
        // That stop belongs to the handover, not to the user pressing the close button.
        // No stall-restart (1.0.65, user rejected close-may-restart):
        // a user close during buffering is indistinguishable from a
        // system removal in didStop, and user experience wins — the
        // window stays closed and playback pauses below. A system
        // removal during a stall likewise stays removed; the OSD
        // didStop line still records it for the E1 experiment
        // (exp=noReopen + didStop, no activate-reopen = removal
        // was system/supply side). Only a preset handover
        // (continuePiP, episode/engine replacement) restarts.
        if continuePiP {
            // Keep the replacement renderer alive until its own PiP controller starts. Clearing
            // this flag here can tear down the newly loaded video while still backgrounded.
            // readyIndex is usually nil here — the stop lands mid-load
            // (1.0.57). The old readyIndex gate skipped the refresh and
            // nothing later restarted the window; the restart loop waits
            // for the load instead.
            refreshPiP()
            schedulePiPRestart()
        } else {
            engine.setPiPActive(false)
            syncPiPSubtitleSelection()
            if !wasRestoring {
                setPaused(true)
            } else {
                // 1.0.68 video: PiP +10, window returned to the app,
                // picture froze paused. The cold-seek rate-0 had
                // been applied as pause (pipRate0PauseAt stamped)
                // and tick adoption required pipBusy, which restore
                // had already cleared — nobody reinterpreted it.
                // If the clock jumped within the stamp window, it
                // was the seek: adopt and land playing.
                if !wantsPlayback, pipRate0PauseAt > 0,
                   CACurrentMediaTime() - pipRate0PauseAt < 6.0,
                   lastTickTime >= 0,
                   abs(engine.currentTime - lastTickTime) > 2.5 {
                    adoptExternalSeek(to: engine.currentTime, from: lastTickTime)
                }
                // A PiP pause still being confirmed when the user
                // returns must win over the restore resume (1.0.59);
                // a seek echo being confirmed keeps playback wanted.
                        if wantsPlayback {
                    pipRestoreGraceUntil = Date().addingTimeInterval(0.35)
                    resumeIfRequested()
                    let token = activation
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard let self, self.activation == token, !self.backgrounded else { return }
                        self.resumeIfRequested()
                    }
                }
            }
        }
    }

    /// True when the active engine has an inline PiP controller that can
    /// auto-start on backgrounding (upstream 1.0.39 #163).
    var canAutoStartPiPOnBackground: Bool {
        guard pipPossible else { return false }
        if let pip { return pip.canStartPictureInPictureAutomaticallyFromInline }
        return true
    }

    func didEnterBackground() {
        backgrounded = true
        backgroundedAt = Date()
        save(force: true)
        LibraryStore.shared.flush()
        backgroundPiPGraceTask?.cancel()
        backgroundPiPGraceTask = nil
        if pipActive || continuePiP || pip?.isPictureInPictureActive == true {
            pausedByBackground = false
            return
        }
        if wantsPlayback, !paused, engine.kind == .avplayer, canAutoStartPiPOnBackground {
            // 1.0.68: autonomous from the first backgrounded
            // instant, so an immediate lock-screen seek does not
            // run inline policy during the grace window.
            (engine as? AVPlayerEngine)?.setBackgroundGraceAutonomy(true)
            ensurePiPSeekLease()
            // Automatic PiP race (1.0.57): willStart may not have arrived
            // yet. Pausing now (backgroundPlay off) or detaching the
            // playerLayer for background audio (on) can prevent the
            // automatic start entirely — the window simply never appears.
            // Give AVKit a short grace window; if no PiP starts, apply
            // the normal background policy unchanged.
            let graceDuration = backgroundPiPGraceDuration
            backgroundPiPGraceTask = Task { [weak self] in
                try? await Task.sleep(for: graceDuration)
                guard let self, !Task.isCancelled, self.backgrounded,
                      !self.pipActive, !self.continuePiP,
                      self.pip?.isPictureInPictureActive != true else { return }
                self.backgroundPiPGraceTask = nil
                self.applyBackgroundPolicy(autoPiPGraceExpired: true)
            }
            return
        }
        applyBackgroundPolicy()
    }

    /// Background policy when no PiP is (or becomes) active: background
    /// audio if enabled, otherwise pause and remember to resume.
    func applyBackgroundPolicy(autoPiPGraceExpired: Bool = false) {
        // Recheck system truth at execution time (1.0.63), including
        // when the 1.2 s automatic-PiP grace fires late: detaching the
        // layer or pausing while a window is up — or while automatic
        // PiP can still start for wanted AV playback — is how the
        // window never appeared / disappeared on backgrounding.
        if pipBusy {
            logPiPSeek("bgPolicy=skip-pip")
            return
        }
        // 1.0.66: the grace task calls back into this same check, so
        // without the expired flag skip-autoPiP matched forever and
        // lock-screen autonomy (backgroundAudioOnly) never activated.
        if !autoPiPGraceExpired, pipPossible, wantsPlayback, !paused, engine.kind == .avplayer {
            logPiPSeek("bgPolicy=skip-autoPiP")
            return
        }
        // Unset = allow (1.0.66): no writer for this key exists in
        // the tree, bool(forKey:) defaulted false and would have
        // paused lock-screen playback once the skip above was fixed.
        // An explicit user off still pauses.
        (engine as? AVPlayerEngine)?.setBackgroundGraceAutonomy(false)
        let allowBackgroundAudio = UserDefaults.standard.object(forKey: "stv.player.backgroundPlay") as? Bool ?? true
        logPiPSeek("bgPolicy=exec audio=\(allowBackgroundAudio) paused=\(paused)")
        if !paused {
            if allowBackgroundAudio {
                pausedByBackground = false
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                engine.setBackgroundAudioOnly(true)
                // Upstream 1.0.39 (#163): iOS may have auto-paused the
                // engine during the grace window; resume audio-only.
                if readyIndex != nil, engine.isPaused {
                    transportPaused = false
                    play()
                }
                publishNowPlaying()
                // Keep prefetch running (1.0.66): pausing it starved
                // lock-screen seeks of their target segment; the
                // lease/audio session keeps the process supplying.
                setPrefetchPaused(false)
                ensurePiPSeekLease()
            } else {
                setPaused(true)
                pausedByBackground = true
            }
        } else {
            pausedByBackground = false
            setPrefetchPaused(true)
        }
    }

    /// Fires before the foreground frame is composited so the inline player never flashes the PiP placeholder pill.
    func willEnterForeground() {
        logPiPSeek("willEnterForeground pipActive=\(pip?.isPictureInPictureActive ?? false)")
        LocalHLSProxy.shared.ensureListeningAsync()
        backgroundPiPGraceTask?.cancel()
        backgroundPiPGraceTask = nil
        // A pending PiP handover restart must not fire over the inline
        // player once the user is back in the app (1.0.57).
        cancelPiPRestart()
        continuePiP = false
        if let pending = pendingPiPError {
            // Terminal PiP error card, revealed only back in the app
            // (1.0.63).
            pendingPiPError = nil
            errors[pending.index] = pending.message
        }
        engine.setBackgroundAudioOnly(false)
        (engine as? AVPlayerEngine)?.setBackgroundGraceAutonomy(false)
        if pip?.isPictureInPictureActive == true || pipActive {
            pausedByBackground = false
            continuePiP = false
            restoringPiP = true
            pipActive = false
            pip?.stopPictureInPicture()
        }
        updateRemoteSkipCommandsEnabled()
        // Experiment 1.0.65 (E1): a failure held under PiP reopens
        // now that the user is back in the app, at the kept position.
        if let held: Int = pipHeldFailureIndex {
            pipHeldFailureIndex = nil
            logPiPSeek("exp=foreground-reopen")
            if current == held, openedIndex == held {
                if heldFrame?.index != held { freezeFrame(for: held) } else { recoveringIndex = held }
                let pos: Double = pipHeldFailurePosition > 0.05
                    ? pipHeldFailurePosition : failureResumePosition(held)
                pipHeldFailurePosition = 0
                if pos > 0.05 { carryPosition = (held, pos) }
                attempts[held]?.engines = []
                pipSuppressHandoverPreset = true
                activate(held)
                pipSuppressHandoverPreset = false
            }
        }
    }

    func reconcileTransportStateOnForeground() {
        guard !backgrounded, let cur = readyIndex, errors[cur] == nil else { return }
        guard !engine.isPaused, !engine.isWaiting else { return }
        startTimer()
        if wantsPlayback && !interrupted {
            if transportPaused { transportPaused = false; publishNowPlaying() }
            return
        }
        if engine.hasRenderedFrame && CACurrentMediaTime() - lastExplicitPauseAt > 0.6 {
            interrupted = false; wantsPlayback = true; transportPaused = false
            splitBrainPlayTicks = 0; publishNowPlaying()
        }
    }

    func didBecomeActive() {
        backgroundPiPGraceTask?.cancel()
        backgroundPiPGraceTask = nil
        clockAnchor = nil
        // Heal the loopback listener and resume in place (1.0.45). The old
        // path fully reopened the episode after >30 s background OR whenever
        // waitingForMedia was set — that alone turned every foreground
        // return into a tens-of-seconds rebuffer. Now: no activate() here
        // for either core. A user-paused AVPlayer is never reopened or
        // played; MPV recovers through its own foreground restoration
        // (vid restore + keyframe seek in the engine). If the connection
        // really died, the mid-stall/seek watchdog (byte-renewed) is the
        // fallback and reopens on the same token first.
        LocalHLSProxy.shared.ensureListeningAsync()
        let shouldResumeFromBackground = pausedByBackground
        pausedByBackground = false
        guard backgrounded else { return }
        let backgroundDuration = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgrounded = false
        backgroundedAt = nil
        midStallSeconds = 0
        midStallTotalSeconds = 0
        midStallSample = nil
        // Prewarm on every foreground return (1.0.49), paused intent too:
        // connections die in background, so restart segment downloads at
        // the current position now — the engine stays paused, but tapping
        // play then starts from warm segments instead of a cold route.
        setPrefetchPaused(false)
        audioSessionActive = false
        continuePiP = false
        if let pending = pendingPiPError {
            pendingPiPError = nil
            errors[pending.index] = pending.message
        }
        updateRemoteSkipCommandsEnabled()
        // Resolve a still-pending PiP pause confirmation before any
        // foreground resume/reopen path reads wantsPlayback (1.0.59).
        if !pipActive {
            engine.setPiPActive(false)
            engine.setBackgroundAudioOnly(false)
            (engine as? AVPlayerEngine)?.setBackgroundGraceAutonomy(false)
        }
        if readyIndex != nil { startTimer() }
        if pip?.isPictureInPictureActive == true {
            restoringPiP = true
            pipActive = false
            pip?.stopPictureInPicture()
        }
        if shouldResumeFromBackground, !interrupted {
            wantsPlayback = true
            transportPaused = false
        }
        blackScreenSeconds = 0
        surfaceRecoveryAttempted = false
        // Arm the frozen-picture watchdog for 90 s after every return
        // (1.0.52c) and reset its sample so pre-background frames do not
        // count as progress.
        surfaceWatchUntil = CACurrentMediaTime() + 90
        frozenSampleHash = nil
        frozenRecoveries = 0
        // The old health check ran here, before resume, while still
        // paused — isVideoSurfaceHealthy short-circuits to true when not
        // playing, so it never fired (1.0.52c). AVPlayer: rebind the
        // layer unconditionally once per return; it is cheap and does
        // not disturb audio/position. MPV restores vid in its own
        // foreground handler; its dead-VO case is caught by the
        // frame-progress watchdog in tick().
        if !pipActive, !restoreHeld, readyIndex != nil, engine.kind == .avplayer {
            engine.recoverVideoSurface()
        }
        // Background return (1.0.46, widened 1.0.49): the loopback
        // listener may have been rebound on a new port, the baked-in
        // segment token / plugin play() address may have expired, and
        // MPV's surface was torn down. The in-place resume then buffers
        // on a dead route — MPV waits out its slow connection timeout,
        // AVPlayer recovers sooner but still cannot play at once.
        // Heal + fresh play() address + reopen at the same position with
        // the frozen frame up, instead of waiting for a stall watchdog.
        // Paused intent included (1.0.49): activate() only plays when
        // wantsPlayback, so a user-paused return reopens paused at the
        // same frame with segments prewarming — tap play, plays at once,
        // never auto-plays. Threshold 20 s: connections are already
        // reaped by then, and shorter returns keep the in-place path.
        if backgroundDuration >= 20, !isLive, !pipActive, !restoringPiP,
           let i = current, readyIndex == i || openedIndex == i {
            if shouldResumeFromBackground, !interrupted {
                wantsPlayback = true
                transportPaused = false
            }
            if heldFrame?.index != i { freezeFrame(for: i) } else { recoveringIndex = i }
            // Heal first and WAIT: registering the fresh route before the
            // listener probe/rebind finishes can bake a dead port into it.
            let token = activation
            Task { [weak self] in
                await Task.detached(priority: .userInitiated) { _ = LocalHLSProxy.shared.ensureListening() }.value
                guard let self, self.activation == token, !self.backgrounded, self.current == i else { return }
                self.reopenAfterLongBackground(i)
            }
            return
        }
        resumeIfRequested()
        let token = activation
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, self.activation == token, !self.backgrounded else { return }
            if self.restoringPiP, self.pip?.isPictureInPictureActive != true {
                self.restoringPiP = false
            }
            self.resumeIfRequested()
        }
    }

    func handleInterruption(_ notification: Notification) {
        guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        if type == AVAudioSession.InterruptionType.began.rawValue {
            audioSessionActive = false
            interrupted = true
            recoverInterruptedTransport = false
            save(force: true)
        } else {
            interrupted = false
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if !AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                if pipBusy, wantsPlayback { logPiPSeek("interruption-ended=keep") } else { setPaused(true) }
            }
            else if wantsPlayback, readyIndex != nil { play() }
        }
    }

    @objc func remotePlay(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        if castActive { castRemote?.play(); anchorNowPlaying(to: castRemote?.position() ?? nowPlayingElapsed()); publishNowPlaying(); return .success }
        setPaused(false)
        return .success
    }

    @objc func remotePause(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        if castActive { castRemote?.pause(); publishNowPlaying(); return .success }
        pausedByBackground = false
        setPaused(true)
        return .success
    }

    @objc func remoteToggle(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        if castActive {
            if castRemote?.isPaused() == true { castRemote?.play() } else { castRemote?.pause() }
            publishNowPlaying(); return .success
        }
        togglePause()
        return .success
    }
    @objc func remoteNextTrack(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        guard castActive else { return .commandFailed }
        castRemote?.next(); return .success
    }
    @objc func remotePreviousTrack(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        guard castActive else { return .commandFailed }
        castRemote?.previous(); return .success
    }

    // Skip / scrub (1.0.58): route through the coordinator seek so
    // seekHold, urgent target prefetch, the seek watchdog and the
    // post-seek play re-assert all apply, and a playing seek lands
    // playing while a paused seek stays paused (seek(fraction:) only
    // re-asserts under wantsPlayback).
    /// Same-tap de-duplication (1.0.59): AVKit's PiP skip/scrub can
    /// seek AVPlayer directly AND deliver the remote command for the
    /// same tap. The direct seek is adopted by the tick detector; a
    /// remote handler running after that would seek a second ±10
    /// from the adopted target (seek(by:) bases on seekHold), or
    /// re-seek the scrub target and restart its buffering. A handler
    /// arriving within 2 s of an adopted external seek in the same
    /// direction (skip) or to the same position (scrub) is that
    /// duplicate. Remote-only routes (lock screen, headset) have no
    /// preceding adoption and are unaffected; a genuine second tap
    /// still lands through its own direct seek + adoption.
    func isDuplicatePiPRemoteSeek(direction: Double) -> Bool {
        guard pipActive, let adopted = lastAdoptedExternalSeek,
              CACurrentMediaTime() - adopted.at < 2.0,
              adopted.direction * direction > 0 else { return false }
        return true
    }

    @objc func remoteSkipForward(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        // Disabled during PiP (1.0.62); guard anyway so a delivery
        // racing the isEnabled toggle can never double-seek against
        // AVKit's direct PiP seek.
        remoteSkipCounter += 1
        logPiPSeek("remote skip fwd #\(remoteSkipCounter) cast=\(castActive)")
        if castActive { castRemote?.seekBy(10); anchorNowPlaying(to: nowPlayingElapsed() + 10); publishNowPlaying(); return .success }
        if pipBusy { return .success }
        guard !isLive, duration > 0 else { return .commandFailed }
        if isDuplicatePiPRemoteSeek(direction: 1) { return .success }
        let interval: Double = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
        seek(by: interval, remote: true)
        return .success
    }

    @objc func remoteSkipBackward(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        remoteSkipCounter += 1
        logPiPSeek("remote skip back #\(remoteSkipCounter) cast=\(castActive)")
        if castActive { castRemote?.seekBy(-10); anchorNowPlaying(to: nowPlayingElapsed() - 10); publishNowPlaying(); return .success }
        if pipBusy { return .success }
        guard !isLive, duration > 0 else { return .commandFailed }
        if isDuplicatePiPRemoteSeek(direction: -1) { return .success }
        let interval: Double = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
        seek(by: -interval, remote: true)
        return .success
    }

    @objc func remoteChangePosition(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        if castActive, let pe = event as? MPChangePlaybackPositionCommandEvent {
            castRemote?.seekTo(pe.positionTime); anchorNowPlaying(to: pe.positionTime); publishNowPlaying(); return .success
        }
        if pipBusy { return .success }
        guard !isLive, duration > 0,
              let positionEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
        if pipActive, let adopted = lastAdoptedExternalSeek,
           CACurrentMediaTime() - adopted.at < 2.0,
           abs(positionEvent.positionTime - adopted.target) < 2.0 {
            return .success
        }
        seek(fraction: positionEvent.positionTime / duration)
        return .success
    }

}
