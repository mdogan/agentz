import AppKit
import SwiftUI

extension NSAttributedString.Key {
    /// A web or mail link in a note. Kept apart from `.link`, which an
    /// editable text view would follow on a plain click.
    static let noteLink = NSAttributedString.Key("agentz.noteLink")
    static let noteCodeBlock = NSAttributedString.Key("agentz.noteCodeBlock")
}

/// Live Markdown styling for a note, drawn over its plain source. Only
/// attributes change; the characters stay the Markdown the user typed, so
/// saving, undo and export see exactly that text.
///
/// Lines outside `active` look rendered: headings are large, `**bold**`
/// is bold, and the Markdown marks themselves are hidden. Lines that hold
/// the cursor or selection show their marks in a faint color for editing.
enum NoteLiveStyle {
    struct Palette {
        var text: NSColor
        var faint: NSColor
        var accent: NSColor
        static let standard = Palette(text: .textColor, faint: .tertiaryLabelColor, accent: .linkColor)
    }

    static let bodySize: CGFloat = 13
    static let codeSize: CGFloat = 12
    static let headingSizes: [CGFloat] = [22, 18, 16, 14, 13, 13]

    /// The attributes text typed at the cursor gets before it is styled.
    static func baseAttributes(_ palette: Palette) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: palette.text, .paragraphStyle: paragraph()]
    }

    static func apply(to text: NSMutableAttributedString, active: NSRange?, palette: Palette = .standard) {
        let source = text.string as NSString
        let all = NSRange(location: 0, length: source.length)
        text.beginEditing()
        defer { text.endEditing() }
        text.setAttributes(baseAttributes(palette), range: all)
        func styleLine(_ line: NSRange, content: String) {
            let shown = isActive(line, active)
            styleBlock(text, line: line, content: content, shown: shown, palette: palette)
            styleInline(text, line: line, shown: shown, palette: palette)
        }

        var rows: [TableRow] = []
        func flushRows() {
            var index = 0
            while index < rows.count {
                let row = rows[index]
                if index + 1 < rows.count, let alignment = rows[index + 1].alignment,
                   alignment.count == row.cells.count {
                    var end = index + 2
                    while end < rows.count && rows[end].cells.count == alignment.count { end += 1 }
                    styleTable(text, rows: rows[index..<end], alignment: alignment, active: active, palette: palette)
                    index = end
                } else {
                    styleLine(row.line, content: source.substring(with: row.line))
                    index += 1
                }
            }
            rows.removeAll(keepingCapacity: true)
        }
        var fence: String?
        source.enumerateSubstrings(in: all, options: [.byLines, .substringNotRequired]) { _, line, _, _ in
            let content = source.substring(with: line)
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            let opensFence = trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
            if fence == nil, !opensFence, content.contains("|"), let row = TableRow(source, line: line) {
                rows.append(row)
                return
            }
            if !rows.isEmpty { flushRows() }
            if fence != nil || opensFence {
                let mono = NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
                text.addAttributes([.font: mono, .noteCodeBlock: true, .backgroundColor: palette.text.withAlphaComponent(0.06)], range: line)
                if opensFence {
                    text.addAttribute(.foregroundColor, value: palette.faint, range: line)
                    let marker = String(trimmed.prefix(3))
                    if fence == nil { fence = marker } else if fence == marker { fence = nil }
                }
                return
            }
            styleLine(line, content: content)
        }
        flushRows()
    }

    private static func isActive(_ line: NSRange, _ active: NSRange?) -> Bool {
        guard let active else { return false }
        if active.length == 0 {
            return active.location >= line.location && active.location <= NSMaxRange(line)
        }
        return NSIntersectionRange(line, active).length > 0
            || (line.length == 0 && line.location >= active.location && line.location < NSMaxRange(active))
    }

    private static func paragraph(indent: CGFloat = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = 2
        style.headIndent = indent
        return style
    }

    // MARK: Blocks

    private static let heading = regex(#"^(#{1,6})[ \t]+"#)
    private static let task = regex(#"^([ \t]*)([-*+])[ \t]+(\[([ xX])\])[ \t]+"#)
    private static let bullet = regex(#"^([ \t]*)([-*+]|\d{1,9}[.)])[ \t]+"#)
    private static let quote = regex(#"^[ \t]*>[ \t]?"#)
    private static let rule = regex(#"^[ \t]*([-*_])([ \t]*\1){2,}[ \t]*$"#)

    private static func styleBlock(_ text: NSMutableAttributedString, line: NSRange, content: String,
                                   shown: Bool, palette: Palette) {
        let local = NSRange(location: 0, length: (content as NSString).length)
        func shift(_ range: NSRange) -> NSRange { NSRange(location: line.location + range.location, length: range.length) }
        if let match = heading.firstMatch(in: content, range: local) {
            let level = match.range(at: 1).length
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: headingSizes[level - 1], weight: .bold), range: line)
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacingBefore = level <= 2 ? 6 : 3
            style.paragraphSpacing = 2
            text.addAttribute(.paragraphStyle, value: style, range: line)
            mark(text, shift(match.range), shown: shown, palette: palette)
        } else if let match = task.firstMatch(in: content, range: local) {
            let done = (content as NSString).substring(with: match.range(at: 4)) != " "
            hang(text, line: line, prefix: match.range, content: content)
            text.addAttribute(.foregroundColor, value: palette.accent, range: shift(match.range(at: 3)))
            text.addAttribute(.foregroundColor, value: palette.faint, range: shift(match.range(at: 2)))
            if done {
                let rest = NSRange(location: NSMaxRange(match.range), length: local.length - NSMaxRange(match.range))
                text.addAttributes([.foregroundColor: palette.faint, .strikethroughStyle: NSUnderlineStyle.single.rawValue],
                                   range: shift(rest))
            }
        } else if let match = bullet.firstMatch(in: content, range: local) {
            hang(text, line: line, prefix: match.range, content: content)
            text.addAttribute(.foregroundColor, value: palette.accent, range: shift(match.range(at: 2)))
        } else if let match = quote.firstMatch(in: content, range: local) {
            text.addAttribute(.foregroundColor, value: palette.text.withAlphaComponent(0.65), range: line)
            text.addAttribute(.foregroundColor, value: palette.accent.withAlphaComponent(0.6), range: shift(match.range))
            hang(text, line: line, prefix: match.range, content: content)
        } else if rule.firstMatch(in: content, range: local) != nil {
            text.addAttribute(.foregroundColor, value: palette.faint, range: line)
        }
    }

    /// Wrapped lines of a list item or quote start under its text, not under its marker.
    private static func hang(_ text: NSMutableAttributedString, line: NSRange, prefix: NSRange, content: String) {
        let marker = (content as NSString).substring(with: prefix)
        let width = (marker as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: bodySize)]).width
        text.addAttribute(.paragraphStyle, value: paragraph(indent: width), range: line)
    }

    // MARK: Inline

    private static let code = regex(#"(`+)([^`\n]+?)\1"#)
    private static let link = regex(#"\[([^\]\n]+)\]\(([^)\s]+)\)"#)
    private static let bare = regex(#"(?<![(\[<])\b(https?://[^\s<>()\]]+[^\s<>()\].,;:!?'"])"#)
    private static let bold = regex(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#)
    private static let italic = regex(#"(?<![*\w])([*_])(?=[^\s*_])(.+?)(?<=[^\s*_])\1(?![*\w])"#)
    private static let strike = regex(#"(~~)(?=\S)(.+?)(?<=\S)~~"#)

    private static func styleInline(_ text: NSMutableAttributedString, line: NSRange, shown: Bool, palette: Palette) {
        let source = text.string
        var taken: [NSRange] = []
        func free(_ range: NSRange) -> Bool { !taken.contains { NSIntersectionRange($0, range).length > 0 } }

        for match in code.matches(in: source, range: line) {
            let mono = NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
            text.addAttributes([.font: mono, .backgroundColor: palette.text.withAlphaComponent(0.07)], range: match.range(at: 2))
            let open = match.range(at: 1)
            mark(text, open, shown: shown, palette: palette)
            mark(text, NSRange(location: NSMaxRange(match.range) - open.length, length: open.length), shown: shown, palette: palette)
            taken.append(match.range)
        }
        for match in link.matches(in: source, range: line) where free(match.range) {
            let label = match.range(at: 1)
            let target = (source as NSString).substring(with: match.range(at: 2))
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: palette.accent]
            if let url = webURL(target) {
                attributes[.noteLink] = url
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attributes[.toolTip] = "⌘-click to open \(target)"
            }
            text.addAttributes(attributes, range: label)
            mark(text, NSRange(location: match.range.location, length: 1), shown: shown, palette: palette)
            mark(text, NSRange(location: NSMaxRange(label), length: NSMaxRange(match.range) - NSMaxRange(label)),
                 shown: shown, palette: palette)
            taken.append(match.range)
        }
        for match in bare.matches(in: source, range: line) where free(match.range) {
            guard let url = webURL((source as NSString).substring(with: match.range)) else { continue }
            text.addAttributes([.foregroundColor: palette.accent, .noteLink: url, .toolTip: "⌘-click to open",
                                .underlineStyle: NSUnderlineStyle.single.rawValue], range: match.range)
            taken.append(match.range)
        }
        for (pattern, trait) in [(bold, NSFontTraitMask.boldFontMask), (italic, .italicFontMask)] {
            for match in pattern.matches(in: source, range: line) where free(match.range) {
                addTrait(trait, to: text, in: match.range(at: 2))
                wrapMarks(text, match, shown: shown, palette: palette)
            }
        }
        for match in strike.matches(in: source, range: line) where free(match.range) {
            text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: match.range(at: 2))
            wrapMarks(text, match, shown: shown, palette: palette)
        }
    }

    private static func wrapMarks(_ text: NSMutableAttributedString, _ match: NSTextCheckingResult, shown: Bool, palette: Palette) {
        let open = match.range(at: 1)
        mark(text, open, shown: shown, palette: palette)
        mark(text, NSRange(location: NSMaxRange(match.range) - open.length, length: open.length), shown: shown, palette: palette)
    }

    private static func addTrait(_ trait: NSFontTraitMask, to text: NSMutableAttributedString, in range: NSRange) {
        text.enumerateAttribute(.font, in: range) { value, run, _ in
            guard let font = value as? NSFont else { return }
            text.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: trait), range: run)
        }
    }

    /// A Markdown mark: faint while its line is being edited, else hidden.
    private static func mark(_ text: NSMutableAttributedString, _ range: NSRange, shown: Bool, palette: Palette) {
        guard range.length > 0 else { return }
        if shown {
            text.addAttribute(.foregroundColor, value: palette.faint, range: range)
        } else {
            text.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear], range: range)
        }
    }

    static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string), ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    }
}

@MainActor
final class NoteFormatting {
    weak var editor: NoteSourceTextView?
}

struct MarkdownTools: View {
    let formatting: NoteFormatting
    let look: Look

    var body: some View {
        HStack(spacing: 4) {
            markdownTool("Bold", look: look, symbol: "bold") { formatting.editor?.wrapSelection("**", "**") }
            markdownTool("Italic", look: look, symbol: "italic") { formatting.editor?.wrapSelection("*", "*") }
            markdownTool("Link", look: look, symbol: "link") { formatting.editor?.wrapSelection("[", "](https://)") }
            markdownTool("Code", look: look, symbol: "chevron.left.forwardslash.chevron.right") { formatting.editor?.wrapSelection("`", "`") }
            markdownTool("Bulleted List", look: look, symbol: "list.bullet") { formatting.editor?.toggleList(.bullet) }
            markdownTool("Numbered List", look: look, symbol: "list.number") { formatting.editor?.toggleList(.number) }
            markdownTool("Checklist", look: look, symbol: "checklist") { formatting.editor?.toggleList(.task) }
            markdownTool("Insert Table", look: look, symbol: "tablecells") { formatting.editor?.insertTable() }
        }
    }
}

@MainActor
func markdownTool(_ title: String, look: Look, symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(look.secondary)
            .frame(width: 22, height: 22)
    }
    .buttonStyle(GitForkHoverButtonStyle(.icon))
    .instantHelp(title)
    .accessibilityLabel(title)
}

/// Edits the note's Markdown source while showing it styled, see `NoteLiveStyle`.
struct NoteTextEditor: NSViewRepresentable {
    @Binding var text: String
    let formatting: NoteFormatting
    let look: Look
    let readOnly: Bool
    var onFocus: () -> Void = {}
    var onCancel: (() -> Void)?
    var focusOnOpen = false
    var accessibilityLabel = "Markdown note"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NoteSourceTextView.scrollableTextView()
        let editor = scroll.documentView as! NoteSourceTextView
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.textContainerInset = NSSize(width: 14, height: 12)
        editor.delegate = context.coordinator
        editor.setAccessibilityLabel(accessibilityLabel)
        editor.focusOnOpen = focusOnOpen
        scroll.drawsBackground = false
        return scroll
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 300, height: 150))
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let editor = scroll.documentView as! NoteSourceTextView
        editor.onFocus = onFocus
        editor.onCancel = onCancel
        editor.onFocusChange = { [weak coordinator = context.coordinator, weak editor] in
            if let editor { coordinator?.restyle(editor, force: true) }
        }
        formatting.editor = editor
        editor.isEditable = !readOnly
        editor.drawsBackground = false
        editor.insertionPointColor = NSColor(look.text)
        editor.linkTextAttributes = [:]
        let palette = NoteLiveStyle.Palette(text: NSColor(look.text), faint: NSColor(look.faint), accent: NSColor(look.accent))
        let changedLook = context.coordinator.palette.map { !($0.text == palette.text && $0.accent == palette.accent) } ?? true
        context.coordinator.palette = palette
        editor.typingAttributes = NoteLiveStyle.baseAttributes(palette)
        if editor.string != text {
            editor.string = text
            editor.undoManager?.removeAllActions()
            context.coordinator.restyle(editor, force: true)
        } else if changedLook {
            context.coordinator.restyle(editor, force: true)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NoteTextEditor
        var palette: NoteLiveStyle.Palette?
        /// The lines last shown as source, to skip restyling when the
        /// cursor moves within them.
        private var shownLines: NSRange?

        init(_ parent: NoteTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            parent.text = editor.string
            restyle(editor, force: true)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            restyle(editor, force: false)
        }

        func restyle(_ editor: NSTextView, force: Bool) {
            guard let storage = editor.textStorage, let palette, !editor.hasMarkedText() else { return }
            let editing = editor.isEditable && editor.window?.firstResponder === editor
            let selection = editor.selectedRange()
            let lines = editing ? (editor.string as NSString).lineRange(for: selection) : nil
            guard force || lines != shownLines else { return }
            shownLines = lines
            NoteLiveStyle.apply(to: storage, active: editing ? selection : nil, palette: palette)
            editor.typingAttributes = NoteLiveStyle.baseAttributes(palette)
        }
    }
}

final class NoteSourceTextView: NSTextView {
    var onFocus: () -> Void = {}
    var onFocusChange: () -> Void = {}
    var onCancel: (() -> Void)?

    var focusOnOpen = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusOnOpen, window != nil else { return }
        focusOnOpen = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            window?.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus(); DispatchQueue.main.async { [weak self] in self?.onFocusChange() } }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { DispatchQueue.main.async { [weak self] in self?.onFocusChange() } }
        return accepted
    }

    override func cancelOperation(_ sender: Any?) {
        if let onCancel, !hasMarkedText() {
            onCancel()
        } else {
            super.cancelOperation(sender)
        }
    }

    /// ⌘-click opens a link; a plain click places the cursor to edit it.
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let url = link(at: event) {
            NSWorkspace.shared.open(url)
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if event.modifierFlags.contains(.command), link(at: event) != nil {
            NSCursor.pointingHand.set()
        } else {
            super.mouseMoved(with: event)
        }
    }

    private func link(at event: NSEvent) -> URL? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        for i in [index, index - 1] where i >= 0 && i < storage.length {
            if let url = storage.attribute(.noteLink, at: i, effectiveRange: nil) as? URL { return url }
        }
        return nil
    }

    func wrapSelection(_ prefix: String, _ suffix: String) {
        guard isEditable else { return }
        let selection = selectedRange()
        let selected = (string as NSString).substring(with: selection)
        window?.makeFirstResponder(self)
        insertText(prefix + selected + suffix, replacementRange: selection)
        setSelectedRange(NSRange(location: selection.location + (prefix as NSString).length, length: selection.length))
    }

    enum ListKind {
        case bullet, number, task

        func prefix(_ number: Int) -> String {
            switch self {
            case .bullet: return "- "
            case .number: return "\(number). "
            case .task: return "- [ ] "
            }
        }
    }

    private static let listPrefix = try! NSRegularExpression(
        pattern: #"^([ \t]*)(?:([-*+])[ \t]+(\[[ xX]\][ \t]+)?|(\d{1,9})([.)])[ \t]+)"#
    )

    func toggleList(_ kind: ListKind) {
        guard isEditable else { return }
        let source = string as NSString
        let selection = selectedRange()
        var range = source.lineRange(for: selection)
        if range.length > 0, source.character(at: NSMaxRange(range) - 1) == 10 { range.length -= 1 }
        if range.length > 0, source.character(at: NSMaxRange(range) - 1) == 13 { range.length -= 1 }
        let lines = source.substring(with: range).components(separatedBy: "\n").map {
            $0.hasSuffix("\r") ? String($0.dropLast()) : $0
        }
        let items = lines.map { line -> (indent: String, kind: ListKind?, body: String) in
            let ns = line as NSString
            if let match = Self.listPrefix.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let current: ListKind = match.range(at: 4).length > 0 ? .number : match.range(at: 3).length > 0 ? .task : .bullet
                return (ns.substring(with: match.range(at: 1)), current, ns.substring(from: match.range.length))
            }
            let indent = line.prefix { $0 == " " || $0 == "\t" }
            return (String(indent), nil, String(line.dropFirst(indent.count)))
        }
        let remove = items.allSatisfy { $0.kind == kind }
        let replacement = items.enumerated().map { index, item in
            item.indent + (remove ? "" : kind.prefix(index + 1)) + item.body
        }.joined(separator: "\n")
        window?.makeFirstResponder(self)
        insertText(replacement, replacementRange: range)
        if selection.length > 0 {
            setSelectedRange(NSRange(location: range.location, length: (replacement as NSString).length))
        }
    }

    override func insertNewline(_ sender: Any?) {
        let selection = selectedRange()
        let source = string as NSString
        let line = source.lineRange(for: selection)
        guard isEditable, selection.length == 0, !hasMarkedText(),
              let match = Self.listPrefix.firstMatch(in: string, range: line),
              selection.location >= NSMaxRange(match.range),
              textStorage?.attribute(.noteCodeBlock, at: line.location, effectiveRange: nil) == nil else {
            super.insertNewline(sender)
            return
        }
        let rest = NSRange(location: NSMaxRange(match.range), length: NSMaxRange(line) - NSMaxRange(match.range))
        if source.substring(with: rest).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            insertText("", replacementRange: match.range)
            return
        }
        var prefix = source.substring(with: match.range(at: 1))
        if match.range(at: 4).length > 0, let number = Int(source.substring(with: match.range(at: 4))) {
            prefix += "\(number + 1)" + source.substring(with: match.range(at: 5)) + " "
        } else {
            prefix += source.substring(with: match.range(at: 2)) + " "
            if match.range(at: 3).length > 0 { prefix += "[ ] " }
        }
        insertText("\n" + prefix, replacementRange: selection)
    }

    func insertTable() {
        guard isEditable else { return }
        let selection = selectedRange()
        let source = string as NSString
        let line = source.lineRange(for: selection)
        let before = selection.location == line.location ? "" : "\n"
        let after = NSMaxRange(selection) == source.length || source.character(at: NSMaxRange(selection)) == 10 ? "" : "\n"
        window?.makeFirstResponder(self)
        insertText(before + "| Column 1 | Column 2 |\n| --- | --- |\n| A | B |" + after, replacementRange: selection)
        setSelectedRange(NSRange(location: selection.location + before.count + 2, length: 8))
    }
}

private extension NoteLiveStyle {
    static let tablePadding = regex(#"^[ \t]+|[ \t]+$"#)

    struct TableRow {
        let line: NSRange
        let cells: [NSRange]
        let pipes: [Int]
        let alignment: [CGFloat]?

        init?(_ source: NSString, line: NSRange) {
            var pipes: [Int] = []
            var escaped = false
            for i in line.location..<NSMaxRange(line) {
                let character = source.character(at: i)
                if character == 124 && !escaped { pipes.append(i) }
                escaped = character == 92 && !escaped
            }
            guard let first = pipes.first, let last = pipes.last else { return nil }
            func blank(_ start: Int, _ end: Int) -> Bool {
                source.substring(with: NSRange(location: start, length: end - start))
                    .trimmingCharacters(in: .whitespaces).isEmpty
            }
            var boundaries = pipes
            if !blank(line.location, first) { boundaries.insert(line.location - 1, at: 0) }
            if !blank(last + 1, NSMaxRange(line)) { boundaries.append(NSMaxRange(line)) }
            guard boundaries.count >= 2 else { return nil }
            self.line = line
            self.pipes = pipes
            cells = zip(boundaries, boundaries.dropFirst()).map { NSRange(location: $0 + 1, length: $1 - $0 - 1) }
            var fractions: [CGFloat] = []
            for cell in cells {
                let value = source.substring(with: cell).trimmingCharacters(in: .whitespaces)
                guard value.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil else { break }
                fractions.append(value.hasSuffix(":") ? (value.hasPrefix(":") ? 0.5 : 1) : 0)
            }
            alignment = fractions.count == cells.count ? fractions : nil
        }
    }

    /// Keep the pipes in the source and pad the rendered cells with kerning.
    /// Measure after inline styling so hidden marks don't take up column space.
    static func styleTable(_ text: NSMutableAttributedString, rows: ArraySlice<TableRow>,
                           alignment: [CGFloat], active: NSRange?, palette: Palette) {
        var widths = Array(repeating: CGFloat(0), count: alignment.count)
        var sizes: [[CGFloat]] = []
        for (index, row) in rows.enumerated() {
            let shown = isActive(row.line, active)
            if index == 0 {
                text.addAttributes([.font: NSFont.boldSystemFont(ofSize: bodySize),
                                    .backgroundColor: palette.accent.withAlphaComponent(0.09)], range: row.line)
            }
            if index == 1 {
                if shown {
                    text.addAttribute(.foregroundColor, value: palette.faint, range: row.line)
                } else {
                    // Keep the delimiter editable as a thin horizontal rule.
                    text.addAttributes([.font: NSFont.systemFont(ofSize: 3), .foregroundColor: NSColor.clear,
                                        .backgroundColor: palette.text.withAlphaComponent(0.14)], range: row.line)
                    sizes.append([])
                    continue
                }
            }
            for pipe in row.pipes {
                text.addAttributes([.foregroundColor: shown ? palette.accent : palette.faint,
                                    .font: NSFont.systemFont(ofSize: bodySize)], range: NSRange(location: pipe, length: 1))
            }
            sizes.append(row.cells.enumerated().map { column, cell in
                if index != 1 {
                    styleInline(text, line: cell, shown: shown, palette: palette)
                    if !shown {
                        for match in tablePadding.matches(in: text.string, range: cell) {
                            mark(text, match.range, shown: false, palette: palette)
                        }
                    }
                }
                let width = text.attributedSubstring(from: cell).size().width
                widths[column] = max(widths[column], width)
                return width
            })
        }

        let source = text.string as NSString
        for (index, row) in rows.enumerated() {
            if sizes[index].isEmpty {
                let width = widths.reduce(0, +) + CGFloat(widths.count) * 8
                let natural = text.attributedSubstring(from: row.line).size().width
                let spacing = max(0, width - natural) / CGFloat(row.line.length - 1)
                text.addAttribute(.kern, value: spacing, range: row.line)
                continue
            }
            var indent: CGFloat = 0
            func pad(before offset: Int, by amount: CGFloat) {
                guard amount > 0 else { return }
                if offset == row.line.location {
                    indent += amount
                } else {
                    let range = source.rangeOfComposedCharacterSequence(at: offset - 1)
                    let current = text.attribute(.kern, at: range.location, effectiveRange: nil) as? CGFloat ?? 0
                    text.addAttribute(.kern, value: current + amount, range: range)
                }
            }
            for (column, cell) in row.cells.enumerated() {
                let extra = widths[column] - sizes[index][column]
                let left = extra * alignment[column]
                pad(before: cell.location, by: 4 + left)
                if NSMaxRange(cell) < NSMaxRange(row.line) {
                    pad(before: NSMaxRange(cell), by: 4 + extra - left)
                }
            }
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = indent
            style.paragraphSpacing = 3
            text.addAttribute(.paragraphStyle, value: style, range: row.line)
        }
    }
}
