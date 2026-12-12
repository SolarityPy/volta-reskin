import AVFoundation
import UIKit

/// Full cover art on the lock screen.
///
/// iOS only shows third-party artwork edge to edge on the lock screen through
/// the iOS 26 animated artwork keys, and the tall 3:4 one is the full-bleed
/// slot. It wants a local video, so for an ordinary cover this builds a short
/// still video: the cover across the full width at the top, running into a
/// soft blur of itself underneath, where the system draws the controls.
/// Older iOS versions keep the normal square artwork (tap it to enlarge).
enum LockScreenCover {
    static let settingKey = "lockScreenFullCover"
    private static let version = 1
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

    /// 3:4 frame: sharp square cover on top, blurred continuation below.
    private static func tallFrame(from image: UIImage) -> UIImage {
        let size = canvas
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true

        // A tiny copy stretched back up is a cheap, smooth blur.
        let tinyFormat = UIGraphicsImageRendererFormat()
        tinyFormat.scale = 1
        tinyFormat.opaque = true
        let tiny = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12), format: tinyFormat).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: 12, height: 12))
        }

        let full = CGRect(origin: .zero, size: size)
        // The blur covers the whole canvas, scaled so it fills the height.
        let blurRect = CGRect(
            x: (size.width - size.height) / 2,
            y: 0,
            width: size.height,
            height: size.height
        )
        let coverRect = CGRect(x: 0, y: 0, width: size.width, height: size.width)
        let fadeHeight: CGFloat = 240
        let steps = 60

        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(full)
            let cg = context.cgContext
            cg.interpolationQuality = .high
            tiny.draw(in: blurRect)
            UIColor.black.withAlphaComponent(0.25).setFill()
            context.fill(full, blendMode: .normal)

            image.draw(in: coverRect)

            // Fade the bottom of the cover into the blur, strip by strip.
            let stripHeight = fadeHeight / CGFloat(steps)
            for step in 0..<steps {
                let alpha = CGFloat(step + 1) / CGFloat(steps)
                let strip = CGRect(
                    x: 0,
                    y: coverRect.maxY - fadeHeight + CGFloat(step) * stripHeight,
                    width: size.width,
                    height: stripHeight + 1
                )
                cg.saveGState()
                cg.clip(to: strip)
                tiny.draw(in: blurRect, blendMode: .normal, alpha: alpha)
                UIColor.black.withAlphaComponent(0.25 * alpha).setFill()
                context.fill(strip, blendMode: .normal)
                cg.restoreGState()
            }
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
