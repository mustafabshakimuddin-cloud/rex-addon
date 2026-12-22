import Foundation

/// What an anime release's name says, beyond what `StremioStreams` reads for every release: the
/// fansub group in leading brackets, whether the torrent is a batch, its audio, its source, and the
/// episode a file in a pack is. Heuristic, and only ever adds facts: what it can't read stays nil.
struct AnimeRelease: Hashable, Sendable {
    enum Audio: Sendable { case dual, dub }
    enum Source: Sendable { case bd, web }

    /// "SubsPlease" in "[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv".
    var group: String?
    /// The torrent holds many episodes or seasons: "(01-28) [Batch]", "S01-04", "Complete".
    var isBatch = false
    var audio: Audio?
    var multiSubs = false
    var source: Source?
    /// The CRC32 fansubbers put in file names, "8E3F8FA5".
    var crc: String?
    /// A re-release: 2 for "05v2".
    var version: Int?
    /// From the file's name: S03E13 gives season 3, episode 13; "- 05" gives episode 5.
    var season: Int?
    var episode: Int?

    private enum P {
        static let leadingGroup = Pattern.make(#"^\s*\[([^\[\]]{1,40})]"#, caseInsensitive: false)
        static let groupNotAGroup = Pattern.make(#"^(\d{3,4}p|[0-9A-Fa-f]{8})$"#)
        static let crc = Pattern.make(#"[\[(]([0-9A-Fa-f]{8})[\])]"#)
        static let batchWords = Pattern.make(#"\b(batch|complete|collection|all seasons|full series)\b"#)
        static let yearRange = Pattern.make(#"\b(19|20)\d{2}\s*-\s*(19|20)\d{2}\b"#)
        static let episodeRange = Pattern.make(#"(?<![\w.])(?:E|EP)?(\d{1,4})\s*(?:-|~|to)\s*(?:E|EP)?(\d{1,4})(?![\d.]|\s*-?bit|p\b)"#)
        static let seasonOnly = Pattern.make(#"\b(?:S\d{1,2}(?:\s*[-+&]\s*S?\d{1,2})*|Season\s*\d{1,2})\b(?!\s*E\d|\s*-\s*\d|\s+\d{1,4}\b)"#)
        static let singleEpisode = Pattern.make(#"\bS\d{1,2}\s*E\d{1,4}\b(?!\s*-\s*E?\d)|\s-\s\d{1,4}(?:v\d)?(?:\s|\.|$|\[|\()"#)
        static let dual = Pattern.make(#"\bdual[\s._-]?audio\b|\bdual\b|\bmulti[\s._-]?audio\b|\beng\s*\+\s*jap|\bjap\s*\+\s*eng"#)
        static let dub = Pattern.make(#"\b(dub|dubbed)\b"#)
        static let multiSub = Pattern.make(#"\bmulti[\s._-]?subs?\b|\bmultiple\s+subtitles?\b|\bmulti[\s._-]?sub\b"#)
        static let bd = Pattern.make(#"\b(bd|bdrip|bd[\s._-]?remux|blu[\s._-]?ray|bluray)\b|\bBD_"#)
        static let web = Pattern.make(#"\b(web[\s._-]?dl|web[\s._-]?rip|web|cr|amzn|nf|b-global|iqiyi|hidive|dsnp)\b"#)
        static let sxe = Pattern.make(#"\bS(\d{1,2})\s*E(\d{1,4})(?:v(\d))?\b"#)
        static let dashEpisode = Pattern.make(#"(?:\s|_)-(?:\s|_)(\d{1,4})(?:v(\d))?(?=\s|_|\.|\[|\(|$)"#, caseInsensitive: false)
        static let eEpisode = Pattern.make(#"(?<![A-Za-z])E(\d{1,4})(?:v(\d))?\b"#, caseInsensitive: false)
        static let trailingNumber = Pattern.make(#"\s(\d{1,4})(?:v(\d))?\s*(?:[\[(][^\]\)]*[\])]\s*)*\.[A-Za-z0-9]{2,4}$"#, caseInsensitive: false)
        static let seasonWord = Pattern.make(#"\b(?:S|Season\s*)(\d{1,2})\b"#)
    }

    /// Reads a release; `file` is the file inside it, when the addon names one.
    static func parse(_ release: String, file: String? = nil) -> AnimeRelease {
        let name = file ?? release
        let both = [release, file].compactMap { $0 }.joined(separator: " ")
        var result = AnimeRelease()
        let group = (P.leadingGroup.firstGroup(in: name) ?? P.leadingGroup.firstGroup(in: release))?
            .trimmingCharacters(in: .whitespaces)
        if let group, !group.isEmpty, !P.groupNotAGroup.matches(group) { result.group = group }
        result.isBatch = isBatch(release)
        if P.dual.matches(both) { result.audio = .dual } else if P.dub.matches(both) { result.audio = .dub }
        result.multiSubs = P.multiSub.matches(both)
        if P.bd.matches(both) { result.source = .bd } else if P.web.matches(both) { result.source = .web }
        result.crc = P.crc.allGroups(in: name).last?.first.map { $0.uppercased() }
        let found = episode(of: name)
        result.season = found.season
        result.episode = found.episode
        result.version = found.version
        return result
    }

    /// A torrent of many episodes, judged from its name (not the file's).
    static func isBatch(_ release: String) -> Bool {
        if P.batchWords.matches(release) { return true }
        let withoutYears = P.yearRange.replacing(in: release, with: " ")
        let ranges = P.episodeRange.allGroups(in: withoutYears)
        if ranges.contains(where: { groups in
            groups.count > 1 && (Int(groups[1]) ?? 0) > (Int(groups[0]) ?? 0)
        }) { return true }
        if P.singleEpisode.matches(release) { return false }
        return P.seasonOnly.matches(release)
    }

    /// How many episodes a batch's name says it holds: 28 for "(01-28)". Nil when it gives no range.
    static func episodeSpan(_ release: String) -> Int? {
        let withoutYears = P.yearRange.replacing(in: release, with: " ")
        let spans = P.episodeRange.allGroups(in: withoutYears).compactMap { groups -> Int? in
            guard groups.count > 1, let first = Int(groups[0]), let last = Int(groups[1]), last > first else { return nil }
            return last - first + 1
        }
        return spans.max()
    }

    /// Season, episode and version from a file name; nils where it doesn't say.
    static func episode(of name: String) -> (season: Int?, episode: Int?, version: Int?) {
        let clean = name.components(separatedBy: "/").last ?? name
        if let g = P.sxe.allGroups(in: clean).first, g.count == 3 {
            return (Int(g[0]), Int(g[1]), Int(g[2]))
        }
        let season = P.seasonWord.firstGroup(in: clean).flatMap { Int($0) }
        for pattern in [P.dashEpisode, P.eEpisode, P.trailingNumber] {
            if let g = pattern.allGroups(in: clean).first, let episode = Int(g[0]) {
                return (season, episode, g.count > 1 ? Int(g[1]) : nil)
            }
        }
        return (season, nil, nil)
    }
}

extension StreamSource {
    /// The anime facts of a release's name.
    var animeRelease: AnimeRelease { AnimeRelease.parse(release, file: file) }
}

extension NSRegularExpression {
    /// Every match's capture groups, in order; a group that didn't take part is "".
    func allGroups(in text: String) -> [[String]] {
        matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<max(match.numberOfRanges, 1)).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }
}
