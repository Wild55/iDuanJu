import AVFoundation
import AVKit
import MediaPlayer
import Combine
import UIKit

@MainActor
extension PlaybackCoordinator {
    // MARK: Controls

    func togglePause() {
        // Manual toggle follows intent + actual engine state (1.0.55):
        // - user-paused / failed / interrupted: this tap means ▶.
        // - wants playback but the engine self-paused on an empty buffer
        //   (stall, picture frozen, ⏸ icon still showing): this tap also
        //   means ▶ — re-assert play now. The old rule required
        //   !engine.isWaiting, so a stall tap fell through to
        //   setPaused(wantsPlayback == true): it paused the intent AND
        //   paused prefetch, the cushion never built, and the user had
        //   to double-tap several times to get playback back.
        // - wants playback and the engine is playing/waiting: ⏸.
        let failed = current.flatMap { errors[$0] } != nil
        if failed || interrupted || !wantsPlayback {
            setPaused(false)
        } else if readyIndex != nil && engine.isPaused {
            setPaused(false)
        } else {
            setPaused(true)
        }
    }

    func setPaused(_ value: Bool) {
        // Any explicit transport decision supersedes a pending PiP
        // pause confirmation (1.0.58).
        pipPauseConfirmGeneration += 1
        pipPauseConfirmTask?.cancel()
        pipPauseConfirmTask = nil
        // Explicit transport decision: a later external-seek jump
        // must not resurrect playback over it (1.0.65). The PiP
        // rate-0 pause path re-stamps after calling setPaused(true).
        pipRate0PauseAt = 0
        pausedByBackground = false
        let wasInterrupted = interrupted
        if !value {
            interrupted = false
            if wasInterrupted { recoverInterruptedTransport = true; audioSessionActive = false }
        } else { recoverInterruptedTransport = false }
        wantsPlayback = !value
        transportPaused = value
        splitBrainPlayTicks = 0
        if value { lastExplicitPauseAt = CACurrentMediaTime() } else { lastExplicitPauseAt = 0 }
        if !value { explicitPlayAt = CACurrentMediaTime() }
        if !value {
            // Explicit ▶ is highest priority (1.0.55): fresh stall
            // budget and prefetch running, so the hysteresis/watchdog
            // state from the stall the user is trying to escape cannot
            // immediately re-pause or reopen under the manual play.
            autoResumeStoppedSeconds = 0
            midStallSeconds = 0
            midStallTotalSeconds = 0
            midStallSample = nil
            setPrefetchPaused(false)
        }
        if value {
            pipRestoreGraceUntil = .distantPast
            continuePiP = false
            updateRemoteSkipCommandsEnabled()
            releasePiPSeekLease()
        }
        if !value, let i = current, !(backgrounded && pipBusy) {
            // Explicit play must never be dead (1.0.68, user video:
            // paused frozen, tapping play did nothing). Two dead
            // branches: readyIndex != nil but the item is .failed
            // (held PiP failure) — play() on a failed item is a
            // no-op and no buffer observer ever fires; and
            // readyIndex == nil with no error/pending card, where
            // neither branch below ran at all. Reopen at the kept
            // position instead. In PiP (backgrounded + window up)
            // keep holding — reopening there kills the window;
            // return-to-app reopens, and play in the window at
            // least re-asserts intent/lease below.
            let failedItem: Bool = (engine as? AVPlayerEngine)?.itemFailed == true
            // Explicit ▶ with an empty buffer at the playhead (1.0.70,
            // user: no waiting at all): play() on a starved item just
            // parks in waiting and the picture stays frozen. Reopen
            // immediately at the same position with a fresh resolve
            // instead of waiting for any watchdog. A healthy paused
            // resume has buffer ahead and takes the normal path.
            let starved: Bool = hasFirstFrame && readyIndex == i && !isLive
                && engine.currentTime > 0.5
                && (engine.isWaiting || engine.isPaused)
                && engine.bufferedUntil <= engine.currentTime + 0.3
            if starved && !failedItem && pipHeldFailureIndex != i {
                // 1.0.71: reopening re-resolves through the plugin and
                // reloads the item — seconds of waiting (user: still
                // waits). Seek in place instead: forces a fresh
                // segment request through the proxy (token refresh
                // included) on the same item, no resolve, no reload.
                // If the clock is still frozen after 3 s the frozen
                // watchdog reopens as the last resort.
                logPiPSeek("play=starved-seek pos=\(engine.currentTime)")
                startTimer()
                enqueueSeek(to: engine.currentTime)
                publishNowPlaying()
                return
            }
            if failedItem || pipHeldFailureIndex == i
                || (readyIndex == nil && errors[i] == nil
                    && pendingPiPError?.index != i && !waitingForMedia) {
                logPiPSeek("play=dead-reopen failed=\(failedItem) held=\(pipHeldFailureIndex == i) starved=\(starved) ready=\(readyIndex != nil)")
                let pos: Double = pipHeldFailurePosition > 0.05
                    ? pipHeldFailurePosition : failureResumePosition(i)
                pipHeldFailureIndex = nil
                pipHeldFailurePosition = 0
                if !isLive, pos > 0.05 { carryPosition = (i, pos) }
                attempts[i]?.engines = []
                startTimer()
                pipSuppressHandoverPreset = true
                activate(i)
                pipSuppressHandoverPreset = false
                publishNowPlaying()
                return
            }
        }
        if value {
            // Freeze the paused picture before pausing (1.0.45).
            if hasFirstFrame, let i = readyIndex ?? current, openedIndex == i { freezeFrame(for: i) }
            engine.pause()
            // Keep prefetch running while paused (upstream cushion):
            // segments keep downloading ahead so tapping play resumes
            // from a warm buffer instead of a cold route.
            save(force: true)
        } else if readyIndex != nil {
            // Keep the frozen frame until stable playing clears it in tick
            // (1.0.52b): clearing on ▶ press showed black while the first
            // post-stall frame was still loading.
            if recoveringIndex == nil, !waitingForMedia, heldFrame?.index != (readyIndex ?? current) {
                heldFrame = nil
            }
            startTimer()
            // An explicit play wins over a stale interruption: iOS does not promise an `.ended` (another app's
            // audio, PiP interrupted by another app), and waiting for it left ▶ dead until the player was reopened.
            if !isLive, duration > 0, engine.currentTime >= duration - 0.15, engine.kind == .avplayer { seek(fraction: 0) }
            play()
        } else if let current, errors[current] != nil || pendingPiPError?.index == current {
            // Terminal PiP error (1.0.63): ▶ in the window retries the
            // episode instead of dead-ending on the retained item.
            startTimer()
            retry(current)
        }
        publishNowPlaying()
    }

    func play() {
        startTimer()
        setPrefetchPaused(false)
        activateAudioSession()
        let rate = effectiveRate
        let recover = recoverInterruptedTransport
        recoverInterruptedTransport = false
        engine.play(rate: rate)
    }

    func bindTransportRequests(_ target: PlayerEngine) {
        target.onPlaybackRequested = { [weak self, weak target] playing in
            guard let self, let target, self.engine === target, !self.restoringPiP else { return }
            if !playing, Date() < self.pipRestoreGraceUntil {
                self.resumeIfRequested()
                return
            }
            guard self.readyIndex != nil else {
                // nothing of the current episode is open yet: what the core holds is the one before
                if playing { target.pause() }
                return
            }
            if !playing, self.pipBusy, self.wantsPlayback {
                // Manual pause is highest priority (1.0.65, user
                // rejected pause-ignored-while-buffering). The
                // transport observer only forwards explicit
                // setRateCalled (PlayerTransportObserver filters
                // rateDidChangeReason), so a stall self-pause /
                // buffer-empty rate drop never reaches here, and an
                // audio interruption reports its own reason. Waiting
                // / bufferEmpty / interrupted are therefore NOT seek
                // evidence and no longer ignore the report (the
                // 1.0.63 gate did, and a pause tap during buffering
                // was swallowed). Only real seek evidence ignores
                // it: the clock already jumped (adopt below), a live
                // seekHold, or the post-landing echo grace. The one
                // remaining ambiguity — a cold AVKit seek whose
                // rate-0 lands before the clock jumps — is resolved
                // by adoptExternalSeek restoring wanted playback if
                // the jump arrives within 6 s of this pause; with
                // no jump the pause stands, one tap, buffer empty
                // or not, and nothing auto-resumes over it
                // (wantsPlayback == false gates every resume path).
                if self.lastTickTime >= 0,
                   abs(self.engine.currentTime - self.lastTickTime) > 2.5,
                   self.seekHold == nil {
                    self.logPiPSeek("rate0=ignore:jump")
                    self.adoptExternalSeek(to: self.engine.currentTime, from: self.lastTickTime)
                    return
                }
                let reason: String? =
                    self.seekHold != nil ? "seekHold"
                    : CACurrentMediaTime() < self.pipSeekEchoGraceUntil ? "echoGrace"
                    : nil
                if let reason {
                    self.logPiPSeek("rate0=ignore:\(reason)")
                    // No continuePiP preset (1.0.65): presetting the
                    // handover here made a user close during seek
                    // buffering restart the window. Hold the lease
                    // and re-assert play; if the system removes the
                    // window anyway it stays removed (user priority
                    // over auto-restart).
                    self.ensurePiPSeekLease()
                    self.setPrefetchPaused(false)
                    self.activateAudioSession(force: true)
                    self.play()
                    // Lock-screen icon (1.0.66): publish at landing,
                    // not only on the 2 s tick sample that could
                    // catch a transient paused and flap the icon.
                    self.publishNowPlaying()
                    return
                }
                let bufLead: Double = self.engine.bufferedUntil - self.engine.currentTime
                self.logPiPSeek("rate0=pause bufLead=\(String(format: "%.1f", bufLead))")
                self.setPaused(true)
                // Stamp AFTER setPaused (which clears it): only this
                // ambiguous report may be reinterpreted as a cold
                // seek by a clock jump in the next 6 s.
                self.pipRate0PauseAt = CACurrentMediaTime()
                return
            }
            self.setPaused(!playing)
        }
    }

    /// Confirm a PiP rate-0 report (1.0.58, polling rewrite 1.0.59).
    /// Seek evidence — a clock jump, a live seekHold, waiting, or the
    /// seek-echo grace window — means it was AVKit's seek (start or
    /// completion echo): adopt if needed, re-assert play, never flip
    /// intent. No evidence and a stationary paused clock for the full
    /// window means the pause button: apply the pause then. The old
    /// one-shot 0.7 s check flipped intent whenever the clock had not
    /// jumped yet (cold target segment) or had already landed and
    /// cleared the hold (delayed echo), which is how 1.0.58 still
    /// landed paused. While confirmation is pending the tick
    /// auto-resume / mid-stall watchdog are suppressed, so a real
    /// pause is not fought during the window; returning to the app
    /// resolves the pending decision immediately
    /// (resolvePendingPiPPauseOnForeground). Known trade-off: pausing
    /// during a PiP seek's buffering, or within the grace window
    /// after it lands, is read as the seek echo and playback resumes
    /// once — pausing again after landing applies normally. The two
    /// are indistinguishable in the rate signal, and flipping on the
    /// echo broke every PiP seek.
    func schedulePiPPauseConfirm() {
        pipPauseConfirmGeneration += 1
        let generation: Int = pipPauseConfirmGeneration
        let token: UUID = activation
        let baseline: Double = engine.currentTime
        let tickBaseline: Double = lastTickTime
        let holdAtStart: Bool = seekHold != nil || seekTask != nil || pendingSeekTarget != nil
        pipPauseConfirmTask?.cancel()
        pipPauseConfirmTask = Task { @MainActor [weak self] in
            var waited: Double = 0
            while waited < 20.0 {
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
                guard let self, !Task.isCancelled,
                      self.pipPauseConfirmGeneration == generation,
                      self.activation == token else { return }
                guard self.wantsPlayback, !self.interrupted, self.readyIndex != nil else {
                    self.pipPauseConfirmTask = nil
                    return
                }
                if !self.engine.isPaused {
                    // Playing again, or waiting at a wanted rate:
                    // AVKit restored the rate itself, or our play
                    // re-assert took. Intent stands either way.
                    self.pipPauseConfirmTask = nil
                    return
                }
                let now: Double = self.engine.currentTime
                let jumped: Bool = abs(now - baseline) > 2.5
                    || (tickBaseline >= 0 && abs(now - tickBaseline) > 2.5)
                let seekEvidence: Bool = jumped || holdAtStart
                    || self.seekHold != nil || self.engine.isWaiting
                    || CACurrentMediaTime() < self.pipSeekEchoGraceUntil
                if seekEvidence {
                    self.logPiPSeek("confirm=seek waited=\(waited)")
                    if jumped, self.seekHold == nil {
                        self.adoptExternalSeek(to: now, from: tickBaseline >= 0 ? tickBaseline : baseline)
                    }
                    if self.engine.isPaused { self.play() }
                    self.pipPauseConfirmTask = nil
                    return
                }
                if waited >= 2.0, self.engine.bufferedUntil <= now + 0.5, waited < 6.0 {
                    // Normal-playback stall (user video 1.0.60): PiP
                    // playing on its own self-pauses on an empty
                    // buffer and the icon flaps pause/play. Forcing
                    // play() here sets explicitPlayPending, bypassing
                    // the cushion hysteresis, so it restarts on the
                    // first bytes, re-empties and self-pauses again.
                    // Empty buffer at the playhead is a stall, not a
                    // landed seek: keep polling for data/evidence up
                    // to 6 s instead of poking play into nothing.
                    continue
                }
                if waited >= 2.0 {
                    // Stationary, paused, no seek evidence YET
                    // (1.0.61): this is exactly a cold-segment PiP
                    // seek whose clock has not moved within 2 s —
                    // currentTime stays at the old position until the
                    // target segment lands, timeControlStatus is
                    // .paused (not waiting) while rate is 0, and no
                    // seekHold exists because adoption needs the
                    // clock jump that has not happened. 1.0.59/1.0.60
                    // read this as the pause button, flipped
                    // wantsPlayback, stopped prefetch and cleared
                    // continuePiP; when the segment finally landed
                    // the picture showed the new scene paused forever
                    // (lease kept the process alive to make the wrong
                    // decision on time). A PiP rate-0 report therefore
                    // NEVER flips intent on first sight: resume and
                    // let the landing / tick adoption take it from
                    // there. Trade-off, stated plainly: a genuine PiP
                    // pause tap also resumes once after ~2 s; tapping
                    // pause again within 6 s of that auto-resume is
                    // honoured as the real pause below. Seek landing
                    // playing outranks one extra pause tap — four
                    // versions of the opposite priority left every
                    // cold PiP seek paused.
                    self.pipPauseConfirmTask = nil
                    let mediaNow: CFTimeInterval = CACurrentMediaTime()
                    if mediaNow - self.pipLastAutoResumeAt < 6.0 {
                        self.logPiPSeek("confirm=re-pause")
                        if self.engine.isPaused { self.setPaused(true) }
                    } else {
                        self.pipLastAutoResumeAt = mediaNow
                        self.logPiPSeek("confirm=auto-resume")
                        if self.engine.isPaused { self.play() }
                    }
                    return
                }
            }
            guard let self, self.pipPauseConfirmGeneration == generation,
                  self.activation == token else { return }
            self.pipPauseConfirmTask = nil
            if self.wantsPlayback, !self.interrupted, self.engine.isPaused {
                self.play()
            }
        }
    }

    /// Returning to the app with a PiP pause confirmation still
    /// pending (1.0.59): resolve it now instead of letting the
    /// foreground resume paths restart a video the user paused in
    /// PiP, or pause one whose seek echo was still being confirmed.
    func resolvePendingPiPPauseOnForeground() {
        guard pipPauseConfirmTask != nil else { return }
        let seekEvidence: Bool = seekHold != nil || seekTask != nil
            || pendingSeekTarget != nil || engine.isWaiting
            || CACurrentMediaTime() < pipSeekEchoGraceUntil
        pipPauseConfirmGeneration += 1
        pipPauseConfirmTask?.cancel()
        pipPauseConfirmTask = nil
        // 1.0.61: a pending rate-0 decision never pauses on return
        // either — same cold-seek evidence gap as the confirm window.
        // Resume under wanted playback; a real pause is re-tapped.
        if wantsPlayback, !interrupted, engine.isPaused {
            logPiPSeek("foreground-resume evidence=\(seekEvidence)")
            play()
        }
    }

    /// Adopt a seek AVKit issued straight to AVPlayer (PiP ±10 / scrub
    /// that bypassed the remote commands, 1.0.58): same bookkeeping as
    /// a coordinator seek minus issuing the seek itself — hold the
    /// clock at the target, urgent-prefetch the target segment, arm
    /// the seek watchdog, and resume if playback was wanted. A paused
    /// external seek stays paused (play only under wantsPlayback).
    func adoptExternalSeek(to target: Double, from: Double? = nil) {
        guard readyIndex != nil, duration > 0, !isLive else { return }
        let clamped: Double = max(0, min(duration, target))
        let now: CFTimeInterval = CACurrentMediaTime()
        ensurePiPSeekLease()
        logPiPSeek("adopt->\(Int(clamped))")
        lastAdoptedExternalSeek = (clamped, clamped - (from ?? lastTickTime), now)
        pipSeekEchoGraceUntil = now + 2.5
        (engine as? FrozenFrameProviding)?.clearFrozenFrameCache()
        seekHold = (clamped, now + 3.0, now + 10.0)
        clockAnchor = (clamped, now, engine.currentTime)
        clock.update { $0.time = clamped }
        // No seek watchdog for PiP adopts (1.0.62): its reopen
        // (pause + replace item under the live window) is how
        // buffering PiP windows disappeared; AVPlayer waits and
        // resumes itself now.
        if !pipActive, let i = readyIndex ?? current, let src = openedSource ?? prepared[i] {
            armSeekWatchdog(i, src: src, target: clamped, token: activation)
        }
        updatePrefetch(at: clamped, force: true)
        if !wantsPlayback, pipRate0PauseAt > 0,
           now - pipRate0PauseAt < 6.0, abs(clamped - (from ?? lastTickTime)) > 2.5 {
            // Cold-seek reinterpretation (1.0.65): the rate-0 just
            // applied as pause was AVKit's seek start, proven by
            // this clock jump. Restore wanted playback so the seek
            // lands playing. A user pause followed by no jump (or
            // an explicit pause/play, which clears the stamp)
            // never reaches here.
            pipRate0PauseAt = 0
            logPiPSeek("rate0=seek-after-pause")
            setPaused(false)
        } else if wantsPlayback, !interrupted, engine.isPaused {
            play()
        }
        publishNowPlaying()
    }

    func resumeIfRequested() {
        guard wantsPlayback, !interrupted, readyIndex != nil else { return }
        if engine.isPaused { play() } else {
            startTimer()
            if transportPaused && !engine.isWaiting { transportPaused = false; publishNowPlaying() }
        }
    }

    /// Hold a background assertion while PiP wants playback but is not
    /// playing (1.0.60, see pipSeekLease). Idempotent; released when
    /// playback advances again, on a real pause, or on teardown.
    func ensurePiPSeekLease() {
        if pipSeekLease?.isInvalid == true { pipSeekLease = nil }
        guard wantsPlayback, pipSeekLease == nil, pipBusy || (backgrounded && seekHold != nil) else { return }
        let lease = PlaybackBackgroundLease()
        lease.onExpire = { [weak self] in
            guard let self, self.pipSeekLease === lease else { return }
            self.pipSeekLease = nil
            self.logPiPSeek("lease=expired")
            // Expiry mid-stall must not leave the window unprotected
            // until the next tick (1.0.63): reopen at once while PiP
            // still wants playback and the buffer is not healthy.
            if self.wantsPlayback,
               (self.pipBusy || (self.backgrounded && self.seekHold != nil)),
               self.engine.isWaiting || self.engine.bufferedUntil <= self.engine.currentTime + 0.5 {
                self.ensurePiPSeekLease()
            }
        }
        pipSeekLease = lease
        NSLog("%@", "[STV] pip-seek lease begin t=\(engine.currentTime)")
        // 1.0.67: renew BEFORE OS expiry with overlap. Expiry only
        // re-took the lease when already waiting/empty; a stall
        // starting after a healthy expiry had no assertion and the
        // process (tick + in-process proxy) could suspend, starving
        // the window until the system removed it. Renew at 20 s
        // (assertion ~30 s): begin new, then end old — no gap.
        pipLeaseRenewTask?.cancel()
        pipLeaseRenewTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, !Task.isCancelled, self.pipSeekLease === lease,
                  self.wantsPlayback, self.pipBusy || (self.backgrounded && self.seekHold != nil) else { return }
            self.pipSeekLease = nil
            self.ensurePiPSeekLease()
            lease.end()
            self.logPiPSeek("lease=renewed")
        }
    }

    func releasePiPSeekLease() {
        pipLeaseRenewTask?.cancel()
        pipLeaseRenewTask = nil
        guard pipSeekLease != nil else { return }
        pipSeekLease?.end()
        pipSeekLease = nil
        NSLog("%@", "[STV] pip-seek lease end t=\(engine.currentTime)")
    }

    func setMuted(_ on: Bool) {
        muted = on
        engine.muted = on
    }

    /// ±10 s buttons / double tap.
    func seek(by seconds: Double) {
        guard duration > 0, !isLive else { return }
        let base = seekHold?.target ?? engine.currentTime
        let t = max(0, min(duration - 0.5, base + seconds))
        seek(fraction: t / duration)
    }

    func attachExternalSubtitles(for index: Int) {
        externalSubtitles.attach(chosen[index]?.subtitles ?? [], lan: chosen[index]?.lan)
        telemetry.subtitle = nil
        switch subtitleRoutePreference {
        case .off:
            if externalSubtitles.selected != nil { externalSubtitles.select(nil) }
            engine.selectSubtitle(nil)
        case .embedded:
            // System-rendered route chosen by the user: host-drawn stays
            // off, the embedded track is (re)selected by
            // refreshMediaOptions once the engine reports its tracks.
            if externalSubtitles.selected != nil { externalSubtitles.select(nil) }
            // Suppress the rendition DEFAULT until refreshMediaOptions
            // picks the preferred embedded track (1.0.66): otherwise
            // the legible group auto-selects DEFAULT while the
            // no-track-yet fallback shows external = double subtitles.
            engine.selectSubtitle(nil)
        case .external, nil:
            let preferred: Int? = preferredExternalTrackID()
            if let preferred {
                // Default route (unchanged): host-drawn external track.
                // The embedded duplicate stays off inline (double
                // subtitles / stall-misrender); PiP flips it on through
                // syncPiPSubtitleSelection.
                if !pipActive { engine.selectSubtitle(nil) }
                externalSubtitles.select(preferred) { _ in }
            } else {
                // Embedded-only source: drop any stale "no subtitle"
                // desire from a previous external-route episode so the
                // rendition's own DEFAULT selection can stand.
                (engine as? AVPlayerEngine)?.resetSubtitleSelectionPreference()
            }
        }
        refreshMediaOptions()
    }

    /// External track to auto-select: the language the user last picked,
    /// else the external list's own preferred (Chinese/default) track.
    private func preferredExternalTrackID() -> Int? {
        if let lang = preferredSubtitleLanguage,
           let match = externalSubtitles.tracks.first(where: { Self.subtitleLanguageMatches($0.language, lang) }) {
            return match.id
        }
        return externalSubtitles.preferredTrackID()
    }

    static func subtitleLanguageMatches(_ a: String?, _ b: String?) -> Bool {
        guard let a = a?.lowercased(), let b = b?.lowercased(), !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let chinese: Set<String> = ["zh", "zh-cn", "zh-hans", "chi", "zho"]
        let chineseTraditional: Set<String> = ["zh-tw", "zh-hk", "zh-hant"]
        if chinese.contains(a), chinese.contains(b) { return true }
        if chineseTraditional.contains(a), chineseTraditional.contains(b) { return true }
        return false
    }

    /// Embedded track matching the user's language / chosen external
    /// track, else the first embedded track.
    private func preferredEmbeddedTrack() -> MediaTrack? {
        let embedded: [MediaTrack] = engine.subtitleTracks
        guard !embedded.isEmpty else { return nil }
        if let lang = preferredSubtitleLanguage,
           let match = embedded.first(where: { Self.subtitleLanguageMatches($0.language, lang) }) {
            return match
        }
        if let extID = externalSubtitles.selected ?? preferredExternalTrackID(),
           let ext = externalSubtitles.tracks.first(where: { $0.id == extID }),
           let match = embedded.first(where: { Self.subtitleTracksDuplicate($0, ext) }) {
            return match
        }
        return embedded.first
    }

    func refreshMediaOptions() {
        let a = engine.audioTracks, st = engine.subtitleTracks
        if a != audioOptions { audioOptions = a }
        // Menu lists BOTH routes (1.0.57): embedded/synthesized legible
        // renditions （内嵌， system-rendered, shows in PiP) and external
        // host-drawn tracks （外挂）. Duplicates are no longer hidden —
        // the user can pick either; suffixes keep same-name pairs
        // apart. Default selection stays the external track.
        let external: [MediaTrack] = externalSubtitles.tracks
        let bothRoutes: Bool = !external.isEmpty && !st.isEmpty
        let embeddedOptions: [MediaTrack] = st.map { track in
            guard bothRoutes else { return track }
            let duplicate: MediaTrack? = external.first { ext in Self.subtitleTracksDuplicate(track, ext) }
            let base: String = duplicate?.title ?? track.title
            return MediaTrack(id: track.id, title: base + "（内嵌）", language: track.language)
        }
        let externalOptions: [MediaTrack] = external.map { track in
            bothRoutes
                ? MediaTrack(id: track.id, title: track.title + "（外挂）", language: track.language)
                : track
        }
        let all: [MediaTrack] = embeddedOptions + externalOptions
        if all != subtitleOptions { subtitleOptions = all }
        if engine.selectedAudio != audioSelected { audioSelected = engine.selectedAudio }
        // Selection reconciliation: subtitleRoutePreference is the
        // user's route choice; externalSubtitles.selected /
        // engine.selectedSubtitle are its two actuators and must never
        // both render inline. PiP is the one exception for the external
        // route, where the embedded duplicate is temporarily selected
        // (syncPiPSubtitleSelection owns that flip).
        switch subtitleRoutePreference {
        case .off:
            if externalSubtitles.selected != nil { externalSubtitles.select(nil) }
            if engine.selectedSubtitle != nil { engine.selectSubtitle(nil) }
            if subtitleSelected != nil { subtitleSelected = nil }
        case .embedded:
            if st.isEmpty, !external.isEmpty, readyIndex != nil {
                // Embedded route unavailable on this source (MP4 /
                // non-proxy route / tracks not reported yet): fall back
                // to host-drawn for now without changing the preference;
                // once embedded tracks appear the branch below takes
                // over again. Subtitles present beats route purity.
                if externalSubtitles.selected == nil, let preferred = preferredExternalTrackID() {
                    externalSubtitles.select(preferred) { _ in }
                }
                if subtitleSelected != externalSubtitles.selected {
                    subtitleSelected = externalSubtitles.selected
                }
                break
            }
            if externalSubtitles.selected != nil { externalSubtitles.select(nil) }
            if let current = engine.selectedSubtitle,
               let lang = preferredSubtitleLanguage,
               let currentTrack = st.first(where: { $0.id == current }),
               !Self.subtitleLanguageMatches(currentTrack.language, lang),
               let match = preferredEmbeddedTrack(), match.id != current {
                engine.selectSubtitle(match.id)
            } else if engine.selectedSubtitle == nil, let match = preferredEmbeddedTrack() {
                engine.selectSubtitle(match.id)
            }
            if subtitleSelected != engine.selectedSubtitle { subtitleSelected = engine.selectedSubtitle }
        case .external, nil:
            if externalSubtitles.selected != nil {
                if subtitleSelected != externalSubtitles.selected {
                    subtitleSelected = externalSubtitles.selected
                }
                if pipActive {
                    syncPiPSubtitleSelection()
                } else if engine.selectedSubtitle != nil {
                    engine.selectSubtitle(nil)
                }
            } else if subtitleSelected != engine.selectedSubtitle {
                // No external track (embedded-only source, or the
                // external fetch failed): the embedded selection stands.
                subtitleSelected = engine.selectedSubtitle
            }
        }
    }

    /// Embedded rendition and external track carrying the same subtitle
    /// (e.g. "繁體中文 · Chinese" in the manifest vs external "繁體中文").
    static func subtitleTracksDuplicate(_ track: MediaTrack, _ ext: MediaTrack) -> Bool {
        track.title == ext.title || track.title.hasPrefix(ext.title + " ·")
            || (isChineseSubtitle(track) && isChineseSubtitle(ext)
                && (track.title.contains("繁") == ext.title.contains("繁"))
                && (track.title.contains("简") == ext.title.contains("简")))
    }

    /// PiP subtitles (1.0.57): the window shows only the AVPlayerLayer,
    /// so host-drawn external subtitles never appear there. While PiP is
    /// active on the external route, select the embedded legible
    /// rendition duplicating the chosen external track (synthesized by
    /// the proxy when the source has none) so AVPlayer renders it
    /// inside the window; on return to inline, deselect it again
    /// (host-drawn resumes, no double subtitles). The embedded route
    /// already renders everywhere; subtitles-off stays off in PiP.
    func syncPiPSubtitleSelection() {
        guard engine.kind == .avplayer else { return }
        if pipActive, !restoringPiP {
            switch subtitleRoutePreference {
            case .off:
                if engine.selectedSubtitle != nil { engine.selectSubtitle(nil) }
            case .embedded:
                if engine.selectedSubtitle == nil, let match = preferredEmbeddedTrack() {
                    engine.selectSubtitle(match.id)
                }
            case .external, nil:
                guard let selectedExternal: Int = externalSubtitles.selected,
                      let ext: MediaTrack = externalSubtitles.tracks.first(where: { $0.id == selectedExternal }) else {
                    return   // embedded-only selection already renders in PiP
                }
                let embedded: [MediaTrack] = engine.subtitleTracks
                let match: MediaTrack? = embedded.first { track in Self.subtitleTracksDuplicate(track, ext) }
                    ?? (embedded.count == 1 ? embedded.first : nil)
                if let match, engine.selectedSubtitle != match.id {
                    engine.selectSubtitle(match.id)
                }
            }
        } else if subtitleRoutePreference == .off {
            if engine.selectedSubtitle != nil { engine.selectSubtitle(nil) }
        } else if subtitleRoutePreference != .embedded,
                  externalSubtitles.selected != nil, engine.selectedSubtitle != nil {
            engine.selectSubtitle(nil)
        }
    }

    private static func isChineseSubtitle(_ track: MediaTrack) -> Bool {
        let lang = (track.language ?? "").lowercased()
        return lang.hasPrefix("zh") || lang == "chi" || lang == "zho"
            || track.title.contains("中文") || track.title.contains("繁") || track.title.contains("简")
    }

    /// Track ids are `MediaTrack.id`; nil subtitle = off. Picking a
    /// track also picks its route, remembered across episode switch /
    /// reopen / PiP entry-exit (1.0.57).
    func selectAudio(_ id: Int) { engine.selectAudio(id); audioSelected = id }
    func selectSubtitle(_ id: Int?) {
        if let id, externalSubtitles.owns(id) {
            subtitleRoutePreference = .external
            externalSubtitlesDisabled = false
            if let lang = externalSubtitles.tracks.first(where: { $0.id == id })?.language {
                preferredSubtitleLanguage = lang
            }
            externalSubtitles.select(id) { [weak self] message in self?.notice = message }
            subtitleSelected = id
            // In PiP the embedded duplicate renders instead; inline the
            // host-drawn track is the only one on screen.
            if pipActive { syncPiPSubtitleSelection() } else { engine.selectSubtitle(nil) }
        } else if let id {
            subtitleRoutePreference = .embedded
            externalSubtitlesDisabled = false
            if let lang = engine.subtitleTracks.first(where: { $0.id == id })?.language {
                preferredSubtitleLanguage = lang
            }
            if externalSubtitles.selected != nil { externalSubtitles.select(nil) }
            engine.selectSubtitle(id)
            subtitleSelected = id
            telemetry.subtitle = nil
        } else {
            subtitleRoutePreference = .off
            externalSubtitlesDisabled = true
            if externalSubtitles.selected != nil { externalSubtitles.select(nil) }
            engine.selectSubtitle(nil)
            subtitleSelected = nil
            telemetry.subtitle = nil
        }
    }

    /// Scrub warm-up (1.0.43): dragging used to download nothing until release,
    /// then the target segment started cold. Debounce ~100 ms of drag stillness (1.0.52b),
    /// then pre-download the would-be target segment at low priority; moving on
    /// cancels the old speculation, releasing boosts it to urgent (seek below).
    func scrubPreview(fraction: Double) {
        guard duration > 0, !isLive else { return }
        let target = max(0, min(duration, duration * fraction))
        scrubWarmTask?.cancel()
        let token = activation
        scrubWarmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, self.activation == token else { return }
            guard let i = self.readyIndex ?? self.current, let tok = self.prefetchTokens[i],
                  self.chosen[i]?.kind.isProgressiveMP4 != true,
                  LocalHLSProxy.shared.tdSession(tok) == nil else { return }
            LocalHLSProxy.shared.speculatePosition(tok, target)
        }
    }

    /// Scrub abandoned without a seek: drop any warm-up download.
    func cancelScrubPreview() {
        scrubWarmTask?.cancel()
        scrubWarmTask = nil
        if let i = readyIndex ?? current, let tok = prefetchTokens[i] {
            LocalHLSProxy.shared.cancelSpeculation(tok)
        }
    }

    func seek(fraction: Double) {
        guard duration > 0, !isLive else { return }
        scrubWarmTask?.cancel()
        scrubWarmTask = nil
        startTimer()
        let now = CACurrentMediaTime()
        let target = max(0, min(duration, duration * fraction))
        // Freeze the current frame NOW (1.0.44), while it is still on screen:
        // a snapshot taken after the stall watchdog fires captures black.
        // Picture follows the seek (user 2026-12-24): no frozen-frame
        // overlay on seek — the live player surface shows the landing
        // frame as soon as the target segment decodes, like upstream.
        // Frozen frames remain for stall/reopen only.
        heldFrame = nil
        recoveringIndex = nil
        (engine as? FrozenFrameProviding)?.clearFrozenFrameCache()
        clock.update { $0.time = target }
        seekHold = (target, now + 3.0, now + 10.0)
        clockAnchor = (target, now, engine.currentTime)
        // A coordinator seek issued from PiP (remote skip/scrub route)
        // gets the same echo grace as an adopted one (1.0.59); the
        // tick landing refresh extends it past completion.
        if pipBusy { pipSeekEchoGraceUntil = now + 4.0 }
        ensurePiPSeekLease()
        publishNowPlaying()
        // Re-arm the stall watchdog for this seek (it previously only armed on load):
        // renews while download bytes keep arriving, fails over only on no progress.
        if let i = readyIndex ?? current, let src = openedSource ?? prepared[i] {
            armSeekWatchdog(i, src: src, target: target, token: activation)
        }
        // Download first, player second (1.0.43): the target segment's urgent
        // download starts now (joining/boosting any scrub warm-up), instead of
        // waiting for the engine seek to make the player ask the proxy for it.
        updatePrefetch(at: target, force: true)
        enqueueSeek(to: target)
    }

    /// Latest seek wins immediately (1.0.43): a new target cancels the in-flight
    /// seek loop instead of queueing behind a seek that may wait tens of seconds
    /// for its segment; the engine cancels its pending seek and issues the new
    /// target at once (AVPlayer `cancelPendingSeeks`, MPV seek is fire-and-forget).
    func enqueueSeek(to target: Double) {
        pendingSeekTarget = target
        if seekTask != nil {
            seekTask?.cancel()
            seekTask = nil
            seekTaskID = nil
        }
        let token = activation
        let taskID = UUID()
        seekTaskID = taskID
        seekTask = Task { @MainActor [weak self] in
            defer {
                if self?.seekTaskID == taskID {
                    self?.seekTask = nil
                    self?.seekTaskID = nil
                }
            }
            while let self, !Task.isCancelled, self.activation == token, let nextTarget = self.pendingSeekTarget {
                self.pendingSeekTarget = nil
                guard self.readyIndex != nil else { return }
                let eng = self.engine
                await eng.seek(to: nextTarget)
                guard !Task.isCancelled, self.activation == token, self.engine === eng else { return }
                if self.pendingSeekTarget == nil, self.wantsPlayback, !self.interrupted {
                    self.activateAudioSession()
                    eng.muted = self.muted
                    // Always re-assert play after a seek (1.0.46), even while
                    // the engine is still waiting for the target segment: the
                    // old `isPaused && !isWaiting` gate skipped exactly the
                    // buffering case, and when the segment finally arrived
                    // the engine had settled into paused with nobody left to
                    // resume it — seek, buffer, self-pause. Originally-paused
                    // seeks keep wantsPlayback == false and stay paused.
                    self.play()
                }
            }
        }
    }

    /// Follow the playhead (seek restarts prefetch from the new position) and refresh the HUD figure.
    func updatePrefetch(at requested: Double, force: Bool = false) {
        // While a seek hold is live the prefetch position is the seek target, never the
        // engine's stale clock: the old 10 s hard expiry dropped the hold mid-wait and the
        // next tick re-aimed prefetch at the pre-seek position, force-cancelling the very
        // segment the player was waiting on.
        let t = force ? requested : (seekHold?.target ?? requested)
        guard let i = readyIndex, let tok = prefetchTokens[i] else { return }
        guard force || Date().timeIntervalSince(lastPrefetchPoll) > 1 else { return }
        lastPrefetchPoll = Date()
        if let td = LocalHLSProxy.shared.tdSession(tok) {
            // TDLib stream: seek moves the download window; the buffer layer = bytes TDLib has from here on.
            let d = duration, frac = d > 0 ? t / d : 0
            Task { [weak self] in
                if force { await td.seek(fraction: frac) }
                guard let b = await td.buffered(from: frac), d > 0 else { return }
                await MainActor.run {
                    guard let self, self.readyIndex == i, self.prefetchTokens[i] == tok else { return }
                    self.setPrebuffer(bytes: b.bytes, until: min(d, b.until * d), lowStorage: false)
                }
            }
            return
        }
        // MP4 units are chunk indices; map playback time to a chunk by fraction of the duration.
        let pos: Double
        if chosen[i]?.kind.isProgressiveMP4 == true, duration > 0, let st = LocalHLSProxy.shared.status(tok), st.total >= 0 {
            pos = (t / duration) * Double(LocalHLSProxy.shared.mp4Chunks(tok))
        } else { pos = t }
        LocalHLSProxy.shared.setPosition(tok, pos, seek: force)
        if let st = LocalHLSProxy.shared.status(tok) {
            let until = chosen[i]?.kind.isProgressiveMP4 == true
                ? min(duration, st.until / Double(max(1, LocalHLSProxy.shared.mp4Chunks(tok))) * duration) : st.until
            setPrebuffer(bytes: st.bytes, until: until, lowStorage: st.lowStorage)
        }
    }

    func setPrebuffer(bytes: Int, until: Double, lowStorage: Bool) {
        clock.update { $0.prebufferedUntil = until }
        // The HUD shows whole megabytes: do not publish every few kilobytes.
        let next = PlaybackTelemetry.Prebuffer(bytes: (bytes >> 20) << 20, until: until.rounded(), lowStorage: lowStorage)
        if next != telemetry.prebuffer { telemetry.prebuffer = next }
    }

    /// Cheap 16x16 luminance hash of a decoded frame sample, for the
    /// frozen-picture watchdog. Static scenes hash equal too, which is
    /// why the watchdog only runs in the 90 s after a foreground return
    /// and its first action is a harmless surface rebuild.
    static func frameSampleHash(_ image: UIImage) -> Int {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side)
        guard let ctx = CGContext(data: &pixels, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let cg = image.cgImage else { return 0 }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var hash = 5381
        for p in pixels { hash = (hash &* 33) &+ Int(p) }
        return hash
    }

    func tick() {
        // didStart reconciliation (1.0.63): a window the system says is
        // active while our flag is down (missed/delayed callbacks)
        // syncs here instead of every PiP guard reading stale state.
        if pip?.isPictureInPictureActive == true, !pipActive, !restoringPiP {
            pipActive = true
            continuePiP = false
            engine.setPiPActive(true)
            logPiPSeek("didStart=sync-tick")
            updateRemoteSkipCommandsEnabled()
        }
        if pipSeekLease?.isInvalid == true {
            pipSeekLease = nil
            if wantsPlayback, pipBusy || (backgrounded && seekHold != nil),
               engine.isWaiting || engine.isPaused {
                ensurePiPSeekLease()
            }
        }
        guard readyIndex != nil else { return }
        let t = engine.currentTime
        guard t.isFinite else { return }
        let d = engine.duration
        let buffered = engine.bufferedUntil
        let waiting = engine.isWaiting
        let inFlightSeek = seekTask != nil || pendingSeekTarget != nil || engine.isSeeking
        // External-seek adoption (1.0.58): AVKit PiP ±10 / scrub can
        // seek AVPlayer directly, bypassing seek(fraction:) — no
        // seekHold, no urgent target prefetch, no seek watchdog, and
        // the landing could settle paused with nobody re-asserting
        // play. A clock jump between ticks with no coordinator seek in
        // flight, same episode, PiP up, is that seek: adopt it. Normal
        // advance per 0.25 s tick stays well under the threshold even
        // at 3x; a false adopt only re-aims prefetch at the playhead.
        // 1.0.68: adoption must also run while restoring / just
        // after a rate-0 pause stamp — restore clears pipBusy
        // before the seek clock jump is seen, and gating on
        // pipBusy alone left the returned-to-app picture frozen
        // paused at the seek target.
        if pipBusy || restoringPiP || (pipRate0PauseAt > 0 && CACurrentMediaTime() - pipRate0PauseAt < 6.0),
           hasFirstFrame, !isLive,
           seekHold == nil, seekTask == nil, pendingSeekTarget == nil,
           lastTickTime >= 0, lastTickReadyIndex == readyIndex, openedIndex == readyIndex {
            let jump: Double = t - lastTickTime
            if jump > 2.5 || jump < -2.5 {
                adoptExternalSeek(to: t, from: lastTickTime)
            }
        }
        var shown = t
        if let hold = seekHold {
            let now = CACurrentMediaTime()
            // The hold lives until the engine actually arrives (±1.5 s) or a new seek
            // replaces it. While the engine is still seeking/waiting, expiry only renews
            // the hold — it must never fall back to the old position (that re-aimed
            // prefetch backwards and cancelled the seek target segment). The hold is
            // dropped early only when the engine has demonstrably settled elsewhere:
            // not seeking, not waiting, soft window passed, still far from the target.
            if !inFlightSeek && !waiting && t >= hold.target - 0.1 && t < hold.target + 1.5 {
                seekHold = nil
                // Landing refreshes the seek-echo grace (1.0.59): a
                // delayed AVKit rate-0 completion echo arriving now
                // must not be read as the pause button.
                if pipBusy { pipSeekEchoGraceUntil = CACurrentMediaTime() + 2.5 }
                // Landed at/after target: re-arm the s+1 chain for THIS seek
                // (1.0.52b — noteFirstFrame only fired once per episode, so
                // post-seek chain waited for the whole target segment).
                // Held frame clears via stable-playing ticks below, not
                // instantly: hasRenderedFrame is stale from pre-seek and
                // clearing here flashed the black surface (1.0.52b).
                if hasFirstFrame, engine.hasRenderedFrame, let i = readyIndex,
                   let tok = prefetchTokens[i] {
                    LocalHLSProxy.shared.noteFirstFrame(tok)
                }
            } else if !inFlightSeek && !waiting && now > hold.until {
                // Engine settled short of target (MPV keyframe landing):
                // same chain re-arm; held clears on stable playing.
                seekHold = nil
                if pipBusy { pipSeekEchoGraceUntil = CACurrentMediaTime() + 2.5 }
                if hasFirstFrame, engine.hasRenderedFrame, let i = readyIndex,
                   let tok = prefetchTokens[i] {
                    LocalHLSProxy.shared.noteFirstFrame(tok)
                }
            } else {
                if waiting || inFlightSeek, now > hold.hardUntil {
                    seekHold = (hold.target, now + 3.0, now + 10.0)
                }
                shown = hold.target
            }
        }
        if !hasFirstFrame, startPosition > 0.05, shown < startPosition - 1.5, seekHold == nil {
            shown = startPosition
        }
        clock.update { s in
            s.time = shown
            s.loadedUntil = buffered
            if d.isFinite, d > 0, !isLive, abs(d - s.duration) > 0.01 { s.duration = d }
        }
        let stopped = engine.isPaused && !waiting
        // PiP seek/stall lease (1.0.60): wanted but not advancing in
        // PiP must stay runnable (tick, confirmation, proxy feed);
        // actually playing releases it, audio rendering keeps the app
        // alive on its own.
        // Lease held for the whole PiP session (1.0.64), not just
        // after a stall is detected: normal playback released it and
        // relied on audio rendering alone, so the stall instant —
        // rate 0, no audio — could suspend the process and freeze
        // the in-process proxy feed before the next tick re-took it.
        if pipBusy, wantsPlayback, !interrupted {
            ensurePiPSeekLease()
            let nowMono = CACurrentMediaTime()
            if nowMono - lastPiPProxyProbeAt > 5.0 {
                lastPiPProxyProbeAt = nowMono
                LocalHLSProxy.shared.ensureListeningAsync()
                // Keep prefetch lead aimed at the playhead in PiP
                // (1.0.67): supply must not idle while backgrounded.
                updatePrefetch(at: t)
            }
            // Stall edges (1.0.67): previously unlogged, so a stall
            // removal was invisible in the ring.
            let stalling = waiting || (engine.isPaused && buffered <= t + 0.5)
            if stalling, !pipStallLogged {
                pipStallLogged = true
                logPiPSeek("stall=start bufLead=\(String(format: "%.1f", buffered - t))")
            } else if !stalling, pipStallLogged {
                pipStallLogged = false
                logPiPSeek("stall=end bufLead=\(String(format: "%.1f", buffered - t))")
            }
        } else if backgrounded, wantsPlayback, seekHold != nil {
            ensurePiPSeekLease()
        } else if !waiting, !engine.isPaused {
            releasePiPSeekLease()
        }
        if stopped != transportPaused { transportPaused = stopped }
        if waiting != waitingForMedia { waitingForMedia = waiting }
        // Upstream #157 split-brain guard.
        if !stopped, !waiting, !backgrounded, !pipActive, !restoringPiP,
           current.flatMap({ errors[$0] }) == nil, engine.hasRenderedFrame,
           (!wantsPlayback || interrupted),
           CACurrentMediaTime() - lastExplicitPauseAt > 0.8 {
            splitBrainPlayTicks += 1
            if splitBrainPlayTicks >= 2 {
                splitBrainPlayTicks = 0; interrupted = false; wantsPlayback = true
                if transportPaused { transportPaused = false }
                publishNowPlaying()
            }
        } else { splitBrainPlayTicks = 0 }
        // Auto-resume (1.0.46): playback is wanted but the engine settled
        // into paused on its own — the seek-buffering path above, a stall
        // that ended paused, MPV cache-pause landing as pause. Nothing else
        // re-asserted play once waiting flipped to stopped, so the picture
        // froze until the user tapped ▶. Debounced 1 s so a transient
        // stopped sample mid-transition does not fight the engine; user
        // pause (wantsPlayback == false), interruption, background and
        // end-of-episode are all excluded.
        // Waiting-with-frame (1.0.48): AVPlayer first play can park in
        // waitingToPlayAtSpecifiedRate with the first frame up and data
        // buffered ahead; neither KVO nor the stopped branch re-issued
        // play. Treat that as stopped for auto-resume (buffer ahead
        // required so a genuinely empty buffer is not poked every second).
        let waitingStuck = waiting && hasFirstFrame && buffered > t + 0.3
        // PiP is foreground-equivalent for stall recovery (1.0.57): the app
        // is backgrounded while the window is up, so the plain !backgrounded
        // gate left a PiP stall self-paused forever until the system took
        // the window away. Pure background (no PiP) keeps the old behaviour.
        let pipForegroundEquivalent: Bool = pipBusy
        if wantsPlayback, !interrupted, (!backgrounded || pipForegroundEquivalent || seekHold != nil), readyIndex != nil, readyIndex == current, stopped || waitingStuck,
           current.flatMap({ errors[$0] }) == nil,
           isLive || duration <= 0 || t < duration - 0.5 {
            // Stall hysteresis (1.0.54): poking play every 1 s into an
            // empty buffer started on the first bytes, re-emptied and
            // self-paused again — the frequent stall/auto-pause loop.
            // Mid-playback, resume once a ~2 s cushion exists; poke
            // anyway after 5 s so a stream that never reports a lead
            // (live, odd ranges) cannot park forever. Prefetch stays
            // unpaused while waiting so the cushion can actually build.
            setPrefetchPaused(false)
            autoResumeStoppedSeconds += 0.25
            // PiP stall flap (1.0.61): resuming on a 2 s cushion in
            // PiP re-emptied within a second on this CDN and the
            // system icon jumped pause/play repeatedly. Require a
            // deeper cushion in PiP and poke later; inline keeps
            // the faster 2 s / 5 s behaviour.
            // PiP (1.0.64): re-assert at once. Plain play with
            // waits=true parks in waiting for data; the old 3 s
            // cushion / 8 s poke both landed after the system
            // removed the buffering window at 2-3 s. Inline keeps
            // the anti-flap cushion.
            let cushionNeeded: Double = 2.0
            let pokeAfter: Double = 5.0
            let cushionReady = pipForegroundEquivalent || !hasFirstFrame || isLive || buffered >= t + cushionNeeded
            if cushionReady && (pipForegroundEquivalent || autoResumeStoppedSeconds >= 1.0) || autoResumeStoppedSeconds >= pokeAfter {
                // 1.0.67 audit: 0.25s poke + 0.3s transport suppress
                // swallowed PiP pause taps. Throttle PiP poke to 2s.
                if pipForegroundEquivalent, CACurrentMediaTime() - pipLastPokeAt < 2.0 {
                    // wait
                } else {
                    pipLastPokeAt = CACurrentMediaTime()
                    autoResumeStoppedSeconds = 0
                    play()
                }
            }
        } else {
            autoResumeStoppedSeconds = 0
        }
        // Keep the decoded-frame cache fresh while a frame is on screen
        // (engine throttles to ~1 fps), and freeze it the moment buffering
        // starts so the spinner sits over the actual picture, not a poster.
        if hasFirstFrame {
            (engine as? FrozenFrameProviding)?.refreshFrozenFrameCache()
            // Stall self-pause counts as waiting for the frozen overlay
            // (1.0.52b): AVPlayer drops to .paused on an empty buffer and
            // MPV masks pausedForCache behind paused, so `waiting` alone
            // went false mid-stall and the overlay dropped to black.
            let stallPaused = wantsPlayback && !interrupted && engine.isPaused && seekHold == nil
                && readyIndex == current && (duration <= 0 || t < duration - 0.5)
                && (recoveringIndex != nil || waitingForMedia || buffered <= t + 0.3)
            if (waiting || stallPaused) && seekHold == nil,
               let i = readyIndex ?? current, openedIndex == i {
                // Always (re)arm recovering while stalled — previously this
                // only ran when heldFrame was nil, so a held frame from a
                // seek left recoveringIndex nil and one transient
                // !waiting sample dropped the overlay to black.
                // seekHold alone does not mark recovering: a paused seek
                // landing must reveal the live frame, not the pre-seek one.
                let markRecovering = waiting || stallPaused
                if heldFrame?.index != i || (markRecovering && recoveringIndex != i) {
                    freezeFrame(for: i, recovering: markRecovering)
                } else if heldFrame == nil {
                    freezeFrame(for: i, recovering: markRecovering)
                }
                stablePlayingTicks = 0
            } else if !waiting, !engine.isPaused, engine.hasRenderedFrame, seekHold == nil {
                // Refresh last-good while genuinely playing.
                if let i = readyIndex, openedIndex == i,
                   let img = (engine as? FrozenFrameProviding)?.latestFrozenFrame {
                    lastGoodFrame = (img, i)
                }
                // Clear held/recovering only after ~0.5 s of stable playing
                // with the clock actually advancing (1.0.52b).
                if t > lastTickTime + 0.05 { stablePlayingTicks += 1 } else { stablePlayingTicks = 0 }
                if stablePlayingTicks >= 2 && (recoveringIndex != nil || heldFrame != nil) {
                    recoveringIndex = nil
                    if heldFrame?.index == readyIndex { heldFrame = nil }
                }
            } else {
                stablePlayingTicks = 0
                // User-paused and not waiting: live paused frame shows;
                // recovering must not keep the frozen overlay up.
                if !waiting, !wantsPlayback, engine.isPaused, seekHold == nil {
                    recoveringIndex = nil
                    // Paused live frame must show (1.0.52c): clearing only
                    // recovering left heldFrame latched, so a paused seek
                    // moved subtitles but not the picture.
                    if heldFrame?.index == readyIndex { heldFrame = nil }
                }
            }
        }
        lastTickTime = t
        lastTickReadyIndex = readyIndex
        if stopped && !wantsPlayback && seekHold == nil && seekTask == nil {
            pauseTimer()
            return
        }
        let s = engine.presentationSize
        if s.width > 0, s != videoSize { videoSize = s }
        if !hasFirstFrame, let i = readyIndex, let src = openedSource, engine.droppedVideoTrack {
            if !isLive, t > 0.05 { carryPosition = (i, t) }
            playbackFailed(i, src: src, container: openedContainer, engine: engine.kind, error: AVError(.decoderNotFound), stalled: false)
            return
        }
        // First frame (1.0.45): a frame on screen reveals the video even if
        // the engine is already waiting/stopped again — requiring
        // !waiting && !stopped kept the cover up over a rendered frame.
        if !hasFirstFrame, engine.hasRenderedFrame
            || (openedContainer == .audio && t > startPosition + 0.15) {
            hasFirstFrame = true
            watchdog?.cancel()
            // First frame while still waiting/stopped is not yet playing:
            // keep the frozen frame over the black surface (1.0.51).
            // Held/recovering clear via stable-playing ticks (1.0.52b),
            // not on this single !waiting sample.
            if let i = readyIndex {
                attempts[i]?.engines = []
                if let tok = prefetchTokens[i] { LocalHLSProxy.shared.noteFirstFrame(tok) }
            }
            (engine as? FrozenFrameProviding)?.refreshFrozenFrameCache()
        }
        // Frozen-clock watchdog (1.0.69, user video on 1.0.68): return
        // from PiP, tap play, icon flips to pause, picture and clock stay
        // frozen while bytes still download. Every existing guard missed
        // it: auto-resume needs stopped or buffer-ahead, mid-stall resets
        // on any byte progress, frozen-picture needs the clock advancing.
        // Wanted playback with an unchanged clock for 8 s in the
        // foreground is dead regardless of download activity: reopen at
        // the same position through the bounded stall ladder.
        if hasFirstFrame, wantsPlayback, !interrupted, !backgrounded, !pipActive,
           !isLive, seekHold == nil, seekTask == nil, pendingSeekTarget == nil,
           readyIndex != nil, readyIndex == current, t > 0.5,
           duration <= 0 || t < duration - 0.5,
           current.flatMap({ errors[$0] }) == nil {
            if frozenClockPos >= 0, abs(t - frozenClockPos) < 0.05 {
                frozenClockSeconds += 0.25
            } else {
                frozenClockPos = t
                frozenClockSeconds = 0
            }
            // Explicit ▶ tap: recover after 3 s frozen, not 8 — the
            // user already told us it is dead (1.0.70). Passive freeze
            // keeps 8 s so normal slow buffering is not reopened.
            let frozenLimit: Double = CACurrentMediaTime() - explicitPlayAt < 15 ? 3 : 8
            if frozenClockSeconds >= frozenLimit, let i = readyIndex, let src = openedSource {
                frozenClockSeconds = 0
                frozenClockPos = -1
                logPiPSeek("frozenClock=reopen waiting=\(waiting) paused=\(engine.isPaused) bufLead=\(String(format: "%.1f", buffered - t))")
                if !isLive { carryPosition = (i, t) }
                freezeFrame(for: i)
                playbackFailed(i, src: src, container: openedContainer,
                               engine: engine.kind, error: URLError(.timedOut), stalled: true)
                return
            }
        } else {
            frozenClockSeconds = 0
            frozenClockPos = -1
        }
        // Mid-playback stall watchdog (1.0.44): waiting with no download /
        // buffer / clock progress for 15 s (e.g. MPV segment connection died
        // across backgrounding) reopens at the same position instead of
        // buffering forever. Seek stalls have their own watchdog.
        // Stall includes the AVPlayer self-pause flip (1.0.54): empty
        // buffer drops to .paused, not waiting, and the old waiting-only
        // condition let every paused tick reset the totals below — the
        // 120 s cap never arrived and the stall loop ran forever.
        if hasFirstFrame, waiting || engine.isPaused, wantsPlayback, !interrupted, pipPauseConfirmTask == nil, !backgrounded, !pipForegroundEquivalent,
           seekHold == nil, let i = readyIndex, let src = openedSource {
            // Segment-boundary stall: re-arm the s+1 chain (1.0.54) —
            // noteFirstFrame only fired on first frame / seek landing,
            // so mid-playback the next segment stayed cold.
            // Prefetch must run while stalled (1.0.55): a prior toggle
            // misroute could leave it paused, starving the cushion.
            setPrefetchPaused(false)
            if let tok = prefetchTokens[i] { LocalHLSProxy.shared.noteFirstFrame(tok) }
            let sample = downloadProgressSample(i)
            midStallTotalSeconds += 0.25
            // Any byte progress on any path (tail-resume included) renews
            // (1.0.45); only a full no-progress window or the 120 s total
            // cap fails over.
            // 1.0.69: bytes arriving somewhere is not progress — the
            // 1.0.68 freeze downloaded at 1.8MB/s with the clock stuck,
            // and byte progress reset this watchdog forever. Only the
            // buffer lead or the clock actually advancing counts.
            let stallProgress: Bool = midStallSample.map { prev in
                sample.bufferedUntil > prev.bufferedUntil + 0.5 || t > prev.time + 0.5
            } ?? false
            if stallProgress {
                midStallSeconds = 0
            } else {
                midStallSeconds += 0.25
            }
            midStallSample = (max(midStallSample?.bytes ?? 0, sample.bytes),
                              max(midStallSample?.bufferedUntil ?? 0, sample.bufferedUntil), t)
            if midStallSeconds >= 10 || midStallTotalSeconds >= 30 {
                midStallSeconds = 0
                midStallTotalSeconds = 0
                midStallSample = nil
                playbackFailed(i, src: src, container: openedContainer, engine: engine.kind,
                               error: URLError(.timedOut), stalled: true)
                return
            }
        } else if midStallSeconds > 0 || midStallSample != nil {
            // Decay, don't reset (1.0.54): waiting<->paused flips must
            // not erase the stall total. Only ~2 s of stable playing
            // (clock advancing) fully resets; otherwise the total
            // decays at quarter rate so a genuine recovery still
            // clears it, but a stall loop accumulates to the cap.
            midStallSeconds = 0
            if stablePlayingTicks >= 8 {
                midStallTotalSeconds = 0
                midStallSample = nil
            } else {
                midStallTotalSeconds = max(0, midStallTotalSeconds - 0.0625)
            }
        }
        // Mid-playback black-screen watchdog (#87): if audio/clock keeps advancing while the inline video surface
        // lost its compositor or video track, rebuild the surface in-place first, then failover at the same timestamp.
        if hasFirstFrame, !stopped, !waiting, !pipActive, !backgrounded, !restoringPiP, openedContainer != .audio, t > 0.5,
           !engine.isVideoSurfaceHealthy {
            blackScreenSeconds += 0.25
            if !surfaceRecoveryAttempted, blackScreenSeconds >= 1.5 {
                surfaceRecoveryAttempted = true
                engine.recoverVideoSurface()
            } else if blackScreenSeconds >= 3.5, let i = readyIndex, let src = openedSource {
                blackScreenSeconds = 0
                surfaceRecoveryAttempted = false
                if !isLive { carryPosition = (i, t) }
                if canTryOtherEngine(i, src, openedContainer) || PlayerEngineSettings.isLocked() {
                    playbackFailed(i, src: src, container: openedContainer, engine: engine.kind, error: AVError(.decoderNotFound), stalled: false)
                } else {
                    var a = attempts[i] ?? Attempts()
                    a.failures += 1
                    attempts[i] = a
                    if a.failures <= Self.maxFailures {
                        save(force: true)
                        engine.stop()
                        activate(i)
                    } else {
                        playbackFailed(i, src: src, container: openedContainer, engine: engine.kind, error: AVError(.decoderNotFound), stalled: false)
                    }
                }
                return
            }
        } else if blackScreenSeconds > 0 {
            // Decay, don't reset (1.0.52c): playing/waiting jitter after a
            // background return reset the count every other tick, so the
            // 1.5 s recover / 3.5 s reopen thresholds were never reached.
            blackScreenSeconds = max(0, blackScreenSeconds - 0.125)
            if blackScreenSeconds == 0 { surfaceRecoveryAttempted = false }
        }
        // Frozen-picture watchdog (1.0.52c), armed 90 s after foreground
        // return: playing, clock advancing, but the decoded-frame sample
        // unchanged for 3 s = surface/VO died in background (subtitles
        // keep moving, seeks don't help). First rebuild the surface,
        // then reopen at the same position. Held frame clears only via
        // stable-playing ticks above, i.e. after real frames return.
        if CACurrentMediaTime() < surfaceWatchUntil, hasFirstFrame, wantsPlayback,
           !waiting, !engine.isPaused, !backgrounded, !pipActive, seekHold == nil,
           openedContainer != .audio, let i = readyIndex, readyIndex == current,
           let img = (engine as? FrozenFrameProviding)?.latestFrozenFrame {
            let now = CACurrentMediaTime()
            if now - frozenSampleAt >= 1.0 {
                let hash = Self.frameSampleHash(img)
                if frozenSampleHash == hash, t > frozenClockAtSample + 2.5 {
                    frozenRecoveries += 1
                    frozenSampleHash = nil
                    frozenSampleAt = now
                    frozenClockAtSample = t
                    if frozenRecoveries == 1 {
                        engine.recoverVideoSurface()
                    } else if let src = openedSource {
                        frozenRecoveries = 0
                        surfaceWatchUntil = now + 90
                        if !isLive { carryPosition = (i, t) }
                        freezeFrame(for: i)
                        playbackFailed(i, src: src, container: openedContainer,
                                       engine: engine.kind,
                                       error: AVError(.decoderNotFound), stalled: false)
                        return
                    }
                } else if frozenSampleHash != hash {
                    frozenSampleHash = hash
                    frozenSampleAt = now
                    frozenClockAtSample = t
                    frozenRecoveries = 0
                }
            }
        }
        // a minute without trouble earns a fresh failure budget
        if hasFirstFrame, !stopped, !waiting { steady += 0.25 }
        // Connection-lost budget refund (1.0.50): once a recovery is
        // actually playing and progressing — clock 2 s past the reopen
        // point, or 3 s steady — its per-position retries clear, so the
        // next seek's dropped connection starts fresh instead of
        // accumulating toward the retry card. A recovery that dies again
        // before progressing keeps spending the same spot's budget.
        if hasFirstFrame, !stopped, !waiting, let i = readyIndex,
           !(attempts[i]?.connectionLostRetries.isEmpty ?? true),
           steady >= 3 || (seekHold == nil && t >= startPosition + 2) {
            attempts[i]?.connectionLostRetries = [:]
        }
        if steady >= 60, let i = readyIndex, attempts[i] != nil { attempts[i] = nil }
        let sub = engine.subtitleText ?? externalSubtitles.text(at: shown)
        if sub != telemetry.subtitle { telemetry.subtitle = sub }
        if Date().timeIntervalSince(lastTech) > 2, let i = readyIndex {
            lastTech = Date()
            let stream = chosen[i]
            let eng = engine
            Task { [weak self] in
                let t = await eng.tech(stream: stream)
                guard let self, self.engine === eng else { return }
                if t != self.telemetry.tech { self.telemetry.tech = t }
                if t.resolution != self.resolutionLabel { self.resolutionLabel = t.resolution }
                if t.hdr != self.nativeHDR {
                    self.nativeHDR = t.hdr
                }
                self.refreshMediaOptions()
                self.refreshPiP()
                self.publishNowPlaying()
            }
        }
        updatePrefetch(at: seekHold?.target ?? t)
        save(force: false)
    }

    func save(force: Bool) {
        guard sourceResolver == nil, !channelList else { return }
        guard let i = readyIndex, episodes.indices.contains(i) else { return }
        guard force || Date().timeIntervalSince(lastSave) > 4 else { return }
        // A seek in flight counts from its target; before the first frame the core still reports the old item's clock.
        guard hasFirstFrame || !force else { return }
        let seconds = seekHold?.target ?? (force ? engine.currentTime : time)
        guard seconds.isFinite, seconds > 0 else { return }
        lastSave = Date()
        // Deep links / season switches may carry a bare series; fill title & cover from the loaded detail.
        var rec = series
        if let d = detail {
            if rec.title.isEmpty { rec.title = d.title }
            if rec.cover.isEmpty { rec.cover = d.cover }
            if rec.episodeCount == 0 { rec.episodeCount = max(d.totalEps, d.episodes.count) }
        }
        LibraryStore.shared.record(rec, index: i, ep: episodes[i].ep, seconds: seconds, duration: duration)
        let effSource = Catalog.effectiveSource(for: series.source)
        if let pid = effSource.pluginID {
            let posMs = Int64((seconds * 1000).rounded())
            let durMs = Int64((max(0, duration) * 1000).rounded())
            PluginAccountManager.shared.reportProgressAsync(
                pluginID: pid,
                seriesId: series.seriesId,
                episodeId: episodes[i].vid,
                episodeNumber: episodes[i].ep,
                positionMs: posMs,
                durationMs: durMs,
                accumulatedMs: max(1500, posMs),
                force: force
            )
        } else if effSource == .hongguo {
            let posMs = Int64((seconds * 1000).rounded())
            HongguoWebAccount.shared.reportProgressAsync(
                seriesId: series.seriesId,
                vid: episodes[i].vid,
                episodeNumber: episodes[i].ep,
                positionMs: posMs,
                accumulatedMs: max(1500, posMs),
                force: force
            )
        }
    }
}
