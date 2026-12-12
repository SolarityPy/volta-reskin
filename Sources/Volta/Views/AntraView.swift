import SwiftUI
import UIKit

/// Get music: search Antra, queue songs and albums, and watch the downloads.
struct AntraView: View {
    var initialQuery: String = ""

    @ObservedObject private var store = AntraStore.shared
    @EnvironmentObject private var appState: AppState

    @State private var tab = 0
    @State private var query = ""
    @State private var searchType = "all"
    @State private var results: [AntraSearchResult] = []
    @State private var hasSearched = false
    @State private var isSearching = false
    @State private var searchFailed: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var albumTracks: [String: [AntraSearchResult]] = [:]
    @State private var loadingAlbums: Set<String> = []
    @State private var queuedResults: Set<String> = []
    @State private var didStart = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                Picker("View", selection: $tab) {
                    Text("Search").tag(0)
                    Text(queueTabTitle).tag(1)
                    Text("Apple Music").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)

                if store.connection == .unreachable {
                    unreachableBanner
                }
                if let status = store.pendingStatus {
                    pendingBanner(status)
                }

                if tab == 0 {
                    searchTab
                } else if tab == 1 {
                    AntraQueueList()
                } else {
                    AppleMusicSyncList()
                }
            }
        }
        .navigationTitle("Get music")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    AntraSettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Antra settings")
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(Theme.colorScheme)
        .onAppear {
            store.retain()
            guard !didStart else { return }
            didStart = true
            query = initialQuery
            if !initialQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                runSearch()
            } else {
                searchFocused = true
            }
        }
        .onDisappear { store.release() }
        .alert(
            "Antra",
            isPresented: Binding(get: { store.notice != nil }, set: { if !$0 { store.notice = nil } })
        ) {
            Button("OK", role: .cancel) { store.notice = nil }
        } message: {
            Text(store.notice ?? "")
        }
    }

    private var queueTabTitle: String {
        let active = store.items.filter(\.isActive).count
        return active > 0 ? "Queue (\(active))" : "Queue"
    }

    // MARK: Banners

    private var unreachableBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(AntraClient.accessClientID.isEmpty
                 ? "Can't reach Antra. Is Tailscale on?"
                 : "Can't reach Antra. Check the address and the Access token.")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.primaryText)
            Text(AntraClient.savedBaseURLString)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
            Button("Try again") {
                store.reconnect()
                if hasSearched || !query.isEmpty { runSearch() }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Theme.secondaryBackground)
    }

    private func pendingBanner(_ status: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(status)
                .font(.subheadline)
                .foregroundStyle(Theme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(store.pendingPlay?.failed == true ? "Dismiss" : "Don't play") {
                store.cancelPendingPlay()
            }
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryText)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Theme.secondaryBackground)
    }

    // MARK: Search

    private var searchTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.secondaryText)
                TextField("Song, album or artist", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .foregroundStyle(Theme.primaryText)
                    .onSubmit { runSearch() }
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.secondaryText)
                    }
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.secondaryBackground)
            .padding(.horizontal, 20)

            Picker("Type", selection: $searchType) {
                Text("All").tag("all")
                Text("Songs").tag("track")
                Text("Albums").tag("album")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .onChangeCompat(of: searchType) { _, _ in
                if hasSearched { runSearch() }
            }

            if isSearching {
                VStack(alignment: .leading, spacing: 10) {
                    ProgressView().tint(Theme.accent)
                    Text("Searching the stores. This can take a few seconds.")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                Spacer()
            } else if let searchFailed {
                Text(searchFailed)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                Spacer()
            } else if hasSearched && results.isEmpty {
                Text("Nothing found for \"\(query)\".")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                Spacer()
            } else if !hasSearched {
                Text("Tap a song to download it and play it when it's ready. Antra downloads one at a time, lossless, about 30 seconds to 3 minutes each.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                Spacer()
            } else {
                resultList
            }
        }
    }

    private var resultList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(results) { result in
                    resultRow(result, indent: false)
                    if result.isAlbum, let tracks = albumTracks[result.id] {
                        if tracks.isEmpty {
                            Text("No track list for this album.")
                                .font(.footnote)
                                .foregroundStyle(Theme.secondaryText)
                                .padding(.leading, 84)
                                .padding(.vertical, 8)
                        }
                        ForEach(tracks) { track in
                            resultRow(track, indent: true)
                        }
                    }
                    Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 84)
                }
                Color.clear.frame(height: 100)
            }
        }
        .scrollDismissesKeyboardCompat()
    }

    private func resultRow(_ result: AntraSearchResult, indent: Bool) -> some View {
        let state = rowState(result)
        return HStack(spacing: 12) {
            if indent {
                Color.clear.frame(width: 52, height: 1)
            } else {
                AntraCover(url: result.thumbnailURL, side: 52)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(result.title)
                    .font(indent ? .subheadline : .body)
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                Text(subtitle(result, indent: indent))
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                if let line = state.line {
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(state.accent ? Theme.accent : Theme.secondaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if result.isAlbum {
                Button {
                    toggleAlbum(result)
                } label: {
                    Group {
                        if loadingAlbums.contains(result.id) {
                            ProgressView().tint(Theme.secondaryText)
                        } else {
                            Image(systemName: albumTracks[result.id] == nil ? "chevron.down" : "chevron.up")
                                .foregroundStyle(Theme.secondaryText)
                        }
                    }
                    .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show tracks")
            }
            if state.canQueue {
                Button {
                    queueOnly(result)
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(result.isAlbum ? "Download album" : "Download without playing")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { tapped(result) }
    }

    private func subtitle(_ result: AntraSearchResult, indent: Bool) -> String {
        var parts: [String] = []
        if result.isAlbum {
            parts.append("Album")
            if !result.artist.isEmpty { parts.append(result.artist) }
            if !result.year.isEmpty { parts.append(result.year) }
            if result.trackCount > 0 { parts.append("\(result.trackCount) songs") }
        } else {
            if !result.artist.isEmpty { parts.append(result.artist) }
            if !indent, !result.album.isEmpty { parts.append(result.album) }
            if result.durationMs > 0 {
                let seconds = result.durationMs / 1000
                parts.append(String(format: "%d:%02d", seconds / 60, seconds % 60))
            }
        }
        if result.isExplicit { parts.append("E") }
        return parts.joined(separator: " · ")
    }

    private struct RowState {
        var line: String?
        var accent = false
        var canQueue = true
    }

    private func rowState(_ result: AntraSearchResult) -> RowState {
        if let item = queueItem(for: result) {
            switch item.state {
            case "done":
                return RowState(line: "Downloaded", accent: false, canQueue: false)
            case "failed":
                return RowState(line: "Failed. Retry it in Queue.", accent: false, canQueue: false)
            case "retrying":
                return RowState(line: "No source yet, Antra keeps trying", accent: false, canQueue: false)
            default:
                return RowState(line: "Downloading, \(store.waitText(for: item))", accent: true, canQueue: false)
            }
        }
        if result.inLibrary {
            return RowState(line: "In library", accent: false, canQueue: false)
        }
        if queuedResults.contains(result.id) {
            return RowState(line: "Queued", accent: true, canQueue: false)
        }
        return RowState()
    }

    private func queueItem(for result: AntraSearchResult) -> AntraQueueItem? {
        guard !result.url.isEmpty else { return nil }
        return store.items.last { $0.url == result.url }
    }

    // MARK: Actions

    private func runSearch() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        searchFocused = false
        searchTask?.cancel()
        isSearching = true
        searchFailed = nil
        let type = searchType
        searchTask = Task {
            guard let client = AntraClient.current else {
                isSearching = false
                searchFailed = "The Antra address in settings isn't a valid URL."
                return
            }
            do {
                let found = try await client.search(text, type: type)
                guard !Task.isCancelled else { return }
                results = found
                albumTracks = [:]
                hasSearched = true
                isSearching = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                isSearching = false
                searchFailed = AntraStore.message(for: error)
                if case AntraError.unreachable = error { store.reconnect() }
            }
        }
    }

    private func tapped(_ result: AntraSearchResult) {
        if result.isAlbum {
            toggleAlbum(result)
            return
        }
        if result.inLibrary || queueItem(for: result)?.isDone == true {
            playFromLibrary(result)
            return
        }
        guard rowState(result).canQueue else {
            // Already downloading: make it the one that plays when ready.
            if let item = queueItem(for: result), item.isActive {
                Task { await store.getAndPlay(result) }
            }
            return
        }
        queuedResults.insert(result.id)
        Task { await store.getAndPlay(result) }
    }

    private func queueOnly(_ result: AntraSearchResult) {
        queuedResults.insert(result.id)
        Task {
            let created = await store.enqueue([result])
            if created.isEmpty && store.connection == .unreachable {
                queuedResults.remove(result.id)
            }
        }
    }

    private func playFromLibrary(_ result: AntraSearchResult) {
        guard let client = appState.client else { return }
        Task {
            if let song = await AntraStore.findSong(title: result.title, artist: result.artist, service: client) {
                appState.audioPlayer.play(song: song)
            } else {
                store.notice = "Antra says \"\(result.title)\" is in the library, but the server hasn't listed it yet."
            }
        }
    }

    private func toggleAlbum(_ result: AntraSearchResult) {
        if albumTracks[result.id] != nil {
            albumTracks[result.id] = nil
            return
        }
        guard !loadingAlbums.contains(result.id), let client = AntraClient.current else { return }
        loadingAlbums.insert(result.id)
        Task {
            let tracks = (try? await client.albumTracks(source: result.source, id: result.remoteID)) ?? []
            loadingAlbums.remove(result.id)
            albumTracks[result.id] = tracks
        }
    }
}

// MARK: - Queue

struct AntraQueueList: View {
    @ObservedObject private var store = AntraStore.shared

    private var ordered: [AntraQueueItem] {
        let active = store.items.filter(\.isActive)
        let finished = store.items.filter(\.isFinished).reversed()
        return active + finished
    }

    var body: some View {
        if store.items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(store.connection == .unreachable ? "No queue to show." : "Nothing in the queue.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 20)
            .padding(.top, 12)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    HStack {
                        if store.isScanning {
                            Text("Adding new songs to your library")
                                .font(.footnote)
                                .foregroundStyle(Theme.secondaryText)
                        }
                        Spacer()
                        if store.items.contains(where: \.isFinished) {
                            Button("Clear finished") { store.clearFinished() }
                                .font(.subheadline)
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)

                    ForEach(ordered) { item in
                        AntraQueueRow(item: item)
                        Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 84)
                    }
                    Color.clear.frame(height: 100)
                }
            }
        }
    }
}

private struct AntraQueueRow: View {
    let item: AntraQueueItem
    @ObservedObject private var store = AntraStore.shared

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AntraCover(url: item.thumbnailURL, side: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title.isEmpty ? item.url : item.title)
                    .font(.body)
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                if !item.artist.isEmpty {
                    Text(item.artist)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                statusLine
                if item.tracksTotal > 1 {
                    Text(trackCounts)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Theme.secondaryText)
                }
                if (item.isFailed || item.isRetrying), !item.lastError.isEmpty {
                    Text(item.lastError)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(3)
                }
            }
            Spacer(minLength: 8)
            Menu {
                if item.isRetrying || item.isFailed {
                    Button("Retry now") { store.retry(item) }
                    Button("Retry, allow lossy") { store.retry(item, allowLossy: true) }
                }
                if item.isActive {
                    Button("Cancel", role: .destructive) { store.cancel(item) }
                } else {
                    Button("Remove", role: .destructive) { store.cancel(item) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Actions")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private var trackCounts: String {
        var text = "\(item.tracksOK) of \(item.tracksTotal) songs"
        if item.tracksFailed > 0 { text += ", \(item.tracksFailed) failed" }
        if item.tracksSkipped > 0 { text += ", \(item.tracksSkipped) skipped" }
        return text
    }

    @ViewBuilder
    private var statusLine: some View {
        switch item.state {
        case "running":
            Text(runningText)
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .lineLimit(2)
        case "retrying":
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(retryText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Theme.primaryText)
            }
        case "done":
            Text(item.quality.isEmpty ? "Done" : "Done, \(item.quality)")
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
        case "failed":
            Text("Failed")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.error)
        default:
            Text("Queued, \(store.waitText(for: item))")
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
        }
    }

    private var runningText: String {
        let phase: String
        switch item.phase {
        case "searching": phase = "Searching"
        case "downloading": phase = "Downloading"
        case "verifying": phase = "Checking the file"
        default: phase = "Starting"
        }
        return item.detail.isEmpty ? phase : "\(phase): \(item.detail)"
    }

    private var retryText: String {
        guard let next = item.nextAttemptAt else { return "No source yet, will try again" }
        let seconds = Int(next - store.serverNow().timeIntervalSince1970)
        if seconds <= 0 { return "Trying again now" }
        let text: String
        if seconds >= 3600 {
            text = "\(seconds / 3600) h \((seconds % 3600) / 60) min"
        } else if seconds >= 60 {
            text = "\(seconds / 60) min \(seconds % 60) s"
        } else {
            text = "\(seconds) s"
        }
        return "No source yet, tries again in \(text)"
    }
}

// MARK: - Apple Music playlists

/// Linked Apple Music playlists: paste a link, Volta downloads what's missing
/// and keeps a playlist with the same name on the server filled in.
struct AppleMusicSyncList: View {
    @ObservedObject private var sync = AppleMusicSyncStore.shared
    @State private var link = ""
    @State private var isAdding = false
    @State private var expanded: Set<String> = []
    @State private var removing: AppleMusicLinkedPlaylist?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Add Apple Music playlist")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.primaryText)
                    TextField("music.apple.com link", text: $link)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.primaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Theme.secondaryBackground)
                        .onSubmit { add() }
                    HStack(spacing: 20) {
                        Button(isAdding ? "Reading" : "Add") { add() }
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .disabled(isAdding || link.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Paste") {
                            if let text = UIPasteboard.general.string { link = text }
                        }
                        .foregroundStyle(Theme.accent)
                    }
                    Text("In Apple Music: Share playlist > Copy link. The playlist has to be shared so its page is public. Volta reads the song list from that page, downloads the songs you don't have with Antra, and fills a playlist with the same name on your server. It only adds songs; removing one in Apple Music doesn't remove it here.")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)

                ForEach(sync.playlists) { playlist in
                    Rectangle().fill(Theme.line).frame(height: 1)
                    row(playlist)
                }
                Rectangle().fill(Theme.line).frame(height: 1)
                AppleMusicSendSection()
                Color.clear.frame(height: 100)
            }
        }
        .alert(
            "Apple Music",
            isPresented: Binding(get: { sync.notice != nil }, set: { if !$0 { sync.notice = nil } })
        ) {
            Button("OK", role: .cancel) { sync.notice = nil }
        } message: {
            Text(sync.notice ?? "")
        }
        .confirmationDialog(
            "Stop syncing \"\(removing?.name ?? "")\"?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove link", role: .destructive) {
                if let removing { sync.remove(removing.id) }
                removing = nil
            }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: {
            Text("The playlist on your server and its songs stay.")
        }
    }

    private func add() {
        let text = link
        guard !isAdding, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isAdding = true
        Task {
            await sync.add(link: text)
            isAdding = false
            if sync.notice == nil { link = "" }
        }
    }

    private func row(_ playlist: AppleMusicLinkedPlaylist) -> some View {
        let busy = sync.isSyncing(playlist.id)
        let notFound = playlist.notFound
        return VStack(alignment: .leading, spacing: 6) {
            Text(playlist.name)
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.primaryText)
            Text(summary(playlist))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(Theme.secondaryText)
            if let step = sync.progress[playlist.id] {
                Text(step)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(Theme.accent)
            } else if let last = playlist.lastSynced {
                Text("Checked \(last.formatted(.relative(presentation: .named)))")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
            if playlist.statedCount > playlist.listedCount {
                Text("Apple's page only lists the first \(playlist.listedCount) of \(playlist.statedCount) songs, so the rest can't be synced.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
            HStack(spacing: 20) {
                Button(busy ? "Syncing" : "Sync now") {
                    Task { await sync.sync(playlist.id, quiet: false) }
                }
                .foregroundStyle(Theme.accent)
                .disabled(busy)
                if !notFound.isEmpty {
                    Button(expanded.contains(playlist.id) ? "Hide missing" : "Show \(notFound.count) missing") {
                        if expanded.contains(playlist.id) {
                            expanded.remove(playlist.id)
                        } else {
                            expanded.insert(playlist.id)
                        }
                    }
                    .foregroundStyle(Theme.accent)
                }
                Spacer()
                Button("Remove") { removing = playlist }
                    .foregroundStyle(Theme.secondaryText)
            }
            .font(.subheadline)
            .padding(.top, 4)
            if expanded.contains(playlist.id) {
                ForEach(notFound) { track in
                    Text(track.artist.isEmpty ? track.title : "\(track.title), \(track.artist)")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func summary(_ playlist: AppleMusicLinkedPlaylist) -> String {
        var parts = ["\(playlist.inLibraryCount) of \(playlist.tracks.count) in your library"]
        if playlist.downloadingCount > 0 { parts.append("\(playlist.downloadingCount) downloading") }
        if !playlist.notFound.isEmpty { parts.append("\(playlist.notFound.count) not found") }
        return parts.joined(separator: ", ")
    }
}

/// Volta to Apple Music: songs waiting to be handed to the user's Shortcut.
struct AppleMusicSendSection: View {
    @ObservedObject private var send = AppleMusicSendStore.shared
    @AppStorage(AppleMusicSendStore.shortcutNameKey) private var shortcutName = ""
    @State private var showSteps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Send to Apple Music")
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.primaryText)
            Text("Apple doesn't let other apps add to an Apple Music playlist, so Volta hands songs to a Shortcut you build once. When you add a song to a linked playlist in Volta it waits here until you send it. Adds only: removing a song in Volta doesn't remove it in Apple Music, and Volta can't see whether the Shortcut found the song.")
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
            TextField(AppleMusicSendStore.defaultShortcutName, text: $shortcutName)
                .autocorrectionDisabled()
                .foregroundStyle(Theme.primaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Theme.secondaryBackground)
            Button(showSteps ? "Hide the Shortcut steps" : "How to build the Shortcut") {
                showSteps.toggle()
            }
            .font(.subheadline)
            .foregroundStyle(Theme.accent)
            if showSteps {
                Text(Self.steps)
                    .font(.footnote)
                    .foregroundStyle(Theme.primaryText)
                    .textSelection(.enabled)
            }

            if send.pending.isEmpty {
                Text("Nothing waiting to send.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.top, 4)
            } else {
                ForEach(send.pendingPlaylists, id: \.self) { name in
                    let count = send.pendingCount(for: name)
                    HStack(spacing: 20) {
                        Text("\(count) \(count == 1 ? "song" : "songs") for \(name.isEmpty ? "your library" : name)")
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(Theme.primaryText)
                        Spacer()
                        Button("Send") { send.send(playlistName: name) }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                        Button("Discard") { send.discard(playlistName: name) }
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .alert(
            "Shortcuts",
            isPresented: Binding(get: { send.notice != nil }, set: { if !$0 { send.notice = nil } })
        ) {
            Button("OK", role: .cancel) { send.notice = nil }
        } message: {
            Text(send.notice ?? "")
        }
    }

    static let steps = """
    Volta sends text: the playlist name on line 1, then one "title - artist" per line.

    In the Shortcuts app, make a shortcut with exactly the name above, then add these actions in order:
    1. Split Text: split Shortcut Input by New Lines.
    2. Get Item from List: First Item. Set Variable "Playlist" to it.
    3. Get Item from List: Items in Range 2 to the last item of the Split Text result.
    4. Repeat with Each (of those items):
       a. Search iTunes Store for Repeat Item. Category Music, Search By All, Results Songs, 1 item.
       b. Add to Playlist: add the iTunes Products from step a to your playlist. Pick the playlist in the action.
    5. End Repeat.

    For more than one playlist, wrap step b in If "Playlist" is "name" blocks, one per playlist. If line 1 is empty, the song came from a song's menu: add it to your library or a default playlist.

    This could not be tested from here. The part most likely to need adjusting is step 4b, whether Add to Playlist accepts the iTunes Store result on your iOS version.
    """
}

// MARK: - Pieces

struct AntraCover: View {
    let url: URL?
    let side: CGFloat

    var body: some View {
        ZStack {
            Rectangle().fill(Theme.secondaryBackground)
            if let url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Color.clear
                    }
                }
            } else {
                Image(systemName: "music.note")
                    .foregroundStyle(Theme.faint)
            }
        }
        .frame(width: side, height: side)
        .clipped()
    }
}

/// The row under Volta's own search results.
struct AntraSearchPrompt: View {
    let query: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 22))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not in your library?")
                        .font(.body)
                        .foregroundStyle(Theme.primaryText)
                    Text("Get \"\(query)\" with Antra")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings

struct AntraSettingsView: View {
    @AppStorage(AntraClient.baseURLKey) private var savedURL = ""
    @State private var text = ""
    @AppStorage(AntraClient.accessClientIDKey) private var accessClientID = ""
    @State private var accessSecret = ""
    @State private var testResult: String?
    @State private var isTesting = false
    @ObservedObject private var store = AntraStore.shared

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            List {
                Section {
                    TextField(AntraClient.defaultBaseURL, text: $text)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.primaryText)
                        .onSubmit { save() }
                    Button(isTesting ? "Checking" : "Check connection") {
                        saveSecret()
                        save()
                        test()
                    }
                    .foregroundStyle(Theme.accent)
                    .disabled(isTesting)
                    if let testResult {
                        Text(testResult)
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    if text.trimmingCharacters(in: .whitespaces) != AntraClient.defaultBaseURL, !text.isEmpty {
                        Button("Use the default address") {
                            text = AntraClient.defaultBaseURL
                            save()
                        }
                        .foregroundStyle(Theme.accent)
                    }
                } header: {
                    Text("Antra address")
                } footer: {
                    Text("Antra finds and downloads songs into your library. It is plain http on your tailnet with no login, so this phone has to be on Tailscale. When a download finishes, Volta asks the music server to rescan so the song shows up right away.")
                }
                .listRowBackground(Theme.secondaryBackground)

                Section {
                    TextField("Client ID", text: $accessClientID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.primaryText)
                    SecureField("Client secret", text: $accessSecret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.primaryText)
                        .onSubmit { saveSecret() }
                } header: {
                    Text("Cloudflare Access token")
                } footer: {
                    Text("Only for a public address like https://antra.arabit.dev behind Cloudflare Access. Paste a service token's ID and secret and Volta sends them with every request, so it works without Tailscale. Leave both empty on the tailnet. The secret is kept in the keychain.")
                }
                .listRowBackground(Theme.secondaryBackground)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
        }
        .navigationTitle("Antra")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(Theme.colorScheme)
        .onAppear {
            text = AntraClient.savedBaseURLString
            accessSecret = AntraClient.accessClientSecret
        }
        .onDisappear {
            saveSecret()
            save()
        }
    }

    private func saveSecret() {
        guard accessSecret.trimmingCharacters(in: .whitespacesAndNewlines) != AntraClient.accessClientSecret else { return }
        AntraClient.saveAccessClientSecret(accessSecret)
        store.reconnect()
    }

    private func save() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed == AntraClient.defaultBaseURL ? "" : trimmed
        guard value != savedURL else { return }
        savedURL = value
        store.reconnect()
    }

    private func test() {
        guard let client = AntraClient.current else {
            testResult = "That isn't a valid address."
            return
        }
        isTesting = true
        testResult = nil
        Task {
            do {
                let queue = try await client.queue()
                testResult = "Connected. \(queue.items.count) in the queue."
            } catch {
                testResult = AntraStore.message(for: error)
            }
            isTesting = false
        }
    }
}

private extension View {
    @ViewBuilder
    func scrollDismissesKeyboardCompat() -> some View {
        if #available(iOS 16.0, *) {
            scrollDismissesKeyboard(.immediately)
        } else {
            self
        }
    }
}
