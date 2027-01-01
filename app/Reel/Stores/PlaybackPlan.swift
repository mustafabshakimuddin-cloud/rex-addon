import Foundation

/// What the player needs to know about a title before it starts, the same on this screen and on a TV.
@MainActor
enum PlaybackPlan {
    /// Languages for the audio and subtitles, best first: the way this film or series was left last
    /// time, then the choice for anime, then the settings.
    static func tracks(for target: PlaybackTarget, settings: AppSettings, library: Library) -> (audio: [String], subtitles: [String]) {
        let choice = ViewingPreferences.choice(for: target.item.id)
        // Anime: Japanese with subtitles or the English dub, unless this series was left another way.
        let anime = library.isAnimeTitle(target.item)
            ? AnimeTracks.languages(settings.animeAudio, subtitleLanguage: settings.preferredSubtitleLanguage) : nil
        let audio = choice?.audioLanguage.map { Languages.codes(for: $0) } ?? anime?.audio ?? Languages.codes(for: settings.preferredAudioLanguage)
        if let chosen = choice?.subtitleLanguage { return (audio, chosen.isEmpty ? [] : Languages.codes(for: chosen)) }
        if let anime { return (audio, anime.subtitles) }
        return (audio, settings.autoplaySubtitles ? Languages.codes(for: settings.preferredSubtitleLanguage) : [])
    }

    /// The aired episode after this one, passing over filler when that's chosen.
    static func nextEpisode(after target: PlaybackTarget, settings: AppSettings, library: Library) async -> Episode? {
        guard let current = target.episode else { return nil }
        let item = target.item
        let loaded: MediaDetail?
        if AnimeCatalog.anilistID(item) != nil {
            loaded = try? await AnimeCatalog.detail(item, filter: library.contentFilter)
        } else {
            loaded = try? await Cinemeta.detail(.series, id: item.id)
        }
        guard let detail = loaded else { return nil }
        library.learnEpisodes(detail)
        let ordered = detail.episodes.filter { $0.season > 0 }.sorted { ($0.season, $0.number) < ($1.season, $1.number) }
        guard let index = ordered.firstIndex(where: { $0.id == current.id }) else { return nil }
        // With "skip filler" on, anime Up Next passes over filler and recap episodes.
        var flags: [String: EpisodeFlag] = [:]
        if settings.skipFiller, library.isAnimeTitle(item) {
            flags = await EpisodeFlags.shared.forEpisodes(of: item, Array(ordered.dropFirst(index + 1).prefix(40)))
        }
        guard let next = EpisodeFlags.next(ordered, after: index, flags: flags, skip: settings.skipFiller), next.hasAired else { return nil }
        return next
    }
}
