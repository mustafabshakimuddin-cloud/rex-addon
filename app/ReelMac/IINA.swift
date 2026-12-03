import AppKit

/// IINA, the Mac video player: Reel finds the release and its link, and IINA plays it.
enum IINA {
    static let bundleID = "com.colliderli.iina"
    static let download = URL(string: "https://iina.io")!

    static var isInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil }

    /// IINA's own link for opening a stream: in a new window, from where it was left, with the
    /// title shown instead of the file name. Every value is encoded in full, as a debrid link can
    /// carry its own `&` and `=`.
    static func link(for stream: URL, title: String, startAt: Double?) -> URL? {
        func encoded(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
        }
        var parts = ["url=\(encoded(stream.absoluteString))", "new_window=1"]
        if let startAt, startAt > 5 { parts.append("mpv_start=\(Int(startAt))") }
        parts.append("mpv_force-media-title=\(encoded(title))")
        return URL(string: "iina://open?" + parts.joined(separator: "&"))
    }

    /// Opens the stream in IINA. False when IINA isn't installed or wouldn't take it.
    @MainActor
    static func open(_ stream: URL, title: String, startAt: Double?) -> Bool {
        guard isInstalled, let link = link(for: stream, title: title, startAt: startAt) else { return false }
        return NSWorkspace.shared.open(link)
    }
}
