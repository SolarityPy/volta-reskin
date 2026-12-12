import SwiftUI

/// The look of the full player. Picked in Settings > Appearance > Player design.
enum PlayerDesign: String, CaseIterable, Identifiable {
    case classic
    case square
    case compact
    case vinyl
    case lyrics

    static let storageKey = "playerDesign"
    static let defaultDesign = PlayerDesign.classic

    var id: String { rawValue }

    static var current: PlayerDesign {
        PlayerDesign(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? defaultDesign
    }

    var title: String {
        switch self {
        case .classic: return "Classic"
        case .square: return "Square cover, big type"
        case .compact: return "Compact with queue"
        case .vinyl: return "Vinyl"
        case .lyrics: return "Lyrics first"
        }
    }

    var summary: String {
        switch self {
        case .classic: return "Cover with a margin, title under it. The calm default."
        case .square: return "Cover edge to edge at the top, heavy title."
        case .compact: return "Small cover and title on top, the queue fills the screen."
        case .vinyl: return "The cover is the label of a record that turns while it plays."
        case .lyrics: return "Small cover and title on top, lyrics fill the screen."
        }
    }

    /// The tab the player opens on.
    var openingTab: PlayerTab {
        switch self {
        case .compact: return .queue
        case .lyrics: return .lyrics
        case .classic, .square, .vinyl: return .nowPlaying
        }
    }
}

enum PlayerCoverCorners: String, CaseIterable, Identifiable {
    case square
    case soft
    case round

    static let storageKey = "playerCoverCorners"
    static let defaultCorners = PlayerCoverCorners.square

    var id: String { rawValue }

    var title: String {
        switch self {
        case .square: return "Square"
        case .soft: return "Soft"
        case .round: return "Round"
        }
    }

    var radius: CGFloat {
        switch self {
        case .square: return 0
        case .soft: return 10
        case .round: return 24
        }
    }
}

enum PlayerTextSize: String, CaseIterable, Identifiable {
    case small
    case regular
    case large

    static let storageKey = "playerTextSize"
    static let defaultSize = PlayerTextSize.regular

    var id: String { rawValue }

    var title: String {
        switch self {
        case .small: return "Small"
        case .regular: return "Regular"
        case .large: return "Large"
        }
    }

    var titlePoints: CGFloat {
        switch self {
        case .small: return 24
        case .regular: return 30
        case .large: return 36
        }
    }

    var bylinePoints: CGFloat {
        switch self {
        case .small: return 15
        case .regular: return 17
        case .large: return 19
        }
    }
}

enum PlayerLookSettings {
    static let accentFromCoverKey = "playerAccentFromCover"
    static let thickScrubberKey = "playerThickScrubber"

    /// A colour from the cover that reads on the player background.
    static func accent(from image: UIImage) -> Color? {
        let candidates = ColorExtractor.dominantColors(from: image, maxColors: 3)
        var best: (color: UIColor, saturation: CGFloat)?
        for candidate in candidates {
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard candidate.getHue(&h, saturation: &s, brightness: &b, alpha: &a) else { continue }
            if best == nil || s > (best?.saturation ?? 0) {
                best = (candidate, s)
            }
        }
        guard let best else { return nil }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard best.color.getHue(&h, saturation: &s, brightness: &b, alpha: &a) else { return nil }
        // A grey cover has no colour worth using.
        guard s >= 0.18 else { return nil }
        let light = Theme.themeMode == "light"
        let saturation = min(1, max(0.5, s))
        let brightness: CGFloat = light ? min(0.6, max(0.4, b)) : min(1, max(0.8, b))
        return Color(UIColor(hue: h, saturation: saturation, brightness: brightness, alpha: 1))
    }
}
