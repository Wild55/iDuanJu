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
        LocalHLSProxy.shared.ensureListeningAsync()
        let shouldResumeFromBackground = pausedByBackground
        pausedByBackground = false
        guard backgrounded else { return }
        backgrounded = false
        let bgSeconds = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil
        midStallSeconds = 0
        midStallSample = nil
        // Prefetch must resume with playback intent regardless of engine
        // pause state (background-audio branch left it paused forever).
        if wantsPlayback { setPrefetchPaused(false) }
        // Long background / was buffering: loopback connections are dead.
        // Heal the listener off-main, then reopen the same episode at the
        // carried position instead of trusting the suspended demuxer.
        if !pipActive, !isLive, let i = readyIndex ?? current, openedIndex == i,
           errors[i] == nil, bgSeconds > 30 || waitingForMedia {
            let pos = max(time, startPosition)
            if pos > 0.05 { carryPosition = (i, pos) }
            if shouldResumeFromBackground, !interrupted {
                wantsPlayback = true
                transportPaused = false
            }
            let token = activation
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = LocalHLSProxy.shared.ensureListening()
                Task { @MainActor [weak self] in
                    guard let self, self.activation == token, !self.backgrounded,
                          self.current == i else { return }
                    self.activate(i)
                }
            }
            return
        }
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
        if !pipActive, !restoringPiP, readyIndex != nil, !engine.isVideoSurfaceHealthy {
            engine.recoverVideoSurface()
        }
        // Keep `restoringPiP` intact if `willEnterForeground` / `restoreUserInterface` already started
        // stopping PiP; `pictureInPictureControllerDidStopPictureInPicture` will consume and clear it.
        resumeIfRequested()
        // Engine foreground restoration may itself be asynchronous. Reconcile once afterwards,
        // re-reading intent so a pause pressed in the meantime always wins.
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
