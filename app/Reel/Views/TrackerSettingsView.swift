import SwiftUI
#if !os(tvOS)
import AuthenticationServices
#endif

/// Connects an anime list account. AniList: its own sign-in page, which hands back a token valid
/// for a year. MyAnimeList: its own sign-in page with PKCE, then a code exchanged for a token. Kitsu: the account's email and password, sent to Kitsu once; only the sign-in it
/// returns is kept. The list comes in; episodes watched, titles listed and scores go back.
struct TrackerSettingsView: View {
    let tracker: Tracker
    @Environment(AnimeTrackers.self) private var trackers
    @Environment(AppSettings.self) private var settings
    #if !os(tvOS)
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    #endif
    @State private var connecting = false
    @State private var error: String?
    @State private var email = ""
    @State private var password = ""
    /// AniList and MyAnimeList: the API client you registered yourself; Reel ships none.
    @State private var clientID = ""

    private var account: TrackerStore { trackers.store(tracker) }

    var body: some View {
        Form {
            if account.isConnected {
                connectedSection
            } else if tracker == .kitsu {
                kitsuSignIn
            } else if tracker == .mal {
                malSignIn
                clientSection("Your MyAnimeList API Client",
                              "MyAnimeList needs an API client of your own: open myanimelist.net/apiconfig, choose Create ID, set App Type to \"other\" and the App Redirect URL to reel://mal, and save. Paste its Client ID here; no secret is needed. It is kept in this device's Keychain.",
                              "Create a MyAnimeList API Client", ServiceKeys.malRegistration)
            } else {
                anilistSignIn
                clientSection("Your AniList API Client",
                              "AniList needs an API client of your own: open anilist.co/settings/developer, choose Create New Client, give it any name, enter reel://anilist as the Redirect URL, and save. Paste its ID here; the secret isn't needed. It is kept in this device's Keychain.",
                              "Create an AniList API Client", ServiceKeys.anilistRegistration)
            }
            Section {
                Toggle("Send anime to Trakt too", isOn: Bindable(settings).animeToTrakt)
            } footer: {
                Text("Off, anime you watch is recorded on your anime lists only, and Trakt keeps to films and series.")
            }
        }
        .clearListBackground()
        .background(Theme.Backdrop())
        .navigationTitle(tracker.title)
        .onAppear {
            clientID = tracker == .mal ? ServiceKeys.malClientID : tracker == .anilist ? ServiceKeys.anilistClientID : ""
        }
    }

    /// The ID of an API client you registered, with how to make one. Not on Apple TV, which can't sign in to these.
    @ViewBuilder
    private func clientSection(_ header: LocalizedStringKey, _ footer: LocalizedStringKey, _ linkTitle: LocalizedStringKey, _ link: URL) -> some View {
        #if !os(tvOS)
        Section {
            TextField("Client ID", text: $clientID)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .plainField()
            Link(destination: link) { Label(linkTitle, systemImage: "arrow.up.right.square") }
        } header: {
            Text(header)
        } footer: {
            Text(footer)
        }
        #endif
    }

    private var connectedSection: some View {
        Section {
            LabeledContent("Account", value: account.viewer?.name ?? "—")
            if let lastSync = account.lastSync {
                LabeledContent("Last sync", value: lastSync.formatted(date: .omitted, time: .shortened))
            }
            LabeledContent("Titles on your list", value: "\(account.entries.count)")
            if !account.pending.isEmpty {
                LabeledContent("Waiting to send", value: "\(account.pending.count)")
            }
            if let token = account.token, token.refreshToken == nil, token.expiresWithin(days: 14) {
                Label(String(format: "Sign-in ends %@. Connect again to keep syncing.".localized,
                             token.expiresAt.formatted(date: .abbreviated, time: .omitted)),
                      systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(.orange).font(.footnote)
            }
            if let error = account.syncError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
            }
            Button {
                Task { await account.sync() }
            } label: {
                HStack {
                    Text("Sync Now")
                    Spacer()
                    if account.isSyncing { ProgressView() }
                }
            }
            .disabled(account.isSyncing)
            Button("Disconnect", role: .destructive) { account.disconnect() }
        } footer: {
            Text("Titles you're watching or have paused join My List. Episodes you finish here move your progress forward, never back; the last episode of a finished show marks it Completed.")
        }
    }

    private var kitsuSignIn: some View {
        Section {
            TextField("Email", text: $email)
                .textContentType(.username)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                #endif
                .plainField()
            SecureField("Password", text: $password)
                .textContentType(.password)
                .plainField()
            Button {
                Task { await connectKitsu() }
            } label: {
                HStack {
                    Text("Connect")
                    Spacer()
                    if connecting { ProgressView() }
                }
            }
            .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty || connecting)
            if let error = error ?? account.syncError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
            }
        } header: {
            Text("Your Kitsu Account")
        } footer: {
            Text("Your email and password go to Kitsu once, to sign in; \(AppConfig.name) keeps the sign-in Kitsu sends back, in this device's Keychain and for this profile only, never your password.")
        }
    }

    private var malSignIn: some View {
        Section {
            #if os(tvOS)
            Text("Apple TV can't open MyAnimeList's sign-in page yet. Connect on iPhone, iPad or Mac; each device keeps its own sign-in.")
                .foregroundStyle(Theme.secondaryText)
            #else
            Button {
                Task { await connectMyAnimeList() }
            } label: {
                HStack {
                    Text("Connect MyAnimeList")
                    Spacer()
                    if connecting { ProgressView() }
                }
            }
            .disabled(connecting || clientID.trimmingCharacters(in: .whitespaces).isEmpty)
            #endif
            if let error = error ?? account.syncError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
            }
        } footer: {
            Text("Sign in on MyAnimeList's own page; \(AppConfig.name) never sees your password. The sign-in is renewed by itself and kept in this device's Keychain, for this profile only.")
        }
    }

    private var anilistSignIn: some View {
        Section {
            #if os(tvOS)
            Text("Apple TV can't open AniList's sign-in page yet. Connect on iPhone, iPad or Mac; each device keeps its own sign-in.")
                .foregroundStyle(Theme.secondaryText)
            #else
            Button {
                Task { await connectAniList() }
            } label: {
                HStack {
                    Text("Connect AniList")
                    Spacer()
                    if connecting { ProgressView() }
                }
            }
            .disabled(connecting || clientID.trimmingCharacters(in: .whitespaces).isEmpty)
            #endif
            if let error = error ?? account.syncError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
            }
        } footer: {
            Text("Sign in on AniList's own page; \(AppConfig.name) never sees your password. The sign-in lasts a year and is kept in this device's Keychain, for this profile only.")
        }
    }

    private func connectKitsu() async {
        connecting = true
        error = nil
        defer { connecting = false }
        do {
            try await account.connect(Kitsu.signIn(email: email, password: password))
            password = ""
        } catch {
            self.error = error.localizedDescription
        }
    }

    #if !os(tvOS)
    private func connectMyAnimeList() async {
        ServiceKeys.malClientID = clientID
        connecting = true
        error = nil
        defer { connecting = false }
        do {
            let callback = try await webAuthenticationSession.authenticate(
                using: MyAnimeList.startSignIn(), callback: .customScheme(MyAnimeList.redirectScheme),
                preferredBrowserSession: nil, additionalHeaderFields: [:])
            try await account.connect(MyAnimeList.finishSignIn(callback.absoluteString))
        } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func connectAniList() async {
        ServiceKeys.anilistClientID = clientID
        connecting = true
        error = nil
        defer { connecting = false }
        do {
            let callback = try await webAuthenticationSession.authenticate(
                using: AniList.authorizeURL, callback: .customScheme(AniList.redirectScheme),
                preferredBrowserSession: nil, additionalHeaderFields: [:])
            guard let token = AniList.token(callback.absoluteString) else { throw AniList.Failure(message: "no sign-in came back. Try again.") }
            try await account.connect(token)
        } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
    #endif
}

/// Release feeds: RSS from fansub groups and trackers. Each time the app opens (every half hour at
/// most), a new release of something you follow brings an alert.
struct ReleaseFeedsView: View {
    @Environment(ReleaseFeeds.self) private var feeds
    @State private var address = ""

    var body: some View {
        Form {
            Section {
                if feeds.feeds.isEmpty {
                    Text("No feeds yet.").foregroundStyle(Theme.secondaryText)
                }
                ForEach(feeds.feeds, id: \.self) { url in
                    HStack {
                        Text(url.replacingOccurrences(of: "https://", with: "")).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(role: .destructive) { feeds.remove(url) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove")
                    }
                }
                if let error = feeds.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
                }
            } footer: {
                Text("A new release of something on My List, or that your anime lists say you're watching, brings an alert when \(AppConfig.name) opens. A feed's first read only learns what's already there.")
            }
            Section("Add a Feed") {
                TextField("RSS address", text: $address)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .plainField()
                Button("Add") {
                    feeds.add(address)
                    address = ""
                    AppStores.current?.checkReleaseFeeds(force: true)
                }
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            let suggested = ReleaseFeedParser.suggestions.filter { !feeds.feeds.contains($0.url) }
            if !suggested.isEmpty {
                Section("Suggested") {
                    ForEach(suggested, id: \.url) { suggestion in
                        Button {
                            feeds.add(suggestion.url)
                            AppStores.current?.checkReleaseFeeds(force: true)
                        } label: {
                            Label(suggestion.name, systemImage: "plus.circle")
                        }
                    }
                }
            }
        }
        .clearListBackground()
        .background(Theme.Backdrop())
        .navigationTitle("Release Feeds")
    }
}
