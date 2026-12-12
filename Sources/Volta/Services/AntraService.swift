import Foundation
import Combine

// Antra finds and downloads songs into the music library on the server.
// Volta talks to its small HTTP API: search, a download queue with live
// events, and retry / cancel. It is plain http on the tailnet with no login,
// so the phone has to be on Tailscale.

extension Notification.Name {
    /// Posted after Antra finished something and the server rescanned.
    static let antraLibraryChanged = Notification.Name("AntraLibraryChanged")
}

// MARK: - Lenient decoding

private struct AntraAnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private extension KeyedDecodingContainer where K == AntraAnyKey {
    func text(_ key: String) -> String? {
        let k = AntraAnyKey(key)
        if let s = try? decode(String.self, forKey: k) { return s }
        if let i = try? decode(Int.self, forKey: k) { return String(i) }
        if let d = try? decode(Double.self, forKey: k) { return String(d) }
        return nil
    }

    func number(_ key: String) -> Double? {
        let k = AntraAnyKey(key)
        if let d = try? decode(Double.self, forKey: k) { return d }
        if let s = try? decode(String.self, forKey: k) { return Double(s) }
        return nil
    }

    func int(_ key: String) -> Int? {
        number(key).map { Int($0) }
    }

    func flag(_ key: String) -> Bool? {
        let k = AntraAnyKey(key)
        if let b = try? decode(Bool.self, forKey: k) { return b }
        if let i = try? decode(Int.self, forKey: k) { return i != 0 }
        return nil
    }
}

// MARK: - Models

struct AntraSearchResult: Decodable, Identifiable, Hashable, Sendable {
    let type: String
    let title: String
    let artist: String
    let album: String
    let year: String
    let durationMs: Int
    let artwork: String
    let url: String
    let source: String
    let remoteID: String
    let contentRating: String
    let inLibrary: Bool
    let trackCount: Int

    var id: String { "\(type)|\(source)|\(remoteID)|\(url)|\(title)" }
    var isAlbum: Bool { type.lowercased() == "album" }
    var isExplicit: Bool { contentRating.lowercased() == "explicit" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AntraAnyKey.self)
        type = c.text("type") ?? "track"
        title = c.text("title") ?? c.text("name") ?? ""
        artist = c.text("artist") ?? ""
        album = c.text("album") ?? ""
        year = c.text("year") ?? ""
        durationMs = c.int("duration_ms") ?? 0
        artwork = c.text("artwork") ?? ""
        url = c.text("url") ?? ""
        source = c.text("source") ?? ""
        remoteID = c.text("id") ?? ""
        contentRating = c.text("content_rating") ?? ""
        inLibrary = c.flag("in_library") ?? false
        trackCount = c.int("tracks") ?? 0
    }

    /// The largest cover the artwork host serves, for big views.
    var artworkURL: URL? { AntraArtwork.url(artwork, pixels: 1200) }
    /// A small cover for list rows.
    var thumbnailURL: URL? { AntraArtwork.url(artwork, pixels: 300) }
}

struct AntraQueueItem: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let artwork: String
    let url: String
    let kind: String
    let state: String
    let phase: String
    let detail: String
    let attempts: Int
    let nextAttemptAt: Double?
    let lastError: String
    let tracksTotal: Int
    let tracksOK: Int
    let tracksSkipped: Int
    let tracksFailed: Int
    let source: String
    let quality: String
    let finishedAt: Double?
    let duplicate: Bool

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AntraAnyKey.self)
        guard let itemID = c.text("id") else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "queue item without id")
            )
        }
        id = itemID
        title = c.text("title") ?? ""
        artist = c.text("artist") ?? ""
        album = c.text("album") ?? ""
        artwork = c.text("artwork") ?? ""
        url = c.text("url") ?? ""
        kind = c.text("kind") ?? ""
        state = c.text("state") ?? "queued"
        phase = c.text("phase") ?? ""
        detail = c.text("detail") ?? ""
        attempts = c.int("attempts") ?? 0
        nextAttemptAt = c.number("next_attempt_at")
        lastError = c.text("last_error") ?? ""
        tracksTotal = c.int("tracks_total") ?? 0
        tracksOK = c.int("tracks_ok") ?? 0
        tracksSkipped = c.int("tracks_skipped") ?? 0
        tracksFailed = c.int("tracks_failed") ?? 0
        source = c.text("source") ?? ""
        quality = c.text("quality") ?? ""
        finishedAt = c.number("finished_at")
        duplicate = c.flag("duplicate") ?? false
    }

    var isDone: Bool { state == "done" }
    var isFailed: Bool { state == "failed" }
    var isRunning: Bool { state == "running" }
    var isRetrying: Bool { state == "retrying" }
    /// Still going to be worked on (retrying is not an error).
    var isActive: Bool { state == "queued" || state == "running" || state == "retrying" }
    var isFinished: Bool { isDone || isFailed }
    var thumbnailURL: URL? { AntraArtwork.url(artwork, pixels: 300) }
}

private struct AntraQueueEnvelope: Decodable {
    let items: [AntraQueueItem]
    let now: Double?
    let libraryTracks: Int?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AntraAnyKey.self)
        items = (try? c.decode([AntraQueueItem].self, forKey: AntraAnyKey("items"))) ?? []
        now = c.number("now")
        libraryTracks = c.int("library_tracks")
    }
}

struct AntraEnqueueItem: Sendable {
    var url: String
    var kind: String
    var title: String
    var artist: String
    var album: String
    var artwork: String

    init(url: String, kind: String, title: String, artist: String, album: String = "", artwork: String = "") {
        self.url = url
        self.kind = kind
        self.title = title
        self.artist = artist
        self.album = album
        self.artwork = artwork
    }

    init(_ result: AntraSearchResult) {
        url = result.url
        kind = result.isAlbum ? "album" : "track"
        title = result.title
        artist = result.artist
        album = result.album
        artwork = result.artwork
    }

    var json: [String: String] {
        var body: [String: String] = ["kind": kind]
        if !url.isEmpty { body["url"] = url }
        if !title.isEmpty { body["title"] = title }
        if !artist.isEmpty { body["artist"] = artist }
        if !album.isEmpty { body["album"] = album }
        if !artwork.isEmpty { body["artwork"] = artwork }
        return body
    }
}

// MARK: - Artwork sizes

enum AntraArtwork {
    /// Rewrites the size in known cover URL patterns (Apple Music, Deezer,
    /// Tidal, Spotify, Qobuz) so the host returns the size we want instead of
    /// its small default. Unknown hosts are used as given.
    static func url(_ raw: String, pixels: Int) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var text = trimmed

        // Apple Music template: .../{w}x{h}bb.jpg
        if text.contains("{w}") || text.contains("{h}") {
            text = text.replacingOccurrences(of: "{w}", with: String(pixels))
            text = text.replacingOccurrences(of: "{h}", with: String(pixels))
            text = text.replacingOccurrences(of: "{f}", with: "jpg")
            text = text.replacingOccurrences(of: "{c}", with: "bb")
        } else if text.contains("mzstatic.com") {
            // Apple Music rendered: .../100x100bb.jpg
            text = replacingLastPathComponent(
                of: text,
                pattern: "^[0-9]+x[0-9]+([a-z]*)(-[0-9]+)?\\.(jpg|jpeg|png|webp)$",
                with: "\(pixels)x\(pixels)bb.jpg"
            )
        } else if text.contains("dzcdn.net") || text.contains("deezer.com") {
            // Deezer: .../250x250-000000-80-0-0.jpg, largest served is 1900.
            let side = min(pixels, 1900)
            text = replacingLastPathComponent(
                of: text,
                pattern: "^[0-9]+x[0-9]+(-.*)?\\.(jpg|jpeg|png)$",
                with: "\(side)x\(side)-000000-90-0-0.jpg"
            )
        } else if text.contains("resources.tidal.com") {
            // Tidal: .../320x320.jpg, sizes 80, 160, 320, 640, 1280.
            let side = pixels > 640 ? 1280 : (pixels > 320 ? 640 : 320)
            text = replacingLastPathComponent(
                of: text,
                pattern: "^[0-9]+x[0-9]+\\.(jpg|jpeg|png)$",
                with: "\(side)x\(side).jpg"
            )
        } else if text.contains("static.qobuz.com") {
            // Qobuz: ..._230.jpg, _600.jpg, _max.jpg
            let suffix = pixels > 600 ? "max" : "600"
            for size in ["_50.jpg", "_230.jpg", "_600.jpg", "_small.jpg", "_large.jpg"] where text.hasSuffix(size) {
                text = String(text.dropLast(size.count)) + "_\(suffix).jpg"
                break
            }
        }
        return URL(string: text)
    }

    private static func replacingLastPathComponent(of text: String, pattern: String, with replacement: String) -> String {
        guard let slash = text.lastIndex(of: "/") else { return text }
        let head = text[...slash]
        var tail = String(text[text.index(after: slash)...])
        var query = ""
        if let mark = tail.firstIndex(of: "?") {
            query = String(tail[mark...])
            tail = String(tail[..<mark])
        }
        guard tail.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else { return text }
        return String(head) + replacement + query
    }
}

/// An object that wraps one or more lists, e.g. {"items": [...]}.
private struct AntraListWrapper<Element: Decodable>: Decodable {
    let lists: [String: [Element]]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AntraAnyKey.self)
        var found: [String: [Element]] = [:]
        for key in c.allKeys {
            if let list = try? c.decode([Element].self, forKey: key) {
                found[key.stringValue] = list
            }
        }
        lists = found
    }
}

// MARK: - Client

enum AntraError: Error {
    case badURL
    case unreachable
    case server(Int)
    case denied
    case badResponse
}

struct AntraClient: Sendable {
    static let defaultBaseURL = "http://100.117.129.61:5050"
    static let baseURLKey = "antraBaseURL"

    let baseURL: URL

    // Cloudflare Access service token, for when Antra sits behind a public
    // hostname instead of the tailnet. Both empty means no extra headers.
    static let accessClientIDKey = "antraAccessClientID"
    private static let accessSecretAccount = "antra-access-client-secret"

    static var accessClientID: String {
        (UserDefaults.standard.string(forKey: accessClientIDKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var accessClientSecret: String {
        (KeychainService.password(for: accessSecretAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func saveAccessClientSecret(_ secret: String) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            _ = KeychainService.delete(for: accessSecretAccount)
        } else {
            _ = KeychainService.save(password: trimmed, for: accessSecretAccount)
        }
    }

    /// Adds the Access headers when a token is set.
    static func authorize(_ request: inout URLRequest) {
        let id = accessClientID
        let secret = accessClientSecret
        guard !id.isEmpty, !secret.isEmpty else { return }
        request.setValue(id, forHTTPHeaderField: "CF-Access-Client-Id")
        request.setValue(secret, forHTTPHeaderField: "CF-Access-Client-Secret")
    }

    static var savedBaseURLString: String {
        let saved = UserDefaults.standard.string(forKey: baseURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? defaultBaseURL : saved
    }

    static func normalized(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") {
            // A bare tailnet IP is plain http; a hostname (a public address
            // behind Cloudflare) is https.
            let host = text.split(separator: "/").first.map(String.init) ?? text
            let isIP = host.split(separator: ":").first.map { part in
                part.allSatisfy { $0.isNumber || $0 == "." }
            } ?? false
            text = (isIP ? "http://" : "https://") + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.host != nil else { return nil }
        return url
    }

    static var current: AntraClient? {
        normalized(savedBaseURLString).map { AntraClient(baseURL: $0) }
    }

    /// The address requests go to, as text for messages.
    static var addressInUse: String {
        normalized(savedBaseURLString)?.absoluteString ?? savedBaseURLString
    }

    static var isUsingDefaultAddress: Bool {
        normalized(savedBaseURLString) == normalized(defaultBaseURL)
    }

    static var hasAccessToken: Bool {
        !accessClientID.isEmpty && !accessClientSecret.isEmpty
    }

    /// What one plain request to the queue came back with, redirects not followed.
    struct Probe: Sendable {
        var url: String
        var sentToken: Bool
        var status: Int?
        var redirect: String?
        var isJSON = false
        var failure: String?

        var lines: [String] {
            var out = ["Asked: \(url)", "Access token sent: \(sentToken ? "yes" : "no")"]
            if let status {
                out.append("Answer: HTTP \(status)" + (redirect.map { ", redirect to \($0)" } ?? ""))
            } else {
                out.append("No answer: \(failure ?? "unknown error")")
            }
            out.append(verdict)
            return out
        }

        var verdict: String {
            guard let status else {
                return url.contains("100.117.") || url.hasPrefix("http://100.")
                    ? "Nothing answered at the tailnet address. Tailscale is off, or this should be the public address."
                    : "Nothing answered at that address."
            }
            let target = (redirect ?? "").lowercased()
            if (300...399).contains(status) {
                if target.contains("cloudflareaccess.com") {
                    return sentToken
                        ? "Cloudflare sent the login page, so the token didn't count. Check the ID and secret, and that the Access policy's action is Service Auth and includes this token."
                        : "Cloudflare wants a login. Fill in the Access token below."
                }
                return "The address redirects. Use the address it redirects to."
            }
            if status == 403 || status == 401 {
                return "Cloudflare rejected the token (\(status)). The ID or secret is wrong, or the token is expired or not in the policy."
            }
            if (200...299).contains(status) {
                return isJSON ? "Connected. Antra answered." : "Something answered, but not Antra (not JSON)."
            }
            return "Antra or Cloudflare answered with an error."
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    func probe() async -> Probe {
        guard let url = url("/api/queue") else {
            return Probe(url: baseURL.absoluteString, sentToken: false, failure: "not a valid address")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        Self.authorize(&request)
        var probe = Probe(url: url.absoluteString, sentToken: Self.hasAccessToken)
        do {
            let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
            if let http = response as? HTTPURLResponse {
                probe.status = http.statusCode
                probe.redirect = http.value(forHTTPHeaderField: "Location")
                    .flatMap { URL(string: $0) }
                    .map { ($0.scheme ?? "https") + "://" + ($0.host ?? "") }
                probe.isJSON = (try? JSONSerialization.jsonObject(with: data)) != nil
            }
        } catch {
            probe.failure = error.localizedDescription
        }
        return probe
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    /// Event streams stay open for hours; only the idle timeout applies and
    /// the server sends a keep-alive comment every 15 seconds.
    static let eventSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60 * 60 * 24
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    func url(_ path: String, query: [URLQueryItem] = []) -> URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var base = comps.path
        while base.hasSuffix("/") { base.removeLast() }
        comps.path = base + path
        if !query.isEmpty { comps.queryItems = query }
        return comps.url
    }

    private func send(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: Any? = nil,
        timeout: TimeInterval = 12
    ) async throws -> Data {
        guard let url = url(path, query: query) else { throw AntraError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        Self.authorize(&request)
        if method != "GET" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body ?? [String: String]())
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let urlError = error as? URLError, urlError.code == .cancelled { throw CancellationError() }
            throw AntraError.unreachable
        }
        if let http = response as? HTTPURLResponse {
            // Cloudflare Access answers with a login page when the token is
            // missing or wrong.
            if http.statusCode == 401 || http.statusCode == 403
                || (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/html") {
                throw AntraError.denied
            }
            if !(200...299).contains(http.statusCode) { throw AntraError.server(http.statusCode) }
        }
        return data
    }

    /// Accepts a bare array or an object that wraps one.
    private static func list<T: Decodable>(_ type: T.Type, from data: Data, keys: [String]) throws -> [T] {
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([T].self, from: data) { return array }
        if let wrapped = try? decoder.decode(AntraListWrapper<T>.self, from: data) {
            for key in keys {
                if let values = wrapped.lists[key] { return values }
            }
            if let values = wrapped.lists.values.first { return values }
        }
        throw AntraError.badResponse
    }

    func search(_ text: String, type: String) async throws -> [AntraSearchResult] {
        // Searching several stores can take a while.
        let data = try await send(
            "/search",
            query: [URLQueryItem(name: "q", value: text), URLQueryItem(name: "type", value: type)],
            timeout: 40
        )
        return try Self.list(AntraSearchResult.self, from: data, keys: ["results", "items"])
    }

    func albumTracks(source: String, id: String) async throws -> [AntraSearchResult] {
        let data = try await send(
            "/album-tracks",
            query: [URLQueryItem(name: "source", value: source), URLQueryItem(name: "id", value: id)],
            timeout: 40
        )
        return try Self.list(AntraSearchResult.self, from: data, keys: ["tracks", "items"])
    }

    func queue() async throws -> (items: [AntraQueueItem], now: Double?) {
        let data = try await send("/api/queue")
        if let envelope = try? JSONDecoder().decode(AntraQueueEnvelope.self, from: data) {
            return (envelope.items, envelope.now)
        }
        return (try Self.list(AntraQueueItem.self, from: data, keys: ["items"]), nil)
    }

    func enqueue(_ items: [AntraEnqueueItem]) async throws -> [AntraQueueItem] {
        let data = try await send("/api/queue", method: "POST", body: ["items": items.map(\.json)], timeout: 30)
        return (try? Self.list(AntraQueueItem.self, from: data, keys: ["items"])) ?? []
    }

    func retry(id: String, allowLossy: Bool) async throws {
        let body: [String: Bool] = allowLossy ? ["allow_lossy": true] : [:]
        _ = try await send("/api/queue/\(Self.escaped(id))/retry", method: "POST", body: body)
    }

    func cancel(id: String) async throws {
        _ = try await send("/api/queue/\(Self.escaped(id))", method: "DELETE")
    }

    func clearFinished() async throws {
        _ = try await send("/api/queue/clear", method: "POST", body: [String: String]())
    }

    private static func escaped(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }
}

// MARK: - Subsonic scan

extension SubsonicClient {
    /// Asks Navidrome to rescan now instead of waiting for its hourly scan.
    func startLibraryScan() async throws {
        _ = try await request("startScan")
    }

    /// True while a scan is still running. Nil when the server did not say.
    func isLibraryScanning() async -> Bool? {
        guard let url = makeURL(endpoint: "getScanStatus") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, _) = try? await session.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let response = root["subsonic-response"] as? [String: Any],
              let status = response["scanStatus"] as? [String: Any] else { return nil }
        return status["scanning"] as? Bool
    }
}

// MARK: - Store

@MainActor
final class AntraStore: ObservableObject {
    static let shared = AntraStore()

    enum Connection: Equatable {
        case unknown
        case connected
        case unreachable
    }

    /// The song the user tapped that is not in the library yet: it plays by
    /// itself once Antra has it and the server has scanned it.
    struct PendingPlay: Equatable {
        var itemID: String
        var title: String
        var artist: String
        /// "Downloading", "Adding to library", "Couldn't get it".
        var failed = false
        /// AudioPlayer.userPickCount when the song was tapped. If it has
        /// moved, something else was chosen since, and the song is queued
        /// next instead of cutting in.
        var pickCount: UInt64 = 0
    }

    @Published private(set) var items: [AntraQueueItem] = []
    @Published private(set) var connection: Connection = .unknown
    @Published private(set) var pendingPlay: PendingPlay?
    @Published private(set) var isScanning = false
    @Published var notice: String?

    /// Server clock minus phone clock, so "tries again in" is right.
    private var clockOffset: TimeInterval = 0
    private var viewers = 0
    private var streamTask: Task<Void, Never>?
    private var streamGeneration = 0
    private var scanTask: Task<Void, Never>?
    private var scanRequested = false
    private var knownStates: [String: String] = [:]
    private var hasSnapshot = false
    private var refetchTask: Task<Void, Never>?

    /// Antra downloads one item at a time, roughly this long each.
    private static let secondsPerItem: Double = 100

    private init() {}

    // MARK: Lifecycle

    /// Screens call this while visible; the live connection also stays up
    /// while something is downloading or waiting to play.
    func retain() {
        viewers += 1
        ensureStream()
    }

    func release() {
        viewers = max(0, viewers - 1)
    }

    /// Something else queued downloads: follow them until they finish.
    func keepWatching() { ensureStream() }

    /// Ask the music server to rescan now, e.g. for downloads that finished
    /// while the app was closed.
    func rescanLibrary() { requestScan() }

    private var wantsStream: Bool {
        viewers > 0 || pendingPlay != nil || items.contains(where: \.isActive)
    }

    private func ensureStream() {
        guard streamTask == nil else { return }
        streamGeneration += 1
        let generation = streamGeneration
        streamTask = Task { [weak self] in
            await self?.runStream()
            guard let self, self.streamGeneration == generation else { return }
            self.streamTask = nil
        }
    }

    /// Drops the connection and starts over, e.g. after the address changed.
    func reconnect() {
        streamTask?.cancel()
        streamTask = nil
        hasSnapshot = false
        knownStates = [:]
        items = []
        connection = .unknown
        if wantsStream || viewers > 0 { ensureStream() }
    }

    func serverNow() -> Date { Date().addingTimeInterval(clockOffset) }

    // MARK: Stream

    private func runStream() async {
        var failures = 0
        while !Task.isCancelled && wantsStream {
            guard let client = AntraClient.current else {
                connection = .unreachable
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
            do {
                try await refresh(client: client)
                failures = 0
                try await listen(client: client)
            } catch is CancellationError {
                return
            } catch {
                failures += 1
                if Task.isCancelled { return }
                connection = .unreachable
            }
            let wait = min(15, 2 + failures * 2)
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
        }
    }

    /// Loads the queue once. Throws when Antra can't be reached.
    func refresh(client: AntraClient? = AntraClient.current) async throws {
        guard let client else { throw AntraError.badURL }
        let result = try await client.queue()
        if let now = result.now { clockOffset = now - Date().timeIntervalSince1970 }
        apply(snapshot: result.items)
        connection = .connected
    }

    private func listen(client: AntraClient) async throws {
        guard let url = client.url("/api/events") else { throw AntraError.badURL }
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 45
        AntraClient.authorize(&request)
        let (bytes, response) = try await AntraClient.eventSession.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AntraError.server(http.statusCode)
        }
        connection = .connected
        // `lines` drops blank lines, so each data line is handled as one
        // event with the event name that came just before it.
        var eventName = "message"
        for try await line in bytes.lines {
            if Task.isCancelled { throw CancellationError() }
            if line.hasPrefix(":") { continue }
            if line.hasPrefix("event:") {
                eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                handle(event: eventName, payload: payload)
                eventName = "message"
            }
            if !wantsStream { return }
        }
    }

    private func handle(event: String, payload: String) {
        guard let data = payload.data(using: .utf8) else { return }
        let decoder = JSONDecoder()
        switch event {
        case "log":
            return
        case "snapshot":
            if let envelope = try? decoder.decode(AntraQueueEnvelope.self, from: data),
               !(envelope.items.isEmpty && payload.hasPrefix("[")) {
                if let now = envelope.now { clockOffset = now - Date().timeIntervalSince1970 }
                apply(snapshot: envelope.items)
            } else if let list = try? decoder.decode([AntraQueueItem].self, from: data) {
                apply(snapshot: list)
            } else {
                scheduleRefetch()
            }
        case "removed":
            if let id = Self.removedID(from: data) {
                items.removeAll { $0.id == id }
                knownStates[id] = nil
            } else {
                scheduleRefetch()
            }
        default:
            if let item = try? decoder.decode(AntraQueueItem.self, from: data) {
                apply(item: item)
            } else if let wrapped = try? decoder.decode([String: AntraQueueItem].self, from: data),
                      let item = wrapped["item"] ?? wrapped.values.first {
                apply(item: item)
            } else {
                scheduleRefetch()
            }
        }
    }

    private static func removedID(from data: Data) -> String? {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        if let object = value as? [String: Any] {
            if let text = object["id"] as? String { return text }
            if let number = object["id"] as? NSNumber { return number.stringValue }
        }
        return nil
    }

    /// An event we could not read: fall back to loading the whole queue.
    private func scheduleRefetch() {
        guard refetchTask == nil else { return }
        refetchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            try? await self?.refresh()
            self?.refetchTask = nil
        }
    }

    private func apply(snapshot: [AntraQueueItem]) {
        for item in snapshot { noteTransition(item) }
        let ids = Set(snapshot.map(\.id))
        knownStates = knownStates.filter { ids.contains($0.key) }
        items = snapshot
        hasSnapshot = true
        checkPendingStillExists()
    }

    private func apply(item: AntraQueueItem) {
        noteTransition(item)
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.append(item)
        }
    }

    private func noteTransition(_ item: AntraQueueItem) {
        let previous = knownStates[item.id]
        knownStates[item.id] = item.state
        // Only a change we watched counts: things that were already done when
        // we connected don't trigger a scan.
        guard let previous, previous != item.state else { return }
        if item.isDone {
            requestScan()
        } else if item.isFailed, pendingPlay?.itemID == item.id {
            pendingPlay?.failed = true
        }
    }

    private func checkPendingStillExists() {
        guard let pending = pendingPlay, !pending.failed else { return }
        if let item = items.first(where: { $0.id == pending.itemID }) {
            if item.isDone { requestScan() }
            if item.isFailed { pendingPlay?.failed = true }
        }
    }

    // MARK: Actions

    /// Queues search results. Returns the queue items Antra created.
    @discardableResult
    func enqueue(_ results: [AntraSearchResult]) async -> [AntraQueueItem] {
        guard let client = AntraClient.current else {
            connection = .unreachable
            return []
        }
        do {
            let created = try await client.enqueue(results.map(AntraEnqueueItem.init))
            connection = .connected
            for item in created {
                // Remember the state so the later "done" counts as a change.
                if knownStates[item.id] == nil { knownStates[item.id] = item.state }
                if let index = items.firstIndex(where: { $0.id == item.id }) {
                    items[index] = item
                } else {
                    items.append(item)
                }
            }
            ensureStream()
            if created.isEmpty { try? await refresh(client: client) }
            return created
        } catch {
            if case AntraError.unreachable = error { connection = .unreachable }
            notice = Self.message(for: error)
            return []
        }
    }

    /// A tap on a song that is not in the library: start the download now
    /// and play it as soon as it has landed.
    func getAndPlay(_ result: AntraSearchResult) async {
        let created = await enqueue([result])
        let item = created.first
            ?? items.last(where: { !$0.url.isEmpty && $0.url == result.url })
        guard let item else { return }
        pendingPlay = PendingPlay(
            itemID: item.id,
            title: result.title,
            artist: result.artist,
            pickCount: AppState.shared.audioPlayer.userPickCount
        )
        ensureStream()
        if item.isDone { requestScan() }
    }

    func cancelPendingPlay() { pendingPlay = nil }

    func retry(_ item: AntraQueueItem, allowLossy: Bool = false) {
        run { try await $0.retry(id: item.id, allowLossy: allowLossy) }
    }

    func cancel(_ item: AntraQueueItem) {
        if pendingPlay?.itemID == item.id { pendingPlay = nil }
        run { try await $0.cancel(id: item.id) }
    }

    func clearFinished() {
        run { try await $0.clearFinished() }
    }

    private func run(_ action: @escaping @Sendable (AntraClient) async throws -> Void) {
        guard let client = AntraClient.current else { return }
        Task { [weak self] in
            do {
                try await action(client)
                try? await self?.refresh(client: client)
            } catch {
                guard let self else { return }
                if case AntraError.unreachable = error { self.connection = .unreachable }
                self.notice = Self.message(for: error)
            }
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case AntraError.unreachable, AntraError.badURL:
            return AntraClient.isUsingDefaultAddress
                ? "Can't reach Antra at \(AntraClient.addressInUse) (the tailnet address). Is Tailscale on?"
                : "Can't reach Antra at \(AntraClient.addressInUse)."
        case AntraError.denied:
            return "\(AntraClient.addressInUse) refused the request. Check the Cloudflare Access token in Antra settings (Check connection shows why)."
        case AntraError.server(let code):
            return "Antra at \(AntraClient.addressInUse) answered with an error (\(code))."
        default:
            return "Antra sent something Volta couldn't read."
        }
    }

    // MARK: Waiting time

    /// How many downloads are ahead of this item, counting itself.
    func position(of item: AntraQueueItem) -> Int {
        guard item.state == "queued" || item.isRunning else { return 0 }
        var count = 0
        for other in items where other.state == "queued" || other.isRunning {
            count += 1
            if other.id == item.id { break }
        }
        return count
    }

    /// "about 4 min": Antra downloads one at a time, 30 seconds to 3 minutes each.
    func waitText(for item: AntraQueueItem) -> String {
        let ahead = max(1, position(of: item))
        let tracks = max(1, item.tracksTotal - item.tracksOK)
        let seconds = Double(ahead - 1) * Self.secondsPerItem + Double(tracks) * Self.secondsPerItem
        let minutes = max(1, Int((seconds / 60).rounded()))
        return "about \(minutes) min"
    }

    var pendingItem: AntraQueueItem? {
        pendingPlay.flatMap { pending in items.first { $0.id == pending.itemID } }
    }

    /// One line for the song that will play when it is ready.
    var pendingStatus: String? {
        guard let pending = pendingPlay else { return nil }
        if pending.failed { return "Couldn't get \"\(pending.title)\"" }
        guard let item = pendingItem else { return "Getting \"\(pending.title)\"" }
        switch item.state {
        case "done":
            return "Adding \"\(pending.title)\" to your library"
        case "retrying":
            return "\"\(pending.title)\": no source yet, Antra keeps trying"
        case "failed":
            return "Couldn't get \"\(pending.title)\""
        default:
            return "Downloading \"\(pending.title)\", \(waitText(for: item)). Plays when ready."
        }
    }

    // MARK: Scan and play

    private func requestScan() {
        scanRequested = true
        guard scanTask == nil else { return }
        scanTask = Task { [weak self] in
            await self?.scanLoop()
            self?.scanTask = nil
        }
    }

    private func scanLoop() async {
        while scanRequested && !Task.isCancelled {
            scanRequested = false
            isScanning = true
            let service = AppState.shared.client
            if let subsonic = service as? SubsonicClient {
                try? await subsonic.startLibraryScan()
                // Wait for the scan to finish: up to 2 minutes.
                for _ in 0..<60 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if await subsonic.isLibraryScanning() == false { break }
                }
            }
            isScanning = false
            NotificationCenter.default.post(name: .antraLibraryChanged, object: nil)
            await playPendingIfReady()
        }
    }

    /// Looks for the finished song on the server until it shows up.
    private func playPendingIfReady() async {
        guard let pending = pendingPlay, !pending.failed,
              let item = items.first(where: { $0.id == pending.itemID }), item.isDone,
              let service = AppState.shared.client else { return }
        for attempt in 0..<20 {
            if pendingPlay?.itemID != pending.itemID { return }
            if let song = await Self.findSong(title: pending.title, artist: pending.artist, service: service) {
                pendingPlay = nil
                let player = AppState.shared.audioPlayer
                if player.userPickCount == pending.pickCount || player.currentSong == nil {
                    player.play(song: song)
                } else {
                    // Another song was picked while this one downloaded.
                    player.playNext(song)
                }
                return
            }
            if attempt == 5, let subsonic = service as? SubsonicClient {
                try? await subsonic.startLibraryScan()
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        if pendingPlay?.itemID == pending.itemID {
            pendingPlay = nil
            notice = "\"\(pending.title)\" downloaded, but it hasn't shown up in the library yet."
        }
    }

    /// Finds a song in the library by title and artist.
    static func findSong(title: String, artist: String, service: any MusicService) async -> Song? {
        let wantedTitle = fold(title)
        let wantedArtist = fold(artist)
        guard !wantedTitle.isEmpty else { return nil }
        let queries = artist.isEmpty ? [title] : ["\(title) \(artist)", title]
        for query in queries {
            guard let found = try? await service.search(query: query, artistCount: 0, albumCount: 0, songCount: 25) else { continue }
            let songs = found.songs
            if let exact = songs.first(where: { fold($0.title) == wantedTitle && artistMatches($0, wantedArtist) }) {
                return exact
            }
            if let loose = songs.first(where: {
                let candidate = fold($0.title)
                return (candidate.hasPrefix(wantedTitle) || wantedTitle.hasPrefix(candidate)) && artistMatches($0, wantedArtist)
            }) {
                return loose
            }
        }
        return nil
    }

    private static func artistMatches(_ song: Song, _ wanted: String) -> Bool {
        guard !wanted.isEmpty else { return true }
        let candidates = [song.artist, song.albumArtist].compactMap { $0 }.map(fold)
        return candidates.contains { !$0.isEmpty && ($0.contains(wanted) || wanted.contains($0)) }
    }

    /// Lowercased letters and digits only, so punctuation and accents don't matter.
    private static func fold(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }
}
