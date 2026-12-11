import Foundation

/// Finds Apple Music's motion artwork for an album: the looping video cover
/// iOS shows full screen on the lock screen. It uses the public iTunes search
/// API to find the album and reads the video links from the public album
/// page on music.apple.com. No Apple account or token is involved.
///
/// Most albums have no motion artwork; misses are cached for a week so the
/// lookup runs once per album, not once per song.
// Same shape as the files the Xcode 26 optimizer hung on (an actor that
// JSON-codes a Codable cache), so it opts out too. It is network-bound.
actor MotionArtworkService {
    static let shared = MotionArtworkService()

    struct Motion: Codable, Equatable, Sendable {
        /// 3:4 portrait loop (what the lock screen uses full screen).
        var tall: URL?
        /// 1:1 loop.
        var square: URL?
        var checkedAt: Date

        var best: URL? { tall ?? square }
    }

    private var cache: [String: Motion] = [:]
    private var inFlight: [String: Task<Motion?, Never>] = [:]
    private var loadedFromDisk = false
    private let missLifetime: TimeInterval = 7 * 24 * 3600
    private let hitLifetime: TimeInterval = 30 * 24 * 3600

    private var cacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("motion-artwork-v1.json")
    }

    /// The best motion artwork URL (an HLS .m3u8) for this album, or nil.
    @_optimize(none)
    func videoURL(album: String?, artist: String?) async -> URL? {
        guard let album = album?.trimmingCharacters(in: .whitespacesAndNewlines), !album.isEmpty,
              let artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines), !artist.isEmpty
        else { return nil }
        loadDiskCacheIfNeeded()

        let key = (AppleMusicLinkService.normalized(artist) ?? artist) + "|"
            + (AppleMusicLinkService.normalized(album) ?? album)
        if let cached = cache[key] {
            let lifetime = cached.best == nil ? missLifetime : hitLifetime
            if Date().timeIntervalSince(cached.checkedAt) < lifetime {
                return cached.best
            }
        }
        if let running = inFlight[key] {
            return await running.value?.best
        }
        let task = Task<Motion?, Never> {
            await Self.lookUp(album: album, artist: artist)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        // A network failure (nil) is not cached, so it is retried next time.
        if let result {
            cache[key] = result
            saveDiskCache()
        }
        return result?.best
    }

    // MARK: - Lookup

    private struct SearchResponse: Decodable {
        let results: [Result]
    }

    private struct Result: Decodable {
        let collectionId: Int?
        let collectionName: String?
        let artistName: String?
    }

    @_optimize(none)
    private static func lookUp(album: String, artist: String) async -> Motion? {
        let storefront = AppleMusicLinkService.storefront()
        guard var components = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "term", value: "\(artist) \(album)"),
            URLQueryItem(name: "country", value: storefront),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let searchURL = components.url,
              let searchData = await fetch(searchURL),
              let results = try? JSONDecoder().decode(SearchResponse.self, from: searchData).results
        else { return nil }

        guard let match = bestMatch(album: album, artist: artist, in: results),
              let id = match.collectionId,
              let pageURL = URL(string: "https://music.apple.com/\(storefront)/album/\(id)")
        else {
            return Motion(tall: nil, square: nil, checkedAt: Date())
        }
        guard let pageData = await fetch(pageURL),
              let html = String(data: pageData, encoding: .utf8) else { return nil }

        return Motion(
            tall: videoURL(after: "\"motionDetailTall\"", in: html),
            square: videoURL(after: "\"motionDetailSquare\"", in: html),
            checkedAt: Date()
        )
    }

    @_optimize(none)
    private static func fetch(_ url: URL) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        // The album page only includes the editorial video data for a browser.
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    /// The page embeds JSON like
    /// "motionDetailTall":{"previewFrame":{...},"video":"https://mvod...m3u8"}.
    /// The preview frame has no "video" key, so the first one after the key
    /// belongs to it.
    @_optimize(none)
    static func videoURL(after key: String, in html: String) -> URL? {
        guard let keyRange = html.range(of: key) else { return nil }
        let window = html[keyRange.upperBound...].prefix(4000)
        guard let videoKey = window.range(of: "\"video\":\"") else { return nil }
        let rest = window[videoKey.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let raw = String(rest[..<end])
            .replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\/", with: "/")
        guard raw.hasPrefix("https://"), raw.contains(".m3u8") else { return nil }
        return URL(string: raw)
    }

    @_optimize(none)
    private static func bestMatch(album: String, artist: String, in results: [Result]) -> Result? {
        let wantAlbum = cleanAlbum(album)
        let wantArtist = AppleMusicLinkService.normalized(artist) ?? ""
        func artistMatches(_ r: Result) -> Bool {
            guard let name = AppleMusicLinkService.normalized(r.artistName) else { return false }
            return name == wantArtist || name.contains(wantArtist) || wantArtist.contains(name)
        }
        let byArtist = results.filter(artistMatches)
        if let exact = byArtist.first(where: { cleanAlbum($0.collectionName ?? "") == wantAlbum }) {
            return exact
        }
        // "Album" vs "Album (Deluxe Edition)": accept a prefix match.
        return byArtist.first { r in
            let name = cleanAlbum(r.collectionName ?? "")
            return !name.isEmpty && !wantAlbum.isEmpty
                && (name.hasPrefix(wantAlbum) || wantAlbum.hasPrefix(name))
        }
    }

    /// Lowercased album name without " - EP", " - Single" or a bracketed suffix.
    @_optimize(none)
    private static func cleanAlbum(_ name: String) -> String {
        var value = name
        for suffix in [" - EP", " - Single"] where value.hasSuffix(suffix) {
            value = String(value.dropLast(suffix.count))
        }
        if let bracket = value.firstIndex(where: { $0 == "(" || $0 == "[" }), bracket != value.startIndex {
            value = String(value[..<bracket])
        }
        return AppleMusicLinkService.normalized(value) ?? ""
    }

    // MARK: - Disk cache

    @_optimize(none)
    private func loadDiskCacheIfNeeded() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let data = try? Data(contentsOf: cacheFile),
              let decoded = try? JSONDecoder().decode([String: Motion].self, from: data) else { return }
        cache.merge(decoded) { current, _ in current }
    }

    @_optimize(none)
    private func saveDiskCache() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: cacheFile, options: .atomic)
    }
}
