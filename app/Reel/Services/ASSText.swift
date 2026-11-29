import Foundation

/// Raw ASS event lines as the engine hands them over for styled rendering
/// (`ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`), turned back into plain text
/// for the ordinary subtitle overlay: when styled rendering is off for a track, or fails.
enum ASSText {
    /// Whether a cue's text is a raw event line rather than display text.
    static func isRawEvent(_ text: String) -> Bool {
        let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        return fields.count == 9 && Int(fields[0].trimmingCharacters(in: .whitespaces)) != nil
    }

    /// The text of one or more raw event lines, with override tags removed and ASS line breaks turned into new lines.
    static func plain(_ raw: String) -> String {
        raw.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line -> String? in
            let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            guard fields.count == 9 else { return String(line) }
            // Drawings (`\p1`…) are shapes, not words.
            if fields[8].range(of: #"\\p[1-9]"#, options: .regularExpression) != nil { return nil }
            let text = String(fields[8])
                .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }.joined(separator: "\n")
    }
}
