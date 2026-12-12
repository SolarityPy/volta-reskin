import SwiftUI

/// Antra results for the main search box: the songs and albums that are not
/// in the library yet, shown under the library results in the same list.
@MainActor
final class AntraInlineSearch: ObservableObject {
    enum Phase: Equatable {
        case idle
        case searching
        case done
        case failed(String)
    }

    @Published private(set) var results: [AntraSearchResult] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var albumTracks: [String: [AntraSearchResult]] = [:]
    @Published private(set) var loadingAlbums: Set<String> = []
    @Published private(set) var queuedResults: Set<String> = []

    private var searchTask: Task<Void, Never>?
    private var activeQuery = ""

    /// Call on every change of the search text. Antra asks the stores, which
    /// takes a few seconds, so it waits for a pause in typing.
    func update(query raw: String, enabled: Bool) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, text.count >= 2 else {
            searchTask?.cancel()
            searchTask = nil
            activeQuery = ""
            results = []
            albumTracks = [:]
            phase = .idle
            return
        }
        guard text != activeQuery else { return }
        activeQuery = text
        searchTask?.cancel()
        results = []
        albumTracks = [:]
        phase = .searching
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            await self?.run(text)
        }
    }

    func retry() {
        let text = activeQuery
        guard !text.isEmpty else { return }
        searchTask?.cancel()
        phase = .searching
        AntraStore.shared.reconnect()
        searchTask = Task { [weak self] in await self?.run(text) }
    }

    private func run(_ text: String) async {
        guard let client = AntraClient.current else {
            phase = .failed("The Antra address in settings isn't a valid URL.")
            return
        }
        do {
            let found = try await client.search(text, type: "all")
            guard !Task.isCancelled, text == activeQuery else { return }
            results = Self.collapsed(found)
            phase = .done
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, text == activeQuery else { return }
            results = []
            phase = .failed(AntraStore.message(for: error))
        }
    }

    // MARK: Keys

    /// Lowercase letters and digits only, so "Don't Stop" and "dont stop" match.
    nonisolated static func normalized(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    nonisolated static func songKey(title: String, artist: String) -> String {
        "s|\(normalized(title))|\(normalized(artist))"
    }

    nonisolated static func albumKey(name: String, artist: String) -> String {
        "a|\(normalized(name))|\(normalized(artist))"
    }

    nonisolated static func key(for result: AntraSearchResult) -> String {
        result.isAlbum
            ? albumKey(name: result.title, artist: result.artist)
            : songKey(title: result.title, artist: result.artist)
    }

    /// Antra's order (relevance) with in-library items and repeats dropped.
    nonisolated static func collapsed(_ found: [AntraSearchResult]) -> [AntraSearchResult] {
        var seen: Set<String> = []
        var kept: [AntraSearchResult] = []
        for result in found where !result.inLibrary {
            guard seen.insert(key(for: result)).inserted else { continue }
            kept.append(result)
        }
        return kept
    }

    /// Results minus anything the library list above already shows.
    func visible(excluding libraryKeys: Set<String>) -> [AntraSearchResult] {
        results.filter { !libraryKeys.contains(Self.key(for: $0)) }
    }

    // MARK: Actions

    func queueItem(for result: AntraSearchResult) -> AntraQueueItem? {
        guard !result.url.isEmpty else { return nil }
        return AntraStore.shared.items.last { $0.url == result.url }
    }

    /// A tap: albums open their track list, songs download and play when ready.
    func tapped(_ result: AntraSearchResult) {
        if result.isAlbum {
            toggleAlbum(result)
            return
        }
        if let item = queueItem(for: result) {
            if item.isDone {
                playFromLibrary(result)
            } else if item.isActive {
                Task { await AntraStore.shared.getAndPlay(result) }
            }
            return
        }
        queuedResults.insert(result.id)
        Task { await AntraStore.shared.getAndPlay(result) }
    }

    /// Download without playing (the whole album for an album row).
    func download(_ result: AntraSearchResult) {
        guard queueItem(for: result) == nil, !queuedResults.contains(result.id) else { return }
        queuedResults.insert(result.id)
        Task {
            let created = await AntraStore.shared.enqueue([result])
            if created.isEmpty && AntraStore.shared.connection == .unreachable {
                queuedResults.remove(result.id)
            }
        }
    }

    private func playFromLibrary(_ result: AntraSearchResult) {
        guard let client = AppState.shared.client else { return }
        Task {
            if let song = await AntraStore.findSong(title: result.title, artist: result.artist, service: client) {
                AppState.shared.audioPlayer.play(song: song)
            } else {
                AntraStore.shared.notice = "\"\(result.title)\" is downloaded, but the server hasn't listed it yet."
            }
        }
    }

    func toggleAlbum(_ result: AntraSearchResult) {
        if albumTracks[result.id] != nil {
            albumTracks[result.id] = nil
            return
        }
        guard !loadingAlbums.contains(result.id), let client = AntraClient.current else { return }
        loadingAlbums.insert(result.id)
        Task {
            let tracks = (try? await client.albumTracks(source: result.source, id: result.remoteID)) ?? []
            loadingAlbums.remove(result.id)
            albumTracks[result.id] = tracks.filter { !$0.inLibrary }
        }
    }
}

/// The "Not in your library" part of the search list.
struct AntraInlineResults: View {
    @ObservedObject var search: AntraInlineSearch
    let libraryKeys: Set<String>
    let openDownloads: () -> Void

    @ObservedObject private var store = AntraStore.shared

    var body: some View {
        let rows = search.visible(excluding: libraryKeys)
        VStack(alignment: .leading, spacing: 0) {
            if let status = store.pendingStatus {
                pendingLine(status)
            }
            switch search.phase {
            case .idle:
                EmptyView()
            case .searching:
                header
                HStack(spacing: 10) {
                    ProgressView().tint(Theme.secondaryText)
                    Text("Looking outside your library")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            case .failed(let message):
                header
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                    Button("Try again") { search.retry() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            case .done:
                if !rows.isEmpty {
                    header
                    ForEach(rows) { result in
                        row(result, indent: false)
                        if result.isAlbum, let tracks = search.albumTracks[result.id] {
                            if tracks.isEmpty {
                                Text("No songs to get from this album.")
                                    .font(.footnote)
                                    .foregroundStyle(Theme.secondaryText)
                                    .padding(.leading, 76)
                                    .padding(.vertical, 8)
                            }
                            ForEach(tracks) { track in
                                row(track, indent: true)
                            }
                        }
                        Divider().background(Theme.secondaryText.opacity(0.2)).padding(.leading, 72)
                    }
                }
            }
            if store.items.contains(where: { $0.isActive || $0.isFailed }) {
                Button(action: openDownloads) {
                    HStack {
                        Text(downloadsTitle)
                            .font(.subheadline)
                            .foregroundStyle(Theme.accent)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .onAppear { store.retain() }
        .onDisappear { store.release() }
    }

    private var header: some View {
        Text("Not in your library")
            .font(.title3.bold())
            .foregroundStyle(Theme.primaryText)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
    }

    private var downloadsTitle: String {
        let active = store.items.filter(\.isActive).count
        return active > 0 ? "Downloads (\(active) in progress)" : "Downloads"
    }

    private func pendingLine(_ status: String) -> some View {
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
        .padding(.bottom, 16)
    }

    private enum RowStatus {
        case available
        case queued
        case downloading(String)
        case waiting
        case failed
        case done
    }

    private func status(_ result: AntraSearchResult) -> RowStatus {
        if let item = search.queueItem(for: result) {
            switch item.state {
            case "done": return .done
            case "failed": return .failed
            case "retrying": return .waiting
            default: return .downloading(store.waitText(for: item))
            }
        }
        return search.queuedResults.contains(result.id) ? .queued : .available
    }

    private func statusLine(_ status: RowStatus) -> String? {
        switch status {
        case .available: return nil
        case .queued: return "Starting download"
        case .downloading(let wait): return "Downloading, \(wait)"
        case .waiting: return "No source yet, Antra keeps trying"
        case .failed: return "Couldn't get it. Retry in Downloads."
        case .done: return "Downloaded"
        }
    }

    private func row(_ result: AntraSearchResult, indent: Bool) -> some View {
        let state = status(result)
        return HStack(spacing: 12) {
            if indent {
                Color.clear.frame(width: 44, height: 1)
            } else {
                AntraCover(url: result.thumbnailURL, side: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title)
                    .font(.body)
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                Text(subtitle(result, indent: indent))
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                if let line = statusLine(state) {
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if result.isAlbum {
                Group {
                    if search.loadingAlbums.contains(result.id) {
                        ProgressView().tint(Theme.secondaryText)
                    } else {
                        Image(systemName: search.albumTracks[result.id] == nil ? "chevron.down" : "chevron.up")
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                .frame(width: 24, height: 44)
            }
            indicator(result, state: state)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { search.tapped(result) }
    }

    /// The mark that says this row is not on the server yet.
    @ViewBuilder
    private func indicator(_ result: AntraSearchResult, state: RowStatus) -> some View {
        switch state {
        case .available:
            Button {
                search.download(result)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 36, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(result.isAlbum ? "Download album" : "Download without playing")
        case .queued, .downloading, .waiting:
            ProgressView()
                .tint(Theme.secondaryText)
                .frame(width: 36, height: 44)
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 20))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 36, height: 44)
        case .done:
            Image(systemName: "checkmark.circle")
                .font(.system(size: 20))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 36, height: 44)
        }
    }

    private func subtitle(_ result: AntraSearchResult, indent: Bool) -> String {
        var parts: [String] = []
        if result.isAlbum {
            parts.append("Album")
            if !result.artist.isEmpty { parts.append(result.artist) }
            if !result.year.isEmpty { parts.append(result.year) }
        } else {
            parts.append("Song")
            if !result.artist.isEmpty { parts.append(result.artist) }
            if !indent, !result.album.isEmpty { parts.append(result.album) }
        }
        if result.isExplicit { parts.append("E") }
        return parts.joined(separator: " · ")
    }
}
