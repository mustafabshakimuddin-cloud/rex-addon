#if os(iOS)
import SwiftUI

/// Opens the list of TVs; filled in while one is in use.
struct CastButton: View {
    /// On its own over a page, rather than in a toolbar.
    var floats = true
    @Environment(CastCenter.self) private var cast
    @State private var showing = false

    var body: some View {
        Group {
            if floats { button.buttonStyle(.glass) } else { button }
        }
        .sheet(isPresented: $showing) { CastSheet() }
    }

    private var button: some View {
        Button { showing = true } label: { CastIcon(isOn: cast.isOn, framed: floats) }
            .accessibilityLabel("Play on a TV")
    }
}

struct CastIcon: View {
    let isOn: Bool
    var framed = true
    var body: some View {
        let icon = Image(systemName: isOn ? "play.tv.fill" : "play.tv").foregroundStyle(isOn ? Theme.accent : .white)
        if framed { icon.font(.headline).frame(width: 22, height: 22) } else { icon }
    }
}

/// The TVs to play on: the ones paired, new ones nearby, and the code to type.
struct CastSheet: View {
    /// Opened from the player: the sheet closes once the TV is there, and the video moves to it.
    var fromPlayer = false
    var moved: () -> Void = {}
    @Environment(CastCenter.self) private var cast
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var forgetting: CastPeer?

    var body: some View {
        NavigationStack {
            Group {
                if let pairing = cast.pairingWith {
                    CastCodeEntry(title: "Type the code on \(pairing.name)", letters: false) { cast.submit($0) } cancel: { cast.cancelPairing() }
                } else if let waking = cast.wakingSetUp {
                    CastCodeEntry(title: "Type the new code on \(waking.name)", letters: true) { cast.submitWakeCode($0) } cancel: { cast.cancelWakingSetUp() }
                } else {
                    list
                }
            }
            .navigationTitle("Play on")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { cast.look() }
        .onDisappear {
            cast.stopLooking()
            cast.cancelPairing()
            cast.cancelWakingSetUp()
            // Nothing moved: the player here carries on, and so does the next thing played.
            if fromPlayer, cast.phase != .connected { cast.leave() }
        }
        .onChange(of: cast.phase) { _, phase in
            if phase == .connected, fromPlayer { moved(); dismiss() }
        }
    }

    private var list: some View {
        Form {
            if let problem = cast.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            }
            Section {
                row(UIDevice.current.userInterfaceIdiom == .pad ? "This iPad".localized : "This iPhone".localized, symbol: "iphone", detail: nil, selected: !cast.isOn) {
                    cast.leave(playHere: true)
                    dismiss()
                }
                ForEach(cast.pairedTVs) { tv in paired(tv) }
            }
            Section {
                if cast.networkDenied {
                    Text("Reel can't look for TVs: iOS has Local Network turned off for it.").foregroundStyle(Theme.warning)
                    Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                } else if others.isEmpty {
                    HStack { Text("Looking for TVs…"); Spacer(); ProgressView() }
                }
                ForEach(others) { tv in
                    row(tv.name, symbol: "tv", detail: "Pair".localized, selected: false) { cast.pair(tv) }
                }
            } header: {
                Text("New TVs")
            } footer: {
                Text("Open Reel on an Android TV or Google TV on the same Wi-Fi and it shows here. You type a code from the TV once. Your debrid key stays on this phone: the TV only gets the link of the video it plays.")
            }
        }
        .alert("Forget \(forgetting?.name ?? "")?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
            Button("Forget", role: .destructive) { if let tv = forgetting { cast.forget(tv) }; forgetting = nil }
            Button("Cancel", role: .cancel) { forgetting = nil }
        } message: {
            Text("To play there again, you'd pair it again with a new code.")
        }
    }

    private var others: [CastCenter.Found] { cast.found.filter { tv in !cast.pairedTVs.contains { $0.id == tv.id } } }

    /// A TV this phone knows: play there, have it turned on from here, or forget it.
    @ViewBuilder private func paired(_ tv: CastPeer) -> some View {
        let mine = cast.tv?.id == tv.id
        row(tv.name, symbol: "tv", detail: status(tv).localized, selected: mine) {
            cast.choose(tv)
            if fromPlayer { if cast.phase == .connected { moved(); dismiss() } } else { dismiss() }
        }
        .swipeActions { Button("Forget", role: .destructive) { forgetting = tv } }
        .contextMenu { Button("Forget", systemImage: "trash", role: .destructive) { forgetting = tv } }
        // Only while the TV is on: it has to show a code.
        if tv.remote == nil, isHere(tv) || (mine && cast.phase == .connected) {
            Button("Let this phone turn it on") { cast.setUpWaking(tv) }
        }
    }

    private func isHere(_ tv: CastPeer) -> Bool { cast.found.contains { $0.id == tv.id } }

    private func status(_ tv: CastPeer) -> String {
        if cast.tv?.id == tv.id {
            if cast.isWaking { return "Turning on…" }
            if cast.phase == .connected { return "Connected" }
            if cast.phase == .connecting || (cast.phase == .lost && cast.problem == nil) { return "Connecting…" }
        }
        if isHere(tv) { return "Reel is open" }
        return tv.remote != nil ? "Off. Reel can turn it on." : "Open Reel on the TV first"
    }

    private func row(_ name: String, symbol: String, detail: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).frame(width: 26).foregroundStyle(selected ? Theme.accent : .white)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(.white)
                    if let detail { Text(detail).font(.caption).foregroundStyle(Theme.secondaryText) }
                }
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Six characters from the TV's screen, sent as soon as the last one is in.
private struct CastCodeEntry: View {
    let title: LocalizedStringKey
    let letters: Bool
    let submit: (String) -> Void
    let cancel: () -> Void
    @Environment(CastCenter.self) private var cast
    @State private var code = ""
    @FocusState private var focused: Bool

    init(title: LocalizedStringKey, letters: Bool, submit: @escaping (String) -> Void, cancel: @escaping () -> Void) {
        self.title = title
        self.letters = letters
        self.submit = submit
        self.cancel = cancel
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "tv").font(.system(size: 40)).foregroundStyle(Theme.accent)
            Text(title).font(.title2.weight(.bold)).multilineTextAlignment(.center)
            TextField("Code", text: $code)
                .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                .multilineTextAlignment(.center)
                .keyboardType(letters ? .asciiCapable : .numberPad)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .focused($focused)
                .disabled(cast.checkingCode)
                .padding(.vertical, 12)
                .frame(maxWidth: 280)
                .background(Theme.surface, in: .rect(cornerRadius: 18))
            if cast.checkingCode { ProgressView() } else { Button("Cancel", role: .cancel, action: cancel) }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .onAppear { focused = true }
        .onChange(of: code) { _, typed in
            let allowed = letters ? "0123456789ABCDEF" : "0123456789"
            let clean = String(typed.uppercased().filter { allowed.contains($0) }.prefix(6))
            if clean != typed { code = clean; return }
            if clean.count == 6 { submit(clean) }
        }
    }
}

extension View {
    /// What the TV plays, above the tabs, and the phone as its remote: over every screen.
    func castOverlays() -> some View { modifier(CastOverlays()) }
}

private struct CastOverlays: ViewModifier {
    @Environment(CastCenter.self) private var cast
    @Environment(PlaybackCenter.self) private var playback

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                // The word on a stream being prepared sits in the same place, and goes first.
                if let target = cast.current?.target ?? cast.sending, !cast.showingRemote, playback.preparing == nil {
                    CastBar(target: target)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 90)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay {
                if cast.showingRemote, let target = cast.current?.target ?? cast.sending {
                    CastRemoteView(target: target).transition(.move(edge: .bottom))
                }
            }
            .animation(.spring(duration: 0.35), value: cast.showingRemote)
            .animation(.spring(duration: 0.35), value: cast.current?.id)
            .onChange(of: cast.current == nil && cast.sending == nil) { _, nothing in if nothing { cast.showingRemote = false } }
    }
}

private extension CastCenter {
    var status: String {
        let name = tv?.name ?? "TV"
        func text(_ format: String) -> String { String(format: format.localized, name) }
        if isWaking { return text("Turning on %@…") }
        if sending != nil { return text("Sending to %@…") }
        // Given up for now: why, and what to do.
        if phase == .lost, let problem { return problem }
        if phase == .lost || phase == .connecting { return text("Reconnecting to %@…") }
        switch state.status {
        case "failed": return state.error ?? "Couldn't play".localized
        case "loading": return text("Opening on %@…")
        case "paused": return text("Paused on %@")
        default: return text("Playing on %@")
        }
    }

    var canControl: Bool { isPlaying && state.status != "loading" }
}

private struct CastBar: View {
    let target: PlaybackTarget
    @Environment(CastCenter.self) private var cast

    var body: some View {
        HStack(spacing: 12) {
            Button { cast.showingRemote = true } label: {
                HStack(spacing: 12) {
                    RemoteImage(url: target.episode?.thumbnail ?? target.item.background ?? target.item.poster, targetWidth: 70)
                        .frame(width: 64, height: 40)
                        .clipShape(.rect(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(target.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(cast.status).font(.caption).foregroundStyle(Theme.secondaryText).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if cast.canControl {
                Button { cast.togglePlay() } label: {
                    Image(systemName: cast.state.status == "paused" ? "play.fill" : "pause.fill").font(.title3).frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play or Pause")
            } else if cast.phase != .lost || cast.problem == nil {
                ProgressView().frame(width: 40, height: 40)
            }
        }
        .padding(10)
        .frame(maxWidth: 460)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
}

/// The phone as the TV's remote.
private struct CastRemoteView: View {
    let target: PlaybackTarget
    @Environment(CastCenter.self) private var cast
    @State private var dragging: Double?

    var body: some View {
        // A phone on its side, or half a screen, has no room for the picture as well.
        ViewThatFits(in: .vertical) {
            controls(picture: true)
            controls(picture: false)
            ScrollView { controls(picture: false) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Backdrop())
        .gesture(DragGesture(minimumDistance: 30).onEnded { if $0.translation.height > 90 { cast.showingRemote = false } })
    }

    private func controls(picture: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { cast.showingRemote = false } label: {
                    Image(systemName: "chevron.down").font(.headline).frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Close")
                Text(cast.status).font(.subheadline).foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: .infinity)
                CastButton()
            }
            Spacer(minLength: 12)
            if picture {
                // The picture fills a 16:9 box; on its own it would take whatever height is left.
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { RemoteImage(url: target.episode?.thumbnail ?? target.item.background ?? target.item.poster, targetWidth: 520) }
                    .clipShape(.rect(cornerRadius: 24))
                    .frame(maxWidth: 520)
                    .frame(minHeight: 120)
            }
            VStack(spacing: 4) {
                Text(target.item.name).font(.title2.weight(.bold)).lineLimit(2)
                if let episode = target.episode { Text(verbatim: "\(episode.code) · \(episode.title)").foregroundStyle(Theme.secondaryText).lineLimit(2) }
            }
            .multilineTextAlignment(.center)
            .padding(.top, 20)
            progress.padding(.top, 16)
            HStack(spacing: 30) {
                round("gobackward.10", "Back 10 Seconds", size: 56) { cast.skip(-10) }
                round(cast.state.status == "paused" ? "play.fill" : "pause.fill", "Play or Pause", size: 84) { cast.togglePlay() }
                round("goforward.10", "Ahead 10 Seconds", size: 56) { cast.skip(10) }
            }
            .disabled(!cast.canControl)
            .padding(.top, 14)
            options.padding(.top, 22)
            Spacer(minLength: 12)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
    }

    private var progress: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let duration = cast.state.duration
            let at = dragging ?? min(max(0, cast.position()), max(duration, 0))
            VStack(spacing: 4) {
                Slider(value: Binding(get: { at }, set: { dragging = $0 }), in: 0...max(duration, 1)) { editing in
                    if !editing, let to = dragging { cast.seek(to: to); dragging = nil }
                }
                .disabled(duration <= 0 || !cast.canControl)
                .accessibilityLabel("Position")
                HStack {
                    Text(verbatim: PlayerView.clock(at))
                    Spacer()
                    Text(verbatim: "-" + PlayerView.clock(duration - at))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.secondaryText)
            }
        }
        .frame(maxWidth: 520)
    }

    private var options: some View {
        HStack(spacing: 14) {
            Group {
                if !cast.state.audio.isEmpty {
                    menu("speaker.wave.2.fill", "Audio") {
                        ForEach(cast.state.audio) { track in choice(track.label, on: track.id == cast.state.audioOn) { cast.selectAudio(track) } }
                    }
                }
                if !cast.state.subtitles.isEmpty {
                    menu("captions.bubble.fill", "Subtitles") {
                        choice("Off".localized, on: cast.state.subtitleOn == nil) { cast.selectSubtitles(nil) }
                        ForEach(cast.state.subtitles) { track in choice(track.label, on: track.id == cast.state.subtitleOn) { cast.selectSubtitles(track) } }
                    }
                }
                menu("gauge.with.needle", "Speed") {
                    ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { rate in
                        choice(rate == 1 ? "Normal".localized : PlayerView.rateLabel(rate), on: abs(cast.state.rate - Double(rate)) < 0.01) { cast.changeRate(rate) }
                    }
                }
                if cast.state.nextReady || cast.upcoming != nil {
                    Button { cast.playNext() } label: { icon("forward.end.fill") }.buttonStyle(.glass).accessibilityLabel("Next Episode")
                }
            }
            .disabled(!cast.isPlaying)
            Button { cast.stop() } label: { icon("stop.fill") }.buttonStyle(.glass).accessibilityLabel("Stop")
        }
    }

    private func icon(_ name: String) -> some View { Image(systemName: name).font(.headline).frame(width: 24, height: 24) }

    private func menu<Items: View>(_ symbol: String, _ title: LocalizedStringKey, @ViewBuilder items: () -> Items) -> some View {
        Menu(content: items) { icon(symbol) }.buttonStyle(.glass).accessibilityLabel(title)
    }

    private func choice(_ label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { if on { Label(label, systemImage: "checkmark") } else { Text(label) } }
    }

    private func round(_ symbol: String, _ label: LocalizedStringKey, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size * 0.42, weight: .semibold)).frame(width: size, height: size)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
#endif
