import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Source extensions: lists you add by address, the extensions they hold, and each one's settings.
/// An extension only finds torrents; your debrid service fetches the file and Reel plays it.
struct ExtensionsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case extensions = "Extensions"
        case repositories = "Repositories"
        var id: String { rawValue }
    }

    @Environment(AppSettings.self) private var settings
    @State private var tab: Tab = .extensions
    @State private var address = ""
    @State private var importing = false
    @State private var choosingFile = false
    @State private var updating = false
    @State private var error: String?
    @State private var note: String?
    @State private var codeShown: SourceExtension?
    @State private var settingsShown: SourceExtension?
    @State private var testing: Set<String> = []

    var body: some View {
        Form {
            Section {
                Picker("Show", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if settings.fetchAccounts.isEmpty {
                Section {
                    Label("Extensions only find torrents, and \(AppConfig.name) never downloads torrents itself. Add a debrid service that can fetch releases, and their results appear with your other sources.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Theme.warning)
                }
            }

            importSection

            switch tab {
            case .extensions: extensionsSection
            case .repositories: repositoriesSection
            }
        }
        .clearListBackground()
        .background(Theme.Backdrop())
        .navigationTitle("Source Extensions")
        #if os(iOS)
        .toolbar { if tab == .extensions && !settings.sourceExtensions.isEmpty { EditButton() } }
        #endif
        .sheet(item: $codeShown) { item in ExtensionCodeView(item: item) }
        .sheet(item: $settingsShown) { item in ExtensionSettingsView(id: item.id) }
    }

    // MARK: Import

    #if !os(tvOS)
    /// What the file picker lets you choose: scripts, and any other file, which Reel then checks.
    private static let scriptTypes: [UTType] = [UTType(filenameExtension: "js"), .javaScript, .sourceCode, .plainText, .text, .data, .item]
        .compactMap { $0 }
    #endif

    private var importSection: some View {
        Section {
            TextField("https://…/manifest.json", text: $address)
                .urlField()
                .autocorrectionDisabled()
                .plainField()
                .onSubmit(importList)
            HStack {
                Button("Import Extensions", action: importList)
                    .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || importing)
                Spacer()
                if importing { ProgressView() }
            }
            #if !os(tvOS)
            Button("Import from File…", action: chooseFile)
                .disabled(importing)
            #if os(macOS)
                .fileImporter(isPresented: $choosingFile, allowedContentTypes: Self.scriptTypes, allowsMultipleSelection: false) { result in
                    switch result {
                    case let .success(urls): if let url = urls.first { importFile(url) }
                    case let .failure(failure): error = failure.localizedDescription
                    }
                }
            #endif
            #endif
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
            }
            if let note {
                Label(note, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.cached).font(.footnote)
            }
        } header: {
            Text("Import")
        } footer: {
            Text("Paste the address of an extension list, which ends in manifest.json, or import an extension's script (.js) from a file on this device. \(AppConfig.name) has none built in. Extensions run locked down: they can make web requests and nothing else, and never see your debrid keys. They only find torrents; your debrid service fetches the file, and \(AppConfig.name) plays it from there.")
        }
    }

    // MARK: Extensions

    private var extensionsSection: some View {
        Section("Installed") {
            if settings.sourceExtensions.isEmpty {
                Text("None yet. Import a list above.").foregroundStyle(Theme.secondaryText)
            }
            ForEach(Bindable(settings).sourceExtensions) { $item in
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $item.enabled) { ExtensionRow(item: item, outcome: ExtensionActivity.shared.outcomes[item.id], testing: testing.contains(item.id)) }
                    #if !os(tvOS)
                    HStack(spacing: 18) {
                        Button { codeShown = item } label: { Label("Code", systemImage: "chevron.left.forwardslash.chevron.right") }
                        if !item.options.isEmpty {
                            Button { settingsShown = item } label: { Label("Settings", systemImage: "gearshape") }
                        }
                        Button { test(item) } label: { Label("Check", systemImage: "stethoscope") }
                            .disabled(testing.contains(item.id))
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .font(.subheadline)
                    #endif
                }
                #if os(tvOS)
                .contextMenu {
                    Button { codeShown = item } label: { Label("View Code", systemImage: "chevron.left.forwardslash.chevron.right") }
                    if !item.options.isEmpty {
                        Button { settingsShown = item } label: { Label("Settings", systemImage: "gearshape") }
                    }
                    Button { test(item) } label: { Label("Check", systemImage: "stethoscope") }
                    Button(role: .destructive) { remove([item.id]) } label: { Label("Remove", systemImage: "trash") }
                }
                #endif
            }
            #if !os(tvOS)
            .onDelete { offsets in remove(offsets.map { settings.sourceExtensions[$0].id }) }
            .onMove { settings.sourceExtensions.move(fromOffsets: $0, toOffset: $1) }
            #endif
        }
    }

    // MARK: Repositories

    @ViewBuilder private var repositoriesSection: some View {
        Section {
            if settings.extensionRepositories.isEmpty {
                Text("None yet. Import a list above.").foregroundStyle(Theme.secondaryText)
            }
            ForEach(settings.extensionRepositories) { repository in
                VStack(alignment: .leading, spacing: 3) {
                    Text(repository.url.host ?? repository.url.absoluteString)
                    Text(repository.url.path).font(.caption).foregroundStyle(Theme.secondaryText).lineLimit(1).truncationMode(.middle)
                    let count = settings.sourceExtensions.filter { $0.source == repository.url }.count
                    Text(([ "\(count) extension\(count == 1 ? "" : "s")" ] + [repository.lastChecked.map { "checked \($0.formatted(.relative(presentation: .named)))" }].compactMap { $0 })
                        .joined(separator: " · "))
                        .font(.caption2).foregroundStyle(Theme.secondaryText)
                    if repository.url.scheme == "http" {
                        Label("Not encrypted: what it sends can be changed on the way.", systemImage: "lock.open")
                            .font(.caption2).foregroundStyle(Theme.warning)
                    }
                }
                #if os(tvOS)
                .contextMenu {
                    Button(role: .destructive) { removeRepository(repository) } label: { Label("Remove", systemImage: "trash") }
                }
                #endif
            }
            #if !os(tvOS)
            .onDelete { offsets in offsets.map { settings.extensionRepositories[$0] }.forEach(removeRepository) }
            #endif
        } header: {
            Text("Lists")
        } footer: {
            Text("Removing a list removes the extensions it added.")
        }

        Section {
            HStack {
                Button("Check for Updates", action: checkForUpdates)
                    .disabled(updating || settings.sourceExtensions.isEmpty)
                Spacer()
                if updating { ProgressView() }
            }
        } footer: {
            Text("Downloads newer versions of your extensions from their lists. Each keeps whether it's on and its settings. One imported from a file changes only when you import its file again.")
        }
    }

    // MARK: Actions

    private func importList() {
        let text = address
        importing = true
        error = nil
        note = nil
        Task {
            defer { importing = false }
            do {
                let found = try await ExtensionInstaller.install(from: text)
                let list = try found.first?.source ?? ExtensionManifest.address(text)
                for fresh in found { await add(fresh) }
                if let index = settings.extensionRepositories.firstIndex(where: { $0.url == list }) {
                    settings.extensionRepositories[index].lastChecked = Date()
                } else {
                    settings.extensionRepositories.append(ExtensionRepository(url: list, lastChecked: Date()))
                }
                address = ""
                note = "Added \(found.count) extension\(found.count == 1 ? "" : "s")."
                tab = .extensions
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Puts a new or newer extension in the list, keeping whether it was on and its settings.
    private func add(_ fresh: SourceExtension) async {
        if let index = settings.sourceExtensions.firstIndex(where: { $0.id == fresh.id }) {
            let old = settings.sourceExtensions[index]
            var replaced = fresh
            replaced.enabled = old.enabled
            replaced.settings = old.settings.filter { key, _ in fresh.options.contains { $0.key == key } }
            settings.sourceExtensions[index] = replaced
        } else {
            settings.sourceExtensions.append(fresh)
        }
        await ExtensionHost.shared.forget(fresh.id)
    }

    #if !os(tvOS)
    private func chooseFile() {
        error = nil
        note = nil
        #if os(iOS)
        // UIKit's own picker, opened from the screen in front: SwiftUI's file importer inside this
        // form opened but wouldn't take the file you tapped. A copy is handed back, so a file in
        // iCloud Drive or another app's folder reads without asking that app.
        ScriptFilePicker.pick(types: Self.scriptTypes) { url in
            if let url { importFile(url) }
        }
        #else
        choosingFile = true
        #endif
    }
    #endif

    private func importFile(_ url: URL) {
        importing = true
        error = nil
        note = nil
        Task {
            defer { importing = false }
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                guard data.count <= ExtensionManifest.maxCodeBytes else { throw ExtensionError.codeTooLarge }
                let fresh = try ExtensionInstaller.importFile(data, named: url.lastPathComponent)
                let replacing = settings.sourceExtensions.contains { $0.id == fresh.id }
                await add(fresh)
                ExtensionActivity.shared.forget(fresh.id)
                note = replacing ? "Replaced \(fresh.name) with the new file." : "Added \(fresh.name)."
                tab = .extensions
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func checkForUpdates() {
        updating = true
        error = nil
        note = nil
        let current = settings.sourceExtensions
        Task {
            defer { updating = false }
            let result = await ExtensionInstaller.update(current)
            for (old, new) in zip(current, result.extensions) where old != new {
                if let index = settings.sourceExtensions.firstIndex(where: { $0.id == old.id }) {
                    var merged = new
                    merged.enabled = settings.sourceExtensions[index].enabled
                    settings.sourceExtensions[index] = merged
                }
                await ExtensionHost.shared.forget(old.id)
            }
            for index in settings.extensionRepositories.indices { settings.extensionRepositories[index].lastChecked = Date() }
            switch (result.updated, result.failed) {
            case (0, 0): note = "Everything is up to date."
            case (let updated, 0): note = "Updated \(updated) extension\(updated == 1 ? "" : "s")."
            case (let updated, let failed): error = "Updated \(updated); \(failed) couldn't be checked. Their lists may be down."
            }
        }
    }

    private func test(_ item: SourceExtension) {
        testing.insert(item.id)
        Task {
            try? await ExtensionHost.shared.test(item)
            testing.remove(item.id)
        }
    }

    private func remove(_ ids: [String]) {
        settings.sourceExtensions.removeAll { ids.contains($0.id) }
        for id in ids {
            ExtensionStore.remove(id)
            ExtensionActivity.shared.forget(id)
            Task { await ExtensionHost.shared.forget(id) }
        }
    }

    private func removeRepository(_ repository: ExtensionRepository) {
        settings.extensionRepositories.removeAll { $0.url == repository.url }
        remove(settings.sourceExtensions.filter { $0.source == repository.url }.map(\.id))
    }
}

/// One extension: its icon, name, version, what it offers and how its last search went.
private struct ExtensionRow: View {
    let item: SourceExtension
    let outcome: ExtensionActivity.Outcome?
    let testing: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.name).font(.headline)
                    if testing { ProgressView().smallControl(.mini) } else { statusDot }
                }
                Text(item.isFromFile ? "From a file" : "\(item.id) · v\(item.version)").font(.caption).foregroundStyle(Theme.secondaryText)
                HStack(spacing: 6) {
                    ExtensionTag(text: "Torrent", tint: Theme.accent)
                    if let accuracy = item.accuracy {
                        ExtensionTag(text: "\(accuracy.capitalized) accuracy", tint: accuracy == "high" ? Theme.cached : accuracy == "low" ? Theme.warning : Theme.secondaryText)
                    }
                    if item.deprecated { ExtensionTag(text: "Deprecated", tint: Theme.problem) }
                    if let media = mediaLabel { ExtensionTag(text: media, tint: Theme.secondaryText) }
                    if !item.languageFlags.isEmpty { Text(item.languageFlags).font(.caption) }
                }
                if let summary = item.summary, !summary.isEmpty {
                    Text(summary).font(.caption2).foregroundStyle(Theme.secondaryText).lineLimit(2)
                }
                if let outcome, !outcome.working, let message = outcome.message {
                    Text(message).font(.caption2).foregroundStyle(Theme.problem).lineLimit(2)
                }
            }
        }
    }

    private var mediaLabel: String? {
        switch item.media {
        case "sub": return "Sub"
        case "dub": return "Dub"
        case "both": return "Sub & Dub"
        default: return nil
        }
    }

    private var statusDot: some View {
        let color: Color = outcome.map { $0.working ? Theme.cached : Theme.problem } ?? Theme.secondaryText.opacity(0.5)
        return Circle().fill(color).frame(width: 8, height: 8)
            .accessibilityLabel(outcome.map { $0.working ? "Working" : "Failed" } ?? "Not used yet")
    }

    @ViewBuilder private var icon: some View {
        Group {
            if let url = item.icon {
                AsyncImage(url: url) { image in image.resizable().scaledToFit() } placeholder: { placeholder }
            } else {
                placeholder
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 9).fill(Theme.surface)
            .overlay(Image(systemName: "puzzlepiece.extension").foregroundStyle(Theme.secondaryText))
    }
}

private struct ExtensionTag: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
            .lineLimit(1)
    }
}

/// The extension's script as it is stored on this device, to read before trusting it.
struct ExtensionCodeView: View {
    let item: SourceExtension
    @Environment(\.dismiss) private var dismiss
    private static let shownLimit = 200_000

    var body: some View {
        NavigationStack {
            ScrollView([.vertical, .horizontal]) {
                Text(code)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    #if !os(tvOS)
                    .textSelection(.enabled)
                    #endif
            }
            .background(Theme.Backdrop())
            .navigationTitle(item.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var code: String {
        guard let text = try? ExtensionStore.code(for: item.id) else {
            return ExtensionError.codeMissing.localizedDescription
        }
        guard text.count > Self.shownLimit else { return text }
        return String(text.prefix(Self.shownLimit)) + "\n\n… (\(text.count - Self.shownLimit) more characters)"
    }
}

/// The settings an extension declares, with yours in place of its defaults.
struct ExtensionSettingsView: View {
    let id: String
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let index = settings.sourceExtensions.firstIndex(where: { $0.id == id }) {
                    let item = settings.sourceExtensions[index]
                    Section {
                        ForEach(item.options) { option in
                            field(option, index: index)
                        }
                    } footer: {
                        Text("These go to the extension with each search.")
                    }
                    Section {
                        Button("Reset to Defaults", role: .destructive) { settings.sourceExtensions[index].settings = [:] }
                            .disabled(item.settings.isEmpty)
                    }
                }
            }
            .clearListBackground()
            .background(Theme.Backdrop())
            .navigationTitle(settings.sourceExtensions.first { $0.id == id }?.name ?? "Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder private func field(_ option: ExtensionOption, index: Int) -> some View {
        let value = Binding<ExtensionValue?>(
            get: { settings.sourceExtensions[index].effectiveSettings[option.key] },
            set: { settings.sourceExtensions[index].settings[option.key] = $0 }
        )
        switch option.kind {
        case .boolean:
            Toggle(option.label, isOn: Binding<Bool>(
                get: { if case let .flag(flag)? = value.wrappedValue { return flag } else { return false } },
                set: { value.wrappedValue = .flag($0) }))
        case .number:
            LabeledContent(option.label) {
                TextField(option.label, value: Binding<Double>(
                    get: { if case let .number(number)? = value.wrappedValue { return number } else { return Double(value.wrappedValue?.text ?? "") ?? 0 } },
                    set: { value.wrappedValue = .number($0) }), format: .number)
                    .multilineTextAlignment(.trailing)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
            }
        case .select:
            Picker(option.label, selection: Binding<String>(
                get: { value.wrappedValue?.text ?? option.choices.first ?? "" },
                set: { value.wrappedValue = .text($0) })) {
                ForEach(option.choices, id: \.self) { Text($0).tag($0) }
            }
        case .string:
            VStack(alignment: .leading, spacing: 4) {
                Text(option.label).font(.subheadline)
                TextField(option.key, text: Binding<String>(
                    get: { value.wrappedValue?.text ?? "" },
                    set: { value.wrappedValue = .text($0) }))
                    .plainField()
            }
        }
    }
}

#if os(iOS)
/// The system file picker, presented straight from the frontmost screen rather than through a
/// SwiftUI presentation, so the page's sheets and form rows can't swallow the file you pick.
@MainActor
enum ScriptFilePicker {
    private static var current: Delegate?

    static func pick(types: [UTType], completion: @escaping @MainActor (URL?) -> Void) {
        guard let top = frontmost() else { completion(nil); return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        let delegate = Delegate(completion: completion)
        picker.delegate = delegate
        current = delegate
        top.present(picker, animated: true)
    }

    private static func frontmost() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.filter { $0.activationState == .foregroundActive }.flatMap(\.windows) + scenes.flatMap(\.windows)
        var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    @MainActor
    final class Delegate: NSObject, UIDocumentPickerDelegate {
        private let completion: @MainActor (URL?) -> Void
        init(completion: @escaping @MainActor (URL?) -> Void) { self.completion = completion }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            completion(urls.first)
            ScriptFilePicker.current = nil
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            completion(nil)
            ScriptFilePicker.current = nil
        }
    }
}
#endif
