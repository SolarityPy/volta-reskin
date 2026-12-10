import SwiftUI
import UIKit

enum Theme {
    // app theme: "dark" (default), "amoled" (pure black), "light", "system"
    static var themeMode: String { UserDefaults.standard.string(forKey: "themeMode") ?? "dark" }

    static var background: Color {
        switch themeMode {
        case "light":  return Color(red: 0.95, green: 0.95, blue: 0.96)
        case "system": return dynamicColor(light: UIColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 1), dark: UIColor(red: 0.043, green: 0.043, blue: 0.047, alpha: 1))
        case "amoled": return .black
        default:       return Color(red: 0.043, green: 0.043, blue: 0.047) // #0b0b0c
        }
    }

    static var secondaryBackground: Color {
        switch themeMode {
        case "light":  return .white
        case "system": return dynamicColor(light: .white, dark: UIColor(red: 0.086, green: 0.086, blue: 0.090, alpha: 1))
        case "amoled": return Color(red: 0.03, green: 0.03, blue: 0.035)
        default:       return Color(red: 0.086, green: 0.086, blue: 0.090) // #161617
        }
    }

    static var primaryText: Color {
        switch themeMode {
        case "light":  return Color(red: 0.08, green: 0.08, blue: 0.10)
        case "system": return dynamicColor(light: UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1), dark: UIColor(red: 0.957, green: 0.957, blue: 0.949, alpha: 1))
        default:       return Color(red: 0.957, green: 0.957, blue: 0.949) // #f4f4f2
        }
    }

    static var secondaryText: Color {
        switch themeMode {
        case "light":  return Color.black.opacity(0.55)
        case "system": return dynamicColor(light: UIColor.black.withAlphaComponent(0.55), dark: UIColor(red: 0.541, green: 0.541, blue: 0.525, alpha: 1))
        default:       return Color(red: 0.541, green: 0.541, blue: 0.525) // #8a8a86
        }
    }

    // Sleeve greys. Flat fills for rules, bar tracks and played/unplayed marks.

    /// Hairline between rows (#232324 on dark).
    static var line: Color {
        switch themeMode {
        case "light":  return Color.black.opacity(0.10)
        case "system": return dynamicColor(light: UIColor.black.withAlphaComponent(0.10), dark: UIColor(red: 0.137, green: 0.137, blue: 0.141, alpha: 1))
        default:       return Color(red: 0.137, green: 0.137, blue: 0.141)
        }
    }

    /// Unplayed part of a bar or waveform (#3a3a3b on dark).
    static var track: Color {
        switch themeMode {
        case "light":  return Color.black.opacity(0.18)
        case "system": return dynamicColor(light: UIColor.black.withAlphaComponent(0.18), dark: UIColor(red: 0.227, green: 0.227, blue: 0.231, alpha: 1))
        default:       return Color(red: 0.227, green: 0.227, blue: 0.231)
        }
    }

    /// Finished or de-emphasised marks (#5c5c5a on dark).
    static var faint: Color {
        switch themeMode {
        case "light":  return Color.black.opacity(0.35)
        case "system": return dynamicColor(light: UIColor.black.withAlphaComponent(0.35), dark: UIColor(red: 0.361, green: 0.361, blue: 0.353, alpha: 1))
        default:       return Color(red: 0.361, green: 0.361, blue: 0.353)
        }
    }

    static var colorScheme: ColorScheme? {
        switch themeMode {
        case "system": return nil
        case "light": return .light
        default: return .dark
        }
    }

    private static func dynamicColor(light: UIColor, dark: UIColor) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    static let error = Color(red: 0.95, green: 0.26, blue: 0.30)

    static var accent: Color { accentColor(named: currentAccentName) }

    static var currentAccentName: String {
        UserDefaults.standard.string(forKey: "accentColorName") ?? "lime"
    }

    /// Sleeve's default accent (#c6f432).
    static let lime = Color(red: 0.776, green: 0.957, blue: 0.196)

    /// Text and icons drawn on top of a fill in `accent`. Lime and other
    /// bright accents need dark ink; white only reads on the darker presets.
    static var onAccent: Color { ink(on: accent) }

    static func ink(on color: Color) -> Color {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return .white }
        let luma = 0.299 * r + 0.587 * g + 0.114 * b
        return luma > 0.6 ? Color(red: 0.043, green: 0.043, blue: 0.047) : .white
    }

    static let accentNames = ["lime", "purple", "blue", "indigo", "teal", "green", "yellow", "orange", "red", "pink"]

    static func accentColor(named name: String) -> Color {
        if name == "custom" { return customAccentColor }
        switch name {
        case "lime":   return lime
        case "blue":   return Color(red: 0.20, green: 0.52, blue: 0.96)
        case "indigo": return Color(red: 0.35, green: 0.34, blue: 0.84)
        case "teal":   return Color(red: 0.18, green: 0.68, blue: 0.71)
        case "pink":   return Color(red: 0.96, green: 0.28, blue: 0.62)
        case "orange": return Color(red: 0.98, green: 0.55, blue: 0.20)
        case "yellow": return Color(red: 0.98, green: 0.78, blue: 0.18)
        case "red":    return Color(red: 0.94, green: 0.27, blue: 0.27)
        case "green":  return Color(red: 0.20, green: 0.78, blue: 0.45)
        default:       return Color(red: 0.55, green: 0.36, blue: 0.96)
        }
    }

    static var customAccentColor: Color {
        let defaults = UserDefaults.standard
        let r = defaults.object(forKey: "customAccentRed") as? Double ?? 0.55
        let g = defaults.object(forKey: "customAccentGreen") as? Double ?? 0.36
        let b = defaults.object(forKey: "customAccentBlue") as? Double ?? 0.96
        return Color(red: r, green: g, blue: b)
    }

    enum Layout {
        static let screenPadding: CGFloat = 20
        static let sectionSpacing: CGFloat = 30
        static let cardCorner: CGFloat = 0
        static let gridSpacing: CGFloat = 16
    }
}
