import Foundation
import AetherEngine
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// How HDR reaches the display, from Settings → Player → HDR on This Display.
///
/// On the Mac, Dolby Vision and HDR10+ already go through Apple's own mapping, which fits the
/// picture to whatever HDR display is attached, as long as the engine sends them as such:
/// - Dolby Vision: the engine can't see whether a Mac presents it, so it would serve Profile 7 and
///   AV1 Dolby Vision as their HDR10 base layer. With the setting on, an HDR display is declared
///   able (`panelPresentsDolbyVision`); if AVFoundation disagrees, the engine falls back to the
///   base layer once, in place.
/// - HDR10+: the dynamic metadata is applied by Apple's player; the engine's tone map stays out of
///   its way so the picture isn't mapped twice.
/// - HDR10 graded brighter than the display: the engine's BT.2390 tone map brings it down to the
///   display's peak (`videoProcessing`), so a 400 or 600 nit monitor doesn't clip the highlights.
@MainActor
enum HDRDisplay {
    struct Options: Equatable {
        var videoProcessing: VideoProcessingOptions?
        var presentsDolbyVision = false
        /// Fake HDR for an SDR title, nil where this display can't show HDR (and on iPhone and iPad).
        var fakeHDR: SDRToHDROptions?
        /// Whether the title starts with fake HDR on (Settings' default).
        var fakeHDROn = false
    }

    /// `screenPeakNits`: on the Mac, the peak of the screen the player's window is on, when known.
    static func options(_ settings: AppSettings, screenPeakNits: Double? = nil) -> Options {
        #if os(macOS)
        let display = AetherEngine.displayCapabilities
        guard display.supportsHDR else { return Options() }
        var options = Options()
        options.presentsDolbyVision = settings.mapDolbyVision
        if settings.toneMapHDR, let peak = settings.displayPeakNits > 0 ? settings.displayPeakNits : estimatedPeakNits {
            options.videoProcessing = VideoProcessingOptions(targetPeakNits: peak)
        }
        // macOS shows 100 nit of PQ at SDR white, so white stays at 100 and highlights rise into the
        // screen's own headroom.
        let peak = settings.displayPeakNits > 0 ? settings.displayPeakNits : (screenPeakNits ?? estimatedPeakNits ?? 1000)
        options.fakeHDR = SDRToHDROptions(output: .automatic, strength: settings.fakeHDRStrength, displayPeakNits: peak,
                                          referenceWhiteNits: edrReferenceWhite)
        options.fakeHDROn = settings.fakeHDRDefault
        return options
        #elseif os(tvOS)
        // tvOS can't read a TV's peak brightness; 1000 nit is a fair aim and the TV fits the rest.
        // The engine picks HDR10 when the TV takes it, else HLG.
        let display = AetherEngine.displayCapabilities
        guard display.supportsHDR10 || display.supportsHLG else { return Options() }
        var options = Options()
        options.fakeHDR = SDRToHDROptions(output: .automatic, strength: settings.fakeHDRStrength, displayPeakNits: 1000)
        options.fakeHDROn = settings.fakeHDRDefault
        return options
        #else
        // iPhone and iPad: only on a screen with HDR headroom. SDR white stays where iOS shows it (100
        // nit of PQ), and highlights rise as far above it as this screen can go at its best
        // (potentialEDRHeadroom). iOS fits that to the room it has at the current brightness, so in
        // bright sun, at full brightness, there is little left above white.
        guard offersFakeHDR else { return Options() }
        var options = Options()
        options.fakeHDR = SDRToHDROptions(output: .automatic, strength: settings.fakeHDRStrength,
                                          displayPeakNits: phoneScreenPeakNits ?? 1000,
                                          referenceWhiteNits: edrReferenceWhite)
        options.fakeHDROn = settings.fakeHDRDefault
        return options
        #endif
    }

    /// Whether fake HDR can be offered on this device at all (Apple TV and Mac with an HDR display).
    static var offersFakeHDR: Bool {
        #if os(macOS)
        return AetherEngine.displayCapabilities.supportsHDR
        #else
        let display = AetherEngine.displayCapabilities
        return display.supportsHDR10 || display.supportsHLG
        #endif
    }

    /// Where Apple's EDR displays put SDR white in PQ terms.
    static let edrReferenceWhite = 100.0

    #if os(iOS)
    /// The peak of the screen Reel is on, from how far above SDR white it can ever go; nil without HDR.
    static var phoneScreenPeakNits: Double? {
        let screen = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen }
            .first
        guard let headroom = screen.map({ Double($0.potentialEDRHeadroom) }), headroom > 1.05 else { return nil }
        return min(headroom * edrReferenceWhite, 4000).rounded()
    }
    #endif

    #if os(macOS)
    /// The peak of a given screen, from its HDR headroom, as `estimatedPeakNits` does for the key window's.
    static func peakNits(of screen: NSScreen?) -> Double? {
        guard let screen else { return nil }
        let headroom = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        guard headroom > 1.05 else { return nil }
        return min(max(headroom * 100, 300), 2000).rounded()
    }
    #endif

    /// The display's peak brightness, estimated from how far above SDR white macOS lets it go:
    /// about 1600 nit on a Pro Display XDR or MacBook Pro, 400 to 600 on most HDR10 monitors.
    /// nil when the display has no HDR headroom.
    static var estimatedPeakNits: Double? {
        #if os(macOS)
        guard let screen = NSApplication.shared.keyWindow?.screen ?? NSScreen.main else { return nil }
        let headroom = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        guard headroom > 1.05 else { return nil }
        return min(max(headroom * 100, 300), 2000).rounded()
        #else
        return nil
        #endif
    }

    /// Peaks to choose from in Settings; 0 is Automatic.
    static let peakChoices: [Double] = [0, 400, 600, 800, 1000, 1400, 1600, 2000]
}
