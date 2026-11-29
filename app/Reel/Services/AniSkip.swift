import Foundation

/// AniSkip's crowd-timed openings, endings and recaps, by MyAnimeList id and episode. No key needed.
/// Each timing carries the episode length it was taken on; the one closest to this file's length
/// is used, and none if every one is more than `tolerance` seconds off (a different cut).
enum AniSkip {
    nonisolated(unsafe) static var base = "https://api.aniskip.com/v2"
    static let tolerance = 20.0

    enum Kind: String, Sendable {
        case intro, recap, credits

        /// A chapter name the player's skip logic reads as this kind.
        var chapterName: String {
            switch self {
            case .intro: return "Opening"
            case .recap: return "Recap"
            case .credits: return "Ending"
            }
        }
    }

    struct Timing: Equatable, Sendable {
        var kind: Kind
        var start: Double
        var end: Double
        var episodeLength: Double
    }

    struct Segment: Equatable, Sendable {
        var kind: Kind
        var start: Double
        var end: Double
    }

    private static let cache = Cache()

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var timings: [String: [Timing]] = [:]
        subscript(key: String) -> [Timing]? {
            get { lock.withLock { timings[key] } }
            set { lock.withLock { timings[key] = newValue } }
        }
    }

    /// Segments for this episode of this file. Failures and unknown episodes are simply none.
    static func segments(malID: Int, episode: Int, duration: Double) async -> [Segment] {
        let key = "\(malID):\(episode)"
        if let timings = cache[key] { return choose(timings, duration: duration) }
        guard let url = URL(string: "\(base)/skip-times/\(malID)/\(episode)?types=op&types=ed&types=recap&types=mixed-op&types=mixed-ed&episodeLength=0"),
              let (data, response) = try? await HTTP.session.data(from: url) else { return [] }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // A 404 means nobody has timed this episode yet; anything else is tried again next time.
        guard status == 200 || status == 404 else { return [] }
        let timings = status == 404 ? [] : parse((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        cache[key] = timings
        return choose(timings, duration: duration)
    }

    static func parse(_ json: [String: Any]) -> [Timing] {
        ((json["results"] as? [Any]) ?? []).compactMap { raw -> Timing? in
            guard let result = raw as? [String: Any], let interval = result["interval"] as? [String: Any],
                  let start = number(interval["startTime"]), let end = number(interval["endTime"]) else { return nil }
            let kind: Kind
            switch result["skipType"] as? String {
            case "op", "mixed-op": kind = .intro
            case "ed", "mixed-ed": kind = .credits
            case "recap": kind = .recap
            default: return nil
            }
            return Timing(kind: kind, start: start, end: end, episodeLength: number(result["episodeLength"]) ?? 0)
        }
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? Double) ?? (value as? Int).map(Double.init) ?? (value as? NSNumber)?.doubleValue
    }

    /// For each kind, the timing taken on the closest episode length, if close enough and inside the file.
    static func choose(_ timings: [Timing], duration: Double) -> [Segment] {
        guard duration > 0 else { return [] }
        return Dictionary(grouping: timings, by: \.kind).compactMap { _, group -> Segment? in
            guard let best = group.min(by: { abs($0.episodeLength - duration) < abs($1.episodeLength - duration) }),
                  abs(best.episodeLength - duration) <= tolerance else { return nil }
            let end = min(best.end, duration)
            guard best.start >= 0, end - best.start >= 5 else { return nil }
            return Segment(kind: best.kind, start: best.start, end: end)
        }.sorted { $0.start < $1.start }
    }
}
