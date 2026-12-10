import AgentzCore
import AppKit
import SwiftUI

/// The window's colors, taken from the terminals' theme so the sidebar and
/// title bar match them.
@MainActor
@Observable
final class Look {
    /// The one the app uses. Made at its first use, once the app runs.
    static let shared = Look()

    private(set) var colors: TerminalColors
    /// Goes up each time the terminal config file is read again, for
    /// views that show what it sets.
    private(set) var configVersion = 0
    /// Every Ghostty theme on disk, for the Theme menu.
    @ObservationIgnored private(set) var themes: [GhosttyTheme] = []
    /// The theme whose colors show: the picked one, or another one the
    /// Theme menu is previewing.
    @ObservationIgnored private var shownTheme: String?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// The session list's font family; nil for the system font.
    private(set) var listFontFamily: String?
    /// The session list's text size, as the size of a session's title.
    /// The rest of its text keeps its size relative to that.
    private(set) var listFontSize: CGFloat
    static let defaultListFontSize: CGFloat = 12.5
    private static let listFontFamilyKey = "sessionListFontFamily"
    private static let listFontSizeKey = "sessionListFontSize"

    init() {
        colors = GhosttyApp.colors(dark: Self.systemIsDark)
        listFontFamily = UserDefaults.standard.string(forKey: Self.listFontFamilyKey)
        let size = UserDefaults.standard.double(forKey: Self.listFontSizeKey)
        listFontSize = size > 0 ? size : Self.defaultListFontSize
        shownTheme = GhosttyApp.pickedTheme
        observation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    private static var systemIsDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func update() {
        let new = GhosttyApp.colors(dark: Self.systemIsDark)
        if new != colors { colors = new }
    }

    /// The name of the picked theme, or nil when it is no longer on disk.
    var selectedTheme: String? {
        let name = GhosttyApp.pickedTheme
        return themes.contains { $0.name == name } ? name : nil
    }

    /// Uses `name`'s colors from now on.
    func selectTheme(_ name: String) {
        GhosttyApp.selectTheme(name)
        shownTheme = name
        update()
    }

    /// Shows `name`'s colors without picking the theme. Nil shows the
    /// wrapper's default ones.
    func previewTheme(_ name: String?) {
        guard name != shownTheme else { return }
        GhosttyApp.showTheme(name)
        shownTheme = name
        update()
    }

    /// Reads the themes on disk again. Sorting them into light and dark
    /// reads every file, so that is only redone when themes were added or
    /// removed.
    func refreshThemes() {
        let dirs = GhosttyApp.themeDirectories
        let names = GhosttyThemes.names(in: dirs)
        if names != themes.map(\.name) { themes = GhosttyThemes.themes(named: names, in: dirs, own: [GhosttyApp.ownThemesDirectory]) }
    }

    /// Reads the terminal config file again and shows what it sets.
    func reloadConfig() {
        GhosttyApp.reloadConfig()
        shownTheme = GhosttyApp.pickedTheme
        update()
        configVersion += 1
    }

    /// Uses `family` in the session list from now on, or the system font
    /// when nil.
    func setListFontFamily(_ family: String?) {
        UserDefaults.standard.set(family, forKey: Self.listFontFamilyKey)
        listFontFamily = family
    }

    /// Sets the session list's title size, within 9 to 24 points, or puts
    /// it back at the default when nil.
    func setListFontSize(_ points: CGFloat?) {
        if let points {
            let size = min(max(points, 9), 24)
            UserDefaults.standard.set(Double(size), forKey: Self.listFontSizeKey)
            listFontSize = size
        } else {
            UserDefaults.standard.removeObject(forKey: Self.listFontSizeKey)
            listFontSize = Self.defaultListFontSize
        }
    }

    /// A session list font: `size` is its size at the default title size,
    /// scaled to the one picked, in the picked family.
    func listFont(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let points = size * listFontSize / Self.defaultListFontSize
        guard let family = listFontFamily,
              let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: Self.fontManagerWeight(weight), size: points)
        else { return .system(size: points, weight: weight) }
        return Font(font as CTFont)
    }

    /// `weight` on NSFontManager's 0 to 15 scale, where 5 is regular.
    private static func fontManagerWeight(_ weight: Font.Weight) -> Int {
        switch weight {
        case .ultraLight, .thin: 2
        case .light: 3
        case .medium: 6
        case .semibold: 8
        case .bold: 9
        case .heavy, .black: 11
        default: 5
        }
    }

    var isDark: Bool { colors.isDark }
    var background: Color { Color(colors.background) }
    /// A little apart from the terminal, toward the text color.
    var sidebar: Color { Color(colors.background.mixed(with: colors.foreground, isDark ? 0.045 : 0.035)) }
    var text: Color { Color(colors.foreground) }
    var secondary: Color { Color(colors.foreground).opacity(0.58) }
    var faint: Color { Color(colors.foreground).opacity(0.3) }
    var hover: Color { Color(colors.foreground).opacity(0.05) }
    var selection: Color { Color(colors.foreground).opacity(0.11) }
    var fieldBackground: Color { Color(colors.foreground).opacity(0.07) }
    var divider: Color { Color(colors.foreground).opacity(0.12) }

    private func ansi(_ i: Int, _ fallback: RGB) -> Color {
        Color(colors.palette[i] ?? fallback)
    }

    var accent: Color { ansi(4, isDark ? RGB(0.47, 0.63, 1) : RGB(0.18, 0.37, 0.84)) }
    var green: Color { ansi(2, isDark ? RGB(0.47, 0.78, 0.55) : RGB(0.1, 0.53, 0.25)) }
    var yellow: Color { ansi(3, isDark ? RGB(0.9, 0.75, 0.24) : RGB(0.65, 0.41, 0)) }
    var red: Color { ansi(1, isDark ? RGB(0.94, 0.4, 0.4) : RGB(0.75, 0.15, 0.15)) }
    var magenta: Color { ansi(5, isDark ? RGB(0.73, 0.52, 0.93) : RGB(0.48, 0.24, 0.62)) }
    var cyan: Color { ansi(6, isDark ? RGB(0.4, 0.78, 0.84) : RGB(0.05, 0.47, 0.53)) }

    func color(for agent: Agent) -> Color {
        switch agent {
        case .claude: Color(isDark ? RGB(0.85, 0.47, 0.34) : RGB(0.75, 0.33, 0.2))
        case .codex: accent
        case .antigravity: cyan
        case .shell: secondary
        case .git: magenta
        }
    }

    /// Makes the window chrome match: its background shows through the
    /// title bar, and its appearance sets light or dark controls.
    func style(_ window: NSWindow) {
        window.backgroundColor = NSColor(colors.background)
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if window.appearance?.name != appearance?.name { window.appearance = appearance }
    }
}

extension Color {
    init(_ c: RGB) {
        self.init(.sRGB, red: c.r, green: c.g, blue: c.b)
    }
}

extension NSColor {
    convenience init(_ c: RGB) {
        self.init(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
    }
}
