import AVFoundation
import AVKit
import UIKit
import VideoToolbox

/// Which playback core plays an episode. `auto` (default) picks per media: system AVPlayer for what AVFoundation opens
/// (HLS, MP4: native Picture-in-Picture, lowest power), MPVKit (`libmpv` + `FFmpeg` + `libdovi`, iOS 16+) for FLV, MKV,
/// MPEG-TS, DASH, RTMP/RTSP, unsupported video/audio codecs, or sources that previously failed decoding on AVPlayer.
/// Selecting `.avplayer` or `.mpv` strictly locks playback to that core without silently crossing over to the other core.
enum PlayerEngineKind: String, CaseIterable, Sendable {
    case auto, avplayer, mpv
    var label: String {
        switch self {
        case .auto: return "自动（推荐）"
        case .avplayer: return "系统播放器"
        case .mpv: return "MPVKit (DV/DTS)"
        }
    }
    var short: String {
        switch self {
        case .auto: return "自动"
        case .avplayer: return "AVPlayer"
        case .mpv: return "MPV"
        }
    }
}

enum PlayerEngineSettings {
    static let key = "stv.player.engine"
    static var preferred: PlayerEngineKind {
        get {
            #if DEBUG
            if let e = ProcessInfo.processInfo.environment["STV_ENGINE"] {
                if e == "aether" || e == "mpv" { return .mpv }
                if let k = PlayerEngineKind(rawValue: e) { return k }
            }
            #endif
            guard let raw = UserDefaults.standard.string(forKey: key) else { return .auto }
            if raw == "aether" { return .mpv }
            return PlayerEngineKind(rawValue: raw) ?? .auto
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    private static let memoryLock = NSLock()
    private static var avDecoderFailedKeys: Set<String> = []

    /// True when the user explicitly locked playback to a single core (`.avplayer` or `.mpv`).
    static func isLocked(_ preferred: PlayerEngineKind = PlayerEngineSettings.preferred) -> Bool {
        preferred != .auto
    }

    /// True when stream metadata indicates a 4K / 2160p class asset.
    static func isHighResolution4K(_ stream: HGStream?) -> Bool {
        guard let stream else { return false }
        if let w = stream.width, w >= 3200 { return true }
        if let h = stream.height, h >= 2000 { return true }
        let q = (stream.quality ?? "").lowercased()
        return q.contains("4k") || q.contains("2160") || q.contains("uhd")
    }

    /// Approximate vertical resolution score used to prefer graceful quality downgrade (e.g. 4K -> 1080P -> 720P).
    static func resolutionRank(_ stream: HGStream?) -> Int {
        guard let stream else { return 0 }
        if let w = stream.width, let h = stream.height, w > 0, h > 0 {
            return min(w, h)
        }
        let q = (stream.quality ?? "").lowercased()
        if q.contains("4k") || q.contains("2160") || q.contains("uhd") { return 2160 }
        if q.contains("2k") || q.contains("1440") { return 1440 }
        if q.contains("1080") || q.contains("蓝光") || q.contains("原画") { return 1080 }
        if q.contains("720") || q.contains("超清") { return 720 }
        if q.contains("480") || q.contains("高清") { return 480 }
        if q.contains("360") || q.contains("标清") { return 360 }
        return 0
    }

    static func qualityTier(of stream: HGStream?) -> String {
        let rank = resolutionRank(stream)
        switch rank {
        case 2000...: return "4k"
        case 1400..<2000: return "2k"
        case 1000..<1400: return "1080p"
        case 700..<1000: return "720p"
        case 460..<700: return "480p"
        case 1..<460: return "\(rank)p"
        default:
            let q = (stream?.quality ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return q.isEmpty ? "default" : q
        }
    }

    private static func codecTokens(_ raw: String) -> [String] {
        raw.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Pre-load check: containers and codecs AVFoundation cannot decode cleanly on iOS go straight to MPVKit in `.auto`.
    static func streamRequiresMPV(_ stream: HGStream?, container: MediaContainer) -> Bool {
        if container == .ffmpeg || container == .dash { return true }
        guard let stream else { return false }
        if let rawCodec = stream.codec?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawCodec.isEmpty {
            let tokens = codecTokens(rawCodec)
            let exactVideo: Set<String> = ["vp8", "vp9", "vp09", "vc1", "wvc1", "theora", "h263", "rv40", "rmvb"]
            let prefixVideo = ["wmv", "mpeg1", "mpeg2", "xvid", "divx"]
            if rawCodec.contains("vc-1")
                || tokens.contains(where: { tok in exactVideo.contains(tok) || prefixVideo.contains(where: { tok.hasPrefix($0) }) }) {
                return true
            }
            if rawCodec.contains("dvhe.07") || rawCodec.contains("dvh1.07")
                || (rawCodec.contains("dolby") && rawCodec.contains("7"))
                || (rawCodec.contains("dv") && rawCodec.contains("p7")) {
                return true
            }
            if rawCodec == "av1" || rawCodec.contains("av01") {
                if container == .hls || !VTIsHardwareDecodeSupported(0x61763031) { return true }
            }
            if isHighResolution4K(stream), (rawCodec.contains("hdr10+") || rawCodec.contains("dovi") || rawCodec.contains("dolby")) {
                return true
            }
        }
        if let rawAudio = stream.audio?.codec?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawAudio.isEmpty {
            let tokens = codecTokens(rawAudio)
            let exactAudio: Set<String> = ["dts", "dca", "truehd", "mlp", "vorbis", "ape"]
            if tokens.contains(where: { tok in exactAudio.contains(tok) || tok.hasPrefix("dts") || tok.hasPrefix("wma") }) {
                return true
            }
        }
        return false
    }

    private static func memoryKey(sourceKey: String, host: String, stream: HGStream?) -> String? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !h.isEmpty || !sourceKey.isEmpty else { return nil }
        return "\(sourceKey)|\(h)|\(qualityTier(of: stream))"
    }

    /// Remembers that AVPlayer failed to decode this source+host+quality tier during the current session
    /// so subsequent episodes skip straight to MPVKit instead of double-loading on AVPlayer first.
    static func rememberAVPlayerDecoderFailure(sourceKey: String, host: String, stream: HGStream?) {
        guard let key = memoryKey(sourceKey: sourceKey, host: host, stream: stream) else { return }
        memoryLock.lock()
        avDecoderFailedKeys.insert(key)
        memoryLock.unlock()
    }

    static func shouldPreferMPVFromMemory(sourceKey: String, host: String, stream: HGStream?) -> Bool {
        guard let key = memoryKey(sourceKey: sourceKey, host: host, stream: stream) else { return false }
        memoryLock.lock()
        let hit = avDecoderFailedKeys.contains(key)
        memoryLock.unlock()
        return hit
    }

    static func resetDecoderMemory() {
        memoryLock.lock()
        avDecoderFailedKeys.removeAll()
        memoryLock.unlock()
    }

    /// Cores to try for this media, in order (never empty).
    /// Locked modes (`.avplayer` / `.mpv`) strictly stay on the chosen core and never cross-switch.
    static func order(
        _ container: MediaContainer,
        preferred: PlayerEngineKind = PlayerEngineSettings.preferred,
        stream: HGStream? = nil,
        preferMPV: Bool = false
    ) -> [PlayerEngineKind] {
        switch preferred {
        case .avplayer:
            return [.avplayer]
        case .mpv:
            return [.mpv]
        case .auto:
            if preferMPV || streamRequiresMPV(stream, container: container) {
                return [.mpv, .avplayer]
            }
            return [.avplayer, .mpv]
        }
    }
}

/// One audio / subtitle track, engine-neutral (Aether `TrackInfo` or an `AVMediaSelectionOption`).
struct MediaTrack: Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    var language: String? = nil

    /// "中文 · AAC 2.0" style title from the pieces an engine knows.
    static func title(name: String, language: String?, codec: String?, channels: Int, index: Int) -> String {
        var parts: [String] = []
        let code = language?.lowercased() ?? ""
        let lang = ["", "und", "unk", "mis", "zxx", "mul"].contains(code) ? nil : Locale.current.localizedString(forLanguageCode: code)
        // Demuxer placeholder names ("UND (aac)", "eng (ac3)") add nothing over language + codec.
        let synthesized = name.range(of: #"^[A-Za-z]{2,3} \([^)]*\)$"#, options: .regularExpression) != nil
        let name = synthesized ? "" : name
        if !name.isEmpty { parts.append(name) } else if let lang { parts.append(lang) } else { parts.append("轨道 \(index + 1)") }
        if let lang, !name.isEmpty, !name.contains(lang) { parts.append(lang) }
        if let codec, !codec.isEmpty { parts.append(codec.uppercased() + (channels > 0 ? " " + PlayerTech.channelLabel(channels) : "")) }
        return parts.isEmpty ? "轨道 \(index + 1)" : parts.joined(separator: " · ")
    }
}

/// The playback core behind `PlaybackCoordinator`. Both implementations are main-actor and drive one
/// video surface each; the coordinator mounts the active engine's surface and polls it on its tick.
@MainActor protocol PlayerEngine: AnyObject {
    var kind: PlayerEngineKind { get }
    /// Called after `load` returned when the item fails later (never for a superseded load).
    var onFailed: ((Error?) -> Void)? { get set }
    var onEnded: (() -> Void)? { get set }
    /// Called when the engine seamlessly auto-advances to the pre-queued next episode (passes the episode index).
    var onSeamlessAdvance: ((Int) -> Void)? { get set }
    /// Explicit transport requests from native or software PiP controls.
    var onPlaybackRequested: ((Bool) -> Void)? { get set }
    var surface: UIView { get }

    /// Whether this engine can take the source at all.
    func supports(_ src: PlaybackCoordinator.Source) -> Bool
    /// Mount the source paused at `start`. Throws when it cannot be opened (the coordinator falls back).
    func load(_ src: PlaybackCoordinator.Source, stream: HGStream?, start: Double?, title: String) async throws
    /// Pre-queues the next episode for gapless transition without interrupting current playback.
    @discardableResult func enqueueNext(_ src: PlaybackCoordinator.Source, stream: HGStream?, index: Int, title: String) -> Bool
    /// Removes any pre-queued next episode without interrupting current playback.
    func clearQueuedNext()
    /// Advances immediately to the pre-queued next episode (used when user manually swipes to an already-queued `i+1`).
    @discardableResult func advanceToQueuedNext(expectedIndex: Int) -> Bool
    func play(rate: Double)
    func pause()
    func setRate(_ rate: Double)
    func seek(to seconds: Double) async
    /// Cancel the in-flight seek (latest-wins supersede past 60 s); completion resumes the seek.
    func cancelInFlightSeek()
    /// Drop the current item (engine switch / leaving the player).
    func stop()

    var currentTime: Double { get }
    var duration: Double { get }
    var bufferedUntil: Double { get }
    var presentationSize: CGSize { get }
    /// True once the current item has actually started rendering/advancing playback (not merely parsed duration/metadata).
    var hasRenderedFrame: Bool { get }
    /// True when a video source opened and began advancing audio, yet dropped or lacks a decodable video track (e.g. HEVC in MPEG-TS HLS on AVPlayer).
    var droppedVideoTrack: Bool { get }
    /// False when an active inline video playback session loses its rendered surface / video track mid-playback (black screen with audio running).
    var isVideoSurfaceHealthy: Bool { get }
    /// Attempts a seamless in-place video surface/output recovery (re-attaching AVPlayerLayer or rebuilding MPV VO) without reloading the episode.
    func recoverVideoSurface()
    var isWaiting: Bool { get }
    var isSeeking: Bool { get }
    var isPaused: Bool { get }
    var muted: Bool { get set }
    var maxRate: Double { get }
    var fill: Bool { get set }

    var audioTracks: [MediaTrack] { get }
    var selectedAudio: Int? { get }
    var subtitleTracks: [MediaTrack] { get }
    var selectedSubtitle: Int? { get }
    func selectAudio(_ id: Int)
    func selectSubtitle(_ id: Int?)
    /// Cue text the host draws (nil when nothing is selected or the platform renders the subtitles).
    var subtitleText: String? { get }

    func tech(stream: HGStream?) async -> PlayerTech
    /// The AVPlayer playing right now, if any (Now Playing session).
    var avPlayer: AVPlayer? { get }
    /// PiP controller for the current picture route; `pipIdentity` changes when it must be rebuilt.
    var pipIdentity: ObjectIdentifier? { get }
    func makePiPController() -> AVPictureInPictureController?
    func setPiPActive(_ active: Bool)
    /// Short route note for the tech strip ("Aether · loopback").
    var routeLabel: String { get }
    /// Audio-only background playback mode (detach video layer / disable video track while backgrounded, #123).
    func setBackgroundAudioOnly(_ enabled: Bool)
}

extension PlayerEngine {
    var onSeamlessAdvance: ((Int) -> Void)? {
        get { nil }
        set {}
    }
    @discardableResult func enqueueNext(_ src: PlaybackCoordinator.Source, stream: HGStream?, index: Int, title: String) -> Bool { false }
    func clearQueuedNext() {}
    @discardableResult func advanceToQueuedNext(expectedIndex: Int) -> Bool { false }
    var hasRenderedFrame: Bool { !isWaiting && !isPaused && presentationSize.width > 0 }
    var droppedVideoTrack: Bool { false }
    var isVideoSurfaceHealthy: Bool { true }
    var isSeeking: Bool { false }
    func recoverVideoSurface() {}
    func cancelInFlightSeek() {}
    func setBackgroundAudioOnly(_ enabled: Bool) {}
}
