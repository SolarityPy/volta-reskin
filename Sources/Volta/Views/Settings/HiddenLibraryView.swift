import SwiftUI

/// Settings > Library > Hidden: everything hidden on this phone, with Unhide.
struct HiddenLibraryView: View {
    @ObservedObject private var hidden = HiddenAlbumStore.shared
    @EnvironmentObject private var appState: AppState

    private var songs: [HiddenEntry] { sorted(hidden.hiddenSongs) }
    private var artists: [HiddenEntry] { sorted(hidden.hiddenArtists) }

    private var albums: [HiddenEntry] {
        hidden.hiddenAlbumIDs
            .map { hidden.albumLabels[$0] ?? HiddenEntry(id: $0, title: "Album", subtitle: "Hidden before names were kept") }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private func sorted(_ entries: [String: HiddenEntry]) -> [HiddenEntry] {
        entries.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            List {
                if songs.isEmpty && artists.isEmpty && albums.isEmpty {
                    Section {
                        Text("Nothing is hidden.")
                            .foregroundStyle(Theme.secondaryText)
                    } footer: {
                        Text("Use \"Hide from library\" in a song, album or artist menu. Hidden things are left out of search, queues, shuffle and mixes on this phone. Nothing is deleted.")
                    }
                    .listRowBackground(Theme.secondaryBackground)
                }

                if !songs.isEmpty {
                    Section("Songs") {
                        ForEach(songs) { entry in
                            row(entry) { hidden.unhideSong(id: entry.id) }
                        }
                    }
                    .listRowBackground(Theme.secondaryBackground)
                }

                if !albums.isEmpty {
                    Section {
                        ForEach(albums) { entry in
                            row(entry) { hidden.unhideAlbum(id: entry.id) }
                        }
                        NavigationLink {
                            HiddenAlbumsSettingsView(client: appState.client)
                        } label: {
                            Text("Pick albums from the whole library")
                                .foregroundStyle(Theme.primaryText)
                        }
                    } header: {
                        Text("Albums")
                    }
                    .listRowBackground(Theme.secondaryBackground)
                }

                if !artists.isEmpty {
                    Section {
                        ForEach(artists) { entry in
                            row(entry) { hidden.unhideArtist(id: entry.id) }
                        }
                    } header: {
                        Text("Artists")
                    } footer: {
                        Text("Hiding an artist hides their songs and albums too.")
                    }
                    .listRowBackground(Theme.secondaryBackground)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
        }
        .navigationTitle("Hidden")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(Theme.colorScheme)
    }

    private func row(_ entry: HiddenEntry, unhide: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button("Unhide", action: unhide)
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.accent)
        }
    }
}

/// Settings > Library > Delete from server: the address of the delete helper.
struct ServerDeleteSettingsView: View {
    @AppStorage(ServerDeleteClient.urlKey) private var savedURL = ""
    @State private var text = ""
    @State private var result: String?
    @State private var isChecking = false

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            List {
                Section {
                    Text("Navidrome never deletes files, by design, and Antra only adds them. So deleting a song from the server needs a small helper running on the server next to them. Until its address is set here, \"Delete from server\" stays disabled.")
                        .font(.footnote)
                        .foregroundStyle(Theme.primaryText)
                }
                .listRowBackground(Theme.secondaryBackground)

                Section {
                    TextField("https://antra.arabit.dev/volta-delete", text: $text)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.primaryText)
                        .onSubmit { save() }
                    Button(isChecking ? "Checking" : "Check connection") {
                        save()
                        check()
                    }
                    .foregroundStyle(Theme.accent)
                    .disabled(isChecking || text.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let result {
                        Text(result)
                            .font(.footnote)
                            .foregroundStyle(Theme.primaryText)
                            .textSelection(.enabled)
                    }
                    if !savedURL.isEmpty {
                        Button("Turn off server delete") {
                            text = ""
                            result = nil
                            save()
                        }
                        .foregroundStyle(Theme.accent)
                    }
                } header: {
                    Text("Delete helper address")
                } footer: {
                    Text("Uses the same Cloudflare Access token as Antra (Settings > Library > Antra address). A delete always asks twice and shows the file path before anything is removed. The helper only touches files inside the music folder.")
                }
                .listRowBackground(Theme.secondaryBackground)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
        }
        .navigationTitle("Delete from server")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(Theme.colorScheme)
        .onAppear { text = savedURL }
    }

    private func save() {
        ServerDeleteClient.save(text)
        text = ServerDeleteClient.savedURLString
    }

    private func check() {
        guard let client = ServerDeleteClient(address: text) else {
            result = "That isn't a valid address."
            return
        }
        isChecking = true
        result = nil
        Task {
            do {
                let health = try await client.health()
                var lines = ["Connected to \(client.baseURL.absoluteString)"]
                if let root = health.root { lines.append("Music folder: \(root)") }
                if let files = health.files { lines.append("\(files) audio files") }
                result = lines.joined(separator: "\n")
            } catch {
                result = "\(client.baseURL.absoluteString)\n\(ServerDeleteClient.describe(error))"
            }
            isChecking = false
        }
    }
}
