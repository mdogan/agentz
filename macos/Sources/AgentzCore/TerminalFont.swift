// The terminals' font beyond its family and size: the regular style, and
// how the text is drawn. Bold and italic faces are left to the config file. Picked in Settings, written as
// Ghostty config lines that win over the config file's.

import Foundation

public struct TerminalFontOptions: Codable, Equatable, Sendable {
    /// Which face of a family to use.
    public enum Style: Codable, Hashable, Sendable {
        /// The one Ghostty finds.
        case automatic
        /// The face the font names so, like "SemiBold".
        case named(String)

        public var isNamed: Bool {
            if case .named = self { true } else { false }
        }
    }

    /// The regular text's face.
    public var regularStyle: Style = .automatic
    /// Makes up bold and italic faces a font does not have.
    public var synthesize = true
    /// Programming ligatures, like => drawn as one arrow.
    public var ligatures = true
    /// Thicker strokes, on macOS only.
    public var thicken = false
    /// Taller or shorter lines, in percent of the font's own line height.
    public var cellHeight = 0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        regularStyle = try c.decodeIfPresent(Style.self, forKey: .regularStyle) ?? .automatic
        synthesize = try c.decodeIfPresent(Bool.self, forKey: .synthesize) ?? true
        ligatures = try c.decodeIfPresent(Bool.self, forKey: .ligatures) ?? true
        thicken = try c.decodeIfPresent(Bool.self, forKey: .thicken) ?? false
        cellHeight = try c.decodeIfPresent(Int.self, forKey: .cellHeight) ?? 0
    }

    /// Ghostty config lines for `family` with these options. Each key is
    /// set or reset, so earlier lines do not show through.
    public func config(family: String) -> String {
        var lines = ["font-family = \"\"", "font-family = \(quoted(family))"]
        // Empty resets the key to Ghostty's default, which is automatic.
        switch regularStyle {
        case .automatic: lines.append("font-style = ")
        case let .named(name): lines.append("font-style = \(quoted(name))")
        }
        lines.append("font-synthetic-style = \(synthesize)")
        lines.append("font-thicken = \(thicken)")
        lines.append("adjust-cell-height = " + (cellHeight == 0 ? "" : "\(cellHeight)%"))
        if !ligatures { lines.append("font-feature = -calt, -liga, -dlig") }
        return lines.joined(separator: "\n")
    }

    private func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "") + "\""
    }

    /// Takes the value of a config line these options set. Returns false
    /// for other keys.
    mutating func take(_ key: String, _ value: String) -> Bool {
        switch key {
        // "false" turns the regular style off, which is not one we pick.
        case "font-style": regularStyle = value.isEmpty || value == "default" || value == "false" ? .automatic : .named(value)
        // Partly off, like "no-bold", counts as on.
        case "font-synthetic-style": synthesize = value != "false"
        case "font-thicken": thicken = value == "true"
        case "adjust-cell-height":
            if value.hasSuffix("%"), let n = Int(value.dropLast().trimmingCharacters(in: .whitespaces)) { cellHeight = n }
        // Only a line that just turns ligatures off; others stay in the file.
        case "font-feature":
            let features = Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            guard !features.isEmpty, features.isSubset(of: ["-calt", "-liga", "-dlig"]) else { return false }
            ligatures = false
        default: return false
        }
        return true
    }
}
