#if os(iOS)
import dnssd
import Foundation
import Network
import Observation
import UIKit

/// The phone's side of playing on a TV: finds and pairs with TVs, sends them what Play would have
/// opened here, and is their remote. The debrid accounts, the history and the search for the next
/// episode all stay on the phone; a TV gets one checked link at a time (see `CastLink`).
@MainActor
@Observable
final class CastCenter {
    /// A TV with Reel open on this network.
    struct Found: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
    }

    enum Phase { case off, connecting, connected, lost }

    /// A video this phone sent: enough to renew its link, so it's kept on the phone in case the app closes.
    struct Casting: Codable, Equatable {
        let id: String
        let target: PlaybackTarget
        let source: StreamSource
        var url: URL
        var isCloud = false
        var alternates: [StreamSource] = []

        func session(at: Double?) -> PlayerSession {
            PlayerSession(target: target, url: url, source: source, startAt: at, alternates: alternates, isLocal: isCloud, isCloud: isCloud)
        }
    }

    private struct Saved: Codable {
        var tv: String?
        var current: Casting?
        var next: Casting?
        /// Whose library each video sent belongs to, by video.
        var owners: [String: String] = [:]
        /// When the TV was last used.
        var usedAt = Date.distantPast
    }

    private(set) var pairedTVs: [CastPeer] = []
    private(set) var found: [Found] = []
    /// The TV everything plays on, until you go back to this phone.
    private(set) var tv: CastPeer?
    private(set) var phase = Phase.off
    /// What went wrong with the connection, for the list of TVs.
    private(set) var problem: String?
    /// The TV waiting for its code to be typed here.
    private(set) var pairingWith: Found?
    /// The TV being set up for turning on, once it shows its second code.
    private(set) var wakingSetUp: CastPeer?
    /// The code was typed and is being checked.
    private(set) var checkingCode = false
    /// The TV is being turned on.
    private(set) var isWaking = false
    /// What is on its way to the TV: its link is being fetched and checked.
    private(set) var sending: PlaybackTarget?
    /// What the TV plays for this phone.
    private(set) var current: Casting?
    /// The TV's last word on how it's going.
    private(set) var state = CastState() { didSet { stateAt = .now } }
    private(set) var stateAt = ContinuousClock.now
    /// The episode after this one, once known.
    private(set) var upcoming: Episode?

    /// iOS doesn't let Reel look around the Wi-Fi.
    private(set) var networkDenied = false
    /// The remote, over whatever screen is open.
    var showingRemote = false

    @ObservationIgnored private let playback: PlaybackCenter
    @ObservationIgnored private let library: Library
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let scrobble: @MainActor (Trakt.ScrobbleAction, PlaybackTarget, Double, Double) -> Void
    @ObservationIgnored private let pairings: CastPairings
    @ObservationIgnored private let remote = TVRemote()
    @ObservationIgnored private let finder = CastFinder()
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let writer: SnapshotWriter
    @ObservationIgnored private var saved: Saved {
        didSet { let value = saved; writer.schedule(after: 0.5) { try? JSONEncoder().encode(value) } }
    }

    @ObservationIgnored private var channel: CastChannel?
    @ObservationIgnored private var linkTask: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var nextTask: Task<Void, Never>?
    @ObservationIgnored private var wakingTask: Task<Void, Never>?
    @ObservationIgnored private var typedCode: AsyncStream<String>.Continuation?
    @ObservationIgnored private var typedWakeCode: AsyncStream<String>.Continuation?
    /// Sent, or to be sent once connected, and not yet confirmed by the TV: whatever it says about anything else is old news.
    @ObservationIgnored private var unanswered: CastPlay?
    @ObservationIgnored private var preparedAhead = false
    @ObservationIgnored private var triedNext = false
    @ObservationIgnored private var hasPlayed = false
    @ObservationIgnored private var lastAction: Trakt.ScrobbleAction?
    @ObservationIgnored private var lastCommit = Date()
    @ObservationIgnored private var leftAt: Date?
    @ObservationIgnored private var isLooking = false

    private static let maxTries = 20
    private static let silence: Double = 20
    /// Seconds into an episode before the next one's link is fetched.
    private static let nextAfter: Double = 60
    private static let staleAfter: TimeInterval = 3600

    init(playback: PlaybackCenter, library: Library, settings: AppSettings, pairings: CastPairings? = nil, file: URL = JSONFile.url("cast.json"),
         scrobble: @escaping @MainActor (Trakt.ScrobbleAction, PlaybackTarget, Double, Double) -> Void = { _, _, _, _ in }) {
        let pairings = pairings ?? CastPairings()
        self.playback = playback
        self.library = library
        self.settings = settings
        self.pairings = pairings
        self.scrobble = scrobble
        self.file = file
        writer = SnapshotWriter(url: file)
        let saved = JSONFile.read(Saved.self, from: file) ?? Saved()
        self.saved = saved
        pairedTVs = pairings.peers
        // A video this phone sent may still be on: the TV is asked when the app comes back.
        tv = pairings.peer(saved.tv)
        current = tv == nil ? nil : saved.current
        playback.playElsewhere = { [weak self] in self?.take($0) ?? false }
        finder.onChange = { [weak self] in self?.found = $0 }
        finder.onDenied = { [weak self] in self?.networkDenied = $0 }
    }

    var isOn: Bool { tv != nil }
    var isPlaying: Bool { current != nil && state.isActive }

    /// Where the TV is now: its last word, carried forward while it plays.
    func position(at now: ContinuousClock.Instant = .now) -> Double {
        let moved = state.status == "playing" ? max(0, (now - stateAt) / .seconds(1)) * state.rate : 0
        return state.duration > 0 ? min(state.at + moved, state.duration) : state.at + moved
    }

    /// Not used for an hour: Play goes back to this phone unless the TV still has something of ours on.
    private var isStale: Bool { Date().timeIntervalSince(saved.usedAt) > Self.staleAfter }

    private func publishPairings() { pairedTVs = pairings.peers }

    // MARK: Choosing a TV

    /// The list is on screen: look for TVs.
    func look() { isLooking = true; finder.start() }
    func stopLooking() { isLooking = false; if tv == nil || channel != nil { finder.stop() } }

    func choose(_ peer: CastPeer) {
        if tv?.id == peer.id, phase == .connected || phase == .connecting { return }
        if tv?.id != peer.id { finishCurrent(); state = CastState() }
        tv = peer
        saved.tv = peer.id
        saved.usedAt = Date()
        connect(peer, wake: true)
    }

    /// Back in the foreground: pick the TV up again, with whatever it kept for this phone.
    func resume() {
        guard let peer = tv else { return }
        // A connection from before a stay in the background is usually dead without knowing it.
        let away = leftAt.map { Date().timeIntervalSince($0) } ?? 0
        leftAt = nil
        if away < 8, channel != nil || (linkTask != nil && phase == .connecting) { return }
        if isStale && current == nil { leave(); return }
        connect(peer, wake: false)
    }

    /// About to go to the background, where iOS soon pauses the app: send the next episode's link
    /// now, so the TV can carry on without it.
    func goingAway() {
        leftAt = Date()
        library.commitLive()
        guard isPlaying, !state.nextReady else { return }
        let done = BackgroundTime.begin("Next episode for the TV")
        prepareNext()
        let task = nextTask
        Task { await task?.value; try? await Task.sleep(nanoseconds: 500_000_000); done() }
    }

    /// Stop using the TV. With `playHere`, what it was playing carries on on this phone.
    func leave(playHere: Bool = false) {
        let back = playHere && isPlaying ? current?.session(at: position() > 5 ? position() : nil) : nil
        if isPlaying { command("stop") }
        finishCurrent()
        disconnect()
        tv = nil
        saved.tv = nil
        finder.stop()
        if let back { playback.session = back }
    }

    /// Unpairs: the TV forgets this phone too, if it's on.
    func forget(_ peer: CastPeer) {
        if tv?.id == peer.id {
            hangUp(CastMessage(t: "bye", what: "forget"))
            leave()
        }
        pairings.remove(peer.id)
        publishPairings()
    }

    private func hangUp(_ last: CastMessage = CastMessage(t: "bye")) {
        guard let channel else { return }
        self.channel = nil
        channel.send(last)
        (channel.wire as? CastSocket)?.finish()
    }

    private func disconnect() {
        linkTask?.cancel()
        linkTask = nil
        sendTask?.cancel()
        nextTask?.cancel()
        unanswered = nil
        sending = nil
        hangUp()
        phase = .off
    }

    /// With `wake`, a TV that doesn't answer is turned on first, if it was set up for that.
    private func connect(_ peer: CastPeer, wake: Bool) {
        linkTask?.cancel()
        channel?.wire.close()
        channel = nil
        problem = nil
        phase = .connecting
        finder.start()
        linkTask = Task { [weak self] in await self?.keepConnected(to: peer, wake: wake) }
    }

    private func keepConnected(to peer: CastPeer, wake: Bool) async {
        var tries = 0
        var mayWake = wake
        while !Task.isCancelled {
            do {
                guard let known = pairings.peer(peer.id), let key = pairings.key(peer.id) else { throw CastError.refused("unknown") }
                let socket = CastSocket(to: try endpoint(of: known))
                do {
                    try await socket.open(within: 5)
                    let greeting = try await CastHandshake.greet(socket, phoneID: pairings.myID, phoneName: "", pairKey: key)
                    guard greeting.tvID == peer.id else { throw CastError.noAnswer(peer.name) }
                    try await adopt(greeting.channel, socket: socket, id: peer.id)
                } catch {
                    socket.close()
                    throw error
                }
                tries = 0
                await listen(to: channel)
            } catch let error as CastError where error.why != .closed && error.why != .unreachable {
                guard !Task.isCancelled else { return }
                if error.why == .unknownPhone { pairings.remove(peer.id); publishPairings() }
                fail(error.message)
                return
            } catch {
                tries += 1
            }
            guard !Task.isCancelled else { return }
            if mayWake, let known = pairings.peer(peer.id), let pinned = known.remote {
                mayWake = false
                await turnOn(known, pinned: pinned)
                continue
            }
            phase = .lost
            if tries >= Self.maxTries { fail(problem ?? CastError.noAnswer(peer.name).message); return }
            try? await Task.sleep(nanoseconds: UInt64(min(5, 0.5 * Double(1 + tries)) * 1_000_000_000))
        }
    }

    private func endpoint(of peer: CastPeer) throws -> NWEndpoint {
        if let here = found.first(where: { $0.id == peer.id }) { return here.endpoint }
        guard let host = peer.host, let port = UInt16(exactly: peer.port).flatMap(NWEndpoint.Port.init(rawValue:)) else { throw CastError.noAnswer(peer.name) }
        return .hostPort(host: NWEndpoint.Host(host), port: port)
    }

    /// The TV's first sealed message opens only if it has the pairing key, so nothing is said before that.
    private func adopt(_ channel: CastChannel, socket: CastSocket, id: String) async throws {
        let ready = try await channel.receive(within: CastHandshake.helloSeconds)
        guard ready.t == "ready" else { throw CastError.protocolError }
        try Task.checkCancellation()
        channel.trust()
        channel.send(CastMessage(t: "hi", version: AppConfig.version))
        if let place = socket.place {
            pairings.update(id) { peer in
                peer.host = place.host
                peer.port = Int(place.port)
                if let name = ready.name { peer.name = CastCenter.clean(name) }
            }
            publishPairings()
            tv = pairings.peer(id) ?? tv
        }
        self.channel = channel
        phase = .connected
        problem = nil
        if !isLooking { finder.stop() }
        if let unanswered { channel.send(CastMessage(t: "play", play: unanswered)) }
    }

    /// Reads what the TV says until the connection ends, and lets it know this phone is there.
    private func listen(to channel: CastChannel?) async {
        guard let channel else { return }
        let pings = Task {
            while !Task.isCancelled {
                channel.send(CastMessage(t: "ping"))
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        defer { pings.cancel() }
        while let message = try? await channel.receive(within: Self.silence) {
            guard self.channel === channel else { return }
            handle(message)
        }
        channel.wire.close()
        if self.channel === channel { self.channel = nil }
    }

    private func fail(_ message: String) {
        if isStale { leave(); return }
        phase = .lost
        problem = message
        sending = nil
        // Something was meant to play there: say why it doesn't, wherever you are in the app.
        if unanswered != nil { playback.errorMessage = message; finishCurrent() }
        if pairings.peer(tv?.id) == nil { tv = nil; phase = .off; saved.tv = nil; finishCurrent() }
    }

    static func clean(_ name: String) -> String {
        let plain = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).trimmingCharacters(in: .whitespaces)
        return plain.isEmpty ? "TV" : String(plain.prefix(40))
    }

    // MARK: Turning the TV on

    private func turnOn(_ peer: CastPeer, pinned: String) async {
        guard let host = peer.host else { return }
        isWaking = true
        defer { isWaking = false }
        do {
            try await remote.open(host: host, pinned: pinned)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            AppLog.record("Turn on \(peer.name)", error)
            problem = (error as? CastError).flatMap { $0.why == .closed ? nil : $0.message }
                ?? String(format: "%@ couldn't be turned on from here. Turn it on and open Reel there.".localized, peer.name)
        }
    }

    /// Asks the TV's own remote service to pair, which shows a second code; `submitWakeCode` takes it.
    func setUpWaking(_ peer: CastPeer) {
        cancelWakingSetUp()
        problem = nil
        let (codes, typed) = AsyncStream<String>.makeStream()
        typedWakeCode = typed
        wakingTask = Task { [weak self, remote] in
            var pairing: TVRemote.Pairing?
            do {
                guard let host = peer.host else { throw CastError.noAnswer(peer.name) }
                let started = try await remote.begin(host: host, phoneName: UIDevice.current.name)
                pairing = started
                try Task.checkCancellation()
                self?.wakingSetUp = peer
                var code: String?
                for await text in codes { code = text; break }
                guard let code else { throw CancellationError() }
                self?.checkingCode = true
                let pinned = try await remote.finish(started, code: code)
                guard let self else { return }
                self.pairings.update(peer.id) { $0.remote = pinned }
                self.publishPairings()
                if self.tv?.id == peer.id { self.tv = self.pairings.peer(peer.id) }
            } catch {
                pairing?.cancel()
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                AppLog.record("Set up turning on \(peer.name)", error)
                self?.problem = (error as? CastError).flatMap { $0.why == .closed || $0.why == .unreachable ? nil : $0.message }
                    ?? String(format: "%@ doesn't let phones turn it on. You can still open Reel there yourself.".localized, peer.name)
            }
            self?.typedWakeCode = nil
            self?.wakingSetUp = nil
            self?.checkingCode = false
        }
    }

    func submitWakeCode(_ code: String) { typedWakeCode?.yield(code) }

    func cancelWakingSetUp() {
        guard let typed = typedWakeCode else { return }
        typed.finish()
        wakingTask?.cancel()
        typedWakeCode = nil
        wakingSetUp = nil
        checkingCode = false
    }

    // MARK: Pairing

    /// Asks a TV to pair. It shows a code, which `submit` takes.
    func pair(_ with: Found) {
        endPairing()
        problem = nil
        let (codes, typed) = AsyncStream<String>.makeStream()
        typedCode = typed
        linkTask?.cancel()
        hangUp()
        linkTask = Task { [weak self] in
            guard let self else { return }
            let socket = CastSocket(to: with.endpoint)
            do {
                try await socket.open(within: 5)
                let greeting = try await CastHandshake.greet(socket, phoneID: self.pairings.myID, phoneName: UIDevice.current.name, pairKey: nil)
                try Task.checkCancellation()
                self.pairingWith = with
                var code: String?
                for await text in codes { code = text; break }
                guard let code else { throw CancellationError() }
                self.checkingCode = true
                let key = try await CastHandshake.prove(greeting.channel, code: code)
                guard try await greeting.channel.receive(within: CastHandshake.helloSeconds).t == "paired" else { throw CastError.protocolError }
                try Task.checkCancellation()
                let peer = CastPeer(id: greeting.tvID, name: Self.clean(greeting.tvName))
                self.pairings.add(peer, key: key)
                self.publishPairings()
                self.finishCurrent()
                self.state = CastState()
                self.tv = peer
                self.saved.tv = peer.id
                self.saved.usedAt = Date()
                // The same connection carries on, now that both sides know each other.
                try await self.adopt(greeting.channel, socket: socket, id: peer.id)
                self.endPairing()
                await self.listen(to: self.channel)
                guard !Task.isCancelled, let tv = self.tv else { return }
                self.connect(tv, wake: false)
            } catch {
                socket.close()
                guard !Task.isCancelled else { return }
                self.endPairing()
                self.problem = (error as? CastError)?.message ?? CastError.noAnswer(with.name).message
                self.phase = self.tv == nil ? .off : .lost
            }
        }
    }

    func submit(_ code: String) { typedCode?.yield(code) }

    func cancelPairing() {
        guard typedCode != nil else { return }
        linkTask?.cancel()
        linkTask = nil
        endPairing()
        // The TV that was in use before is picked up again.
        if let tv { connect(tv, wake: false) }
    }

    private func endPairing() {
        typedCode?.finish()
        typedCode = nil
        pairingWith = nil
        checkingCode = false
    }

    // MARK: Sending

    /// Play, while a TV is chosen: it goes there.
    private func take(_ session: PlayerSession) -> Bool {
        guard let tv else { return false }
        if session.isLocal && !session.isCloud {
            playback.listNotice = String(format: "The copy saved on this phone can't play on %@. Pick a release to stream there.".localized, tv.name)
            playback.chooseSource(for: session.target)
            return true
        }
        send(session)
        return true
    }

    /// From the player here to the TV, at the same place.
    func moveToTV(_ session: PlayerSession, at: Double) {
        let moved = PlayerSession(target: session.target, url: session.url, source: session.source, startAt: at > 5 ? at : session.startAt,
                                  alternates: session.alternates, isLocal: session.isLocal, isCloud: session.isCloud)
        playback.closeForTV { [weak self] in _ = self?.take(moved) }
    }

    private func send(_ session: PlayerSession) {
        sendTask?.cancel()
        sending = session.target
        problem = nil
        saved.usedAt = Date()
        sendTask = Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await CastLink.forTV(session.url, source: session.source, settings: self.settings)
                try Task.checkCancellation()
                let casting = Casting(id: UUID().uuidString, target: session.target, source: session.source, url: url, isCloud: session.isCloud, alternates: session.alternates)
                self.finishCurrent()
                self.begin(casting)
                let play = self.play(casting, at: session.startAt ?? 0)
                self.state = CastState(status: "loading", id: play.id, title: casting.target.displayTitle, at: play.at)
                self.unanswered = play
                if let channel = self.channel { channel.send(CastMessage(t: "play", play: play)) }
                else if self.linkTask == nil || self.phase == .lost, let tv = self.tv { self.connect(tv, wake: true) }
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.record("Send \(session.target.displayTitle)", error)
                let reason = PlaybackError.describe(error)
                if session.isCloud || HTTP.isOffline(error) { self.playback.errorMessage = reason }
                else { self.playback.passOver(session, reason: reason, settings: self.settings) }
            }
            self.sending = nil
        }
    }

    private func play(_ casting: Casting, at: Double) -> CastPlay {
        let target = casting.target
        let choice = ViewingPreferences.choice(for: target.item.id)
        // A subtitle track picked for this series before wins over the rules for anime.
        let anime = library.isAnimeTitle(target.item) && choice?.subtitleLanguage == nil
        let tracks = PlaybackPlan.tracks(for: target, settings: settings, library: library)
        return CastPlay(id: casting.id, target: target.forTV(secrets: CastLink.secrets(settings)), url: casting.url.absoluteString,
                        quality: casting.source.quality, release: casting.source.release, size: casting.source.size,
                        fileBytes: casting.source.sizeBytes > 0 ? casting.source.sizeBytes : nil, at: at, audio: tracks.audio, subtitles: tracks.subtitles,
                        rate: Double(choice?.rate ?? 1), anime: anime, animeAudio: anime ? settings.animeAudio.rawValue : nil, autoNext: settings.autoPlayNext)
    }

    private func begin(_ casting: Casting) {
        current = casting
        var kept = saved
        kept.current = casting
        kept.next = nil
        if kept.owners.count > 100 { kept.owners.removeAll() }
        kept.owners[casting.target.videoID] = ProfileStore.currentKeySuffix
        saved = kept
        preparedAhead = false
        triedNext = false
        hasPlayed = false
        lastAction = nil
        upcoming = nil
        nextTask?.cancel()
        nextTask = nil
        guard !casting.isCloud, casting.target.episode != nil else { return }
        nextTask = Task { [weak self] in
            guard let self else { return }
            let next = await PlaybackPlan.nextEpisode(after: casting.target, settings: self.settings, library: self.library)
            guard !Task.isCancelled, self.current?.id == casting.id else { return }
            self.nextTask = nil
            self.upcoming = next
            guard let next else { self.channel?.send(CastMessage(t: "nonext", id: casting.id, what: "last")); return }
            self.playback.prefetch(PlaybackTarget(item: casting.target.item, episode: next), settings: self.settings, library: self.library,
                                   immediately: true, prepare: false)
        }
    }

    /// Finds, checks and sends the next episode's link, well before it's needed.
    private func prepareNext(asked: Bool = false) {
        guard let casting = current, nextTask == nil || asked else { return }
        nextTask?.cancel()
        triedNext = true
        nextTask = Task { [weak self] in
            guard let self else { return }
            do {
                var episode = self.upcoming
                if episode == nil { episode = await PlaybackPlan.nextEpisode(after: casting.target, settings: self.settings, library: self.library) }
                guard !Task.isCancelled, self.current?.id == casting.id else { return }
                self.upcoming = episode
                if let episode, !casting.isCloud {
                    let target = PlaybackTarget(item: casting.target.item, episode: episode)
                    let settings = self.settings
                    let ready = try await self.playback.readyNext(target, after: casting.session(at: nil), settings: settings, library: self.library) { url, source in
                        try await CastLink.forTV(url, source: source, settings: settings)
                    }
                    guard !Task.isCancelled, self.current?.id == casting.id else { return }
                    if let ready {
                        let next = Casting(id: UUID().uuidString, target: target, source: ready.source, url: ready.url, alternates: ready.alternates)
                        self.saved.next = next
                        self.saved.owners[target.videoID] = ProfileStore.currentKeySuffix
                        self.channel?.send(CastMessage(t: "next", id: casting.id, play: self.play(next, at: 0)))
                    } else if asked {
                        self.noNext(casting, "notready", "The next episode has no release that's ready to play. Pick one on your phone.".localized)
                    }
                } else {
                    self.noNext(casting, "last")
                }
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.record("Next for the TV", error)
                if asked { self.noNext(casting, "notready", PlaybackError.describe(error)) }
            }
            self.nextTask = nil
        }
    }

    private func noNext(_ casting: Casting, _ what: String, _ why: String? = nil) {
        channel?.send(CastMessage(t: "nonext", id: casting.id, what: what, why: why))
    }

    // MARK: What the TV says

    private func handle(_ message: CastMessage) {
        switch message.t {
        case "state": if let state = message.state { update(state) }
        case "seen": collect(message.seen ?? [])
        case "need":
            if message.what == "next", message.id == current?.id { prepareNext(asked: true) }
            if message.what == "link", let id = message.id { renew(id) }
        case "bye" where message.what == "forget":
            if let tv { pairings.remove(tv.id); publishPairings() }
            channel?.wire.close()
            channel = nil
            linkTask?.cancel()
            fail(CastError.refused("unknown").message)
        default: break
        }
    }

    private func update(_ new: CastState) {
        if let asked = unanswered {
            guard new.id == asked.id else { return }
            unanswered = nil
        }
        // The TV moved on to the episode this phone had sent ahead.
        if new.mine, let next = saved.next, new.id == next.id, current?.id != next.id {
            if let ended = current { markWatched(ended) }
            begin(next)
        }
        guard let casting = current, new.mine, new.id == casting.id else {
            // Another phone took over, or the TV was closed and opened: nothing of ours is on.
            if sending == nil { finishCurrent() }
            state = new
            if isStale && sending == nil { leave() }
            return
        }
        state = new
        if Date().timeIntervalSince(saved.usedAt) > 60 { saved.usedAt = Date() }
        if new.status == "playing" && !hasPlayed {
            hasPlayed = true
            playback.playerStarted(casting.session(at: nil))
        }
        record(casting, new)
        switch new.status {
        case "failed" where !hasPlayed:
            let at = new.at > 5 ? new.at : nil
            let reason = new.error ?? "The TV couldn't play that release.".localized
            let session = casting.session(at: at)
            forgetCurrent()
            if casting.isCloud { playback.errorMessage = reason }
            else if !playback.playerFailed(session, reason: reason, position: at, settings: settings) {
                playback.passOver(PlayerSession(target: session.target, url: session.url, source: session.source, startAt: at), reason: reason, settings: settings)
            }
        case "ended", "stopped": finishCurrent()
        case "playing":
            if !triedNext && new.at > Self.nextAfter { prepareNext() }
            // As in the player here: with nothing ready, the next episode is fetched ahead from halfway.
            if !preparedAhead, let upcoming, !new.nextReady, new.duration > 0, new.at / new.duration >= 0.5 {
                preparedAhead = true
                playback.prepareAhead(PlaybackTarget(item: casting.target.item, episode: upcoming), settings: settings, library: library)
                prepareNext()
            }
        default: break
        }
    }

    private func record(_ casting: Casting, _ state: CastState) {
        guard !casting.isCloud, state.duration > 0 else { return }
        if state.at > 0 { library.record(casting.target, position: state.at, duration: state.duration, live: true) }
        let action: Trakt.ScrobbleAction? = state.status == "playing" ? .start : state.status == "paused" ? .pause : nil
        if let action, action != lastAction { lastAction = action; tellTrakt(action, casting, state.at, state.duration) }
        if Date().timeIntervalSince(lastCommit) >= 60 { lastCommit = Date(); library.commitLive() }
    }

    private func tellTrakt(_ action: Trakt.ScrobbleAction, _ casting: Casting, _ at: Double, _ duration: Double) {
        guard !casting.isCloud, duration > 0, settings.animeToTrakt || !library.isAnimeTitle(casting.target.item) else { return }
        scrobble(action, casting.target, at, duration)
    }

    private func markWatched(_ casting: Casting) {
        let duration = state.duration
        guard !casting.isCloud, duration > 0 else { return }
        library.record(casting.target, position: duration, duration: duration, live: true)
        if lastAction != nil { tellTrakt(.stop, casting, duration, duration) }
        lastAction = nil
        library.commitLive()
    }

    /// What the phone sent is over, on the TV or for this phone.
    private func finishCurrent() {
        guard let casting = current else { return }
        if lastAction != nil { tellTrakt(.stop, casting, state.at, state.duration) }
        forgetCurrent()
        library.commitLive()
    }

    private func forgetCurrent() {
        lastAction = nil
        nextTask?.cancel()
        nextTask = nil
        current = nil
        upcoming = nil
        unanswered = nil
        saved.current = nil
        saved.next = nil
    }

    /// Where videos got to while this phone was away. A position newer than the phone's own counts;
    /// one that belongs to another profile stays on the TV until that profile is back.
    private func collect(_ seen: [CastSeen]) {
        let profile = ProfileStore.currentKeySuffix
        let mine = seen.filter { (saved.owners[$0.id] ?? profile) == profile }
        for item in mine where !item.id.hasPrefix("cloud:") {
            // The phone knows the title in full; the TV had only what it needed to show.
            let known = library.progress(for: item.target)
            let target = [current?.target, saved.next?.target, known?.target].compactMap { $0 }.first { $0.videoID == item.id } ?? item.target
            if let known, !known.isUpNext, known.updatedAt.timeIntervalSince1970 >= item.seenAt { continue }
            library.record(target, position: item.at, duration: item.duration, live: true)
            let playingNow = state.isActive && current?.target.videoID == item.id
            if !playingNow, item.duration > 0, item.at / item.duration >= Library.finishedFraction,
               settings.animeToTrakt || !library.isAnimeTitle(target.item) {
                scrobble(.stop, target, item.at, item.duration)
            }
        }
        guard !mine.isEmpty else { return }
        library.commitLive()
        channel?.send(CastMessage(t: "got", got: mine.map(\.id)))
    }

    /// The TV's link stopped working: the same release again, checked again.
    private func renew(_ id: String) {
        guard let casting = [current, saved.next].compactMap({ $0 }).first(where: { $0.id == id }) else {
            channel?.send(CastMessage(t: "nolink", id: id))
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let fresh = try await self.playback.reconnect(casting.session(at: nil), settings: self.settings)
                let url = try await CastLink.forTV(fresh, source: casting.source, settings: self.settings)
                if self.current?.id == id { self.current?.url = url; self.saved.current = self.current }
                self.channel?.send(CastMessage(t: "link", id: id, url: url.absoluteString))
            } catch {
                AppLog.record("Link for the TV", error)
                self.channel?.send(CastMessage(t: "nolink", id: id, why: PlaybackError.describe(error)))
            }
        }
    }

    // MARK: The remote

    private func command(_ what: String, value: Double? = nil, track: String? = nil) {
        guard let current else { return }
        channel?.send(CastMessage(t: "do", id: current.id, what: what, value: value, track: track))
    }

    /// Shows a change at once; the TV's next word settles it.
    private func show(_ change: (inout CastState) -> Void) {
        var new = state
        new.at = position()
        change(&new)
        state = new
    }

    func togglePlay() {
        let playing = state.status == "playing" || state.status == "buffering"
        command(playing ? "pause" : "play")
        show { $0.status = playing ? "paused" : "playing" }
    }

    func seek(to seconds: Double) {
        let at = state.duration > 0 ? min(max(0, seconds), state.duration) : max(0, seconds)
        command("seek", value: at)
        show { $0.at = at }
    }

    func skip(_ seconds: Double) { seek(to: position() + seconds) }

    func stop() {
        command("stop")
        finishCurrent()
        state = CastState()
    }

    func changeRate(_ rate: Float) {
        command("rate", value: Double(rate))
        remember { $0.rate = rate }
        show { $0.rate = Double(rate) }
    }

    func selectAudio(_ track: CastTrack) {
        command("audio", track: track.id)
        if let language = track.language { remember { $0.audioLanguage = Languages.codes(for: language).first ?? language } }
        show { $0.audioOn = track.id }
    }

    func selectSubtitles(_ track: CastTrack?) {
        command("subtitles", track: track?.id)
        if track == nil { remember { $0.subtitleLanguage = "" } }
        else if let language = track?.language { remember { $0.subtitleLanguage = Languages.codes(for: language).first ?? language } }
        show { $0.subtitleOn = track?.id }
    }

    /// The next episode now: the TV has it already, or this phone finds it as Up Next would.
    func playNext() {
        guard let casting = current else { return }
        if state.nextReady { command("next"); return }
        guard let upcoming else { return }
        markWatched(casting)
        playback.playNext(PlaybackTarget(item: casting.target.item, episode: upcoming), after: casting.session(at: nil), settings: settings, library: library)
    }

    /// What you pick here is remembered for the title, as it is in the player.
    private func remember(_ change: (inout ViewingChoice) -> Void) {
        guard let current, !current.isCloud else { return }
        var choice = ViewingPreferences.choice(for: current.target.item.id) ?? ViewingChoice()
        change(&choice)
        choice.updatedAt = Date()
        ViewingPreferences.store(choice, for: current.target.item.id)
    }

    #if DEBUG
    /// The remote with something on, for the screenshots.
    func showSample(_ target: PlaybackTarget) {
        tv = CastPeer(id: "sample-tv", name: "Living Room TV")
        pairedTVs = [CastPeer(id: "sample-tv", name: "Living Room TV"), CastPeer(id: "other-tv", name: "Bedroom TV", remote: "x")]
        phase = .connected
        if let url = URL(string: "https://example.com/video.mkv") {
            current = Casting(id: "sample", target: target, source: StreamSource(
                id: "tour", addon: "Sample addon", addonHost: nil, quality: "1080p", tags: [], release: "Sample stream", file: nil, size: nil, sizeBytes: 0,
                seeders: nil, provider: nil, languages: nil, debridTag: nil, cached: true, url: nil, infoHash: nil, fileIndex: nil, bingeGroup: nil), url: url)
        }
        state = CastState(status: "paused", id: "sample", title: target.displayTitle, at: 1240, duration: 3480,
                          audio: [CastTrack(id: "1", label: "English · Dolby Digital Plus · 5.1", language: "en")],
                          subtitles: [CastTrack(id: "2", label: "English · SRT", language: "en")], audioOn: "1", nextReady: true)
    }
    #endif
}

/// Looks for TVs with Reel open on the Wi-Fi. The first search is what makes iOS ask for the local network.
@MainActor
final class CastFinder {
    var onChange: (([CastCenter.Found]) -> Void)?
    var onDenied: ((Bool) -> Void)?
    private var browser: NWBrowser?

    func start() {
        guard browser == nil, !MockServer.isActive else { return }
        onChange?([])
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_reel._tcp", domain: nil), using: NWParameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(Self.found).sorted { $0.name < $1.name }
            MainActor.assumeIsolated { self?.publish(found) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            // What iOS answers when Local Network is off for Reel.
            var denied = false
            if case let .waiting(.dns(code)) = state { denied = code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) }
            MainActor.assumeIsolated { self?.onDenied?(denied) }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private func publish(_ found: [CastCenter.Found]) {
        guard browser != nil else { return }
        var seen = Set<String>()
        onChange?(found.filter { seen.insert($0.id).inserted })
    }

    nonisolated private static func found(_ result: NWBrowser.Result) -> CastCenter.Found? {
        guard case let .service(name, _, _, _) = result.endpoint, case let .bonjour(record) = result.metadata,
              let id = record["id"], (8...64).contains(id.count) else { return nil }
        return CastCenter.Found(id: id, name: String(name.prefix(60)), endpoint: result.endpoint)
    }
}
#endif
