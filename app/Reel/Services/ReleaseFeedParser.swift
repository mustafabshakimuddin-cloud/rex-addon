import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// RSS from fansub groups and trackers, and telling a show's title from a release name.
enum ReleaseFeedParser {
    /// One release a feed lists.
    struct FeedItem: Equatable, Sendable {
        var guid: String
        var title: String
        var link: String?
        var infoHash: String?
    }

    /// RSS 2.0 items: title, link, guid, and nyaa's info hash when present.
    static func parse(_ data: Data) -> [FeedItem]? {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        // Feeds are other people's files: no external entities.
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.items
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var items: [FeedItem] = []
        private var current: [String: String]?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            if name == "item" { current = [:] }
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, foundCDATA block: Data) { text += String(decoding: block, as: UTF8.self) }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "item", let item = current {
                if let title = item["title"] {
                    items.append(FeedItem(guid: item["guid"] ?? item["link"] ?? title, title: title, link: item["link"],
                                          infoHash: item["nyaa:infoHash"]?.lowercased()))
                }
                current = nil
            } else if current != nil, !value.isEmpty, current?[qualifiedName ?? name] == nil {
                current?[qualifiedName ?? name] = value
            }
            text = ""
        }
    }

    /// A release's show title, the way titles are compared:
    /// "[SubsPlease] Sousou no Frieren - 29 (1080p)" → "sousou no frieren".
    static func showKey(_ release: String) -> String {
        var bare = release.replacingOccurrences(of: #"\.(mkv|mp4|avi|ts|webm)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        bare = bare.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|【[^】]*】"#, with: " ", options: .regularExpression)
        bare = bare.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        bare = bare.replacingOccurrences(of: #"(?:\s+-\s+\d{1,4}(?:v\d)?\b|\s+S\d{1,2}\s*E\d{1,4}\b|\s+E\d{1,4}\b|\s+\d{1,4}(?:v\d)?\s*$).*$"#,
                                         with: "", options: [.regularExpression, .caseInsensitive])
        return normalise(bare)
    }

    static func normalise(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Every way a followed title might be written in a release name.
    static func keys(_ item: MediaItem) -> Set<String> {
        Set([item.name, item.anime?.titleRomaji, item.anime?.titleEnglish].compactMap { $0 }.map(normalise).filter { $0.count >= 2 })
    }

    /// Feeds offered in Settings, ready to add.
    static let suggestions: [(name: String, url: String)] = [
        ("SubsPlease (1080p)", "https://subsplease.org/rss/?r=1080"),
        ("Nyaa, English-translated anime", "https://nyaa.si/?page=rss&c=1_2&f=0"),
    ]
}
