import Foundation
import Testing
@testable import Reel

/// A paused video on iPhone and iPad survives an app switch whole, instead of being released and
/// reopened (with a seek back to the paused frame) when the app comes back.
@MainActor
struct BackgroundPauseTests {
    @Test func iPhoneKeepsAPausedVideoInTheBackground() {
        #expect(EngineHost.retainsPausedVideoInBackground)
    }

    @Test func theSharedEngineIsToldToKeepIt() {
        // The engine can't start on every simulator; when it does, the setting must be on it.
        guard let engine = EngineHost.engine else { return }
        #expect(engine.retainsVideoPipelineWhenBackgrounded)
        // Background playback stays as it was: keeping a paused video doesn't make one play.
        #expect(engine.backgroundPlaybackEnabled)
    }
}
