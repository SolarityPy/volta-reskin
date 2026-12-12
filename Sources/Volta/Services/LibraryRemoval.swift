import Foundation
import UIKit

// Three different things get called "delete" in a music app. They are kept
// apart here and every button says which one it does:
//
//   Remove download     the copy on this phone. The song stays in the library.
//   Hide from library   a local, reversible hide (HiddenAlbumStore).
//   Delete from server  the file itself. Navidrome cannot do that and neither
//                       can Antra, so it goes through a small helper that runs
//                       beside them (docs/server-delete). Without the helper
//                       the button is disabled and says why.

// MARK: - Confirm dialogs

/// Alerts presented from the top view controller, so they work from menus,
/// swipes and sheets without each screen carrying its own alert state.
@MainActor
enum ConfirmDialog {
    static func ask(
        title: String,
        message: String,
        confirm: String,
        onConfirm: @escaping @MainActor () -> Void
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: confirm, style: .destructive) { _ in
            Task { @MainActor in onConfirm() }
        })
        present(alert)
    }

    static func inform(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert)
    }

    private static func present(_ alert: UIAlertController) {
        guard let scene = UIApplication.shared.connectedScenes
                .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
                ?? UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = (scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first)?.rootViewController
        else { return }
        var top = root
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        top.present(alert, animated: true)
    }
}

// MARK: - Actions

@MainActor
enum LibraryRemoval {
    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func quoted(_ song: Song) -> String {
        let artist = (song.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return artist.isEmpty ? "\"\(song.title)\"" : "\"\(song.title)\" by \(artist)"
    }

    // MARK: Remove download

    static func removeDownload(song: Song, onDone: (@MainActor () -> Void)? = nil) {
        let bytes = DownloadService.shared.downloadedBytes(ids: [song.id])
        ConfirmDialog.ask(
            title: "Remove download?",
            message: "\(quoted(song)) is removed from this phone only. It stays in your library. Frees \(sizeText(bytes)).",
            confirm: "Remove download"
        ) {
            DownloadService.shared.removeDownload(id: song.id)
            onDone?()
        }
    }

    /// For an album, a playlist or any other group of songs.
    static func removeDownloads(ids: [String], name: String, onDone: (@MainActor () -> Void)? = nil) {
        let downloaded = DownloadService.shared.downloadedIDs(among: ids)
        guard !downloaded.isEmpty else {
            VoltaNotificationCenter.shared.post(L(.notif_no_downloads_to_remove), tone: .info)
            return
        }
        let bytes = DownloadService.shared.downloadedBytes(ids: downloaded)
        let count = downloaded.count == 1 ? "1 downloaded song" : "\(downloaded.count) downloaded songs"
        ConfirmDialog.ask(
            title: "Remove download?",
            message: "\(count) in \"\(name)\" are removed from this phone only. They stay in your library. Frees \(sizeText(bytes)).",
            confirm: "Remove download"
        ) {
            DownloadService.shared.removeDownloads(ids: downloaded)
            onDone?()
        }
    }

    // MARK: Hide

    static func hide(song: Song) {
        ConfirmDialog.ask(
            title: "Hide from library?",
            message: "\(quoted(song)) stops showing up in search, queues, shuffle and mixes on this phone. Nothing is deleted. Undo it in Settings > Library > Hidden.",
            confirm: "Hide"
        ) {
            HiddenAlbumStore.shared.hide(song: song)
            AppState.shared.audioPlayer.dropUpcoming { $0.id == song.id }
            VoltaNotificationCenter.shared.post("Hidden", tone: .info)
        }
    }

    static func hide(album: Album) {
        ConfirmDialog.ask(
            title: "Hide from library?",
            message: "The album \"\(album.name)\" stops showing up in search, queues, shuffle and mixes on this phone. Nothing is deleted. Undo it in Settings > Library > Hidden.",
            confirm: "Hide"
        ) {
            HiddenAlbumStore.shared.hide(album)
            AppState.shared.audioPlayer.dropUpcoming { $0.albumId == album.id }
            VoltaNotificationCenter.shared.post("Hidden", tone: .info)
        }
    }

    static func hideArtist(id: String, name: String) {
        ConfirmDialog.ask(
            title: "Hide from library?",
            message: "\(name) and all their songs and albums stop showing up in search, queues, shuffle and mixes on this phone. Nothing is deleted. Undo it in Settings > Library > Hidden.",
            confirm: "Hide"
        ) {
            HiddenAlbumStore.shared.hideArtist(id: id, name: name)
            AppState.shared.audioPlayer.dropUpcoming { $0.artistId == id || $0.albumArtistId == id }
            VoltaNotificationCenter.shared.post("Hidden", tone: .info)
        }
    }

    // MARK: Delete from server

    /// Why server delete can't run right now, or nil when it can.
    static var serverDeleteBlocker: String? {
        if AppState.shared.isLocalMode { return "Not available for music stored on this phone" }
        if !(AppState.shared.client is SubsonicClient) { return "Only set up for Navidrome" }
        if !ServerDeleteClient.isConfigured { return "Needs the delete helper on the server. See Settings > Library" }
        return nil
    }

    static func deleteFromServer(song: Song) {
        deleteFromServer(
            songs: [song],
            firstTitle: "Delete from server?",
            firstMessage: "\(quoted(song)) is deleted from the server: the file itself, for every device. This is not the download on this phone, and it can't be undone."
        )
    }

    static func deleteFromServer(album: Album, songs: [Song]) {
        guard !songs.isEmpty else { return }
        let count = songs.count == 1 ? "1 song" : "all \(songs.count) songs"
        deleteFromServer(
            songs: songs,
            firstTitle: "Delete album from server?",
            firstMessage: "\"\(album.name)\" by \(album.displayArtist): \(count) are deleted from the server, the files themselves, for every device. It can't be undone."
        )
    }

    private static func deleteFromServer(songs: [Song], firstTitle: String, firstMessage: String) {
        if let blocker = serverDeleteBlocker {
            ConfirmDialog.inform(title: "Can't delete from server", message: blocker + ".")
            return
        }
        guard let client = ServerDeleteClient() else { return }
        ConfirmDialog.ask(title: firstTitle, message: firstMessage, confirm: "Delete") {
            Task { @MainActor in
                await resolveThenConfirm(songs: songs, client: client)
            }
        }
    }

    private static func resolveThenConfirm(songs: [Song], client: ServerDeleteClient) async {
        var found: [(song: Song, file: ServerDeleteClient.File)] = []
        var problems: [String] = []
        for song in songs {
            do {
                let file = try await client.locate(song)
                found.append((song, file))
            } catch {
                problems.append("\"\(song.title)\": \(ServerDeleteClient.describe(error))")
            }
        }
        guard !found.isEmpty else {
            ConfirmDialog.inform(
                title: "Nothing deleted",
                message: "Couldn't match a file on the server.\n\n" + problems.prefix(3).joined(separator: "\n")
            )
            return
        }

        var lines = found.prefix(4).map { $0.file.path }
        if found.count > 4 { lines.append("and \(found.count - 4) more") }
        var message = lines.joined(separator: "\n")
        if !problems.isEmpty {
            message += "\n\n\(problems.count) couldn't be matched and will be left alone."
        }
        let title: String
        if found.count == 1, let only = found.first {
            title = "Delete \"\(only.song.title)\" for good?"
        } else {
            title = "Delete \(found.count) files for good?"
        }
        ConfirmDialog.ask(
            title: title,
            message: message,
            confirm: found.count == 1 ? "Delete file" : "Delete \(found.count) files"
        ) {
            Task { @MainActor in
                await run(found, client: client)
            }
        }
    }

    private static func run(_ items: [(song: Song, file: ServerDeleteClient.File)], client: ServerDeleteClient) async {
        var deleted: [Song] = []
        var failures: [String] = []
        for item in items {
            do {
                try await client.delete(item.file)
                deleted.append(item.song)
            } catch {
                failures.append("\"\(item.song.title)\": \(ServerDeleteClient.describe(error))")
            }
        }

        if !deleted.isEmpty {
            let ids = deleted.map(\.id)
            let gone = Set(ids)
            let local = DownloadService.shared.downloadedIDs(among: ids)
            if !local.isEmpty { DownloadService.shared.removeDownloads(ids: local) }
            HiddenAlbumStore.shared.markGone(songIDs: ids)
            AppState.shared.audioPlayer.dropUpcoming { gone.contains($0.id) }
            Task { @MainActor in await rescan() }
        }

        if failures.isEmpty {
            VoltaNotificationCenter.shared.post(
                deleted.count == 1 ? "Deleted from server" : "Deleted \(deleted.count) from server",
                tone: .info
            )
        } else {
            ConfirmDialog.inform(
                title: deleted.isEmpty ? "Nothing deleted" : "Deleted \(deleted.count), \(failures.count) failed",
                message: failures.prefix(3).joined(separator: "\n")
            )
        }
    }

    /// Navidrome only notices a missing file on a scan.
    private static func rescan() async {
        guard let subsonic = AppState.shared.client as? SubsonicClient else { return }
        try? await subsonic.startLibraryScan()
        for _ in 0..<45 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if await subsonic.isLibraryScanning() == false { break }
        }
        NotificationCenter.default.post(name: .antraLibraryChanged, object: nil)
    }
}

// MARK: - Delete helper client

/// Talks to the delete helper described in docs/server-delete/README.md.
/// Same Cloudflare Access token as Antra; the address is its own setting.
struct ServerDeleteClient: Sendable {
    static let urlKey = "serverDeleteURL"

    struct File: Decodable, Sendable, Hashable {
        let path: String
        let size: Int
    }

    struct Health: Decodable, Sendable {
        let ok: Bool
        let root: String?
        let files: Int?
    }

    enum Failure: Error {
        case badURL
        case noSize
        case notFound
        case ambiguous(Int)
        case loginPage
        case http(Int, String)
        case notJSON
        case transport(String)
    }

    let baseURL: URL

    static var savedURLString: String {
        (UserDefaults.standard.string(forKey: urlKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var isConfigured: Bool { !savedURLString.isEmpty }

    static func save(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: urlKey)
        } else {
            UserDefaults.standard.set(AntraClient.normalized(trimmed)?.absoluteString ?? trimmed, forKey: urlKey)
        }
    }

    init?() {
        guard let url = AntraClient.normalized(Self.savedURLString) else { return nil }
        baseURL = url
    }

    init?(address: String) {
        guard let url = AntraClient.normalized(address) else { return nil }
        baseURL = url
    }

    static func describe(_ error: Error) -> String {
        guard let failure = error as? Failure else { return error.localizedDescription }
        switch failure {
        case .badURL: return "the helper address isn't a valid URL"
        case .noSize: return "the server didn't report a file size, so it can't be matched safely"
        case .notFound: return "no file with that exact size on the server"
        case .ambiguous(let count): return "\(count) files match, so none was picked"
        case .loginPage: return "got the Cloudflare login page, so the Access token wasn't accepted"
        case .http(let status, let text): return text.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(text)"
        case .notJSON: return "the address answered, but not like the delete helper"
        case .transport(let text): return text
        }
    }

    private func url(_ path: String, query: [URLQueryItem] = []) -> URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var base = comps.path
        while base.hasSuffix("/") { base.removeLast() }
        comps.path = base + path
        if !query.isEmpty { comps.queryItems = query }
        return comps.url
    }

    private func send(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: [String: Any]? = nil) async throws -> Data {
        guard let url = url(path, query: query) else { throw Failure.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        AntraClient.authorize(&request)
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let result: (Data, URLResponse)
        do {
            result = try await URLSession.shared.data(for: request)
        } catch {
            throw Failure.transport("couldn't reach \(baseURL.absoluteString): \(error.localizedDescription)")
        }
        let data = result.0
        let response = result.1
        guard let http = response as? HTTPURLResponse else { throw Failure.notJSON }
        if let host = http.url?.host, host.hasSuffix("cloudflareaccess.com") { throw Failure.loginPage }
        guard (200..<300).contains(http.statusCode) else {
            var text = ""
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let message = object["error"] as? String {
                text = message
            }
            throw Failure.http(http.statusCode, text)
        }
        return data
    }

    func health() async throws -> Health {
        let data = try await send("/health")
        guard let health = try? JSONDecoder().decode(Health.self, from: data) else { throw Failure.notJSON }
        return health
    }

    /// Files on the server with exactly this many bytes.
    func files(size: Int) async throws -> [File] {
        let data = try await send("/library", query: [URLQueryItem(name: "size", value: String(size))])
        struct Listing: Decodable { let files: [File] }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { throw Failure.notJSON }
        return listing.files
    }

    /// Finds the one file that is this song. Navidrome reports the exact byte
    /// size of the file; the helper lists files of that size and the extension
    /// has to agree. More than one match means nothing is picked.
    func locate(_ song: Song) async throws -> File {
        guard let size = song.size, size > 0 else { throw Failure.noSize }
        let candidates = try await files(size: size)
        return try Self.pick(for: song, from: candidates)
    }

    static func pick(for song: Song, from candidates: [File]) throws -> File {
        guard !candidates.isEmpty else { throw Failure.notFound }
        if let reported = song.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !reported.isEmpty {
            let exact = candidates.filter { $0.path == reported || $0.path.hasSuffix("/" + reported) }
            if exact.count == 1, let only = exact.first { return only }
        }
        var pool = candidates
        if let suffix = song.suffix?.lowercased(), !suffix.isEmpty {
            pool = pool.filter { $0.path.lowercased().hasSuffix("." + suffix) }
        }
        if pool.isEmpty { throw Failure.notFound }
        if pool.count == 1, let only = pool.first { return only }
        throw Failure.ambiguous(pool.count)
    }

    func delete(_ file: File) async throws {
        let data = try await send("/delete", method: "POST", body: ["path": file.path, "size": file.size])
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["deleted"] as? Bool == true else { throw Failure.notJSON }
    }
}
