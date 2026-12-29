import XCTest
import AVFoundation
import AVKit
import MediaPlayer
import QuartzCore
@testable import STV

@MainActor final class PlayerTransportTests: XCTestCase {
    private var oldAutoNext: Any?
    override func setUp() async throws {
        await MainActor.run { oldAutoNext = UserDefaults.standard.object(forKey:"stv.player.autoNext") }
    }
    override func tearDown() async throws {
        await MainActor.run { UserDefaults.standard.set(oldAutoNext,forKey:"stv.player.autoNext") }
    }
    private func coordinator(_ engine: TestPlayerEngine) -> PlaybackCoordinator {
        let id = "transport-" + UUID().uuidString
        let series = HGSeries(source: .telegram, seriesId: id, title: "transport", cover: "")
        let co = PlaybackCoordinator(series: series, engine: engine, resolve: { _ in .file(URL(fileURLWithPath: "/fixture.mp4")) })
        co.detail = HGSeriesDetail(source: .telegram, seriesId: id, title: "transport", author: nil, actors: [], onlineTime: 0, totalEps: 3,
            episodes: (1...3).map { HGEpisode(ep: $0, vid: "ep\($0)", duration: 60, title: "episode") })
        co.autoNext = true
        co.start()
        return co
    }

    private func ready(_ co: PlaybackCoordinator, _ index: Int) async throws {
        for _ in 0..<200 {
            if co.readyIndex == index { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("episode \(index) never became ready")
    }

    func testAVPlayerTeardownAfterLocalPlayback() async throws {
        guard let media = Bundle(for: PlayerTransportTests.self).url(
            forResource: "player_landscape", withExtension: "mp4", subdirectory: "Fixtures"
        ) else { throw XCTSkip("Local player fixture is not in the test bundle") }
        let id = "avplayer-teardown-" + UUID().uuidString
        let series = HGSeries(source: .telegram, seriesId: id, title: "AVPlayer teardown", cover: "")
        let co = PlaybackCoordinator(series: series, resolve: { _ in .file(media) })
        defer { co.teardown() }
        co.detail = HGSeriesDetail(source: .telegram, seriesId: id, title: "AVPlayer teardown", author: nil, actors: [], onlineTime: 0, totalEps: 1,
            episodes: [HGEpisode(ep: 1, vid: "local", duration: 60, title: "fixture")])
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        co.start()
        co.select(0)
        try await ready(co, 0)
        XCTAssertNotNil(co.av.player.currentItem)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "AVPlayer teardown")
        try await Task.sleep(for: .milliseconds(250))

        co.teardown()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(co.av.player.currentItem, "leaving the player must release the current AVPlayerItem")
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo, "leaving the player must clear Now Playing metadata")
    }

    func testTeardownIsIdempotentButAllowsANewPlaybackLifecycle() async throws {
        let e = TestPlayerEngine(); let co = coordinator(e)
        defer { co.teardown() }
        co.select(0); try await ready(co, 0)
        co.teardown()
        co.teardown()
        XCTAssertEqual(e.stopCount, 1, "exit and onDisappear must not stop the same engine twice")

        co.start()
        co.teardown()
        XCTAssertEqual(e.stopCount, 2, "a later mounted lifecycle must still clean up")
    }

    func testInternalPauseDuringEpisodeReplacementDoesNotCancelAutoplay() async throws {
        let e = TestPlayerEngine(); let co = coordinator(e)
        defer { co.teardown() }
        co.select(0); try await ready(co,0)
        XCTAssertFalse(e.isPaused)
        // The old item must pause while a new item is opened. Even a queued transport
        // callback in that interval must not overwrite the requested next-episode play.
        e.notifyInternalPause = true
        e.onEnded?()
        try await ready(co,1)
        XCTAssertEqual(co.current,1)
        XCTAssertFalse(e.isPaused)
        XCTAssertFalse(co.paused)
    }

    func testPiPPauseAndPlayRequestsRemainConsistentWhenReturningToApp() async throws {
        let e = TestPlayerEngine(); let co = coordinator(e)
        defer { co.teardown() }
        co.select(0); try await ready(co,0)
        co.didEnterBackground()
        e.onPlaybackRequested?(false)
        XCTAssertTrue(co.paused); XCTAssertTrue(e.isPaused)
        co.didBecomeActive()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(e.isPaused,"foreground must respect the PiP pause button")
        e.onPlaybackRequested?(true)
        XCTAssertFalse(co.paused); XCTAssertFalse(e.isPaused)
    }

    func testOldPiPStopDoesNotTearDownTheReplacementEpisode() async throws {
        let e = TestPlayerEngine(); e.exposePiP = true
        let co = coordinator(e); defer { co.teardown() }
        co.select(0); try await ready(co,0)
        guard let old = e.lastPiP else { throw XCTSkip("PiP controller unavailable in this simulator") }
        co.pictureInPictureControllerWillStartPictureInPicture(old)
        co.didEnterBackground()
        e.replacePiPOnLoad = true
        e.onEnded?(); try await ready(co,1)
        co.pictureInPictureControllerDidStopPictureInPicture(old)
        XCTAssertTrue(e.pictureIsActive,"stopping the old window must not release the replacement renderer")
        XCTAssertFalse(co.paused); XCTAssertFalse(e.isPaused)
        co.didBecomeActive()
        XCTAssertFalse(e.pictureIsActive,"foreground inline playback no longer needs the handover flag")
    }

    func testRestoringPiPKeepsPlaybackRunningAcrossForegroundCallbacks() async throws {
        let e = TestPlayerEngine()
        let co = coordinator(e); defer { co.teardown() }
        co.select(0); try await ready(co, 0)

        // Path 1: User taps the PiP window's restore button (restoreUserInterface -> didBecomeActive -> didStop)
        co.handlePiPWillStart()
        co.didEnterBackground()
        XCTAssertTrue(co.handlePiPRestoreUI())
        // Simulate AVKit pausing the player transiently and didBecomeActive arriving before didStop.
        e.isPaused = true
        co.didBecomeActive()
        co.handlePiPDidStop()
        XCTAssertFalse(co.paused, "restoring from PiP must not pause playback")
        XCTAssertFalse(e.isPaused, "engine must resume when returning from PiP")
        // Even a stray late AVKit rate=0 callback right after didStop must not pause playback.
        e.isPaused = true
        e.onPlaybackRequested?(false)
        XCTAssertFalse(co.paused, "late AVKit pause right after PiP restore must be ignored")
        XCTAssertFalse(e.isPaused)

        // Path 2: User returns to app via icon / app switcher (willEnterForeground -> didBecomeActive -> didStop)
        co.handlePiPWillStart()
        co.didEnterBackground()
        co.willEnterForeground()
        co.didBecomeActive()
        e.isPaused = true
        co.handlePiPDidStop()
        XCTAssertFalse(co.paused, "foregrounding app from active PiP must keep playback running")
        XCTAssertFalse(e.isPaused)

        // Path 3: User paused inside PiP, then restores to app -> must stay paused.
        co.handlePiPWillStart()
        co.didEnterBackground()
        e.onPlaybackRequested?(false)
        XCTAssertTrue(co.paused)
        XCTAssertTrue(co.handlePiPRestoreUI())
        co.didBecomeActive()
        co.handlePiPDidStop()
        XCTAssertTrue(co.paused, "restoring a PiP window that the user paused must stay paused")
        XCTAssertTrue(e.isPaused)

        // Path 4: didEnterBackground arrives 1 tick before automatic PiP WillStart -> recovers playback.
        co.togglePause()
        XCTAssertFalse(co.paused)
        co.didEnterBackground()
        co.handlePiPWillStart()
        XCTAssertFalse(co.paused, "automatic PiP starting right after backgrounding must resume playback")
        XCTAssertFalse(e.isPaused)

        // Path 5: User taps X close button on PiP while backgrounded (no restoreUserInterface / willEnterForeground)
        co.handlePiPDidStop()
        XCTAssertTrue(co.paused, "closing PiP with X button must pause playback")
        XCTAssertTrue(e.isPaused)
    }

    func testBackgroundDeferralAllowsAutoPiPBeforePauseOrAudioOnlyDetach() async throws {
        let key = "stv.player.backgroundPlay"
        let prev = UserDefaults.standard.object(forKey: key)
        defer {
            if let prev { UserDefaults.standard.set(prev, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        // Case 1: backgroundPlay = true + pipPossible = true -> does NOT immediately detach playerLayer;
        // auto-PiP starting within grace window cancels fallback cleanly.
        UserDefaults.standard.set(true, forKey: key)
        let e1 = TestPlayerEngine(); let co1 = coordinator(e1)
        defer { co1.teardown() }
        co1.backgroundPiPGraceDuration = .milliseconds(80)
        co1.select(0); try await ready(co1, 0)
        co1.pipPossible = true
        co1.didEnterBackground()
        XCTAssertFalse(e1.backgroundAudioOnly, "must not detach playerLayer before auto-PiP grace window expires")
        XCTAssertFalse(e1.isPaused)
        co1.handlePiPWillStart()
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertFalse(e1.backgroundAudioOnly, "active PiP must keep playerLayer attached after grace window")
        XCTAssertFalse(co1.paused)
        XCTAssertFalse(e1.isPaused)

        // Case 2: backgroundPlay = true + pipPossible = true, but PiP never starts (e.g. screen lock) ->
        // enters background audio-only after grace window.
        let e2 = TestPlayerEngine(); let co2 = coordinator(e2)
        defer { co2.teardown() }
        co2.backgroundPiPGraceDuration = .milliseconds(50)
        co2.select(0); try await ready(co2, 0)
        co2.pipPossible = true
        co2.didEnterBackground()
        XCTAssertFalse(e2.backgroundAudioOnly)
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertTrue(e2.backgroundAudioOnly, "screen lock without PiP must fall back to background audio-only")
        XCTAssertFalse(co2.paused)

        // Case 3: backgroundPlay = false + pipPossible = true, PiP never starts ->
        // defers pause during grace window, then pauses and resumes on foreground.
        UserDefaults.standard.set(false, forKey: key)
        let e3 = TestPlayerEngine(); let co3 = coordinator(e3)
        defer { co3.teardown() }
        co3.backgroundPiPGraceDuration = .milliseconds(50)
        co3.select(0); try await ready(co3, 0)
        co3.pipPossible = true
        co3.didEnterBackground()
        XCTAssertFalse(co3.paused, "must not immediately pause while auto-PiP may still start")
        XCTAssertFalse(e3.isPaused)
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertTrue(co3.paused, "must pause after grace window if PiP did not start")
        XCTAssertTrue(e3.isPaused)
        co3.didBecomeActive()
        XCTAssertFalse(co3.paused, "foregrounding after deferred background pause must resume")
        XCTAssertFalse(e3.isPaused)

        // Case 4: iOS auto-pauses AVPlayer during the grace window (before playerLayer detaches) and tick()
        // marks transportPaused = true -> backgroundPlay = true must still detach playerLayer and resume audio.
        UserDefaults.standard.set(true, forKey: key)
        let e4 = TestPlayerEngine(); let co4 = coordinator(e4)
        defer { co4.teardown() }
        co4.backgroundPiPGraceDuration = .milliseconds(60)
        co4.select(0); try await ready(co4, 0)
        co4.pipPossible = true
        co4.didEnterBackground()
        e4.isPaused = true
        co4.tick()
        XCTAssertTrue(co4.transportPaused, "tick observes transient iOS appBackgrounded pause")
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(e4.backgroundAudioOnly, "transient iOS pause must not skip background audio-only fallback")
        XCTAssertFalse(co4.paused, "background audio-only fallback must resume playback")
        XCTAssertFalse(e4.isPaused)

        // Case 5: Episode switches during grace window (activation rotates) while backgroundPlay = false ->
        // deferred fallback must still fire instead of letting the new episode play in background.
        UserDefaults.standard.set(false, forKey: key)
        let e5 = TestPlayerEngine(); let co5 = coordinator(e5)
        defer { co5.teardown() }
        co5.backgroundPiPGraceDuration = .milliseconds(80)
        co5.select(0); try await ready(co5, 0)
        co5.pipPossible = true
        co5.didEnterBackground()
        e5.onEnded?()
        try await ready(co5, 1)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertTrue(co5.paused, "activation change during grace window must not drop background pause fallback")
        XCTAssertTrue(e5.isPaused)

        // Case 6: PiP failure callback in background immediately runs fallback without waiting for grace window.
        UserDefaults.standard.set(true, forKey: key)
        let e6 = TestPlayerEngine(); let co6 = coordinator(e6)
        defer { co6.teardown() }
        co6.backgroundPiPGraceDuration = .seconds(5)
        co6.select(0); try await ready(co6, 0)
        co6.pipPossible = true
        co6.didEnterBackground()
        XCTAssertFalse(e6.backgroundAudioOnly)
        co6.handlePiPFailedToStart()
        XCTAssertTrue(e6.backgroundAudioOnly, "PiP failure in background must immediately apply fallback")
        XCTAssertNil(co6.backgroundPiPGraceTask)

        // Case 7: Returning to foreground before grace window expires cancels fallback cleanly.
        UserDefaults.standard.set(false, forKey: key)
        let e7 = TestPlayerEngine(); let co7 = coordinator(e7)
        defer { co7.teardown() }
        co7.backgroundPiPGraceDuration = .milliseconds(80)
        co7.select(0); try await ready(co7, 0)
        co7.pipPossible = true
        co7.didEnterBackground()
        co7.willEnterForeground()
        co7.didBecomeActive()
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertFalse(co7.paused, "cancelling grace window on foreground must not pause playback")
        XCTAssertFalse(e7.isPaused)
    }

    func testInterruptedIconShowsPausedAndOneExplicitPlayRecovers() async throws {
        let e = TestPlayerEngine(); let co = coordinator(e)
        defer { co.teardown() }
        co.select(0); try await ready(co,0)
        e.isPaused = true
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        XCTAssertTrue(co.paused)
        co.didEnterBackground(); co.didBecomeActive()
        XCTAssertTrue(co.paused,"an unended interruption must not display playing")
        co.togglePause()
        XCTAssertFalse(co.paused); XCTAssertFalse(e.isPaused)
    }

    func testPauseDuringLoadWinsOverAutoplay() async throws {
        let e = TestPlayerEngine(); e.loadDelay = .milliseconds(100)
        let co = coordinator(e); defer { co.teardown() }
        co.select(0); co.togglePause()
        try await ready(co,0)
        XCTAssertTrue(co.paused); XCTAssertTrue(e.isPaused)
    }

    func testExplicitPlayDuringInterruptedLoadIsAppliedWhenReady() async throws {
        let e = TestPlayerEngine(); e.loadDelay = .milliseconds(100)
        let co = coordinator(e); defer { co.teardown() }
        co.select(0)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        XCTAssertTrue(co.paused)
        co.togglePause()
        try await ready(co,0)
        XCTAssertFalse(e.isPaused); XCTAssertFalse(co.paused)
    }

    func testForegroundRecoveryDoesNotUndoNewPause() async throws {
        let e = TestPlayerEngine(); let co = coordinator(e)
        defer { co.teardown() }
        co.select(0); try await ready(co,0)
        co.didEnterBackground(); e.isPaused = true; co.didBecomeActive()
        XCTAssertFalse(e.isPaused)
        co.togglePause()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(e.isPaused); XCTAssertTrue(co.paused)
    }

    func testLateEndNotificationDoesNotOverrideExplicitPause() async throws {
        let e = TestPlayerEngine(); let co = coordinator(e)
        defer { co.teardown() }
        co.select(0); try await ready(co,0)
        co.togglePause(); e.onEnded?()
        XCTAssertEqual(co.current,0)
        XCTAssertTrue(co.paused)
    }

    func testFailedPlaybackShowsPlayAndTheButtonRetries() async throws {
        let e = TestPlayerEngine(); e.failLoad = true
        let co = coordinator(e); defer { co.teardown() }
        co.select(0)
        for _ in 0..<200 where co.errors[0] == nil { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertNotNil(co.errors[0]); XCTAssertTrue(co.paused)
        e.failLoad = false
        co.togglePause(); try await ready(co,0)
        XCTAssertNil(co.errors[0]); XCTAssertFalse(e.isPaused); XCTAssertFalse(co.paused)
    }

    /// Two lines of three episodes; the resolver serves the same fixture for every index.
    private func multiLine(_ engine: TestPlayerEngine) -> PlaybackCoordinator {
        let co = coordinator(engine)
        func eps(_ p: String) -> [HGEpisode] { (1...3).map { HGEpisode(ep: $0, vid: "\(p)\($0)", duration: 60, title: "第\($0)集") } }
        co.detail?.lines = [HGPlayLine(id: "a", name: "甲", episodes: eps("a")), HGPlayLine(id: "b", name: "乙", episodes: eps("b")),
                            HGPlayLine(id: "c", name: "丙", episodes: eps("c")), HGPlayLine(id: "d", name: "丁", episodes: eps("d")),
                            HGPlayLine(id: "e", name: "戊", episodes: eps("e"))]
        return co
    }

    func testLockedAVPlayerDowngrades4KTo1080PInsteadOfSwitchingCore() async throws {
        let oldPref = PlayerEngineSettings.preferred
        PlayerEngineSettings.resetDecoderMemory()
        defer {
            PlayerEngineSettings.preferred = oldPref
            PlayerEngineSettings.resetDecoderMemory()
        }
        PlayerEngineSettings.preferred = .avplayer

        let e = TestPlayerEngine()
        let co = coordinator(e); defer { co.teardown() }
        let s4k = HGStream(streamId: "4k", quality: "4K", url: "https://cdn.example/4k.m3u8", key: "", width: 3840, height: 2160, codec: "hevc", kind: .hls)
        let s1080 = HGStream(streamId: "1080p", quality: "1080P", url: "https://cdn.example/1080p.m3u8", key: "", width: 1920, height: 1080, codec: "h264", kind: .hls)
        let s720 = HGStream(streamId: "720p", quality: "720P", url: "https://cdn.example/720p.m3u8", key: "", width: 1280, height: 720, codec: "h264", kind: .hls)
        co.streams[0] = [s4k, s1080, s720]
        co.chosen[0] = s4k
        co.select(0); try await ready(co, 0)

        let src = PlaybackCoordinator.Source.remote(URL(string: s4k.url)!, [:])
        XCTAssertFalse(co.canTryOtherEngine(0, src, .hls), "locked AVPlayer must never switch to MPVKit")
        co.playbackFailed(0, src: src, container: .hls, engine: .avplayer, error: AVError(.decoderNotFound), stalled: false)
        try await ready(co, 0)

        XCTAssertEqual(co.chosen[0]?.id, "1080p", "4K decoder failure under locked AVPlayer must downgrade to 1080P")
        XCTAssertEqual(co.notice, "4K 当前播放器不支持，已自动切换至 1080P")
        XCTAssertEqual(co.engineKind, .avplayer)
    }

    func testAutoModeRemembers4KAVPlayerDecoderFailurePerHostAndQuality() async throws {
        let oldPref = PlayerEngineSettings.preferred
        PlayerEngineSettings.resetDecoderMemory()
        defer {
            PlayerEngineSettings.preferred = oldPref
            PlayerEngineSettings.resetDecoderMemory()
        }
        PlayerEngineSettings.preferred = .auto

        let e = TestPlayerEngine()
        let co = coordinator(e); defer { co.teardown() }
        let s4k = HGStream(streamId: "4k", quality: "4K", url: "https://4k-cdn.example/ep1.m3u8", key: "", width: 3840, height: 2160, kind: .hls)
        let s1080 = HGStream(streamId: "1080p", quality: "1080P", url: "https://4k-cdn.example/ep1-1080.m3u8", key: "", width: 1920, height: 1080, kind: .hls)
        co.streams[0] = [s4k, s1080]
        co.chosen[0] = s4k
        co.select(0); try await ready(co, 0)

        let src = PlaybackCoordinator.Source.remote(URL(string: s4k.url)!, [:])
        co.playbackFailed(0, src: src, container: .hls, engine: .avplayer, error: AVError(.decoderNotFound), stalled: false)

        XCTAssertTrue(
            PlayerEngineSettings.shouldPreferMPVFromMemory(sourceKey: co.series.source.rawValue, host: "4k-cdn.example", stream: s4k),
            "Auto mode must remember 4K decoder failure so next episode starts directly on MPVKit"
        )
        XCTAssertFalse(
            PlayerEngineSettings.shouldPreferMPVFromMemory(sourceKey: co.series.source.rawValue, host: "4k-cdn.example", stream: s1080),
            "1080P on the same host must remain eligible for AVPlayer"
        )
    }

    func testDeadLineFallsThroughToTheNextOneAndKeepsTheEpisode() async throws {
        let e = TestPlayerEngine(); e.failLoads = 1
        let co = multiLine(e); defer { co.teardown() }
        co.select(1); try await ready(co, 1)
        XCTAssertEqual(co.lineIndex, 1)
        XCTAssertEqual(co.episodes[1].vid, "b2")
        XCTAssertNotNil(co.notice)
        XCTAssertNil(co.errors[1]); XCTAssertFalse(co.paused)
    }

    func testAutomaticLineSwitchesAreBoundedAndEndInAnError() async throws {
        let e = TestPlayerEngine(); e.failLoad = true
        let co = multiLine(e); defer { co.teardown() }
        co.select(0)
        for _ in 0..<300 where co.errors[0] == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(co.errors[0])
        XCTAssertEqual(co.lineIndex, PlaybackCoordinator.maxAutoSwitches, "three automatic switches, then stop")
        // 重试 starts over with every line allowed again.
        e.failLoad = false
        co.retry(0); try await ready(co, 0)
        XCTAssertNil(co.errors[0])
    }

    func testManualLineSwitchKeepsEpisodeAndPosition() async throws {
        let e = TestPlayerEngine()
        let co = multiLine(e); defer { co.teardown() }
        co.select(2); try await ready(co, 2)
        e.currentTime = 33
        try await Task.sleep(for: .milliseconds(600))   // let a tick see the frame
        co.selectLine(2); try await ready(co, 2)
        XCTAssertEqual(co.current, 2)
        XCTAssertEqual(co.episodes[2].vid, "c3")
        XCTAssertEqual(e.lastStart ?? 0, 33, accuracy: 0.5)
    }

    func testLiveListIgnoresTimelineAndReconnectsWhenItEnds() async throws {
        let e = TestPlayerEngine(); e.duration = 0
        let co = coordinator(e); defer { co.teardown() }
        co.detail?.isLive = true
        co.select(0); try await ready(co, 0)
        e.currentTime = 5
        co.seek(fraction: 0.5)
        XCTAssertEqual(e.currentTime, 5, "live has no timeline")
        let loads = e.loads
        e.onEnded?()   // a live source that ends dropped its connection: same channel, not the next one
        for _ in 0..<200 where e.loads == loads { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(e.loads, loads + 1)
        XCTAssertEqual(co.current, 0); XCTAssertNil(co.errors[0])
    }

    func testSeekTargetIsShownUntilTheCoreArrives() async throws {
        let e = TestPlayerEngine(); e.holdSeeks = true
        let co = coordinator(e); defer { co.teardown() }
        co.select(0); try await ready(co, 0)
        try await Task.sleep(for: .milliseconds(400))
        co.seek(fraction: 0.5)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(co.time, 30, accuracy: 0.1, "the knob must not jump back to the old position")
        e.currentTime = 30.2
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(co.time, 30.2, accuracy: 0.1)
    }

    func testNativeObserverIgnoresExpectedCommandsAndBackgroundPauses() async throws {
        let player = AVPlayer(); let observer = PlayerTransportObserver()
        var requests: [Bool] = []
        observer.bind(player); observer.acceptingRequests = true
        observer.onRequest = { requests.append($0) }
        func notify(_ reason: AVPlayer.RateDidChangeReason) {
            NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player,
                userInfo: [AVPlayer.rateDidChangeReasonKey: reason.rawValue])
        }
        observer.expectPaused(true); notify(.setRateCalled)
        observer.expectPaused(false); notify(.appBackgrounded)
        XCTAssertTrue(requests.isEmpty)
        // A paused player differing from our expected playing state is an external PiP pause.
        notify(.setRateCalled)
        XCTAssertEqual(requests,[false])
        notify(.setRateCalled)
        XCTAssertEqual(requests,[false],"duplicate callback must not toggle intent")
        observer.bind(nil)
    }

    func testRapidSeeksCoalesceSeriallyWithoutOverlap() async throws {
        let e = TestPlayerEngine()
        e.seekDelay = .milliseconds(60)
        let co = coordinator(e)
        defer { co.teardown() }
        co.select(0); try await ready(co, 0)
        XCTAssertFalse(e.isPaused)

        // Rapidly tap the scrubber 5 times while the first seek is still in flight.
        co.seek(fraction: 0.10)
        co.seek(fraction: 0.25)
        co.seek(fraction: 0.40)
        co.seek(fraction: 0.65)
        co.seek(fraction: 0.80)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(e.maxConcurrentSeeks, 1, "rapid scrubber taps must never fire overlapping core seeks")
        XCTAssertLessThan(e.seekTargets.count, 5, "intermediate rapid taps should coalesce to the latest target")
        XCTAssertEqual(e.seekTargets.last ?? -1, 48.0, accuracy: 0.1)
        XCTAssertFalse(e.isPaused, "rapid seeking must leave playback running")
        XCTAssertFalse(e.muted, "rapid seeking must not mute audio")
    }

    func testTeardownKeepsAudioSessionOwnershipWhileReplacementCoordinatorIsActive() async throws {
        PlaybackCoordinator.activeAudioOwners.removeAll()
        let e1 = TestPlayerEngine(); let co1 = coordinator(e1)
        co1.select(0); try await ready(co1, 0)
        XCTAssertEqual(PlaybackCoordinator.activeAudioOwners.count, 1)

        // Replacement player starts before the outgoing player's onDisappear calls teardown().
        let e2 = TestPlayerEngine(); let co2 = coordinator(e2)
        co2.select(0); try await ready(co2, 0)
        XCTAssertEqual(PlaybackCoordinator.activeAudioOwners.count, 2)

        co1.teardown()
        XCTAssertEqual(PlaybackCoordinator.activeAudioOwners.count, 1, "outgoing teardown must preserve the active player's audio session ownership")
        XCTAssertTrue(PlaybackCoordinator.activeAudioOwners.contains(ObjectIdentifier(co2)))

        co2.teardown()
        XCTAssertTrue(PlaybackCoordinator.activeAudioOwners.isEmpty)
    }

    func testFeedDriftStaysCenteredWhenSettledEvenWithStaleOffset() {
        // Stale feed.y = 0 when starting at episode 2 or 10 must never push videoLayer off-screen while settled.
        XCTAssertEqual(FeedDriftMath.offset(feedY: 0, index: 1, page: 852, active: false), 0)
        XCTAssertEqual(FeedDriftMath.offset(feedY: 0, index: 10, page: 852, active: false), 0)
        // Active vertical swipe still follows the finger clamped to ±1 page.
        XCTAssertEqual(FeedDriftMath.offset(feedY: 1052, index: 1, page: 852, active: true), -200)
        XCTAssertEqual(FeedDriftMath.offset(feedY: 0, index: 5, page: 852, active: true), 852)
    }

    func testHasFirstFrameStaysFalseUntilRenderedEvenAfterDurationAndDimensionsArrive() async throws {
        let e = TestPlayerEngine()
        e.duration = 3600
        e.presentationSize = CGSize(width: 1280, height: 720)
        e.isWaiting = true
        e.renderedFrame = false
        let co = coordinator(e)
        defer { co.teardown() }

        co.select(0)
        try await ready(co, 0)
        try await Task.sleep(for: .milliseconds(400))
        // Playlist duration & dimensions already arrived, but engine is still waiting before frame 0 renders.
        XCTAssertEqual(co.duration, 3600, accuracy: 0.1)
        XCTAssertFalse(co.hasFirstFrame, "must not dismiss loading state just because duration/dimensions arrived")
        XCTAssertTrue(co.waitingForMedia)

        // Even if engine transiently reports not waiting before any frame renders or clock advances, stay loading.
        e.isWaiting = false
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(co.hasFirstFrame)

        // Once the first frame actually renders / playback starts, hasFirstFrame flips true.
        e.renderedFrame = true
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(co.hasFirstFrame)
        XCTAssertFalse(co.waitingForMedia)
    }

    func testLiveChannelIgnoresSavedPlaybackRateAndKeepsRateAtOne() async throws {
        let oldRate = UserDefaults.standard.object(forKey: "stv.player.rate")
        defer { UserDefaults.standard.set(oldRate, forKey: "stv.player.rate") }
        UserDefaults.standard.set(2.0, forKey: "stv.player.rate")

        let e = TestPlayerEngine(); e.duration = 0
        let co = coordinator(e); defer { co.teardown() }
        co.detail?.isLive = true

        XCTAssertEqual(co.playbackRate, 2.0, accuracy: 0.001, "saved VOD playback rate preference should be preserved")
        XCTAssertEqual(co.effectiveRate, 1.0, accuracy: 0.001, "live channel effective rate must stay 1.0x")

        co.select(0); try await ready(co, 0)
        XCTAssertEqual(e.lastPlayedRate ?? -1, 1.0, accuracy: 0.001, "live channel must start at 1.0x even when saved rate is 2.0x")

        co.applyRate(1.75)
        XCTAssertEqual(e.rateCalls.last ?? -1, 1.0, accuracy: 0.001, "applying rate during live playback must clamp engine rate to 1.0x")
        XCTAssertEqual(co.playbackRate, 2.0, accuracy: 0.001, "live playback must not clobber saved VOD speed")

        // Leaving live mode (e.g. replay or VOD) restores effectiveRate to saved VOD speed.
        co.detail?.isLive = false
        XCTAssertEqual(co.effectiveRate, 2.0, accuracy: 0.001)
        co.applyRate(1.5)
        XCTAssertEqual(e.rateCalls.last ?? -1, 1.5, accuracy: 0.001)
    }

    func testRapidSeeksThenEpisodeSwitchNeverIgnitesPausePlayOscillation() async throws {
        // 1. Unit check on PlayerTransportObserver: delayed `setRateCalled` echo inside internal suppression window
        //    must never flip `expectedPaused` or trigger a pause<->play ping-pong loop.
        let player = AVPlayer()
        let observer = PlayerTransportObserver()
        var requests: [Bool] = []
        observer.bind(player)
        observer.acceptingRequests = true
        observer.onRequest = { requests.append($0) }
        observer.expectPaused(true)
        observer.suppress(for: 0.20)
        observer.expectPaused(false)
        try await Task.sleep(for: .milliseconds(40))
        NotificationCenter.default.post(
            name: AVPlayer.rateDidChangeNotification,
            object: player,
            userInfo: [AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateCalled.rawValue]
        )
        XCTAssertTrue(requests.isEmpty, "delayed internal pause rate notification must not trigger an external pause request")
        observer.bind(nil)

        // 2. End-to-end check on real AVPlayerEngine: rapid scrubbing on Ep 1 followed by swiping to cached Ep 2
        //    (and back) must play smoothly without pausing, oscillating, or rolling back.
        guard let media = Bundle(for: PlayerTransportTests.self).url(
            forResource: "player_landscape", withExtension: "mp4", subdirectory: "Fixtures"
        ) else { throw XCTSkip("Local player fixture is not in the test bundle") }
        let id = "rapid-seek-switch-" + UUID().uuidString
        let series = HGSeries(source: .hongguo, seriesId: id, title: "Rapid seek switch", cover: "")
        let co = PlaybackCoordinator(series: series, resolve: { _ in .file(media) })
        defer { co.teardown() }
        co.detail = HGSeriesDetail(
            source: .hongguo, seriesId: id, title: "Rapid seek switch", author: nil, actors: [], onlineTime: 0, totalEps: 3,
            episodes: (1...3).map { HGEpisode(ep: $0, vid: "ep\($0)", duration: 5, title: "第\($0)集") }
        )
        co.start()
        co.select(0)
        try await ready(co, 0)

        // Rapid seeks on Episode 1 followed immediately by switching to Episode 2.
        co.seek(fraction: 0.25)
        co.seek(fraction: 0.55)
        co.seek(fraction: 0.80)
        co.select(1)
        try await ready(co, 1)

        // Inject a delayed stale `setRateCalled` notification on AVPlayer right after Episode 2 starts.
        NotificationCenter.default.post(
            name: AVPlayer.rateDidChangeNotification,
            object: co.av.player,
            userInfo: [AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateCalled.rawValue]
        )
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(co.paused, "Episode 2 must remain playing without pause/play oscillation")
        XCTAssertGreaterThan(co.av.currentTime, 0.15, "Episode 2 must advance normally instead of getting stuck at 0:00")
    }

    func testCancelledPreviousEpisodeSeekDoesNotClobberNextEpisodeSeekSerialization() async throws {
        let e = TestPlayerEngine()
        e.seekDelay = .milliseconds(70)
        let co = coordinator(e)
        defer { co.teardown() }
        co.select(0)
        try await ready(co, 0)

        // Start an in-flight seek on Episode 0, then immediately switch to Episode 1 before it finishes.
        co.seek(fraction: 0.50)
        co.select(1)
        try await ready(co, 1)

        // Episode 0's cancelled seek task is still sleeping (~70 ms). Start a longer seek on Episode 1,
        // wait past Episode 0's defer (~80 ms), then fire a second seek on Episode 1 while its first is still running.
        e.maxConcurrentSeeks = 0
        e.seekDelay = .milliseconds(140)
        co.seek(fraction: 0.20)
        try await Task.sleep(for: .milliseconds(90))
        co.seek(fraction: 0.75)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(e.maxConcurrentSeeks, 1, "cancelled seekTask defer from previous episode must not clear the new episode's seekTask")
        XCTAssertEqual(e.seekTargets.last ?? -1, 45.0, accuracy: 0.1)
    }

    func testPlayheadNeverSnapsBackwardWhileSeekingOrBuffering() async throws {
        let e = TestPlayerEngine()
        e.holdSeeks = true
        let co = coordinator(e)
        defer { co.teardown() }
        co.select(0)
        try await ready(co, 0)
        e.renderedFrame = true
        e.currentTime = 1.0
        try await Task.sleep(for: .milliseconds(350))

        // Seek to 15s while engine clock has not caught up yet: playhead must stay at 15s, never snap back to 1s.
        co.seek(fraction: 0.25)
        XCTAssertEqual(co.playhead, 15.0, accuracy: 0.05)

        // Once core arrives at 15s and stalls, playhead must never sawtooth-rollback across > 0.7s wall time.
        e.currentTime = 15.0
        var samples: [Double] = []
        for _ in 0..<10 {
            samples.append(co.playhead)
            try await Task.sleep(for: .milliseconds(80))
        }
        for (prev, next) in zip(samples, samples.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next, prev - 0.001, "playhead must be monotonic without sawtooth rollback when stalled")
        }
    }

    func testRateAboveTwoSwitchesFromAVPlayerToMPVAndPlays() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("rate_handover_\(UUID().uuidString).mp4")
        try data.write(to: u)
        defer { try? FileManager.default.removeItem(at: u) }

        let d = UserDefaults.standard
        let oldEngine = d.object(forKey: PlayerEngineSettings.key)
        let oldRate = d.object(forKey: "stv.player.rate")
        d.set("auto", forKey: PlayerEngineSettings.key)
        d.set(1.0, forKey: "stv.player.rate")
        defer {
            d.set(oldEngine, forKey: PlayerEngineSettings.key)
            d.set(oldRate, forKey: "stv.player.rate")
        }

        let id = "rate-handover-" + UUID().uuidString
        let series = HGSeries(source: .telegram, seriesId: id, title: "Rate Handover", cover: "")
        let co = PlaybackCoordinator(series: series, resolve: { _ in .file(u) })
        defer { co.teardown() }
        co.detail = HGSeriesDetail(source: .telegram, seriesId: id, title: "Rate Handover", author: nil, actors: [], onlineTime: 0, totalEps: 1,
            episodes: [HGEpisode(ep: 1, vid: "ep1", duration: 10, title: "ep1")])
        co.setMuted(true)
        co.start()
        co.select(0)
        try await ready(co, 0)
        if ProcessInfo.processInfo.environment["STV_ENGINE"] == nil {
            XCTAssertEqual(co.engineKind, .avplayer)
        }

        co.applyRate(2.5)
        let deadline = Date().addingTimeInterval(6.0)
        while (co.engineKind != .mpv || co.readyIndex != 0) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(co.engineKind, .mpv, "rates above 2.0x must seamlessly hand over to MPV")
        XCTAssertEqual(co.playbackRate, 2.5, accuracy: 0.01)
    }

    func testDroppedVideoTrackAutomaticallySwitchesFromAVPlayerToMPV() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("src_av_\(UUID().uuidString).mp4")
        try data.write(to: srcURL)
        defer { try? FileManager.default.removeItem(at: srcURL) }

        // Build an `.mp4` carrying only the AAC audio track so AVPlayer opens it (`readyToPlay`, `presentationSize == .zero`)
        // and advances `currentTime` with no video track — matching 4K HEVC-in-MPEG-TS streams where AVPlayer drops video.
        let srcAsset = AVURLAsset(url: srcURL)
        let audioTracks = try await srcAsset.loadTracks(withMediaType: .audio)
        guard let srcAudio = audioTracks.first else { throw XCTSkip("fixture has no audio track") }
        let comp = AVMutableComposition()
        let dstAudio = try XCTUnwrap(comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let dur = try await srcAsset.load(.duration)
        try dstAudio.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: srcAudio, at: .zero)

        let m4aURL = FileManager.default.temporaryDirectory.appendingPathComponent("audio_only_\(UUID().uuidString).m4a")
        let disguisedMP4 = FileManager.default.temporaryDirectory.appendingPathComponent("disguised_video_\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: m4aURL)
            try? FileManager.default.removeItem(at: disguisedMP4)
        }
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetAppleM4A))
        exporter.outputURL = m4aURL
        exporter.outputFileType = .m4a
        await exporter.export()
        guard exporter.status == .completed else { throw XCTSkip("audio export failed: \(String(describing: exporter.error))") }
        try FileManager.default.moveItem(at: m4aURL, to: disguisedMP4)

        let d = UserDefaults.standard
        let oldEngine = d.object(forKey: PlayerEngineSettings.key)
        let oldRate = d.object(forKey: "stv.player.rate")
        d.set("auto", forKey: PlayerEngineSettings.key)
        d.set(1.0, forKey: "stv.player.rate")
        defer {
            d.set(oldEngine, forKey: PlayerEngineSettings.key)
            d.set(oldRate, forKey: "stv.player.rate")
        }

        let id = "dropped-video-" + UUID().uuidString
        let series = HGSeries(source: .telegram, seriesId: id, title: "Dropped Video", cover: "")
        let co = PlaybackCoordinator(series: series, resolve: { _ in .file(disguisedMP4) })
        defer { co.teardown() }
        co.detail = HGSeriesDetail(source: .telegram, seriesId: id, title: "Dropped Video", author: nil, actors: [], onlineTime: 0, totalEps: 1,
            episodes: [HGEpisode(ep: 1, vid: "ep1", duration: 10, title: "ep1")])
        co.setMuted(true)
        co.start()
        co.select(0)

        let deadline = Date().addingTimeInterval(6.0)
        while co.engineKind != .mpv && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(co.engineKind, .mpv, "AVPlayer playing audio with missing/undecodable video track must auto-fallback to MPV")
    }

    func testMPVEngineClearsWaitingWhenSurfaceMountsDuringLoad() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("mpv_portrait_\(UUID().uuidString).mp4")
        try data.write(to: u)
        defer { try? FileManager.default.removeItem(at: u) }

        let e = try MPVPlayerEngine()
        defer { e.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()

        // Simulate portrait short-drama feed mounting `e.surface` while `load` is in flight (`mounted == false`).
        let loadTask = Task {
            try await e.load(.file(u), stream: nil, start: nil, title: "Portrait Short Drama")
        }
        e.surface.frame = host.view.bounds
        host.view.addSubview(e.surface)
        host.view.layoutIfNeeded()
        try await loadTask.value

        e.muted = true
        e.play(rate: 1.0)
        let deadline = Date().addingTimeInterval(6.0)
        while (e.isWaiting || !e.hasRenderedFrame) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(e.isWaiting, "MPV must clear isWaiting after FILE_LOADED + PLAYBACK_RESTART burst")
        XCTAssertTrue(e.hasRenderedFrame, "MPV must report hasRenderedFrame after portrait surface mount")
    }

    func testAutoModeFallsBackFromAVPlayerToMPVOnWatchdogStallAndTimeout() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("auto_mpv_fallback_\(UUID().uuidString).mp4")
        try data.write(to: u)
        defer { try? FileManager.default.removeItem(at: u) }

        let d = UserDefaults.standard
        let oldEngine = d.object(forKey: PlayerEngineSettings.key)
        let oldRate = d.object(forKey: "stv.player.rate")
        d.set("auto", forKey: PlayerEngineSettings.key)
        d.set(1.0, forKey: "stv.player.rate")
        defer {
            d.set(oldEngine, forKey: PlayerEngineSettings.key)
            d.set(oldRate, forKey: "stv.player.rate")
        }

        let id = "auto-stall-" + UUID().uuidString
        let series = HGSeries(source: .telegram, seriesId: id, title: "Auto Fallback", cover: "")
        let co = PlaybackCoordinator(series: series, resolve: { _ in .file(u) })
        defer { co.teardown() }
        co.detail = HGSeriesDetail(source: .telegram, seriesId: id, title: "Auto Fallback", author: nil, actors: [], onlineTime: 0, totalEps: 2,
            episodes: [
                HGEpisode(ep: 1, vid: "ep1", duration: 10, title: "ep1"),
                HGEpisode(ep: 2, vid: "ep2", duration: 10, title: "ep2"),
            ])
        co.setMuted(true)
        co.start()
        co.select(0)
        try await ready(co, 0)
        if ProcessInfo.processInfo.environment["STV_ENGINE"] == nil {
            XCTAssertEqual(co.engineKind, .avplayer)
            // Case 1: First-frame watchdog stall on AVPlayer switches to MPV on the same source.
            co.simulateWatchdogStallForTesting()
            let stallDeadline = Date().addingTimeInterval(6.0)
            while (co.engineKind != .mpv || co.readyIndex != 0) && Date() < stallDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(co.engineKind, .mpv, "AVPlayer first-frame watchdog stall must switch to MPV in auto mode")
            XCTAssertNil(co.errors[0])
        }

        // Case 2: Episode 1 opens on AVPlayer and fails with URLError.timedOut -> must switch to MPV, not error out.
        co.select(1)
        try await ready(co, 1)
        if ProcessInfo.processInfo.environment["STV_ENGINE"] == nil {
            XCTAssertEqual(co.engineKind, .avplayer)
            co.av.onFailed?(URLError(.timedOut))
            let timeoutDeadline = Date().addingTimeInterval(6.0)
            while (co.engineKind != .mpv || co.readyIndex != 1) && Date() < timeoutDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(co.engineKind, .mpv, "AVPlayer timeout must fall back to MPV on the same source")
            XCTAssertNil(co.errors[1])
        }
    }

    func testMPVRapidLoopbackEpisodeSwitchDoesNotEmitSpuriousError() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let d = UserDefaults.standard
        let oldEngine = d.object(forKey: PlayerEngineSettings.key)
        d.set("mpv", forKey: PlayerEngineSettings.key)
        defer { d.set(oldEngine, forKey: PlayerEngineSettings.key) }

        let id = "mpv-swipe-" + UUID().uuidString
        let series = HGSeries(source: .hongguo, seriesId: id, title: "MPV Rapid Swipe", cover: "")
        let co = PlaybackCoordinator(series: series, resolve: { idx in
            let src = MockTDFileSource(data, block: 16_384)
            let proxied = try XCTUnwrap(LocalHLSProxy.shared.tdURL(TDFileRef(id: Int32(7000 + idx), size: data.count), budget: 2 * 1_048_576, source: src, chunk: 65_536))
            return .direct(try XCTUnwrap(URL(string: proxied)))
        })
        defer { co.teardown() }
        co.detail = HGSeriesDetail(source: .hongguo, seriesId: id, title: "MPV Rapid Swipe", author: nil, actors: [], onlineTime: 0, totalEps: 3,
            episodes: [
                HGEpisode(ep: 1, vid: "v1", duration: 10, title: "ep1"),
                HGEpisode(ep: 2, vid: "v2", duration: 10, title: "ep2"),
                HGEpisode(ep: 3, vid: "v3", duration: 10, title: "ep3"),
            ])
        co.setMuted(true)
        co.start()
        co.select(0)
        try await ready(co, 0)
        co.select(1)
        try await ready(co, 1)
        co.select(2)
        try await ready(co, 2)
        XCTAssertNil(co.errors[0])
        XCTAssertNil(co.errors[1])
        XCTAssertNil(co.errors[2])
        XCTAssertEqual(co.engineKind, .mpv)
    }

    func testMidPlaybackBlackScreenRecoversVideoSurfaceInPlace() async throws {
        let e = TestPlayerEngine()
        let co = coordinator(e)
        defer { co.teardown() }
        co.select(0)
        try await ready(co, 0)
        e.currentTime = 5.0
        let firstFrameDeadline = Date().addingTimeInterval(2.0)
        while !co.hasFirstFrame && Date() < firstFrameDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(co.hasFirstFrame)
        XCTAssertEqual(e.loads, 1)

        // Simulate mid-playback video surface loss while audio/clock continues.
        e.recoverRestoresSurface = true
        e.surfaceHealthy = false
        let recoverDeadline = Date().addingTimeInterval(3.0)
        while e.recoverSurfaceCount == 0 && Date() < recoverDeadline {
            e.currentTime += 0.1
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(e.recoverSurfaceCount, 1, "Black-screen watchdog must attempt in-place surface recovery")
        XCTAssertTrue(e.surfaceHealthy, "Surface recovery should restore video output without reloading")
        XCTAssertEqual(e.loads, 1, "Successful in-place recovery must not reload the episode")
        XCTAssertEqual(co.readyIndex, 0)
        XCTAssertNil(co.errors[0])
    }

    func testPersistentMidPlaybackBlackScreenFailsOverAtCurrentTimestamp() async throws {
        let e = TestPlayerEngine()
        let co = coordinator(e)
        defer { co.teardown() }
        co.select(0)
        try await ready(co, 0)
        e.currentTime = 12.5
        let firstFrameDeadline = Date().addingTimeInterval(2.0)
        while !co.hasFirstFrame && Date() < firstFrameDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(co.hasFirstFrame)
        XCTAssertEqual(e.loads, 1)

        // Simulate persistent compositor/decoder black screen that in-place recovery cannot fix.
        e.recoverRestoresSurface = false
        e.surfaceHealthy = false
        let failoverDeadline = Date().addingTimeInterval(6.0)
        while e.loads < 2 && Date() < failoverDeadline {
            e.currentTime += 0.1
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThanOrEqual(e.recoverSurfaceCount, 1, "Must attempt in-place recovery before failover")
        XCTAssertGreaterThanOrEqual(e.loads, 2, "Persistent black screen must automatically reopen/failover")
        XCTAssertGreaterThanOrEqual(e.lastStart ?? 0, 12.0, "Failover must preserve the exact playback timestamp")
    }

    func testLongVideoSeekHoldPreventsZeroSnapWhileEngineSeeksOrBuffers() async throws {
        let e = TestPlayerEngine()
        e.duration = 3600
        e.currentTime = 45
        e.holdSeeks = true
        e.seekDelay = .milliseconds(120)
        let co = coordinator(e)
        defer { co.teardown() }
        co.select(0)
        try await ready(co, 0)
        co.tick()
        XCTAssertEqual(co.clock.sample.duration, 3600, accuracy: 0.1)

        // User drags progress bar to 50% (1800s); engine transiently reports 0s and isSeeking/isWaiting while demuxer flushes.
        e.simulatedSeeking = true
        e.isWaiting = true
        co.seek(fraction: 0.5)
        XCTAssertEqual(co.clock.sample.time, 1800, accuracy: 0.5)

        // Transient 0.0 time-pos & 0.0 duration while seeking/buffering must NOT pull the scrubber back to 0.
        e.currentTime = 0
        e.duration = 0
        co.tick()
        XCTAssertEqual(co.clock.sample.time, 1800, accuracy: 0.5, "Scrubber must not snap back to 0 during seek")
        XCTAssertEqual(co.clock.sample.duration, 3600, accuracy: 0.5, "Known duration must be preserved across transient 0")
        XCTAssertEqual(co.playhead, 1800, accuracy: 0.5, "Playhead must also hold target during seek")

        // Even if the engine briefly fakes target time while still marked `isSeeking`, hold must stay intact until seek completes.
        e.currentTime = 1800
        co.tick()
        e.currentTime = 0
        co.tick()
        XCTAssertEqual(co.clock.sample.time, 1800, accuracy: 0.5, "Transient 0 after premature time-pos echo while isSeeking must still be masked")

        // Once seek finishes and playback resumes near target, tick releases hold and tracks real engine clock.
        try await Task.sleep(for: .milliseconds(180))
        e.simulatedSeeking = false
        e.isWaiting = false
        e.duration = 3600
        e.currentTime = 1800.4
        co.tick()
        XCTAssertEqual(co.clock.sample.time, 1800.4, accuracy: 0.1)
        XCTAssertNil(co.seekHold)
    }

    func testRootTabNavVisibilityAndStalePathSelfHealingRules() {
        XCTAssertTrue(RootTabNavVisibility.shouldShowNav(pathIsEmpty: true, atRoot: true))
        XCTAssertFalse(RootTabNavVisibility.shouldShowNav(pathIsEmpty: false, atRoot: true))
        XCTAssertFalse(RootTabNavVisibility.shouldShowNav(pathIsEmpty: true, atRoot: false))
        XCTAssertFalse(RootTabNavVisibility.shouldShowNav(pathIsEmpty: false, atRoot: false))

        // Desync case: UIKit stack settled at root (count == 1), no transition in flight, but SwiftUI path stayed non-empty.
        XCTAssertTrue(RootTabNavVisibility.shouldHealStalePath(navStackCount: 1, pathIsEmpty: false, hasActiveTransition: false))
        // Never clear path while a push/pop transition is still animating.
        XCTAssertFalse(RootTabNavVisibility.shouldHealStalePath(navStackCount: 1, pathIsEmpty: false, hasActiveTransition: true))
        // Never clear path while a pushed view controller is actually on the stack.
        XCTAssertFalse(RootTabNavVisibility.shouldHealStalePath(navStackCount: 2, pathIsEmpty: false, hasActiveTransition: false))
        // No-op when path is already empty.
        XCTAssertFalse(RootTabNavVisibility.shouldHealStalePath(navStackCount: 1, pathIsEmpty: true, hasActiveTransition: false))
    }

    func testOrientationPolicyAndFoldableLargeCanvas() {
        // Standard iPhone & folded iPhone Duo outer screen (466×678): compact, respects phoneMask.
        let stdPhone = CGRect(x: 0, y: 0, width: 393, height: 852)
        let duoFolded = CGRect(x: 0, y: 0, width: 466, height: 678)
        XCTAssertFalse(OrientationPolicy.isLargeCanvas(idiom: .phone, bounds: stdPhone))
        XCTAssertFalse(OrientationPolicy.isLargeCanvas(idiom: .phone, bounds: duoFolded))
        XCTAssertEqual(OrientationPolicy.supportedMask(idiom: .phone, bounds: duoFolded, phoneMask: .portrait), .portrait)
        XCTAssertEqual(OrientationPolicy.supportedMask(idiom: .phone, bounds: duoFolded, phoneMask: .allButUpsideDown), .allButUpsideDown)

        // Unfolded iPhone Duo inner screen (951×669 landscape / 669×951 portrait): phone idiom, tablet-class canvas -> never portrait-locked!
        let duoUnfoldedLand = CGRect(x: 0, y: 0, width: 951, height: 669)
        let duoUnfoldedPort = CGRect(x: 0, y: 0, width: 669, height: 951)
        XCTAssertTrue(OrientationPolicy.isLargeCanvas(idiom: .phone, bounds: duoUnfoldedLand))
        XCTAssertTrue(OrientationPolicy.isLargeCanvas(idiom: .phone, bounds: duoUnfoldedPort))
        XCTAssertEqual(OrientationPolicy.supportedMask(idiom: .phone, bounds: duoUnfoldedLand, phoneMask: .portrait), .allButUpsideDown)
        XCTAssertEqual(OrientationPolicy.supportedMask(idiom: .phone, bounds: duoUnfoldedPort, phoneMask: .portrait), .allButUpsideDown)

        // iPad always allows all orientations.
        XCTAssertTrue(OrientationPolicy.isLargeCanvas(idiom: .pad, bounds: stdPhone))
        XCTAssertEqual(OrientationPolicy.supportedMask(idiom: .pad, bounds: stdPhone, phoneMask: .portrait), .all)

        // LayoutMetrics.isTabletCanvas mirrors the same 600 pt short-side threshold.
        XCTAssertFalse(LayoutMetrics(width: 466, height: 678).isTabletCanvas)
        XCTAssertTrue(LayoutMetrics(width: 951, height: 669).isTabletCanvas)
        XCTAssertTrue(LayoutMetrics(width: 669, height: 951).isTabletCanvas)
    }

    func testPlayerStatusBarStaysWhiteInLightModeWithoutFlippingUnderlyingTheme() async throws {
        let origAppearance = AppThemeStore.shared.appearance
        AppThemeStore.shared.appearance = .light
        StatusBarGate.shared.resetForTests()
        defer {
            StatusBarGate.shared.resetForTests()
            AppThemeStore.shared.appearance = origAppearance
        }
        try await Task.sleep(for: .milliseconds(350))

        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let win = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              let root = win.rootViewController else {
            XCTFail("Expected active UIWindowScene and rootViewController")
            return
        }
        let mgr = try XCTUnwrap(scene.statusBarManager)

        // 1. Root page in Light mode -> black status bar icons (.darkContent)
        XCTAssertEqual(mgr.statusBarStyle, .darkContent, "Light mode root must display darkContent status bar")
        XCTAssertFalse(mgr.isStatusBarHidden)

        // 2. Push player in Light mode -> white status bar icons (.lightContent) while underlying nav root stays .light
        let dummySeries = HGSeries(source: .telegram, seriesId: "sb-verify-\(UUID().uuidString)", title: "SBVerify", cover: "")
        Router.push(.play(dummySeries, 0))
        try await Task.sleep(for: .milliseconds(700))

        XCTAssertEqual(mgr.statusBarStyle, .lightContent, "Black player in Light mode MUST have white (.lightContent) status bar icons")
        XCTAssertTrue(StatusBarGate.shared.homeIndicatorAutoHidden, "Player must enable root home-indicator auto-hide")

        // Verify the underlying NavigationStack root VC stays light (prevents black flash during back-swipe)
        func findNav(_ vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController, nav.viewControllers.count >= 2 { return nav }
            for ch in vc.children { if let found = findNav(ch) { return found } }
            return nil
        }
        let nav = try XCTUnwrap(findNav(root), "Expected active UINavigationController with pushed player")
        XCTAssertEqual(nav.viewControllers.first?.traitCollection.userInterfaceStyle, .light, "Underlying root page must stay Light during player presentation")
        XCTAssertEqual(nav.topViewController?.overrideUserInterfaceStyle, .dark, "Player leaf controller must stay Dark")

        // 3. Hide & show controls -> statusBarStyle stays .lightContent (no black/white flicker) and hidden toggles cleanly
        let diagOwner = UUID()
        StatusBarGate.shared.acquire(owner: diagOwner, hidden: true, style: .lightContent, animated: false)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(mgr.isStatusBarHidden)
        XCTAssertEqual(mgr.statusBarStyle, .lightContent)

        StatusBarGate.shared.update(owner: diagOwner, hidden: false, style: .lightContent, animated: true)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(mgr.isStatusBarHidden)
        XCTAssertEqual(mgr.statusBarStyle, .lightContent, "Showing controls in player must keep white (.lightContent) status bar without flickering black")
        StatusBarGate.shared.release(owner: diagOwner, animated: false)

        // 4. Pop back to Light-mode root -> darkContent status bar restored cleanly
        nav.popToRootViewController(animated: false)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(mgr.isStatusBarHidden)
        XCTAssertEqual(mgr.statusBarStyle, .darkContent, "Popping player in Light mode must restore darkContent status bar")
        XCTAssertFalse(StatusBarGate.shared.homeIndicatorAutoHidden, "Popping player must restore home indicator visibility")

        // 5. Switching app appearance to Dark mode updates both status bar style and root hosting trait
        AppThemeStore.shared.appearance = .dark
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mgr.statusBarStyle, .lightContent, "Dark mode root must display lightContent status bar")
        XCTAssertEqual(nav.viewControllers.first?.traitCollection.userInterfaceStyle, .dark, "Dark mode must propagate to child hosting views")
    }

    func testStatusBarGateOwnerStackPreventsOverlappingTransitionClobber() {
        let origAppearance = AppThemeStore.shared.appearance
        AppThemeStore.shared.appearance = .light
        StatusBarGate.shared.resetForTests()
        defer {
            StatusBarGate.shared.resetForTests()
            AppThemeStore.shared.appearance = origAppearance
        }

        XCTAssertEqual(StatusBarGate.resolveStyle(override: nil, appearance: .light), .darkContent)
        XCTAssertEqual(StatusBarGate.resolveStyle(override: nil, appearance: .dark), .lightContent)
        XCTAssertEqual(StatusBarGate.resolveStyle(override: nil, appearance: .system), .default)
        XCTAssertEqual(StatusBarGate.resolveStyle(override: .lightContent, appearance: .light), .lightContent)

        let playerA = UUID()
        let playerB = UUID()
        StatusBarGate.shared.acquire(owner: playerA, hidden: true, style: .lightContent, homeIndicatorAutoHidden: true, animated: false)
        XCTAssertTrue(StatusBarGate.shared.hidden)
        XCTAssertTrue(StatusBarGate.shared.homeIndicatorAutoHidden)
        XCTAssertEqual(StatusBarGate.shared.resolvedStatusBarStyle, .lightContent)

        // Player B opens (e.g. season switch) before Player A's onDisappear runs
        StatusBarGate.shared.acquire(owner: playerB, hidden: false, style: .lightContent, homeIndicatorAutoHidden: true, animated: false)
        XCTAssertFalse(StatusBarGate.shared.hidden)
        XCTAssertTrue(StatusBarGate.shared.homeIndicatorAutoHidden)
        XCTAssertEqual(StatusBarGate.shared.resolvedStatusBarStyle, .lightContent)

        // Player A's delayed release must NOT wipe Player B's active override
        StatusBarGate.shared.release(owner: playerA, animated: false)
        XCTAssertEqual(StatusBarGate.shared.resolvedStatusBarStyle, .lightContent)
        XCTAssertFalse(StatusBarGate.shared.hidden)
        XCTAssertTrue(StatusBarGate.shared.homeIndicatorAutoHidden)

        // Releasing Player B restores Light-mode .darkContent & visible status bar
        StatusBarGate.shared.release(owner: playerB, animated: false)
        XCTAssertEqual(StatusBarGate.shared.resolvedStatusBarStyle, .darkContent)
        XCTAssertFalse(StatusBarGate.shared.hidden)
        XCTAssertFalse(StatusBarGate.shared.homeIndicatorAutoHidden)
    }

    func testLivePluginCoordinatorLocksRateSkipsQueueAndResume() async throws {
        let oldRate = UserDefaults.standard.object(forKey: "stv.player.rate")
        defer { UserDefaults.standard.set(oldRate, forKey: "stv.player.rate") }
        UserDefaults.standard.set(2.0, forKey: "stv.player.rate")

        let pid = "com.test.live.transport"
        let manifestObj: [String: Any] = [
            "schema": 1, "id": pid, "name": "直播测试源", "version": "1.0.0",
            "author": ["name": "t"], "type": "live", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["live.example.com"]],
            "capabilities": ["home", "play"],
        ]
        let src = "export default { async home(){ return { items: [] }; }, async play(){ return { streams: [] }; } };"
        let bundle = try JSONSerialization.data(withJSONObject: ["manifest": manifestObj, "files": ["main.js": src]])
        try PluginStore.shared.commit(try PluginInstaller.prepare(bundle: bundle, origin: "test"))
        defer { PluginStore.shared.uninstall(pid) }

        let series = HGSeries(source: .plugin(pid), seriesId: "live-ch-\(UUID().uuidString)", title: "央视直播", cover: "")
        // Pre-seed a stale watch-progress record to verify live playback refuses to restore or overwrite resumeTime.
        LibraryStore.shared.record(series, index: 0, ep: 1, seconds: 42, duration: 120)
        defer { LibraryStore.shared.removeProgress(series) }

        let e = TestPlayerEngine()
        e.duration = 0
        let co = PlaybackCoordinator(series: series, engine: e, resolve: { _ in .file(URL(fileURLWithPath: "/live.ts")) })
        defer { co.teardown() }
        // Even before detail.isLive is set (or if left false), source.isLivePlugin enforces live mode.
        co.detail = HGSeriesDetail(
            source: series.source, seriesId: series.seriesId, title: series.title,
            author: nil, actors: [], onlineTime: 0, totalEps: 3,
            episodes: [
                HGEpisode(ep: 1, vid: "c1", duration: 0, title: "CCTV-1"),
                HGEpisode(ep: 2, vid: "c2", duration: 0, title: "CCTV-2"),
                HGEpisode(ep: 3, vid: "c3", duration: 0, title: "CCTV-3"),
            ],
            isLive: false
        )
        co.autoNext = true
        co.start()

        XCTAssertTrue(co.channelList)
        XCTAssertTrue(co.isLive)
        XCTAssertEqual(co.effectiveRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(co.playbackRate, 2.0, accuracy: 0.001, "saved VOD speed must remain intact")

        co.select(0)
        try await ready(co, 0)
        XCTAssertEqual(e.lastPlayedRate ?? -1, 1.0, accuracy: 0.001, "live plugin must start at 1.0x")
        XCTAssertNil(e.lastStart, "live plugin must never restore mid-episode resumeTime")

        // Give scheduleShortDramaPrefetch time to run (if it were mistakenly active) and explicitly attempt queue.
        try await Task.sleep(for: .milliseconds(450))
        co.tryEnqueuePreparedNext(after: 0)
        XCTAssertNil(co.queuedNextIndex, "live plugin must never enqueue i+1 into auto-next queue")
        XCTAssertTrue(e.enqueuedIndices.isEmpty, "engine enqueueNext must never be called for live streams")

        // Now Playing advertises live stream without a VOD scrubber.
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyIsLiveStream] as? Bool, true)

        // Live save() is a no-op (pre-seeded progress seconds must remain untouched at 42, not updated to 99).
        e.currentTime = 99
        co.save(force: true)
        XCTAssertEqual(LibraryStore.shared.progress(for: series)?.seconds ?? -1, 42, accuracy: 0.1)

        // Speed changes & seeks are ignored while live.
        co.applyRate(1.75)
        XCTAssertEqual(e.rateCalls.last ?? -1, 1.0, accuracy: 0.001)
        co.seek(by: 10)
        XCTAssertTrue(e.seekTargets.isEmpty)

        // Stream drop (onEnded) reconnects channel 0 instead of advancing to channel 1.
        let loadsBeforeDrop = e.loads
        e.onEnded?()
        for _ in 0..<200 where e.loads == loadsBeforeDrop { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(e.loads, loadsBeforeDrop + 1)
        XCTAssertEqual(co.current, 0)

        // Manual channel switching still works cleanly.
        co.select(1)
        try await ready(co, 1)
        XCTAssertEqual(co.current, 1)
        XCTAssertEqual(co.episodes[1].title, "CCTV-2")
    }

    func testEpisodeSwitchOverlayNeverFlashesAutoAdvanceToastOrChrome() {
        XCTAssertFalse(
            EpisodeSwitchOverlayPolicy.shouldShowEpisodeToast(
                isIOS18OrNewer: true,
                isLive: false,
                isChannelList: false,
                isAutoAdvance: true,
                hideEpisodeToast: false
            ),
            "iOS 18+ auto-advance must not flash center episode toast"
        )
        XCTAssertFalse(
            EpisodeSwitchOverlayPolicy.shouldShowEpisodeToast(
                isIOS18OrNewer: false,
                isLive: false,
                isChannelList: false,
                isAutoAdvance: true,
                hideEpisodeToast: false
            ),
            "iOS < 18 auto-advance must not flash center episode toast"
        )
        XCTAssertTrue(
            EpisodeSwitchOverlayPolicy.shouldShowEpisodeToast(
                isIOS18OrNewer: false,
                isLive: false,
                isChannelList: false,
                isAutoAdvance: false,
                hideEpisodeToast: false
            )
        )
        XCTAssertFalse(
            EpisodeSwitchOverlayPolicy.shouldShowEpisodeToast(
                isIOS18OrNewer: true,
                isLive: true,
                isChannelList: true,
                isAutoAdvance: false,
                hideEpisodeToast: true
            )
        )
        XCTAssertFalse(EpisodeSwitchOverlayPolicy.revealChromeOnEpisodeToast)
    }

    func testLayoutMetricsIgnoresKeyboardHeightCollapse() {
        // Standard iPhone portrait viewport (393 x 759) collapses to 393 x 457 when the software keyboard appears.
        let fullPhone = CGSize(width: 393, height: 759)
        let withKeyboard = CGSize(width: 393, height: 457)
        let resolved = LayoutMetrics.resolveViewportSize(stable: fullPhone, fallback: withKeyboard)
        XCTAssertEqual(resolved.width, 393, accuracy: 0.5)
        XCTAssertEqual(resolved.height, 759, accuracy: 0.5)
        let metrics = LayoutMetrics(width: resolved.width, height: resolved.height)
        XCTAssertGreaterThanOrEqual(metrics.height, 740, "keyboard collapse must not trigger < 740 short-viewport sizing")
        XCTAssertFalse(metrics.isLandscape)

        // Genuine rotation changes width, so fallback takes effect immediately without 1-frame lag.
        let rotated = CGSize(width: 759, height: 393)
        let afterRotate = LayoutMetrics.resolveViewportSize(stable: fullPhone, fallback: rotated)
        XCTAssertEqual(afterRotate.width, 759, accuracy: 0.5)
        XCTAssertEqual(afterRotate.height, 393, accuracy: 0.5)

        // Unseeded stable size (first layout pass) falls back cleanly to live geometry.
        let initial = LayoutMetrics.resolveViewportSize(stable: .zero, fallback: fullPhone)
        XCTAssertEqual(initial, fullPhone)

        // Genuinely short display (e.g. iPhone SE / folded Duo outer display) still reports < 740.
        let foldedDuo = CGSize(width: 466, height: 678)
        let foldedResolved = LayoutMetrics.resolveViewportSize(stable: foldedDuo, fallback: CGSize(width: 466, height: 380))
        XCTAssertEqual(foldedResolved.height, 678, accuracy: 0.5)
        XCTAssertLessThan(foldedResolved.height, 740)
    }

    func testStreamRequiresMPVDoesNotMisclassifyAVC1HVC1OrByteVC1() {
        func stream(_ codec: String) -> HGStream {
            HGStream(streamId: codec, quality: "1080P", url: "https://example.com/v.mp4", key: "", codec: codec, kind: .mp4Cenc)
        }
        // Standard H.264 / HEVC codecs containing "vc1" must stay on AVPlayer so native PiP works.
        for codec in ["bytevc1", "avc1", "avc1.640028", "hvc1", "hvc1.1.6.L120.90", "hevc", "h264"] {
            XCTAssertFalse(
                PlayerEngineSettings.streamRequiresMPV(stream(codec), container: .mp4),
                "\(codec) must not be routed to MPV"
            )
            XCTAssertEqual(
                PlayerEngineSettings.order(.mp4, preferred: .auto, stream: stream(codec)).first,
                .avplayer,
                "\(codec) should prefer AVPlayer in auto mode"
            )
        }
        // Genuine VC-1 and other unsupported codecs still route to MPV.
        for codec in ["vc1", "vc-1", "wvc1", "vp9", "vp09.00.10.08", "wmv3", "mpeg2video"] {
            XCTAssertTrue(
                PlayerEngineSettings.streamRequiresMPV(stream(codec), container: .mp4),
                "\(codec) should still route to MPV"
            )
        }
    }
}

@MainActor private final class TestPlayerEngine: PlayerEngine {
    let kind: PlayerEngineKind = .avplayer
    var onFailed: ((Error?) -> Void)?
    var onEnded: (() -> Void)?
    var onPlaybackRequested: ((Bool) -> Void)?
    let surface = UIView()
    var currentTime: Double = 0
    var duration: Double = 60
    var bufferedUntil: Double = 60
    var presentationSize: CGSize = .init(width:640,height:360)
    var renderedFrame = true
    var hasRenderedFrame: Bool { renderedFrame && !isWaiting && !isPaused && presentationSize.width > 0 }
    var surfaceHealthy = true
    var recoverRestoresSurface = true
    var recoverSurfaceCount = 0
    var isVideoSurfaceHealthy: Bool { surfaceHealthy }
    func recoverVideoSurface() {
        recoverSurfaceCount += 1
        if recoverRestoresSurface { surfaceHealthy = true }
    }
    var isWaiting = false
    var simulatedSeeking = false
    var isSeeking: Bool { simulatedSeeking || activeSeeks > 0 }
    var isPaused = true
    var muted = false
    var maxRate: Double = 3
    var fill = false
    var audioTracks: [MediaTrack] = []
    var selectedAudio: Int?
    var subtitleTracks: [MediaTrack] = []
    var selectedSubtitle: Int?
    var subtitleText: String?
    var avPlayer: AVPlayer? { nil }
    var exposePiP = false
    var replacePiPOnLoad = false
    var pictureIsActive = false
    var backgroundAudioOnly = false
    var pipLayer = AVPlayerLayer()
    var lastPiP: AVPictureInPictureController?
    var pipIdentity: ObjectIdentifier? { exposePiP ? ObjectIdentifier(pipLayer) : nil }
    var routeLabel: String { "test" }
    var loadDelay: Duration = .zero
    var notifyInternalPause = false
    var failLoad = false
    /// Fail this many loads, then succeed.
    var failLoads = 0
    var loads = 0
    var stopCount = 0
    var lastStart: Double?
    /// Accept seeks without moving the clock (a core still fetching).
    var holdSeeks = false
    var seekDelay: Duration = .zero
    var activeSeeks = 0
    var maxConcurrentSeeks = 0
    var seekTargets: [Double] = []
    var lastPlayedRate: Double?
    var rateCalls: [Double] = []
    var enqueuedIndices: [Int] = []
    func supports(_ src: PlaybackCoordinator.Source) -> Bool { true }
    @discardableResult func enqueueNext(_ src: PlaybackCoordinator.Source, stream: HGStream?, index: Int, title: String) -> Bool {
        enqueuedIndices.append(index)
        return true
    }
    func load(_ src: PlaybackCoordinator.Source, stream: HGStream?, start: Double?, title: String) async throws {
        try await Task.sleep(for:loadDelay); isPaused = true
        loads += 1
        lastStart = start
        if failLoads > 0 { failLoads -= 1; throw URLError(.cannotOpenFile) }
        if failLoad { throw URLError(.cannotOpenFile) }
        if replacePiPOnLoad { pipLayer = AVPlayerLayer() }
    }
    func play(rate: Double) { isPaused = false; lastPlayedRate = rate }
    func pause() { isPaused = true; if notifyInternalPause { onPlaybackRequested?(false) } }
    func setRate(_ rate: Double) { rateCalls.append(rate) }
    func seek(to seconds: Double) async {
        activeSeeks += 1
        maxConcurrentSeeks = max(maxConcurrentSeeks, activeSeeks)
        seekTargets.append(seconds)
        if seekDelay > .zero { try? await Task.sleep(for: seekDelay) }
        if !holdSeeks { currentTime = seconds }
        activeSeeks -= 1
    }
    func stop() { stopCount += 1; isPaused = true }
    func selectAudio(_ id: Int) {}
    func selectSubtitle(_ id: Int?) {}
    func tech(stream: HGStream?) async -> PlayerTech { PlayerTech() }
    func makePiPController() -> AVPictureInPictureController? {
        lastPiP = AVPictureInPictureController(playerLayer:pipLayer)
        return lastPiP
    }
    func setPiPActive(_ active: Bool) { pictureIsActive = active }
    func setBackgroundAudioOnly(_ enabled: Bool) { backgroundAudioOnly = enabled }
}
