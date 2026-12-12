import Foundation
import Combine
import UIKit

// Apple Music -> Volta playlist sync.
//
// No Apple account is involved. A shared Apple Music playlist (or album) has
// a public web page, and that page carries its track list as embedded JSON.
// Volta reads the list, finds each song in the library, asks Antra to
// download the ones that are missing, and keeps a playlist with the same
// name on the music server filled in as the songs arrive. It only ever adds:
// a song removed in Apple Music stays in the server playlist.

// MARK: - Models

struct AppleMusicTrack: Codable, Identifiable, Hashable, Sendable {
    enum State: String, Codable, Sendable {
        /// Not looked at yet.
        case pending
        /// Found in the library (songID is set).
        case inLibrary
        /// Asked Antra for it.
        case downloading
        /// Antra gave up, or it never showed up in the library.
        case notFound
    }

    var id: String
    var title: String
    var artist: String
    var durationMs: Int
    var url: String
    var state: State = .pending
    var songID: String?
    /// When Antra was asked, so a stuck download can be reported.
    var queuedAt: Date?
}

struct AppleMusicLinkedPlaylist: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var link: String
    var isAlbum: Bool
    var serverPlaylistID: String?
    var tracks: [AppleMusicTrack]
    var lastSynced: Date?
    /// The page lists fewer songs than the playlist says it has.
    var listedCount: Int = 0
    var statedCount: Int = 0

    var inLibraryCount: Int { tracks.filter { $0.state == .inLibrary }.count }
    var downloadingCount: Int { tracks.filter { $0.state == .downloading }.count }
    var notFound: [AppleMusicTrack] { tracks.filter { $0.state == .notFound } }
    var hasWaitingTracks: Bool { tracks.contains { $0.state == .downloading || $0.state == .pending } }
}

// MARK: - Reading the public page

enum AppleMusicPage {
    struct Listing: Sendable {
        var name: String
        var isAlbum: Bool
        var statedCount: Int
        var tracks: [AppleMusicTrack]
    }

    enum PageError: Error {
        case notAppleMusic
        case unreachable
        case noTrackList
    }

    /// Accepts playlist and album links on music.apple.com.
    static func normalizedLink(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.lowercased().hasPrefix("http") { text = "https://" + text }
        guard let url = URL(string: text),
              let host = url.host?.lowercased(),
              host == "music.apple.com" || host.hasSuffix(".music.apple.com"),
              url.path.contains("/playlist/") || url.path.contains("/album/") else { return nil }
        return url
    }

    static func fetch(_ url: URL) async throws -> Listing {
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            throw PageError.unreachable
        }
        guard let listing = parse(html: html, isAlbum: url.path.contains("/album/")) else {
            throw PageError.noTrackList
        }
        return listing
    }

    /// Pulls the track list out of the page's embedded "serialized-server-data".
    static func parse(html: String, isAlbum: Bool) -> Listing? {
        guard let marker = html.range(of: "id=\"serialized-server-data\""),
              let open = html.range(of: ">", range: marker.upperBound..<html.endIndex),
              let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex) else { return nil }
        let json = String(html[open.upperBound..<close.lowerBound])
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) else { return nil }

        // The payload is {"data":[{"data":{"sections":[...]}}]} (older pages: a bare array).
        var pages: [[String: Any]] = []
        if let object = root as? [String: Any], let list = object["data"] as? [[String: Any]] {
            pages = list
        } else if let list = root as? [[String: Any]] {
            pages = list
        }

        var name = ""
        var headerArtist = ""
        var statedCount = 0
        var tracks: [AppleMusicTrack] = []
        var seen: Set<String> = []

        for page in pages {
            guard let inner = page["data"] as? [String: Any],
                  let sections = inner["sections"] as? [[String: Any]] else { continue }
            for section in sections {
                let kind = (section["itemKind"] as? String) ?? ""
                let items = (section["items"] as? [[String: Any]]) ?? []
                if kind == "containerDetailHeaderLockup", let header = items.first {
                    if name.isEmpty { name = (header["title"] as? String) ?? "" }
                    statedCount = (header["trackCount"] as? NSNumber)?.intValue ?? statedCount
                    if let links = header["subtitleLinks"] as? [[String: Any]],
                       let first = links.first?["title"] as? String {
                        headerArtist = first
                    }
                } else if kind == "trackLockup" {
                    for item in items {
                        guard let title = item["title"] as? String, !title.isEmpty else { continue }
                        var artist = (item["artistName"] as? String) ?? ""
                        if artist.isEmpty,
                           let links = item["subtitleLinks"] as? [[String: Any]],
                           let first = links.first?["title"] as? String {
                            artist = first
                        }
                        if artist.isEmpty, isAlbum { artist = headerArtist }
                        let descriptor = item["contentDescriptor"] as? [String: Any]
                        let identifiers = descriptor?["identifiers"] as? [String: Any]
                        let storeID = (identifiers?["storeAdamID"] as? String)
                            ?? (identifiers?["storeAdamID"] as? NSNumber)?.stringValue
                        let id = storeID ?? "\(title)|\(artist)"
                        guard !seen.contains(id) else { continue }
                        seen.insert(id)
                        tracks.append(AppleMusicTrack(
                            id: id,
                            title: title,
                            artist: artist,
                            durationMs: (item["duration"] as? NSNumber)?.intValue ?? 0,
                            url: (descriptor?["url"] as? String) ?? ""
                        ))
                    }
                }
            }
        }
        guard !tracks.isEmpty else { return nil }
        if name.isEmpty { name = isAlbum ? "Apple Music album" : "Apple Music playlist" }
        return Listing(name: name, isAlbum: isAlbum, statedCount: max(statedCount, tracks.count), tracks: tracks)
    }
}

// MARK: - Store

@MainActor
final class AppleMusicSyncStore: ObservableObject {
    static let shared = AppleMusicSyncStore()

    @Published private(set) var playlists: [AppleMusicLinkedPlaylist] = []
    /// What a running sync is doing, by playlist id.
    @Published private(set) var progress: [String: String] = [:]
    @Published var notice: String?

    private var running: Set<String> = []
    private var observers: [NSObjectProtocol] = []
    private var followUpTask: Task<Void, Never>?
    private var didAutoSync = false

    /// A download that hasn't landed after this long is reported as not found.
    private static let downloadPatience: TimeInterval = 60 * 60 * 6

    private var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Volta", isDirectory: true)
            .appendingPathComponent("apple_music_links.json")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([AppleMusicLinkedPlaylist].self, from: data) {
            playlists = decoded
        }
    }

    /// Call once at launch: re-checks linked playlists when the app opens and
    /// picks up songs as Antra finishes them.
    func start() {
        guard observers.isEmpty else { return }
        let token = NotificationCenter.default.addObserver(
            forName: .antraLibraryChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleFollowUp(delay: 2) }
        }
        observers.append(token)
        guard !playlists.isEmpty, !didAutoSync else { return }
        didAutoSync = true
        Task { [weak self] in
            // Let the app finish launching and log in first.
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            await self?.syncAll(quiet: true)
        }
    }

    func isSyncing(_ id: String) -> Bool { running.contains(id) }

    // MARK: Linking

    /// Adds a playlist by its link and runs the first sync.
    func add(link raw: String) async {
        guard let url = AppleMusicPage.normalizedLink(raw) else {
            notice = "That isn't an Apple Music playlist or album link. It should start with music.apple.com."
            return
        }
        let link = url.absoluteString
        if let existing = playlists.first(where: { $0.link == link }) {
            await sync(existing.id, quiet: false)
            return
        }
        let id = UUID().uuidString
        progress[id] = "Reading the playlist"
        do {
            let listing = try await AppleMusicPage.fetch(url)
            let playlist = AppleMusicLinkedPlaylist(
                id: id,
                name: listing.name,
                link: link,
                isAlbum: listing.isAlbum,
                serverPlaylistID: nil,
                tracks: listing.tracks,
                lastSynced: nil,
                listedCount: listing.tracks.count,
                statedCount: listing.statedCount
            )
            playlists.append(playlist)
            save()
            progress[id] = nil
            await sync(id, quiet: false, listing: listing)
        } catch {
            progress[id] = nil
            notice = Self.message(for: error)
        }
    }

    /// Forgets the link. The playlist on the server and its songs stay.
    func remove(_ id: String) {
        playlists.removeAll { $0.id == id }
        progress[id] = nil
        save()
    }

    func syncAll(quiet: Bool) async {
        for playlist in playlists {
            await sync(playlist.id, quiet: quiet)
        }
    }

    // MARK: Sync

    func sync(_ id: String, quiet: Bool, listing preloaded: AppleMusicPage.Listing? = nil) async {
        guard !running.contains(id), let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        guard let service = AppState.shared.client, !AppState.shared.isOfflineMode else {
            if !quiet { notice = "Connect to your music server first." }
            return
        }
        running.insert(id)
        defer {
            running.remove(id)
            progress[id] = nil
        }
        var playlist = playlists[index]

        // 1. The current track list from Apple Music.
        progress[id] = "Reading the playlist"
        var listing = preloaded
        if listing == nil, let url = URL(string: playlist.link) {
            listing = try? await AppleMusicPage.fetch(url)
        }
        if let listing {
            var known: [String: AppleMusicTrack] = [:]
            for track in playlist.tracks { known[track.id] = track }
            var merged: [AppleMusicTrack] = []
            for track in listing.tracks {
                if var old = known[track.id] {
                    old.title = track.title
                    old.artist = track.artist
                    old.url = track.url
                    merged.append(old)
                    known[track.id] = nil
                } else {
                    merged.append(track)
                }
            }
            // Songs no longer on the Apple Music list stay if they made it in.
            merged.append(contentsOf: playlist.tracks.filter { known[$0.id] != nil && $0.state == .inLibrary })
            playlist.tracks = merged
            playlist.name = listing.name
            playlist.listedCount = listing.tracks.count
            playlist.statedCount = listing.statedCount
        } else if !quiet {
            notice = "Couldn't read the Apple Music page. Using the song list from last time."
        }

        // 2. Find each song in the library.
        let total = playlist.tracks.count
        for position in playlist.tracks.indices {
            let track = playlist.tracks[position]
            if track.state == .inLibrary, track.songID != nil { continue }
            progress[id] = "Checking your library, \(position + 1) of \(total)"
            if let song = await AntraStore.findSong(title: track.title, artist: track.artist, service: service) {
                playlist.tracks[position].state = .inLibrary
                playlist.tracks[position].songID = song.id
            } else if track.state == .downloading,
                      let queuedAt = track.queuedAt,
                      Date().timeIntervalSince(queuedAt) > Self.downloadPatience {
                playlist.tracks[position].state = .notFound
            }
        }
        store(playlist)

        // 3. Queue what's missing in Antra, one item per song.
        let missing = playlist.tracks.filter { $0.state == .pending || $0.state == .notFound }
        if !missing.isEmpty {
            progress[id] = "Asking Antra for \(missing.count) songs"
            let queued = await queueInAntra(missing)
            for position in playlist.tracks.indices where queued.contains(playlist.tracks[position].id) {
                playlist.tracks[position].state = .downloading
                playlist.tracks[position].queuedAt = Date()
            }
            if queued.isEmpty {
                for position in playlist.tracks.indices where playlist.tracks[position].state == .pending {
                    playlist.tracks[position].state = .notFound
                }
                if !quiet { notice = "Can't reach Antra at \(AntraClient.addressInUse), so the missing songs were not queued." }
            }
            store(playlist)
        }

        // 4. Put the songs that are in the library into the server playlist.
        progress[id] = "Updating the playlist"
        await fillServerPlaylist(&playlist, service: service, quiet: quiet)
        playlist.lastSynced = Date()
        store(playlist)
        NotificationCenter.default.post(name: .appleMusicPlaylistChanged, object: nil)

        if playlist.downloadingCount > 0 { AntraStore.shared.keepWatching() }
    }

    /// Returns the ids of the tracks Antra accepted.
    private func queueInAntra(_ tracks: [AppleMusicTrack]) async -> Set<String> {
        guard let client = AntraClient.current else { return [] }
        let items = tracks.map { track in
            AntraEnqueueItem(url: track.url, kind: "track", title: track.title, artist: track.artist)
        }
        var accepted: Set<String> = []
        // Small batches keep one bad item from sinking the rest.
        var start = 0
        while start < items.count {
            let end = min(start + 20, items.count)
            do {
                _ = try await client.enqueue(Array(items[start..<end]))
                for track in tracks[start..<end] { accepted.insert(track.id) }
            } catch {
                break
            }
            start = end
        }
        if !accepted.isEmpty { try? await AntraStore.shared.refresh(client: client) }
        return accepted
    }

    private func fillServerPlaylist(
        _ playlist: inout AppleMusicLinkedPlaylist,
        service: any MusicService,
        quiet: Bool
    ) async {
        let wanted = playlist.tracks.compactMap { $0.state == .inLibrary ? $0.songID : nil }
        guard !wanted.isEmpty else { return }

        // Reuse the playlist we made before, or one with the same name.
        var existing: Playlist?
        if let serverID = playlist.serverPlaylistID {
            existing = try? await service.playlist(id: serverID)
        }
        if existing == nil, let all = try? await service.playlists(),
           let sameName = all.first(where: { $0.name == playlist.name }) {
            existing = try? await service.playlist(id: sameName.id)
        }

        guard let existing else {
            if let created = try? await service.createPlaylist(name: playlist.name, songIDs: wanted) {
                playlist.serverPlaylistID = created.id
            } else if !quiet {
                notice = "Couldn't create the playlist \"\(playlist.name)\" on the server."
            }
            return
        }
        playlist.serverPlaylistID = existing.id
        let present = Set((existing.entry ?? []).map(\.id))
        var added: Set<String> = []
        for songID in wanted where !present.contains(songID) && !added.contains(songID) {
            do {
                try await service.addToPlaylist(playlistID: existing.id, songID: songID)
                added.insert(songID)
            } catch {
                if !quiet { notice = "Couldn't add some songs to \"\(playlist.name)\" on the server." }
                break
            }
        }
    }

    private func store(_ playlist: AppleMusicLinkedPlaylist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[index] = playlist
        save()
    }

    /// After Antra finished something: check the playlists that are waiting.
    private func scheduleFollowUp(delay: UInt64) {
        guard playlists.contains(where: \.hasWaitingTracks) else { return }
        followUpTask?.cancel()
        followUpTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            for playlist in self.playlists where playlist.hasWaitingTracks {
                await self.followUp(playlist.id)
            }
        }
    }

    /// A light pass: only look for the songs that were downloading.
    private func followUp(_ id: String) async {
        guard !running.contains(id),
              var playlist = playlists.first(where: { $0.id == id }),
              let service = AppState.shared.client else { return }
        running.insert(id)
        defer { running.remove(id) }
        var changed = false
        for position in playlist.tracks.indices where playlist.tracks[position].state == .downloading {
            let track = playlist.tracks[position]
            if let song = await AntraStore.findSong(title: track.title, artist: track.artist, service: service) {
                playlist.tracks[position].state = .inLibrary
                playlist.tracks[position].songID = song.id
                changed = true
            } else if AntraStore.shared.items.contains(where: { $0.isFailed && !track.url.isEmpty && $0.url == track.url }) {
                playlist.tracks[position].state = .notFound
                changed = true
            }
        }
        guard changed else { return }
        await fillServerPlaylist(&playlist, service: service, quiet: true)
        store(playlist)
        NotificationCenter.default.post(name: .appleMusicPlaylistChanged, object: nil)
    }

    private func save() {
        let snapshot = playlists
        let url = fileURL
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case AppleMusicPage.PageError.noTrackList:
            return "Opened the page but found no song list. Is the playlist shared publicly?"
        case AppleMusicPage.PageError.notAppleMusic:
            return "That isn't an Apple Music link."
        default:
            return "Couldn't open that Apple Music page. Check the link and your connection."
        }
    }
}

extension Notification.Name {
    /// A linked playlist on the server got new songs.
    static let appleMusicPlaylistChanged = Notification.Name("AppleMusicPlaylistChanged")
}

// MARK: - Volta -> Apple Music (through an iOS Shortcut)

/// A song waiting to be handed to the Shortcut.
struct AppleMusicPendingSend: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var artist: String
    /// The Apple Music playlist it should go into. Empty: just the library.
    var playlistName: String

    var line: String { artist.isEmpty ? title : "\(title) - \(artist)" }
}

/// Apple gives third-party apps no way to add to an Apple Music playlist
/// without a developer account, so Volta hands the songs to a Shortcut the
/// user builds once. The Shortcut gets text: the playlist name on the first
/// line, then one "title - artist" per line. Adds only; nothing is removed
/// on the Apple Music side, and Volta can't see whether the Shortcut worked.
@MainActor
final class AppleMusicSendStore: ObservableObject {
    static let shared = AppleMusicSendStore()

    static let shortcutNameKey = "appleMusicShortcutName"
    static let defaultShortcutName = "Add to Apple Music"

    @Published private(set) var pending: [AppleMusicPendingSend] = []
    @Published var notice: String?

    private var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Volta", isDirectory: true)
            .appendingPathComponent("apple_music_pending.json")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([AppleMusicPendingSend].self, from: data) {
            pending = decoded
        }
    }

    static var shortcutName: String {
        let saved = (UserDefaults.standard.string(forKey: shortcutNameKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? defaultShortcutName : saved
    }

    /// Playlist names with something waiting, in the order they were queued.
    var pendingPlaylists: [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for item in pending where !seen.contains(item.playlistName) {
            seen.insert(item.playlistName)
            names.append(item.playlistName)
        }
        return names
    }

    func pendingCount(for playlistName: String) -> Int {
        pending.filter { $0.playlistName == playlistName }.count
    }

    func queue(_ songs: [Song], playlistName: String) {
        for song in songs {
            let id = "\(playlistName)|\(song.id)"
            guard !pending.contains(where: { $0.id == id }) else { continue }
            pending.append(AppleMusicPendingSend(
                id: id,
                title: song.title,
                artist: song.artist ?? "",
                playlistName: playlistName
            ))
        }
        save()
    }

    /// Songs were added to a server playlist: if it is linked to an Apple
    /// Music playlist, line them up to be sent there too.
    func songsAdded(_ songs: [Song], toServerPlaylistID playlistID: String) {
        guard let linked = AppleMusicSyncStore.shared.playlists.first(where: {
            $0.serverPlaylistID == playlistID && !$0.isAlbum
        }) else { return }
        queue(songs, playlistName: linked.name)
    }

    func discard(playlistName: String) {
        pending.removeAll { $0.playlistName == playlistName }
        save()
    }

    /// Opens the Shortcut with everything waiting for one playlist. The
    /// songs leave the queue once Shortcuts has been opened.
    func send(playlistName: String) {
        let items = pending.filter { $0.playlistName == playlistName }
        guard !items.isEmpty else { return }
        let text = ([playlistName] + items.map(\.line)).joined(separator: "\n")
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: Self.shortcutName),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: text),
        ]
        guard let url = components.url else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            Task { @MainActor in
                guard let self else { return }
                if opened {
                    let ids = Set(items.map(\.id))
                    self.pending.removeAll { ids.contains($0.id) }
                    self.save()
                } else {
                    self.notice = "Couldn't open the Shortcuts app."
                }
            }
        }
    }

    /// One song straight away, from a song's menu.
    func sendNow(_ song: Song, playlistName: String = "") {
        queue([song], playlistName: playlistName)
        send(playlistName: playlistName)
    }

    private func save() {
        let snapshot = pending
        let url = fileURL
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
    }
}
