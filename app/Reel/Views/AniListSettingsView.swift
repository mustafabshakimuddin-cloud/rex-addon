import SwiftUI
#if !os(tvOS)
import AuthenticationServices
#endif

/// Connects an AniList account: AniList's own sign-in page, which hands back a token valid for a
/// year. The list comes in; episodes watched, titles listed and scores go back.
struct AniListSettingsView: View {
    @Environment(AniListStore.self) private var anilist
    @Environment(AppSettings.self) private var settings
    #if !os(tvOS)
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    #endif
    @State private var connecting = false
    @State private var error: String?

    var body: some View {
        Form {
            if anilist.isConnected {
                Section {
                    LabeledContent("Account", value: anilist.viewer?.name ?? "—")
                    if let lastSync = anilist.lastSync {
                        LabeledContent("Last sync", value: lastSync.formatted(date: .omitted, time: .shortened))
                    }
                    LabeledContent("Titles on your list", value: "\(anilist.entries.count)")
                    if !anilist.pending.isEmpty {
                        LabeledContent("Waiting to send", value: "\(anilist.pending.count)")
                    }
                    if let token = anilist.token, token.expiresWithin(days: 14) {
                        Label(String(format: "Sign-in ends %@. Connect again to keep syncing.".localized,
                                     token.expiresAt.formatted(date: .abbreviated, time: .omitted)),
                              systemImage: "clock.badge.exclamationmark")
                            .foregroundStyle(.orange).font(.footnote)
                    }
                    if let error = anilist.syncError {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
                    }
                    Button {
                        Task { await anilist.sync() }
                    } label: {
                        HStack {
                            Text("Sync Now")
                            Spacer()
                            if anilist.isSyncing { ProgressView() }
                        }
                    }
                    .disabled(anilist.isSyncing)
                    Button("Disconnect", role: .destructive) { anilist.disconnect() }
                } footer: {
                    Text("Titles you're watching or have paused join My List. Episodes you finish here move your AniList progress forward, never back; the last episode of a finished show marks it Completed.")
                }
            } else {
                Section {
                    #if os(tvOS)
                    Text("Apple TV can't open AniList's sign-in page yet. Connect on iPhone, iPad or Mac; each device keeps its own sign-in.")
                        .foregroundStyle(Theme.secondaryText)
                    #else
                    Button {
                        Task { await connect() }
                    } label: {
                        HStack {
                            Text("Connect AniList")
                            Spacer()
                            if connecting { ProgressView() }
                        }
                    }
                    .disabled(connecting)
                    #endif
                    if let error = error ?? anilist.syncError {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
                    }
                } footer: {
                    Text("Sign in on AniList's own page; \(AppConfig.name) never sees your password. The sign-in lasts a year and is kept in this device's Keychain, for this profile only.")
                }
            }
            Section {
                Toggle("Send anime to Trakt too", isOn: Bindable(settings).animeToTrakt)
            } footer: {
                Text("Off, anime you watch is recorded on AniList only, and Trakt keeps to films and series.")
            }
        }
        .clearListBackground()
        .background(Theme.Backdrop())
        .navigationTitle("AniList")
    }

    #if !os(tvOS)
    private func connect() async {
        connecting = true
        error = nil
        defer { connecting = false }
        do {
            let callback = try await webAuthenticationSession.authenticate(
                using: AniList.authorizeURL, callback: .customScheme(AniList.redirectScheme),
                preferredBrowserSession: nil, additionalHeaderFields: [:])
            try await anilist.connect(redirect: callback.absoluteString)
        } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
    #endif
}
