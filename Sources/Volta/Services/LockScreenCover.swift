import AVFoundation
import UIKit

/// Full cover art on the lock screen.
///
/// iOS only shows third-party artwork edge to edge on the lock screen through
/// the iOS 26 animated artwork keys, and the tall 3:4 one is the full-bleed
/// slot. It wants a local video, so for an ordinary cover this builds a short
/// still video: the cover scaled to fill the whole 3:4 frame (the sides of a
/// square cover are cropped, like Apple Music's tall covers). The system
/// adds its own fade under the controls, so nothing is blurred here.
/// Older iOS versions keep the normal square artwork (tap it to enlarge).
enum LockScreenCover {
    static let settingKey = "lockScreenFullCover"
    private static let version = 2
    private static let canvas = CGSize(width: 1080, height: 1440)

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }

    struct Asset {
        let key: String
        let artworkID: String
        let preview: UIImage
        let videoURL: URL
    }

    private static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LockScreenCovers", isDirectory: true)
    }

    /// Builds the tall frame and its video, or reuses the saved video.
    static func asset(for image: UIImage, key: String) async -> Asset? {
        let name = Crypto.md5Hex(key) + "-v\(version)"
        let url = directory.appendingPathComponent(name + ".mov")
        let frame = await Task.detached(priority: .utility) { tallFrame(from: image) }.value
        let artworkID = "cover-\(name)"

        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return Asset(key: key, artworkID: artworkID, preview: frame, videoURL: url)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard await writeStillVideo(frame: frame, to: url) else { return nil }
        prune()
        return Asset(key: key, artworkID: artworkID, preview: frame, videoURL: url)
    }

    /// 3:4 frame filled edge to edge by the cover, centred.
    private static func tallFrame(from image: UIImage) -> UIImage {
        let size = canvas
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let source = image.size
        guard source.width > 0, source.height > 0 else { return image }
        let scale = max(size.width / source.width, size.height / source.height)
        let drawn = CGSize(width: source.width * scale, height: source.height * scale)
        let rect = CGRect(
            x: (size.width - drawn.width) / 2,
            y: (size.height - drawn.height) / 2,
            width: drawn.width,
            height: drawn.height
        )
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.interpolationQuality = .high
            image.draw(in: rect)
        }
    }

    /// Two seconds of the same frame, HEVC, 30 fps.
    private static func writeStillVideo(frame: UIImage, to url: URL) async -> Bool {
        let width = Int(canvas.width)
        let height = Int(canvas.height)
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: 30,
                // A still frame: spend the bits on detail.
                AVVideoAverageBitRateKey: 16_000_000,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        guard let buffer = pixelBuffer(from: frame) else {
            writer.cancelWriting()
            return false
        }
        let frameCount = 60
        for tick in 0..<frameCount {
            var waited = 0
            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 5_000_000)
                waited += 1
                if waited > 2000 {
                    writer.cancelWriting()
                    return false
                }
            }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(tick * 20), timescale: 600))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            AppLogger.shared.log(
                "Lock-screen cover video failed; status=\(writer.status.rawValue); error=\(String(describing: writer.error))",
                category: .artwork,
                level: .warning
            )
            return false
        }
        // The lock screen reads this from another process while locked.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.none], ofItemAtPath: url.path
        )
        return true
    }

    private static func pixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        let width = Int(canvas.width)
        let height = Int(canvas.height)
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, attrs as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else { return nil }
        // Pixel buffer rows run top to bottom; flip so UIKit drawing is upright.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        image.draw(in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        UIGraphicsPopContext()
        return buffer
    }

    /// Keeps the newest 40 videos.
    private static func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ), files.count > 40 else { return }
        let dated = files.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (url, date ?? .distantPast)
        }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(40) {
            try? fm.removeItem(at: url)
        }
    }
}

/// Apple's own tall motion cover for an album, when its public Apple Music
/// page has one. The page lists it as an HLS stream whose variants are byte
/// ranges of a single MP4, so the best variant's file is downloaded whole and
/// handed to the lock screen as a local video.
enum AppleMotionCover {
    static let settingKey = "lockScreenAppleMotionCover"
    static let artworkPrefix = "applemotion-"
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    private static let maxBytes: Int64 = 60_000_000

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }

    private static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppleMotionCovers", isDirectory: true)
    }

    static func asset(for song: Song, key: String) async -> LockScreenCover.Asset? {
        let fm = FileManager.default
        let name = Crypto.md5Hex(key)
        let videoURL = directory.appendingPathComponent(name + ".mp4")
        let previewURL = directory.appendingPathComponent(name + ".jpg")
        let missURL = directory.appendingPathComponent(name + ".none")
        let artworkID = artworkPrefix + name

        if fm.fileExists(atPath: videoURL.path),
           let preview = UIImage(contentsOfFile: previewURL.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: videoURL.path)
            return LockScreenCover.Asset(key: key, artworkID: artworkID, preview: preview, videoURL: videoURL)
        }
        // Looked before and the album had none: ask again after two weeks.
        if let checked = (try? fm.attributesOfItem(atPath: missURL.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(checked) < 14 * 86_400 {
            return nil
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        guard let page = await AppleMusicLinkService.url(for: song),
              page.host?.contains("music.apple.com") == true,
              page.path.contains("/album/") else { return nil }
        guard let html = await text(at: page) else { return nil }
        guard let found = motionTall(in: html) else {
            fm.createFile(atPath: missURL.path, contents: Data())
            AppLogger.shared.log("Apple motion cover: none on the album page; song='\(song.title)'", category: .artwork)
            return nil
        }
        guard let master = await text(at: found.video),
              let variant = bestVariant(in: master, base: found.video),
              let playlist = await text(at: variant),
              let file = singleFile(in: playlist, base: variant) else {
            AppLogger.shared.log("Apple motion cover: stream layout not understood; song='\(song.title)'", category: .artwork, level: .warning)
            return nil
        }
        guard !Task.isCancelled else { return nil }

        var request = URLRequest(url: file)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (downloaded, response) = try? await URLSession.shared.download(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        defer { try? fm.removeItem(at: downloaded) }
        let size = ((try? fm.attributesOfItem(atPath: downloaded.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= maxBytes else { return nil }

        // AVFoundation picks the container by extension.
        let staged = directory.appendingPathComponent(name + "-raw.mp4")
        try? fm.removeItem(at: staged)
        guard (try? fm.moveItem(at: downloaded, to: staged)) != nil else { return nil }
        try? fm.removeItem(at: videoURL)
        if await rewrap(staged, to: videoURL) {
            try? fm.removeItem(at: staged)
        } else {
            // Keep the file as Apple serves it (fragmented MP4).
            try? fm.removeItem(at: videoURL)
            guard (try? fm.moveItem(at: staged, to: videoURL)) != nil else { return nil }
        }

        var preview: UIImage?
        if let previewRemote = found.preview,
           let (data, _) = try? await URLSession.shared.data(from: previewRemote) {
            preview = UIImage(data: data)
            if preview != nil { try? data.write(to: previewURL) }
        }
        if preview == nil, let frame = firstFrame(of: videoURL) {
            preview = frame
            try? frame.jpegData(compressionQuality: 0.92)?.write(to: previewURL)
        }
        guard let preview else {
            try? fm.removeItem(at: videoURL)
            return nil
        }
        // The lock screen reads these from another process while locked.
        for url in [videoURL, previewURL] {
            try? fm.setAttributes([.protectionKey: FileProtectionType.none], ofItemAtPath: url.path)
        }
        prune()
        AppLogger.shared.log(
            "Apple motion cover ready; song='\(song.title)'; bytes=\(size); file=\(videoURL.lastPathComponent)",
            category: .artwork
        )
        return LockScreenCover.Asset(key: key, artworkID: artworkID, preview: preview, videoURL: videoURL)
    }

    private static func text(at url: URL) async -> String? {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The tall motion cover's stream and still frame from the page's data.
    static func motionTall(in html: String) -> (video: URL, preview: URL?)? {
        guard let start = html.range(of: "\"motionDetailTall\":{") else { return nil }
        let window = String(html[start.upperBound...].prefix(3000))
        guard let videoText = firstMatch("\"video\":\"(https:[^\"]+?\\.m3u8[^\"]*)\"", in: window),
              let video = URL(string: videoText.replacingOccurrences(of: "\\u002F", with: "/")) else { return nil }
        var preview: URL?
        if let template = firstMatch("\"url\":\"(https:[^\"]+?)\"", in: window) {
            let filled = template
                .replacingOccurrences(of: "\\u002F", with: "/")
                .replacingOccurrences(of: "{w}", with: "1080")
                .replacingOccurrences(of: "{h}", with: "1440")
                .replacingOccurrences(of: "{f}", with: "jpg")
            preview = URL(string: filled)
        }
        return (video, preview)
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    /// The tallest variant; among those, the highest bitrate.
    static func bestVariant(in master: String, base: URL) -> URL? {
        let lines = master.components(separatedBy: .newlines)
        var best: (height: Int, bandwidth: Int, url: URL)?
        for (index, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") {
            guard let uri = lines[(index + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                  let url = URL(string: uri.trimmingCharacters(in: .whitespaces), relativeTo: base)?.absoluteURL else { continue }
            let height = firstMatch("RESOLUTION=\\d+x(\\d+)", in: line).flatMap { Int($0) } ?? 0
            let bandwidth = firstMatch("[:,]BANDWIDTH=(\\d+)", in: line).flatMap { Int($0) } ?? 0
            if best == nil || (height, bandwidth) > (best!.height, best!.bandwidth) {
                best = (height, bandwidth, url)
            }
        }
        return best?.url
    }

    /// The one media file a byte-range playlist points into, or nil when the
    /// stream is split over several files.
    static func singleFile(in playlist: String, base: URL) -> URL? {
        var names: Set<String> = []
        for raw in playlist.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = firstMatch("URI=\"([^\"]+)\"", in: line) { names.insert(uri) }
            } else if !line.isEmpty, !line.hasPrefix("#") {
                names.insert(line)
            }
        }
        guard names.count == 1, let name = names.first else { return nil }
        return URL(string: name, relativeTo: base)?.absoluteURL
    }

    /// Copies the stream into an ordinary, non-fragmented MP4 without re-encoding.
    private static func rewrap(_ source: URL, to destination: URL) async -> Bool {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return false
        }
        session.outputURL = destination
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await session.export()
        return session.status == .completed
    }

    private static func firstFrame(of url: URL) -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        guard let image = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: image)
    }

    /// Keeps the newest 12 videos (they are 10 to 20 MB each).
    private static func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let videos = files.filter { $0.pathExtension == "mp4" }
        guard videos.count > 12 else { return }
        let dated = videos.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (url, date ?? .distantPast)
        }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(12) {
            try? fm.removeItem(at: url)
            try? fm.removeItem(at: url.deletingPathExtension().appendingPathExtension("jpg"))
        }
    }
}
