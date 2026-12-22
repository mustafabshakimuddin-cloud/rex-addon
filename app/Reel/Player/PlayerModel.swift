import Observation
import AVFoundation
import CoreGraphics
import AVKit
import Combine
import MediaPlayer
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import AetherEngine
#if os(iOS)
import Network
#endif

/// One AetherEngine for the app's lifetime, as its author requires: hosts call `load(url:)` for each
/// title against the same engine instead of rebuilding the audio session and display criteria.
@MainActor
enum EngineHost {
    static let engine: AetherEngine? = {
        guard let engine = try? AetherEngine() else { return nil }
        // We draw our own transport, so the engine publishes the lock-screen / Control Center card
        // and answers its play, pause and skip commands. Read at host creation: set before load().
        engine.ownsVideoNowPlayingSession = true
        engine.ownsVideoNowPlayingCommands = true
        engine.retainsVideoPipelineWhenBackgrounded = retainsPausedVideoInBackground
        return engine
    }()

    /// The player that last started a title on the engine. A player closing after another took
    /// over (a session replaced while its window was open) leaves the engine to the new one.
    static var owner: ObjectIdentifier?

    /// iPhone and iPad keep a paused video whole when the app goes to the background. The engine's
    /// default releases it 15 s after the app leaves, so any longer app switch came back to a
    /// reload that reopened the stream and sought back to the paused frame. Kept, the return is
    /// the same frame, and Play just plays. If the system did invalidate something meanwhile, the
    /// stream recovers on its own: the engine reopens a dropped connection at the same byte, a
    /// loopback port iOS took back is found on return and only then is the video reopened
    /// (`checkKeptVideoAfterBackground`), and a stream that fails after it played (an expired
    /// debrid link) is opened again from a fresh link by the player.
    ///
    /// The Apple TV keeps the release: its engine author measured multi-hour tvOS suspensions with
    /// a held decoder wedging the system's media server until a reboot. The Mac never suspends.
    static var retainsPausedVideoInBackground: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }
}

/// The position the scrubber shows, kept apart from PlayerModel: the engine's clock ticks ten
/// times a second, and only the scrubber and its time labels should redraw on a tick.
@MainActor
@Observable
final class PlaybackTime {
    fileprivate(set) var currentTime: Double = 0
    /// Published in whole-second steps: the buffered bar is a few points wide per minute of film.
    fileprivate(set) var buffered: Double = 0
}

/// The subtitle cues on screen now. The engine republishes its whole cue list on every subtitle
/// drain tick (twice a second) and the source clock ten times a second; this turns both into one
/// publication each time the visible set actually changes, which is a few times a minute.
@MainActor
@Observable
final class SubtitleFeed {
    private(set) var visible: [SubtitleCue] = []
    private var cues: [SubtitleCue] = []
    private var now: Double = 0
    /// Positive shows subtitles later, negative earlier.
    private(set) var delay: Double = 0

    fileprivate func update(delay: Double) {
        self.delay = delay
        refresh()
    }

    fileprivate func update(cues: [SubtitleCue]) {
        self.cues = cues
        refresh()
    }

    fileprivate func update(time: Double) {
        now = time
        refresh()
    }

    private func refresh() {
        let at = now - delay
        let next = cues.isEmpty ? [] : cues.filter { at >= $0.startTime && at <= $0.endTime }
        guard next.count != visible.count
            || zip(next, visible).contains(where: { $0.id != $1.id || $0.startTime != $1.startTime || $0.endTime != $1.endTime })
        else { return }
        visible = next
    }
}

/// Mirrors the engine's published state for the player UI and drives a playback session.
@MainActor
@Observable
final class PlayerModel {
    let engine: AetherEngine?

    private(set) var state: PlaybackState = .idle
    private(set) var phase: PlaybackPhase = .idle
    private(set) var duration: Double = 0
    let time = PlaybackTime()
    let subtitles = SubtitleFeed()
    /// ASS/SSA tracks drawn by libass, when styled subtitles are on.
    let styled = StyledSubtitles()
    /// Width over height of the picture, for the styled subtitle layer.
    private(set) var videoAspect: Double?
    @ObservationIgnored private var wantsStyledSubtitles = false
    @ObservationIgnored private var lastCues: [SubtitleCue] = []
    var currentTime: Double { time.currentTime }
    private(set) var audioTracks: [TrackInfo] = []
    private(set) var subtitleTracks: [TrackInfo] = []
    private(set) var activeAudio: Int?
    private(set) var activeSubtitle: Int?
    private(set) var videoFormat: VideoFormat = .sdr
    /// Fake HDR for this title: offered when the display shows HDR, on from Settings' default, and
    /// switched from the player for this title only (a new title starts from the default again),
    /// instantly once the title plays through its route.
    private(set) var fakeHDROffered = false
    private(set) var fakeHDROn = false
    /// What the conversion is doing, from the engine; nil until a converted frame is shown.
    private(set) var fakeHDRStatus: SDRToHDRStatus?
    @ObservationIgnored private var fakeHDROptions: SDRToHDROptions?
    @ObservationIgnored private var fakeHDRReload: Task<Void, Never>?
    private(set) var hasFirstFrame = false
    private(set) var errorMessage: String?
    private(set) var rate: Float = 1
    private(set) var chapters: [ChapterInfo] = []
    private(set) var subtitleDelay: Double = 0
    private(set) var onlineSubtitles: [OnlineSubtitles.Result] = []
    private(set) var searchingSubtitles = false
    /// Raised each time the engine reports a rebuffer, for the source memory.
    private(set) var stallCount = 0
    var fillsScreen = false {
        didSet { engine?.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect }
    }
    /// When playback pauses by itself: after a set time, or at the end of this episode.
    var sleepTimer: SleepTimer? {
        didSet { sleepFired = false }
    }
    /// The length picked for the running timer, so the menu shows it picked when it opens again.
    var sleepMinutes: Int?
    /// Raised when the sleep timer paused playback.
    private(set) var sleepFired = false
    /// Being held for double speed.
    private(set) var boosted = false
    /// Whether night mode and the dialogue lift are reaching the speakers.
    private(set) var shapingState: AudioShapingState = .off

    enum SleepTimer: Equatable {
        case at(Date)
        case endOfEpisode

        var title: String {
            switch self {
            case let .at(date): return "Pauses at \(date.formatted(date: .omitted, time: .shortened))"
            case .endOfEpisode: return "Pauses at the end"
            }
        }
    }

    let pip = PictureInPicture()
    @ObservationIgnored private var bag = Set<AnyCancellable>()
    private var started = false
    /// Set once the player is closed: work still on its way (a reconnect, a subtitle lookup, the
    /// lock screen picture) then leaves the shared engine, and the next title on it, alone.
    @ObservationIgnored private var stopped = false
    private var restoring = false
    /// Play pressed while the video was being reopened: it plays once it's back.
    @ObservationIgnored private var playAfterRestore = false
    /// Up Next marked this one finished: nothing saved after that (the close) moves it back.
    @ObservationIgnored private var progressLocked = false
    private var lastSaved: Double = -100
    private var onProgress: ((Double, Double) -> Void)?
    private var loadOptions = LoadOptions()

    /// How far ahead the engine loads, in its ~4 s segments: about 10 minutes, kept on the device's
    /// storage. The engine's own default is 10 (~40 s), which a large, high-bitrate file drains in
    /// a brief slowdown of the debrid service or the network, so playback paused to refill in short,
    /// frequent bursts. The engine stops at its safe share of free storage whatever this asks.
    nonisolated static let forwardBufferSegments = 150
    private var rateBeforeBoost: Float = 1

    init() {
        engine = EngineHost.engine
        guard let engine else {
            errorMessage = "The video engine couldn't start on this device."
            return
        }
        // Every assignment to a @Published property redraws the whole player, glass and all, even
        // when the value is the one it already held, so nothing reaches it unchanged.
        engine.$state.removeDuplicates().sinkOnMain { [weak self] value in self?.handle(state: value) }.store(in: &bag)
        engine.$playbackPhase.removeDuplicates().sinkOnMain { [weak self] in self?.phase = $0 }.store(in: &bag)
        engine.$duration.removeDuplicates().sinkOnMain { [weak self] in self?.duration = $0 }.store(in: &bag)
        engine.$audioTracks.removeDuplicates().sinkOnMain { [weak self] in self?.audioTracks = $0 }.store(in: &bag)
        engine.$subtitleTracks.removeDuplicates().sinkOnMain { [weak self] in self?.subtitleTracks = $0; self?.updateStyledTrack() }.store(in: &bag)
        engine.$activeAudioTrackIndex.removeDuplicates().sinkOnMain { [weak self] in self?.activeAudio = $0 }.store(in: &bag)
        engine.$activeSubtitleTrackIndex.removeDuplicates().sinkOnMain { [weak self] in self?.activeSubtitle = $0; self?.updateStyledTrack() }.store(in: &bag)
        engine.$videoFormat.removeDuplicates().sinkOnMain { [weak self] in self?.videoFormat = $0 }.store(in: &bag)
        engine.$activeSDRToHDR.removeDuplicates().sinkOnMain { [weak self] in self?.fakeHDRStatus = $0 }.store(in: &bag)
        engine.$hasFirstFrameReadyForDisplay.removeDuplicates().sinkOnMain { [weak self] in
            self?.hasFirstFrame = $0
            if $0 { self?.watchForFonts() }
        }.store(in: &bag)
        engine.$sourceVideoWidth.removeDuplicates().sinkOnMain { [weak self] _ in self?.updateVideoAspect() }.store(in: &bag)
        engine.$sourceVideoHeight.removeDuplicates().sinkOnMain { [weak self] _ in self?.updateVideoAspect() }.store(in: &bag)
        engine.$mediaChapters.removeDuplicates().sinkOnMain { [weak self] in self?.chapters = $0 }.store(in: &bag)
        engine.$audioShapingState.removeDuplicates().sinkOnMain { [weak self] in self?.shapingState = $0 }.store(in: &bag)
        engine.$playbackPhase.removeDuplicates().sinkOnMain { [weak self] phase in
            guard let self, self.hasFirstFrame, case .rebuffering = phase else { return }
            self.stallCount += 1
        }.store(in: &bag)
        // Cues and the source clock go to the subtitle feed only, never to the player.
        engine.$subtitleCues.sinkOnMain { [weak self] in self?.route(cues: $0) }.store(in: &bag)
        engine.clock.$sourceTime.removeDuplicates().sinkOnMain { [weak self] in
            guard let self else { return }
            self.subtitles.update(time: $0)
            self.styled.anchor(time: $0, playing: self.isPlaying)
        }.store(in: &bag)
        engine.clock.$bufferedPosition
            .map { $0.isFinite ? $0.rounded(.down) : 0 }
            .removeDuplicates()
            .sinkOnMain { [weak self] in self?.time.buffered = $0 }.store(in: &bag)
        engine.clock.$currentTime.removeDuplicates().sinkOnMain { [weak self] value in
            guard let self else { return }
            self.time.currentTime = value
            self.saveProgress(force: false)
            self.checkSleepTimer()
        }.store(in: &bag)
        // A new AVPlayer (every load and reroute) means a new layer to build PiP around.
        engine.$currentAVPlayer.sinkOnMain { [weak self] _ in
            guard let self, let engine = self.engine else { return }
            self.pip.attach(layer: engine.nativePlayerLayer, engine: engine)
        }.store(in: &bag)
    }

    func start(url: URL, title: String, subtitle: String?, startAt: Double?,
               audioLanguages: [String], subtitleLanguages: [String], artwork: URL? = nil,
               localSubtitles: [URL] = [], audioShaping: AudioShaping = AudioShaping(),
               hdr: HDRDisplay.Options = HDRDisplay.Options(), styledSubtitles: Bool = false,
               autoplay: Bool = true,
               onProgress: @escaping (Double, Double) -> Void) {
        guard !started, !stopped, let engine else { return }
        started = true
        EngineHost.owner = ObjectIdentifier(self)
        self.onProgress = onProgress
        engine.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect

        var options = LoadOptions()
        options.forwardBufferSegments = Self.forwardBufferSegments
        options.preferredAudioLanguages = audioLanguages
        options.preferredSubtitleLanguages = subtitleLanguages
        options.audioShaping = audioShaping
        options.videoProcessing = hdr.videoProcessing
        options.panelPresentsDolbyVision = hdr.presentsDolbyVision
        fakeHDROptions = hdr.fakeHDR
        fakeHDROffered = hdr.fakeHDR != nil
        fakeHDROn = fakeHDROffered && hdr.fakeHDROn
        options.sdrToHDR = fakeHDROn ? hdr.fakeHDR : nil
        // ASS/SSA tracks arrive as raw event lines for libass; every other kind is unchanged.
        options.preserveASSMarkup = styledSubtitles
        // A player reopened after iOS ended Reel comes back paused on the frame it was left on.
        options.autoplay = autoplay
        wantsStyledSubtitles = styledSubtitles
        loadOptions = options
        // Only the first mount stays paused; a reload for an expired link plays as it always has.
        loadOptions.autoplay = true
        var info: [String: Any] = [MPMediaItemPropertyTitle: title]
        if let subtitle { info[MPMediaItemPropertyArtist] = subtitle }
        engine.setNowPlayingInfo(info)
        // The lock screen and Control Center show the title's picture once it has loaded.
        if let artwork {
            let base = info
            Task {
                guard let image = await ImageLoader.shared.image(for: artwork, maxPixelSize: 600), !stopped else { return }
                var withArtwork = base
                withArtwork[MPMediaItemPropertyArtwork] = Self.artwork(image)
                engine.setNowPlayingInfo(withArtwork)
            }
        }

        Task {
            // We mount the engine's layer ourselves rather than AVPlayerViewController, so we
            // activate the session the engine declared (category .playback, multichannel).
            #if !os(macOS)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif
            do {
                _ = try await engine.load(url: url, startPosition: startAt, options: options)
                guard !stopped else { return }
                for file in localSubtitles {
                    let language = file.deletingPathExtension().pathExtension
                    let name = "\(Languages.name(for: language)) · Saved"
                    _ = engine.addExternalSubtitleTrack(ExternalSubtitleTrack(url: file, name: name, language: language))
                }
            } catch is CancellationError {
                // A newer load replaced this one; not a failure.
            } catch {
                if !stopped { errorMessage = Self.message(for: error) }
            }
        }
    }

    /// The lock screen's picture. MediaPlayer asks for it on its own queue, so the closure must
    /// not belong to the main actor, as one written inside `start` would; under Swift 6 that
    /// stopped the app as soon as the picture loaded.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    /// Opens a fresh address for the same file at the same place, after a link expired.
    func reload(url: URL, at position: Double?) {
        // A fresh link that arrives after the player closed must not start the video again.
        guard let engine, !stopped else { return }
        errorMessage = nil
        let at = position.flatMap { $0 > 1 ? $0 : nil }
        Task {
            do {
                _ = try await engine.load(url: url, startPosition: at, options: loadOptions)
            } catch is CancellationError {
            } catch {
                if !stopped { errorMessage = Self.message(for: error) }
            }
        }
    }

    // MARK: Sleep timer

    private func checkSleepTimer() {
        guard case let .at(date)? = sleepTimer, !sleepFired, Date() >= date else { return }
        sleepFired = true
        sleepTimer = nil
        if isPlaying { engine?.togglePlayPause() }
        sleepFired = true
    }

    /// The end-of-episode timer: playback stops instead of going on to the next one.
    var stopsAtEnd: Bool { sleepTimer == .endOfEpisode }

    // MARK: Hold for speed

    func beginBoost() {
        guard !boosted, isPlaying else { return }
        rateBeforeBoost = rate
        boosted = true
        setRate(2)
    }

    func endBoost() {
        guard boosted else { return }
        boosted = false
        setRate(rateBeforeBoost)
    }

    /// Up Next: this title counts as finished, and the close that follows doesn't move it back.
    func markWatched() {
        guard duration > 0 else { return }
        onProgress?(duration, duration)
        progressLocked = true
    }

    /// The rate chosen in the menu, not the 2× of holding for speed.
    var chosenRate: Float { boosted ? rateBeforeBoost : rate }

    func stop() {
        guard !stopped else { return }
        saveProgress(force: true)
        stopped = true
        fakeHDRReload?.cancel()
        fakeHDRReload = nil
        // The engine is shared: what it publishes from now on is the next title's.
        bag.removeAll()
        styled.deactivate()
        guard EngineHost.owner == nil || EngineHost.owner == ObjectIdentifier(self) else { return }
        EngineHost.owner = nil
        pip.stop()
        engine?.stop()
    }

    // MARK: Transport

    var isPlaying: Bool { state == .playing }
    var isBusy: Bool {
        switch phase {
        case .loading, .seeking, .rebuffering, .stalled: return true
        default: return !hasFirstFrame && errorMessage == nil
        }
    }

    func togglePlay() {
        guard let engine, !stopped else { return }
        // Pressed while the video is being reopened: it plays as soon as it's back.
        if restoring {
            playAfterRestore = true
            return
        }
        // Play after the stream was released in the background reopens it playing.
        if engine.needsForegroundVideoRestore {
            restore(playing: true)
            return
        }
        engine.togglePlayPause()
    }

    // MARK: Background

    /// When the engine did release the video in the background (always on the Apple TV; on iPhone
    /// and iPad only in the cases it still must, see `EngineHost.retainsPausedVideoInBackground`),
    /// it leaves reopening it to the app. Without this the player came back to a spinner over a
    /// stream that no longer existed. Called when the scene becomes active again; a kept session
    /// has nothing to restore and is left alone.
    func restoreAfterBackground() {
        guard engine?.needsForegroundVideoRestore == true else { return }
        restore(playing: false)
    }

    #if os(iOS)
    /// A kept paused video plays through the engine's loopback server on this device, and iOS can
    /// take a suspended app's listening sockets back. Reel's engine fork (7.70) doesn't bind the port
    /// again after a suspension, so Play would only find a dead address. On return from the
    /// background the port is knocked on (a bare connection, no request); only if nothing answers
    /// is the video reopened where it was, paused, as before. A live port costs nothing.
    func checkKeptVideoAfterBackground() {
        // Playing or in Picture in Picture, the app wasn't suspended, so the port is still there.
        guard let engine, !stopped, !restoring, !engine.needsForegroundVideoRestore, hasFirstFrame, !isPlaying, !pip.isActive,
              let url = (engine.currentAVPlayerItem?.asset as? AVURLAsset)?.url,
              let host = url.host, ["127.0.0.1", "localhost", "::1"].contains(host),
              let port = url.port.flatMap({ UInt16(exactly: $0) }) else { return }
        Task {
            guard await Self.listens(host: host, port: port) == false else { return }
            // The same item is still mounted, still paused, so a reload is still what's wanted.
            guard !stopped, !isPlaying, !engine.needsForegroundVideoRestore,
                  (engine.currentAVPlayerItem?.asset as? AVURLAsset)?.url == url else { return }
            restore(playing: false)
        }
    }

    /// Whether something accepts a connection on the port: true, false when it's refused, nil when
    /// the answer doesn't come within two seconds (left alone then).
    nonisolated static func listens(host: String, port: UInt16) async -> Bool? {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp)
        let queue = DispatchQueue(label: "reel.loopback-knock")
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            let once = KnockOnce(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.finish(true); connection.cancel()
                case .failed, .waiting: once.finish(false); connection.cancel()
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2) { once.finish(nil); connection.cancel() }
        }
    }

    private final class KnockOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool?, Never>?
        init(_ continuation: CheckedContinuation<Bool?, Never>) { self.continuation = continuation }
        func finish(_ value: Bool?) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
    #endif

    private func restore(playing: Bool) {
        guard let engine, !restoring, !stopped else { return }
        restoring = true
        playAfterRestore = false
        Task {
            defer { restoring = false }
            do {
                // The one rebuild where `autoplay` is applied: there is no transport left to keep,
                // so the app decides. It was paused when the app left, so it comes back paused,
                // on the same frame, unless Play was what brought it back.
                try await engine.reloadAtCurrentPosition { $0.autoplay = playing }
                guard !stopped else { return }
                if playAfterRestore, !playing, engine.state != .playing { engine.togglePlayPause() }
            } catch is CancellationError {
            } catch {
                if !stopped { errorMessage = Self.message(for: error) }
            }
            playAfterRestore = false
        }
    }


    func seek(to seconds: Double) {
        guard let engine, duration > 0 else { return }
        let target = min(max(0, seconds), max(0, duration - 1))
        time.currentTime = target
        Task { await engine.seek(to: target) }
    }

    func skip(_ seconds: Double) { seek(to: currentTime + seconds) }

    func setRate(_ value: Float) {
        guard let engine else { return }
        let clamped = min(value, engine.maxSupportedRate)
        engine.setRate(clamped)
        rate = clamped
    }

    func selectAudio(_ track: TrackInfo) { engine?.selectAudioTrack(index: track.id) }

    /// Night mode, the dialogue lift and the loudness lift, applied to the running session (the
    /// engine rebuilds at the playhead, about a third of a second) and to any reload after.
    func setAudioShaping(_ shaping: AudioShaping) {
        loadOptions.audioShaping = shaping
        engine?.setAudioShaping(shaping)
    }

    // MARK: Fake HDR

    /// Whether the switch applies to what's playing: an SDR title. The engine reports SDR titles as
    /// SDR while it converts them, so the switch stays put after it's turned on.
    var fakeHDRApplies: Bool { fakeHDROffered && videoFormat == .sdr }

    /// Turns fake HDR on or off for this title only; the next title goes back to Settings' default.
    /// Once the title plays through Fake HDR's route, the switch is instant on the playing picture (a
    /// short fade, no reload), so on and off can be compared directly. A title that started with it
    /// off has to be reopened at the playhead once, the first time it's turned on.
    func setFakeHDR(_ on: Bool) {
        guard let engine, !stopped, var options = fakeHDROptions, on != fakeHDROn else { return }
        fakeHDROn = on
        if engine.setSDRToHDREnabled(on) {
            loadOptions.sdrToHDR?.enabled = on
            return
        }
        // Not on the route. Turning it off: a reload opening the route may still be on its way;
        // it finds the switch off when it lands, and later reloads open with it off.
        guard on else {
            loadOptions.sdrToHDR?.enabled = false
            return
        }
        options.enabled = true
        reloadFakeHDR(options, engine: engine)
    }

    /// The Mac: the player's window moved to a screen with another peak. Only a peak from the screen
    /// itself, not one set in Settings, comes here. The curve is set when the title opens, so a title
    /// on the route reopens at the playhead with the new peak.
    func updateFakeHDRPeak(_ nits: Double) {
        guard let engine, var options = fakeHDROptions, nits > 0,
              abs(nits - options.displayPeakNits) / options.displayPeakNits > 0.1 else { return }
        options.displayPeakNits = nits
        fakeHDROptions = options
        guard engine.sdrToHDRArmed else { return }
        options.enabled = fakeHDROn
        reloadFakeHDR(options, engine: engine)
    }

    private func reloadFakeHDR(_ options: SDRToHDROptions, engine: AetherEngine) {
        loadOptions.sdrToHDR = options
        guard started, !stopped else { return }
        fakeHDRReload?.cancel()
        fakeHDRReload = Task {
            do {
                try await engine.reloadAtCurrentPosition { $0.sdrToHDR = options }
                guard !stopped else { return }
                // Switched off while the route opened: back to SDR on the picture now playing.
                if options.enabled, !fakeHDROn {
                    _ = engine.setSDRToHDREnabled(false)
                    loadOptions.sdrToHDR?.enabled = false
                }
            } catch is CancellationError {
            } catch {
                guard !stopped else { return }
                // Nothing converted is playing, so the switch says so.
                fakeHDROn = false
                loadOptions.sdrToHDR?.enabled = false
                errorMessage = Self.message(for: error)
            }
        }
    }

    // MARK: Subtitles

    func setSubtitleDelay(_ seconds: Double) {
        let value = (seconds * 4).rounded() / 4
        subtitleDelay = value
        subtitles.update(delay: value)
        styled.delay = value
        engine?.setSoftwareSubtitleDelay(value)
    }

    /// Looks the title up on OpenSubtitles. With `autoAdd`, the first result in a preferred
    /// language becomes a track, which the engine then selects by the same language preference.
    func searchOnlineSubtitles(kind: MediaKind, videoID: String, filename: String?, size: Double?, autoAdd languages: [String] = []) {
        guard !searchingSubtitles, !stopped else { return }
        searchingSubtitles = true
        Task {
            defer { searchingSubtitles = false }
            let results = (try? await OnlineSubtitles.search(kind: kind, videoID: videoID, filename: filename, size: size)) ?? []
            guard !stopped else { return }
            onlineSubtitles = results
            guard !languages.isEmpty else { return }
            let hasOwn = subtitleTracks.contains { track in
                guard let language = track.language?.lowercased() else { return false }
                return languages.contains(language)
            }
            if !hasOwn, let pick = results.first(where: { languages.contains($0.language) }) {
                addOnlineSubtitle(pick, select: false)
            }
        }
    }

    func addOnlineSubtitle(_ result: OnlineSubtitles.Result, name: String? = nil, select: Bool = true) {
        guard let engine, !stopped else { return }
        let name = name ?? "\(Languages.name(for: result.language)) · OpenSubtitles"
        if let existing = subtitleTracks.first(where: { $0.isExternal && $0.name == name }) {
            if select { engine.selectSubtitleTrack(index: existing.id) }
            return
        }
        let info = engine.addExternalSubtitleTrack(ExternalSubtitleTrack(url: result.url, name: name, language: result.language))
        if select { engine.selectSubtitleTrack(index: info.id) }
    }

    // MARK: Previews

    func thumbnail(at seconds: Double) async -> CGImage? {
        await engine?.scrubThumbnail(atSeconds: seconds, maxWidth: 320)
    }

    func selectSubtitle(_ track: TrackInfo?) {
        guard let engine else { return }
        if let track { engine.selectSubtitleTrack(index: track.id) } else { engine.clearSubtitle() }
    }


    // MARK: Styled subtitles

    /// Cues go to libass while it draws the track; otherwise to the plain overlay, with any raw
    /// ASS lines turned back into text so markup never shows.
    private func route(cues: [SubtitleCue]) {
        lastCues = cues
        if styled.isActive {
            styled.add(cues)
            subtitles.update(cues: [])
        } else if wantsStyledSubtitles {
            subtitles.update(cues: cues.map(Self.plainCue))
        } else {
            subtitles.update(cues: cues)
        }
    }

    private static func plainCue(_ cue: SubtitleCue) -> SubtitleCue {
        guard case let .text(text) = cue.body, ASSText.isRawEvent(text) else { return cue }
        return SubtitleCue(id: cue.id, startTime: cue.startTime, endTime: cue.endTime, body: .text(ASSText.plain(text)), placement: cue.placement)
    }

    /// Styled drawing follows the selected track: an ASS or SSA track with its styles header.
    private func updateStyledTrack() {
        guard wantsStyledSubtitles, let engine, let id = activeSubtitle,
              let track = subtitleTracks.first(where: { $0.id == id }),
              ["ass", "ssa"].contains(track.codec.lowercased()),
              let header = track.assHeader ?? (track.isExternal ? engine.sidecarASSHeader : nil), !header.isEmpty else {
            if styled.isActive { styled.deactivate(); route(cues: lastCues) }
            return
        }
        guard styled.trackID != id else { return }
        styled.delay = subtitleDelay
        styled.activate(trackID: id, header: header, fonts: engine.fontAttachments)
        route(cues: lastCues)
    }

    /// The file's fonts are read after the first frame, on a second reader: look for them a few
    /// times, and redraw with them once they're in.
    private func watchForFonts() {
        guard wantsStyledSubtitles else { return }
        Task { [weak self] in
            for delay in [1.0, 3.0, 8.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !self.stopped, let engine = self.engine else { return }
                self.styled.refresh(fonts: engine.fontAttachments)
            }
        }
    }

    private func updateVideoAspect() {
        guard let engine, engine.sourceVideoWidth > 0, engine.sourceVideoHeight > 0 else { videoAspect = nil; return }
        let aspect = Double(engine.sourceVideoWidth) * engine.sourceVideoPixelAspectRatio / Double(engine.sourceVideoHeight)
        if videoAspect != aspect { videoAspect = aspect }
    }

    // MARK: State

    private func handle(state value: PlaybackState) {
        state = value
        switch value {
        case let .error(message):
            errorMessage = engine?.errorInfo.map { "\(message) (\($0.kind))" } ?? message
        case .ended:
            saveProgress(force: true)
        default:
            break
        }
    }

    private func saveProgress(force: Bool) {
        // Not before the first picture: until the opening seek lands the clock reads 0, and saving
        // that would wipe the place a resumed title was left at.
        guard !stopped, !progressLocked, hasFirstFrame, duration > 0, currentTime.isFinite else { return }
        if force || abs(currentTime - lastSaved) >= 10 {
            lastSaved = currentTime
            onProgress?(currentTime, duration)
        }
    }

    private static func message(for error: Error) -> String {
        let text = (error as NSError).localizedDescription
        return text.isEmpty ? "This stream couldn't be opened. Try another source." : text
    }
}

/// Picture in Picture around the engine's own AVPlayerLayer (the native route). The engine keeps
/// the pipeline alive in the background while `pictureInPictureActive` is set.
@MainActor
@Observable
final class PictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
    private(set) var isPossible = false
    private(set) var isActive = false
    private var controller: AVPictureInPictureController?
    @ObservationIgnored private weak var engine: AetherEngine?
    private var possibleObservation: AnyCancellable?

    func attach(layer: AVPlayerLayer?, engine: AetherEngine) {
        self.engine = engine
        guard let layer, AVPictureInPictureController.isPictureInPictureSupported() else {
            if isActive { markStopped() }
            controller = nil
            possibleObservation = nil
            isPossible = false
            return
        }
        if controller?.playerLayer === layer { return }
        // The controller being replaced won't report stopping once it's gone.
        if controller != nil, isActive { markStopped() }
        let pip = AVPictureInPictureController(playerLayer: layer)
        pip?.delegate = self
        #if os(iOS)
        pip?.canStartPictureInPictureAutomaticallyFromInline = true
        #endif
        controller = pip
        possibleObservation = pip?.publisher(for: \.isPictureInPicturePossible)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                guard let self, self.isPossible != value else { return }
                self.isPossible = value
            }
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() } else { controller.startPictureInPicture() }
    }

    /// Ends Picture in Picture with the player. The controller may be gone before it reports
    /// stopping, so the engine is told here, or it would keep the pipeline alive for the next title.
    func stop() {
        controller?.stopPictureInPicture()
        markStopped()
    }

    private func markStopped() {
        engine?.pictureInPictureActive = false
        if isActive { isActive = false }
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.engine?.pictureInPictureActive = true
            self.isActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.engine?.pictureInPictureActive = false
            self.isActive = false
        }
    }
}
