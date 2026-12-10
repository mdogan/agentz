// A Ghostty config made into Agentz's own terminal config. The theme and
// the font options move to Settings, so their lines are commented out; the
// rest stays as it is.

import Foundation

public struct GhosttyImport: Equatable, Sendable {
    /// The config without the lines Settings took over.
    public var text: String
    public var lightTheme: String?
    public var darkTheme: String?
    /// The first family after the last reset (`font-family = ""`).
    public var fontFamily: String?
    public var fontSize: Float?
    /// Bold and italic faces, and how text is drawn.
    public var fontOptions = TerminalFontOptions()

    /// `config` is the text of a Ghostty config file in `directory`, which
    /// relative `config-file` paths are resolved against.
    public init(config: String, directory: String) {
        var lines: [String] = []
        var families: [String] = []
        for line in config.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].hasPrefix("#") else {
                lines.append(line)
                continue
            }
            let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            switch parts[0] {
            case "theme":
                (lightTheme, darkTheme) = Self.themes(value)
            case "font-family":
                if value.isEmpty { families = [] } else { families.append(value) }
            case "font-size":
                fontSize = Float(value).flatMap { $0 > 0 ? $0 : nil } ?? fontSize
            case "config-file":
                lines.append("config-file = " + Self.absolute(value, in: directory))
                continue
            default:
                if !fontOptions.take(parts[0], value) {
                    lines.append(line)
                    continue
                }
            }
            lines.append("# Set in Agentz Settings: " + line.trimmingCharacters(in: .whitespaces))
        }
        fontFamily = families.first
        text = lines.joined(separator: "\n")
    }

    /// The theme for the light or dark appearance, or the other one.
    public func theme(dark: Bool) -> String? {
        dark ? darkTheme ?? lightTheme : lightTheme ?? darkTheme
    }

    /// `Name` for both, or `light:Name,dark:Name`.
    static func themes(_ value: String) -> (light: String?, dark: String?) {
        var light: String?, dark: String?, plain: String?
        for part in value.split(separator: ",") {
            let pieces = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            switch (pieces.count, pieces.first) {
            case (2, "light"): light = pieces[1]
            case (2, "dark"): dark = pieces[1]
            default: plain = part.trimmingCharacters(in: .whitespaces)
            }
        }
        return (light ?? plain, dark ?? plain)
    }

    /// A `config-file` path, `?` first when optional, made absolute.
    static func absolute(_ value: String, in directory: String) -> String {
        let optional = value.hasPrefix("?")
        let path = optional ? String(value.dropFirst()) : value
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return value }
        return (optional ? "?" : "") + directory + "/" + path
    }
}
