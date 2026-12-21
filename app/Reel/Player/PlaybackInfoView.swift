import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import AetherEngine

/// What is actually reaching the screen: the source's format, what the engine presents, whether
/// this display can show HDR, and whether the panel is lighting highlights above SDR white right
/// now. A badge alone cannot answer "is HDR working", because a source can be HDR while the route
/// to the panel is not.
///
/// Reads the engine once a second instead of observing it. Observing would redraw on every one of
/// the engine's many internal publications, and the display check is a query to the system, so
/// both are done once per tick.
struct PlaybackInfoView: View {
    let engine: AetherEngine
    #if os(macOS)
    /// The Mac: the screen the player's window is on, or the main one.
    private var screen: NSScreen? { NSApplication.shared.keyWindow?.screen ?? NSScreen.main }
    #else
    @State private var screen: UIScreen?
    #endif

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            content(headroom: Self.headroom(screen, potential: false) ?? 1,
                    display: AetherEngine.displayCapabilities)
        }
        #if !os(macOS)
        .background(ScreenReader { screen = $0 }.frame(width: 0, height: 0))
        #endif
    }

    #if os(macOS)
    /// How far above SDR white the Mac's display can go, now and at most (an XDR panel reaches 16).
    private static func headroom(_ screen: NSScreen?, potential: Bool) -> CGFloat? {
        guard let screen else { return nil }
        return potential ? screen.maximumPotentialExtendedDynamicRangeColorComponentValue
                         : screen.maximumExtendedDynamicRangeColorComponentValue
    }
    #else
    /// The screen's extended-range headroom. Apple TV doesn't report one; the TV's own HDR mode
    /// decides, and "Can show HDR" says whether it is on.
    private static func headroom(_ screen: UIScreen?, potential: Bool) -> CGFloat? {
        #if os(iOS)
        guard let screen else { return nil }
        return potential ? screen.potentialEDRHeadroom : screen.currentEDRHeadroom
        #else
        return nil
        #endif
    }
    #endif

    @ViewBuilder
    private func content(headroom: CGFloat, display: DisplayCapabilities) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            verdict(headroom: headroom, display: display)
            section("Display") {
                line("Can show HDR", yesNo(display.supportsHDR))
                line("Dolby Vision", yesNo(display.supportsDolbyVision))
                #if !os(tvOS)
                line("Highlight boost now", Self.headroomText(headroom))
                #endif
                if let potential = Self.headroom(screen, potential: true), potential > 1 {
                    line("Highlight boost max", Self.headroomText(potential))
                }
                #if !os(tvOS)
                if ProcessInfo.processInfo.isLowPowerModeEnabled {
                    line("Low Power Mode", "On")
                }
                #endif
            }

            if let processing = engine.activeVideoProcessing {
                section("Tone mapping") {
                    if let reason = processing.disabledReason {
                        line("Status", "Off: \(reason)")
                    } else {
                        line("Status", "On")
                    }
                    line("From", "\(Int(processing.sourcePeakNits)) nit (\(processing.sourcePeak == .maxCLL ? "MaxCLL" : "mastering"))")
                    line("To this display", "\(Int(processing.targetPeakNits)) nit")
                }
            }

            if let fake = engine.activeSDRToHDR {
                section("Fake HDR") {
                    if let reason = fake.disabledReason {
                        line("Status", "Off: \(reason)")
                    } else {
                        line("Status", fake.enabled ? "On" : "Off, ready to switch on instantly")
                    }
                    line("Sent as", fake.signal == .hdr10 ? "HDR10" : "HLG")
                    line("Strength", fake.strength.rawValue.capitalized)
                    line("SDR white", "\(Int(fake.referenceWhiteNits)) nit")
                    line("Highlights up to", "\(Int(fake.highlightPeakNits)) nit")
                    line("Large bright areas", "\(Int(fake.areaPeakNits)) nit")
                    #if !os(tvOS)
                    if fake.disabledReason == nil, headroom < 1.3 {
                        // Full brightness or bright sun: the screen has no room above white right now.
                        line("Right now", "Little HDR room at this brightness, so highlights stay near white")
                    }
                    #endif
                }
            } else if let note = engine.sdrToHDRRouteNote {
                // Fake HDR was asked for and didn't run: say why, so "it changes nothing" has an answer.
                section("Fake HDR") {
                    line("Status", "Not running")
                    line("Why", note)
                }
            }

            section("Video") {
                line("Source format", Self.formatName(engine.sourceVideoFormat)
                     + (engine.sourceDVProfile.map { " (Profile \($0))" } ?? ""))
                line("Presented as", Self.formatName(engine.videoFormat))
                if let stream = engine.sourceVideoStreamFormat {
                    if let transfer = stream.transferLabel { line("Transfer", transfer) }
                    if let primaries = stream.colorPrimariesLabel { line("Colour", primaries) }
                    if let depth = stream.bitDepth { line("Bit depth", "\(depth)-bit") }
                    if let profile = stream.profile { line("Profile", profile) }
                }
                line("Codec", (engine.sourceVideoCodecName ?? "–").uppercased())
                if engine.sourceVideoWidth > 0 {
                    line("Resolution", "\(engine.sourceVideoWidth) × \(engine.sourceVideoHeight)")
                }
                if let fps = engine.sourceVideoFrameRate, fps > 0 {
                    line("Frame rate", String(format: "%.3g fps", fps))
                }
                if engine.sourceVideoBitrate > 0 {
                    line("Bitrate", String(format: "%.1f Mb/s", Double(engine.sourceVideoBitrate) / 1_000_000))
                }
                if let decoder = engine.activeVideoDecoder { line("Decoder", decoder) }
                line("Route", Self.routeName(engine.videoRoute))
            }

            section("Audio") {
                if let decoder = engine.activeAudioDecoder { line("Decoder", decoder) }
                line("Delivery", Self.deliveryName(engine.audioDelivery))
            }

            if let live = engine.liveTelemetry {
                section("Live") {
                    if let fps = live.observedFps { line("Frames shown", String(format: "%.1f fps", fps)) }
                    if let dropped = live.droppedFrameCount { line("Dropped frames", "\(dropped)") }
                    if let mbps = live.networkThroughputMbps { line("Network", String(format: "%.1f Mb/s", mbps)) }
                    if let mbps = live.averageBitrateMbps { line("Video bitrate", String(format: "%.1f Mb/s average", mbps)) }
                    else if let mbps = live.instantBitrateMbps { line("Video bitrate", String(format: "%.1f Mb/s", mbps)) }
                    if let gap = live.avSyncGapMs { line("Audio sync", String(format: "%+.0f ms", gap)) }
                    if let cached = live.cachedBytes, cached > 0 {
                        line("Cached", ByteCountFormatter.string(fromByteCount: cached, countStyle: .file))
                    }
                    if let ahead = live.forwardBufferSeconds { line("Buffered ahead", String(format: "%.0f s", ahead)) }
                }
            }
        }
    }

    // MARK: Verdict

    private enum Status { case on, partial, off }

    @ViewBuilder
    private func verdict(headroom: CGFloat, display: DisplayCapabilities) -> some View {
        let (status, title, detail) = assess(headroom: headroom, display: display)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: status == .on ? "sun.max.fill" : status == .partial ? "sun.haze.fill" : "sun.min")
                .font(.title2)
                .foregroundStyle(status == .on ? AnyShapeStyle(Theme.accentGradient)
                                 : status == .partial ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(Color.white.opacity(0.6)))
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.bold))
                Text(detail).font(.caption).foregroundStyle(.white.opacity(0.7)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func assess(headroom: CGFloat, display: DisplayCapabilities) -> (Status, String, String) {
        let source = engine.sourceVideoFormat
        let presented = engine.videoFormat
        let boosting = headroom > 1.05
        if engine.sourceVideoCodecName == nil {
            return (.off, "Waiting for the video", "The details appear once the stream has opened.")
        }
        if source == .sdr, let fake = engine.activeSDRToHDR, fake.enabled, fake.disabledReason == nil {
            return (.on, "SDR source, shown as HDR",
                    "Fake HDR is turning this SDR picture into HDR for this screen.")
        }
        if source == .sdr {
            return (.off, "This source is SDR",
                    "The file itself has no HDR. Choose a source tagged HDR, HDR10+ or DV in Sources.")
        }
        if !display.supportsHDR || presented == .sdr {
            return (.off, "HDR source, shown as SDR",
                    "This screen or the current route (AirPlay, an external display) can't show HDR, so the picture is mapped to SDR.")
        }
        #if os(tvOS)
        // The TV does the tone mapping; Apple TV's part ends once it sends the signal.
        return (.on, "\(Self.formatName(presented)) is on", "Apple TV is sending \(Self.formatName(presented)) to the TV.")
        #endif
        if boosting {
            return (.on, "\(Self.formatName(presented)) is on",
                    "The screen is driving highlights \(Self.headroomText(headroom)) brighter than SDR white.")
        }
        return (.partial, "\(Self.formatName(presented)) is being sent",
                "The screen isn't boosting highlights at the moment. That's normal while paused, behind these controls or in a dark scene. Low Power Mode and a very high brightness setting can also limit it.")
    }

    // MARK: Layout

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(.white.opacity(0.5))
            VStack(spacing: 6) { content() }
                .padding(12)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func line(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.white.opacity(0.62))
            Spacer(minLength: 12)
            Text(value).fontWeight(.semibold).multilineTextAlignment(.trailing)
        }
        .font(.caption)
    }

    private func yesNo(_ value: Bool) -> String { value ? "Yes" : "No" }

    // MARK: Names

    static func headroomText(_ headroom: CGFloat) -> String {
        headroom <= 1.01 ? "None" : String(format: "%.1f×", headroom)
    }

    static func formatName(_ format: VideoFormat) -> String {
        switch format {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .dolbyVision: return "Dolby Vision"
        case .hlg: return "HLG"
        }
    }

    static func routeName(_ route: VideoRoute) -> String {
        switch route {
        case .loopback: return "AVPlayer (hardware)"
        case .remoteBypass: return "AVPlayer (direct HLS)"
        case .software: return "Software renderer"
        case .audio: return "Audio only"
        case .none: return "–"
        }
    }

    static func deliveryName(_ delivery: AudioDelivery) -> String {
        switch delivery {
        case .streamCopy: return "Passed through"
        case .bridged: return "Converted for playback"
        case .decoded: return "Decoded"
        case .playerManaged: return "System player"
        case .noAudioInSource: return "No audio in source"
        case .droppedNoPipeline: return "Not playable"
        case .none: return "–"
        }
    }
}

#if !os(macOS)
/// Reports the screen the player's window is on. On iPhone Duo the two displays are different
/// screens with different headroom, so the main screen is not necessarily the right one to ask.
private struct ScreenReader: UIViewRepresentable {
    let onChange: (UIScreen?) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.onChange = onChange
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) { view.onChange = onChange }

    final class Probe: UIView {
        var onChange: ((UIScreen?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            let screen = window?.windowScene?.screen
            DispatchQueue.main.async { [weak self] in self?.onChange?(screen) }
        }
    }
}
#endif
