import SwiftUI
import QuartzCore
import AetherEngine
import SwiftAssRenderer
import SwiftLibass

/// ASS/SSA subtitles drawn by libass, with the file's own styles, positions, signs and fonts:
/// what fansub releases are made with. The engine hands over raw event lines
/// (`LoadOptions.preserveASSMarkup`); `ASSScriptBuilder` puts the script back together, and the
/// renderer draws it in a layer the size of the picture.
@MainActor
@Observable
final class StyledSubtitles {
    /// Set while a styled track is showing; the view draws it.
    private(set) var renderer: AssSubtitlesRenderer?
    @ObservationIgnored private var builder: ASSScriptBuilder?
    @ObservationIgnored private(set) var trackID: Int?
    @ObservationIgnored private var fontNames: Set<String> = []
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// The last source time the engine reported, and when, to move smoothly between its updates.
    @ObservationIgnored private var anchorTime: Double = 0
    @ObservationIgnored private var anchorAt: CFTimeInterval = 0
    /// Positive shows subtitles later, negative earlier. A change shows at once, paused too.
    @ObservationIgnored var delay: Double = 0 {
        didSet { if delay != oldValue { renderer?.setTimeOffset(max(0, anchorTime - delay)) } }
    }
    /// Whether the last frame was a playing one, so a resume starts from the paused position.
    @ObservationIgnored private var wasPlaying = false

    var isActive: Bool { renderer != nil }

    /// Starts drawing a track: its header (styles) and the fonts the file carries.
    func activate(trackID: Int, header: String, fonts: [FontAttachment]) {
        deactivate()
        let builder = ASSScriptBuilder(header: header)
        let renderer = Self.makeRenderer(fonts: fonts)
        renderer.loadTrack(content: builder.script())
        self.builder = builder
        self.trackID = trackID
        fontNames = Set(fonts.map(\.filename))
        self.renderer = renderer
        renderer.setTimeOffset(max(0, anchorTime - delay))
    }

    func deactivate() {
        reloadTask?.cancel()
        reloadTask = nil
        renderer?.freeTrack()
        renderer = nil
        builder = nil
        trackID = nil
        fontNames = []
    }

    /// Fonts read after the first frame: a renderer with them replaces the first, same script.
    func refresh(fonts: [FontAttachment]) {
        guard let builder, renderer != nil, !fonts.isEmpty, !Set(fonts.map(\.filename)).isSubset(of: fontNames) else { return }
        let renderer = Self.makeRenderer(fonts: fonts)
        renderer.loadTrack(content: builder.script())
        fontNames = Set(fonts.map(\.filename))
        // The layer may still draw the old renderer for a frame: its track is freed after the swap.
        let old = self.renderer
        self.renderer = renderer
        renderer.setTimeOffset(max(0, anchorTime - delay))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            old?.freeTrack()
        }
    }

    /// New cues from the engine: their event lines join the script, which is reloaded once a burst settles.
    func add(_ cues: [SubtitleCue]) {
        guard let builder else { return }
        var added = false
        for cue in cues {
            guard case let .text(raw) = cue.body else { continue }
            if builder.add(rawEventText: raw, start: cue.startTime, end: cue.endTime) { added = true }
        }
        guard added else { return }
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, let builder = self.builder, let renderer = self.renderer else { return }
            renderer.reloadTrack(content: builder.script())
            renderer.setTimeOffset(max(0, self.anchorTime - self.delay))
        }
    }

    /// The engine's source clock (ten times a second). While paused, this alone moves the picture.
    func anchor(time: Double, playing: Bool) {
        anchorTime = time
        anchorAt = CACurrentMediaTime()
        if !playing { renderer?.setTimeOffset(max(0, time - delay)) }
    }

    /// Each display frame while playing: the source time now, moved on from the last report.
    func tick(playing: Bool, rate: Float) {
        guard let renderer else { return }
        // Just resumed: the last report is from before the pause, not half a second ago.
        if playing && !wasPlaying { anchorAt = CACurrentMediaTime() }
        wasPlaying = playing
        let elapsed = playing ? min(CACurrentMediaTime() - anchorAt, 0.5) * Double(rate) : 0
        renderer.setTimeOffset(max(0, anchorTime + elapsed - delay))
    }

    /// A renderer with CoreText for system fonts and the file's attached fonts added as memory
    /// fonts, which libass prefers when a style names them.
    private static func makeRenderer(fonts: [FontAttachment]) -> AssSubtitlesRenderer {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ass-fonts", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let blobs = fonts.map { ($0.filename, $0.data) }
        return AssSubtitlesRenderer(
            fontConfig: FontConfig(fontsPath: folder, fontProvider: .coreText),
            librarySetup: { library in
                for (name, data) in blobs {
                    data.withUnsafeBytes { bytes in
                        guard let base = bytes.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                        name.withCString { ass_add_font(library, $0, base, Int32(bytes.count)) }
                    }
                }
            }
        )
    }
}

/// The styled subtitle layer: libass's drawing in a frame the shape of the picture, so positions
/// written for the video land where the video is, letterboxed or filled.
struct StyledSubtitleLayer: View {
    let styled: StyledSubtitles
    let renderer: AssSubtitlesRenderer
    /// Width over height of the picture as shown.
    let aspect: Double?
    let fills: Bool
    let playing: Bool
    let rate: Float

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !playing)) { context in
            AssSubtitles(renderer: renderer)
                .onChange(of: context.date) { _, _ in styled.tick(playing: playing, rate: rate) }
        }
        // Pausing and resuming are frames too, so a resume moves on from where it paused.
        .onChange(of: playing) { _, now in styled.tick(playing: now, rate: rate) }
        .aspectRatio(aspect.map { CGFloat($0) }, contentMode: fills ? .fill : .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
