import Foundation
import Combine

/// A hidden song or artist, kept with its name so Settings can list it.
struct HiddenEntry: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var title: String
    var subtitle: String
}

// Hiding is local to this phone and reversible. Nothing on the server changes.
// Albums are hidden by id (the original store); songs and artists were added
// on top, and every `visible…` filter below covers all three.
@MainActor
final class HiddenAlbumStore: ObservableObject {
    static let shared = HiddenAlbumStore()
    nonisolated static let storageKey = "hiddenAlbumIDs"

    @Published private(set) var hiddenAlbumIDs: Set<String>
    @Published private(set) var hiddenSongs: [String: HiddenEntry]
    @Published private(set) var hiddenArtists: [String: HiddenEntry]
    /// Names for albums hidden from a menu, so the Hidden list can show them.
    @Published private(set) var albumLabels: [String: HiddenEntry]
    /// Songs deleted from the server this session: gone from lists right away,
    /// before the rescan catches up. Not saved.
    private(set) var goneSongIDs: Set<String> = []
    @Published private(set) var revision = 0
    private var knownAlbumsByArtistID: [String: [Album]] = [:]

    private init() {
        hiddenAlbumIDs = Self.loadHiddenAlbumIDs()
        hiddenSongs = Self.loadEntries(Self.songsKey)
        hiddenArtists = Self.loadEntries(Self.artistsKey)
        albumLabels = Self.loadEntries(Self.albumLabelsKey)
    }

    func register(albums: [Album]) {
        guard !albums.isEmpty else { return }
        for album in albums {
            guard let artistID = album.artistId else { continue }
            var known = knownAlbumsByArtistID[artistID] ?? []
            if !known.contains(where: { $0.id == album.id }) {
                known.append(album)
                knownAlbumsByArtistID[artistID] = known
            }
        }
    }

    func register(artists: [Artist]) {
        for artist in artists {
            if let albums = artist.album {
                register(albums: albums)
            }
        }
    }

    func isHidden(_ album: Album) -> Bool {
        if hiddenAlbumIDs.contains(album.id) { return true }
        if let artistID = album.artistId, hiddenArtists[artistID] != nil { return true }
        return false
    }

    func isSongHidden(_ song: Song) -> Bool {
        if hiddenSongs[song.id] != nil || goneSongIDs.contains(song.id) { return true }
        if let albumID = song.albumId, hiddenAlbumIDs.contains(albumID) { return true }
        if hiddenArtists.isEmpty { return false }
        if let artistID = song.artistId, hiddenArtists[artistID] != nil { return true }
        if let artistID = song.albumArtistId, hiddenArtists[artistID] != nil { return true }
        return false
    }

    /// True only when this exact song was hidden (not its album or artist).
    func isSongItselfHidden(_ id: String) -> Bool { hiddenSongs[id] != nil }
    func isArtistItselfHidden(_ id: String) -> Bool { hiddenArtists[id] != nil }

    func isArtistHidden(_ artist: Artist) -> Bool {
        if hiddenArtists[artist.id] != nil { return true }
        let albums = artist.album ?? knownAlbumsByArtistID[artist.id] ?? []
        guard !albums.isEmpty else { return false }
        if let albumCount = artist.albumCount, albums.count < albumCount {
            return false
        }
        return albums.allSatisfy { isHidden($0) }
    }

    func visibleAlbums(_ albums: [Album]) -> [Album] {
        albums.filter { !isHidden($0) }
    }

    func visibleArtists(_ artists: [Artist]) -> [Artist] {
        artists.filter { !isArtistHidden($0) }
    }

    func visibleSongs(_ songs: [Song]) -> [Song] {
        songs.filter { !isSongHidden($0) }
    }

    func hide(_ album: Album) {
        albumLabels[album.id] = HiddenEntry(id: album.id, title: album.name, subtitle: album.displayArtist)
        Self.saveEntries(albumLabels, key: Self.albumLabelsKey)
        setHidden(true, for: album.id)
    }

    func unhide(_ album: Album) {
        setHidden(false, for: album.id)
    }

    func unhideAlbum(id: String) {
        setHidden(false, for: id)
    }

    func hide(song: Song) {
        hiddenSongs[song.id] = HiddenEntry(id: song.id, title: song.title, subtitle: song.artist ?? "")
        Self.saveEntries(hiddenSongs, key: Self.songsKey)
        revision += 1
    }

    func unhideSong(id: String) {
        guard hiddenSongs.removeValue(forKey: id) != nil else { return }
        Self.saveEntries(hiddenSongs, key: Self.songsKey)
        revision += 1
    }

    func hideArtist(id: String, name: String) {
        hiddenArtists[id] = HiddenEntry(id: id, title: name, subtitle: "")
        Self.saveEntries(hiddenArtists, key: Self.artistsKey)
        revision += 1
    }

    func unhideArtist(id: String) {
        guard hiddenArtists.removeValue(forKey: id) != nil else { return }
        Self.saveEntries(hiddenArtists, key: Self.artistsKey)
        revision += 1
    }

    func markGone(songIDs: some Sequence<String>) {
        goneSongIDs.formUnion(songIDs)
        revision += 1
    }

    func toggle(_ album: Album) {
        setHidden(!hiddenAlbumIDs.contains(album.id), for: album.id)
    }

    func hide(albumIDs: some Sequence<String>) {
        update { ids in
            ids.formUnion(albumIDs)
        }
    }

    func unhide(albumIDs: some Sequence<String>) {
        update { ids in
            ids.subtract(albumIDs)
        }
    }

    func unhideAll() {
        update { $0.removeAll() }
    }

    func reloadFromDefaults() {
        let updated = Self.loadHiddenAlbumIDs()
        let songs = Self.loadEntries(Self.songsKey)
        let artists = Self.loadEntries(Self.artistsKey)
        guard updated != hiddenAlbumIDs || songs != hiddenSongs || artists != hiddenArtists else { return }
        hiddenAlbumIDs = updated
        hiddenSongs = songs
        hiddenArtists = artists
        albumLabels = Self.loadEntries(Self.albumLabelsKey)
        revision += 1
    }

    private func setHidden(_ hidden: Bool, for albumID: String) {
        update { ids in
            if hidden {
                ids.insert(albumID)
            } else {
                ids.remove(albumID)
            }
        }
    }

    private func update(_ mutate: (inout Set<String>) -> Void) {
        var updated = hiddenAlbumIDs
        mutate(&updated)
        guard updated != hiddenAlbumIDs else { return }
        hiddenAlbumIDs = updated
        revision += 1
        Self.save(updated)
    }

    nonisolated static let songsKey = "hiddenSongEntries"
    nonisolated static let artistsKey = "hiddenArtistEntries"
    nonisolated static let albumLabelsKey = "hiddenAlbumLabels"

    nonisolated static func loadEntries(_ key: String) -> [String: HiddenEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([HiddenEntry].self, from: data) else {
            return [:]
        }
        var out: [String: HiddenEntry] = [:]
        for entry in list { out[entry.id] = entry }
        return out
    }

    private nonisolated static func saveEntries(_ entries: [String: HiddenEntry], key: String) {
        let sorted = entries.values.sorted { $0.id < $1.id }
        if let data = try? JSONEncoder().encode(sorted) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    nonisolated static func loadHiddenAlbumIDs() -> Set<String> {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(ids)
    }

    nonisolated static func isAlbumHidden(id: String?, hiddenAlbumIDs: Set<String> = loadHiddenAlbumIDs()) -> Bool {
        guard let id else { return false }
        return hiddenAlbumIDs.contains(id)
    }

    nonisolated static func isSongHidden(
        _ song: Song,
        hiddenAlbumIDs: Set<String> = loadHiddenAlbumIDs(),
        hiddenSongs: [String: HiddenEntry] = loadEntries(songsKey),
        hiddenArtists: [String: HiddenEntry] = loadEntries(artistsKey)
    ) -> Bool {
        if hiddenSongs[song.id] != nil { return true }
        if isAlbumHidden(id: song.albumId, hiddenAlbumIDs: hiddenAlbumIDs) { return true }
        if let artistID = song.artistId, hiddenArtists[artistID] != nil { return true }
        if let artistID = song.albumArtistId, hiddenArtists[artistID] != nil { return true }
        return false
    }

    nonisolated static func visibleAlbums(_ albums: [Album], hiddenAlbumIDs: Set<String> = loadHiddenAlbumIDs()) -> [Album] {
        let artists = loadEntries(artistsKey)
        return albums.filter { album in
            if hiddenAlbumIDs.contains(album.id) { return false }
            if let artistID = album.artistId, artists[artistID] != nil { return false }
            return true
        }
    }

    nonisolated static func visibleSongs(_ songs: [Song], hiddenAlbumIDs: Set<String> = loadHiddenAlbumIDs()) -> [Song] {
        let hiddenSongs = loadEntries(songsKey)
        let hiddenArtists = loadEntries(artistsKey)
        return songs.filter {
            !isSongHidden($0, hiddenAlbumIDs: hiddenAlbumIDs, hiddenSongs: hiddenSongs, hiddenArtists: hiddenArtists)
        }
    }

    private nonisolated static func save(_ ids: Set<String>) {
        let sorted = ids.sorted()
        if let data = try? JSONEncoder().encode(sorted) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

extension Artist {
    func replacingAlbums(_ albums: [Album]) -> Artist {
        Artist(
            id: id,
            name: name,
            coverArt: coverArt,
            albumCount: albums.count,
            artistImageUrl: artistImageUrl,
            starred: starred,
            album: albums
        )
    }
}
