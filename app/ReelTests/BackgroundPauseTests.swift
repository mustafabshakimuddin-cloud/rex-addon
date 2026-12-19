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

/// If iOS ends Reel while it's away, the next launch reopens the same file at the same moment.
struct InterruptedPlaybackTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "interrupted-\(UUID().uuidString)")! }

    private func saved(at date: Date) -> InterruptedPlayback {
        let source = StreamSource(id: "s", addon: "Torrentio", addonHost: nil, quality: "2160p", tags: ["DV"], release: "Film.2024.2160p.REMUX",
                                  file: "Film.mkv", size: nil, sizeBytes: 0, seeders: 9, provider: nil, languages: nil, debridTag: "RD+",
                                  cached: true, url: URL(string: "https://addon.example/resolve/abc")!, infoHash: "ABC", fileIndex: 2, bingeGroup: nil)
        return InterruptedPlayback(target: PlaybackTarget(item: MediaItem(id: "tt9", kind: .movie, name: "Film")),
                                   source: source, url: URL(string: "https://cdn.example/file")!, position: 1834.5,
                                   isLocal: false, isCloud: false,
                                   tracks: .init(audio: 2, subtitle: 5, subtitleOff: false),
                                   profileID: "", savedAt: date)
    }

    @Test func comesBackWholeAndOnlyOnce() {
        let store = defaults()
        let now = Date()
        InterruptedPlayback.save(saved(at: now.addingTimeInterval(-600)), defaults: store)
        let back = InterruptedPlayback.take(now: now, defaults: store)
        #expect(back == saved(at: now.addingTimeInterval(-600)))
        #expect(back?.source.fileKey == "abc:2")
        #expect(back?.position == 1834.5)
        #expect(InterruptedPlayback.take(now: now, defaults: store) == nil)
    }

    @Test func anOldOneIsANewVisit() {
        let store = defaults()
        let now = Date()
        InterruptedPlayback.save(saved(at: now.addingTimeInterval(-InterruptedPlayback.maxAge - 1)), defaults: store)
        #expect(InterruptedPlayback.take(now: now, defaults: store) == nil)
    }

    @Test func clearedWhenReelSurvives() {
        let store = defaults()
        InterruptedPlayback.save(saved(at: Date()), defaults: store)
        InterruptedPlayback.clear(defaults: store)
        #expect(InterruptedPlayback.take(defaults: store) == nil)
    }
}
