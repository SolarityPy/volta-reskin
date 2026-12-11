import SwiftUI
import AVFoundation
import UIKit

/// Sleeve: the Now Playing cover fills the whole screen, like the iOS lock
/// screen's expanded artwork. Order of preference:
/// 1. Apple Music motion artwork for the album (looping video, tall 3:4).
/// 2. The server's own animated cover, if it has one.
/// 3. The static cover, cropped to fill.
/// A dark fade at the bottom keeps the title and controls readable.
struct FullScreenPlayerArtwork: View {
    let album: String?
    let artist: String?
    let stillImage: UIImage?
    let animatedImage: UIImage?
    /// False while the player is on queue or lyrics, so the video stops.
    let isActive: Bool

    @State private var motionURL: URL?

    private var lookupKey: String { (artist ?? "") + "|" + (album ?? "") }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let animatedImage {
                    AnimatedImageView(image: animatedImage)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else if let stillImage {
                    Image(uiImage: stillImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }

                if let motionURL, isActive {
                    MotionArtworkVideoView(url: motionURL)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .transition(.opacity)
                }

                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0), location: 0),
                            .init(color: .black.opacity(0.55), location: 0.45),
                            .init(color: .black.opacity(0.85), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: geo.size.height * 0.62)
                }
                .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: lookupKey) {
            motionURL = nil
            let url = await MotionArtworkService.shared.videoURL(album: album, artist: artist)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.35)) { motionURL = url }
        }
        .accessibilityHidden(true)
    }
}

/// A muted, looping HLS video on an AVPlayerLayer. It stays transparent until
/// the first frame is ready, then fades in over the still cover.
private struct MotionArtworkVideoView: UIViewRepresentable {
    let url: URL

    final class VideoView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

        private(set) var url: URL?
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var readyObservation: NSKeyValueObservation?
        private var foregroundObserver: NSObjectProtocol?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            playerLayer.videoGravity = .resizeAspectFill
            alpha = 0
        }

        required init?(coder: NSCoder) { fatalError() }

        func play(_ newURL: URL) {
            guard newURL != url else { return }
            stop()
            url = newURL
            alpha = 0

            let player = AVQueuePlayer()
            // Video only. Never touch the music's audio or keep the screen on.
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            let item = AVPlayerItem(url: newURL)
            // The lock screen asks for about this much; it keeps data use low.
            item.preferredMaximumResolution = CGSize(width: 1080, height: 1440)
            looper = AVPlayerLooper(player: player, templateItem: item)
            self.player = player
            playerLayer.player = player

            readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async {
                    UIView.animate(withDuration: 0.45) { self?.alpha = 1 }
                }
            }
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak player] _ in
                player?.play()
            }
            player.play()
        }

        func stop() {
            player?.pause()
            readyObservation?.invalidate()
            readyObservation = nil
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
            foregroundObserver = nil
            looper = nil
            player = nil
            playerLayer.player = nil
            url = nil
        }

        deinit {
            player?.pause()
            readyObservation?.invalidate()
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
        }
    }

    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        view.play(url)
        return view
    }

    func updateUIView(_ uiView: VideoView, context: Context) {
        uiView.play(url)
    }

    static func dismantleUIView(_ uiView: VideoView, coordinator: ()) {
        uiView.stop()
    }
}
