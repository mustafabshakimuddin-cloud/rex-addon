import Foundation

/// The app's name lives here and in project.yml (`CFBundleDisplayName`). "Reel" is a working name.
enum AppConfig {
    static let name = "Reel"
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0" }
}
