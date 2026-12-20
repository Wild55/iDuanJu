import AVFoundation
import AVKit
import MediaPlayer
import Combine
import UIKit

@MainActor
extension PlaybackCoordinator {
    // MARK: PiP

    /// (Re)build the PiP controller when the active core's picture route changes.
    func refreshPiP() {
        let id = engine.pipIdentity
        guard id != pipIdentity else { return }
        guard !pipActive else { return }                 // never swap under a live PiP window
        pipIdentity = id
        pipObservation = nil
        pip?.delegate = nil
        pip = nil
        pipPossible = false
        guard id != nil, AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = engine.makePiPController() else {
            cancelPiPHandover()
            return
        }
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pip = controller
        pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            Task { @MainActor in
                guard self?.pip === controller else { return }
                self?.pipPossible = controller.isPictureInPicturePossible
                if let self, self.continuePiP, self.wantsPlayback, self.readyIndex != nil,
                   controller.isPictureInPicturePossible, self.backgrounded {
                    self.continuePiP = false
                    controller.startPictureInPicture()
                }
            }
        }
    }

    func togglePiP() {
        guard let pip else { return }
        if pip.isPictureInPictureActive {
            continuePiP = false
            restoringPiP = true
            pipActive = false
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            restoringPiP = false
            pip.startPictureInPicture()
        }
    }

    func cancelPiPHandover() {
        guard continuePiP else { return }
        continuePiP = false
        engine.setPiPActive(false)
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        handlePiPWillStart()
    }

    func handlePiPWillStart() {
        restoringPiP = false
        pipRestoreGraceUntil = .distantPast
        pipActive = true
        engine.setPiPActive(true)
        if pausedByBackground {
            pausedByBackground = false
            setPaused(false)
        }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pip else { return }
        pipActive = false
        restoringPiP = false
        engine.setPiPActive(false)
        continuePiP = false
        if !backgrounded { pipError = error.localizedDescription }
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        if !continuePiP { pipActive = false }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        completion(handlePiPRestoreUI(matchesController: controller === pip))
    }

    @discardableResult
    func handlePiPRestoreUI(matchesController: Bool = true) -> Bool {
        restoringPiP = true
        pipActive = false
        return matchesController && observer != nil
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        handlePiPDidStop()
    }

    func handlePiPDidStop() {
        let wasRestoring = restoringPiP
        pipActive = false
        restoringPiP = false
        clockAnchor = nil
        // A software source or fallback can replace the PiP content during an episode load.
        // That stop belongs to the handover, not to the user pressing the close button.
        if continuePiP {
            // Keep the replacement renderer alive until its own PiP controller starts. Clearing
            // this flag here can tear down the newly loaded video while still backgrounded.
            if readyIndex != nil { refreshPiP() }
        } else {
            engine.setPiPActive(false)
            if !wasRestoring {
                setPaused(true)
            } else {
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

    func didEnterBackground() {
        backgrounded = true
        backgroundedAt = Date()
        save(force: true)
        LibraryStore.shared.flush()
        let allowBackgroundAudio = UserDefaults.standard.bool(forKey: "stv.player.backgroundPlay")
        if !pipActive && !continuePiP && pip?.isPictureInPictureActive != true && !paused {
            if allowBackgroundAudio {
                pausedByBackground = false
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                engine.setBackgroundAudioOnly(true)
                setPrefetchPaused(true)
            } else {
                setPaused(true)
                pausedByBackground = true
            }
        } else {
            pausedByBackground = false
            if !pipActive && !continuePiP { setPrefetchPaused(true) }
        }
    }

    /// Fires before the foreground frame is composited so the inline player never flashes the PiP placeholder pill.
    func willEnterForeground() {
        LocalHLSProxy.shared.ensureListeningAsync()
        engine.setBackgroundAudioOnly(false)
        if pip?.isPictureInPictureActive == true || pipActive {
            pausedByBackground = false
            continuePiP = false
            restoringPiP = true
            pipActive = false
            pip?.stopPictureInPicture()
        }
    }

    func didBecomeActive() {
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
        if !pipActive {
            engine.setPiPActive(false)
            engine.setBackgroundAudioOnly(false)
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
        if !pipActive, !restoringPiP, readyIndex != nil, engine.kind == .avplayer {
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
            if !AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { setPaused(true) }
            else if wantsPlayback, readyIndex != nil { play() }
        }
    }

    @objc func remotePlay(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        setPaused(false)
        return .success
    }

    @objc func remotePause(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        pausedByBackground = false
        setPaused(true)
        return .success
    }

    @objc func remoteToggle(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        togglePause()
        return .success
    }

}
