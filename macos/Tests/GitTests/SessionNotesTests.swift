import AgentzCore
import AppKit
import SwiftUI
import Testing
@testable import agentz

@MainActor
struct SessionNotesTests {
    private func location() throws -> URL {
        let directory = URL(fileURLWithPath: "/tmp/codex-501/agentz-notes/tests/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("notes", isDirectory: true)
    }

    private func files(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    @Test func roundTripKeepsProvidersSeparateAndMarkdownExact() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SessionNotes(directory: url)
        let claude = try #require(store.create(for: SessionKey(.claude, "same-id"), title: "Review", folder: "/project"))
        let codex = try #require(store.create(for: SessionKey(.codex, "same-id"), title: "Fix", folder: "/project"))
        let markdown = "# Résumé 📝\n\n- [ ] Test sleep\n\n```swift\nlet x = 1\n```\n"
        store.update(claude, text: markdown)
        store.update(codex, text: "Different note")
        #expect(store.flush())
        let restored = SessionNotes(directory: url)
        #expect(restored.note(claude)?.text == markdown)
        #expect(restored.note(codex)?.text == "Different note")
        #expect(restored.notes.count == 2)
        #expect(!restored.isReadOnly)
    }

    @Test func provisionalIDMigrationSurvivesRestartAndKeepsEditorIdentity() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SessionNotes(directory: url)
        let old = SessionKey(.codex, "new-\(UUID())"), real = SessionKey(.codex, "thread-id")
        let id = try #require(store.create(for: old, title: "New session", folder: "/project"))
        store.update(id, text: "Before the first prompt")
        store.rebind(from: old, to: real)
        #expect(store.note(for: old) == nil)
        #expect(store.note(for: real)?.id == id)
        #expect(store.flush())
        let restored = SessionNotes(directory: url)
        #expect(restored.note(for: real)?.text == "Before the first prompt")
        #expect(restored.note(for: real)?.id == id)
    }

    @Test func migrationPreservesAnExistingDestinationNote() throws {
        // Destination first exercises removal shifting the draft's index.
        let store = SessionNotes()
        let old = SessionKey(.codex, "new-draft"), real = SessionKey(.codex, "thread")
        let existing = try #require(store.create(for: real, title: "Known title", folder: "/project"))
        store.update(existing, text: "Existing note")
        let draft = try #require(store.create(for: old, title: "New session", folder: "/project"))
        store.update(draft, text: "Draft note")
        store.rebind(from: old, to: real)
        #expect(store.notes.count == 1)
        #expect(store.note(for: real)?.id == draft)
        #expect(store.note(draft)?.text == "Existing note\n\n---\n\nDraft note")
        #expect(store.note(draft)?.title == "Known title")
    }

    @Test func eachNoteIsAMarkdownFileNamedAfterItsSession() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SessionNotes(directory: url)
        let id = try #require(store.create(for: SessionKey(.claude, "abc"), title: "New: a/b", folder: "/project"))
        store.update(id, text: "# Plan\n\n- one")
        #expect(store.flush())
        let short = id.uuidString.prefix(8).lowercased()
        #expect(files(url) == ["New a b \(short).md"])
        let file = try String(contentsOf: url.appendingPathComponent("New a b \(short).md"), encoding: .utf8)
        #expect(file.hasPrefix("---\nid: \(id.uuidString)\nsession: \"claude:abc\"\ntitle: \"New: a/b\"\nfolder: \"/project\"\n"))
        #expect(file.hasSuffix("---\n\n# Plan\n\n- one"))

        // A new title renames the file; the old one is removed.
        store.refreshMetadata([Session(agent: .claude, id: "abc", title: "Fix parser", cwd: "/project", originator: nil,
                                       created: Date(), updated: Date(), inProject: true, branch: nil, pr: nil,
                                       limit: nil, turnStarted: nil, action: nil, context: nil, model: nil, modelName: nil, effort: nil)])
        #expect(store.flush())
        #expect(files(url) == ["Fix parser \(short).md"])
        #expect(SessionNotes(directory: url).note(id)?.title == "Fix parser")
    }

    @Test func caseOnlyRenameKeepsTheNoteAndAnExternalEdit() throws {
        let dir = try location()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let notes = SessionNotes(directory: dir)
        let key = SessionKey(.codex, "thread")
        let id = try #require(notes.create(for: key, title: "Parser", folder: "/project"))
        notes.update(id, text: "Draft")
        #expect(notes.flush())
        var edited = try #require(notes.note(id))
        let original = dir.appendingPathComponent(NoteFile.name(for: edited))
        edited.text = "Saved in another editor"
        try NoteFile.format(edited).write(to: original, atomically: true, encoding: .utf8)
        notes.refreshMetadata([Session(agent: .codex, id: "thread", title: "parser", cwd: "/project", originator: nil,
                                      created: Date(), updated: Date(), inProject: true, branch: nil, pr: nil,
                                      limit: nil, turnStarted: nil, action: nil, context: nil, model: nil, modelName: nil, effort: nil)])
        #expect(notes.flush())
        let reopened = SessionNotes(directory: dir)
        #expect(reopened.notes.count == 1)
        #expect(reopened.note(id)?.text == edited.text)
        #expect(reopened.note(id)?.title == "parser")
        #expect(files(dir).count == 1)
    }

    @Test func twoEditorsChangingOneBodyKeepBothVersions() throws {
        let dir = try location()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let first = SessionNotes(directory: dir)
        let id = try #require(first.create(for: SessionKey(.claude, "thread"), title: "Fix", folder: "/project"))
        first.update(id, text: "Original")
        #expect(first.flush())
        let second = SessionNotes(directory: dir)
        second.update(id, text: "Second draft")
        first.update(id, text: "First draft")
        #expect(first.flush())
        #expect(second.flush())
        #expect(SessionNotes(directory: dir).note(id)?.text == "Second draft")
        let recovered = dir.appendingPathComponent("Recovered")
        #expect(SessionNotes(directory: recovered).note(id)?.text == "First draft")
        #expect(second.problem?.contains("Recovered") == true)
    }

    @Test func unreadableFilesAreSkippedAndNeverOverwritten() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let broken = url.appendingPathComponent("Broken.md")
        try "no front matter".write(to: broken, atomically: true, encoding: .utf8)
        let store = SessionNotes(directory: url)
        #expect(!store.isReadOnly)
        #expect(store.problem?.contains("Broken.md") == true)
        let id = try #require(store.create(for: SessionKey(.claude, "id"), title: "Note", folder: "/"))
        store.update(id, text: "Works")
        #expect(store.flush())
        #expect(try String(contentsOf: broken, encoding: .utf8) == "no front matter")
        #expect(SessionNotes(directory: url).note(id)?.text == "Works")
    }

    @Test func unreadableFolderMakesNotesReadOnly() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try "not a folder".write(to: url, atomically: true, encoding: .utf8)
        let store = SessionNotes(directory: url)
        #expect(store.isReadOnly)
        #expect(store.problem != nil)
        #expect(store.create(for: SessionKey(.claude, "id"), title: "Note", folder: "/") == nil)
        store.flush()
        #expect(try String(contentsOf: url, encoding: .utf8) == "not a folder")
    }

    @Test func failedWriteKeepsDraftAndCanBeRetried() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SessionNotes(directory: url)
        let id = try #require(store.create(for: SessionKey(.claude, "id"), title: "Note", folder: "/"))
        store.update(id, text: "Do not lose this")
        try "blocks the folder".write(to: url, atomically: true, encoding: .utf8)
        #expect(!store.flush())
        #expect(store.isDirty)
        #expect(store.note(id)?.text == "Do not lose this")
        try FileManager.default.removeItem(at: url)
        #expect(store.flush())
        #expect(!store.isDirty)
        #expect(store.problem == nil)
        #expect(SessionNotes(directory: url).note(id)?.text == "Do not lose this")
    }

    @Test func deletingOneNotePersistsWithoutDeletingAnother() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SessionNotes(directory: url)
        let first = try #require(store.create(for: SessionKey(.claude, "first"), title: "First", folder: "/"))
        let second = try #require(store.create(for: SessionKey(.claude, "second"), title: "Second", folder: "/"))
        store.update(first, text: "Remove")
        store.update(second, text: "Keep")
        #expect(store.flush())
        store.delete(first)
        #expect(store.flush())
        let restored = SessionNotes(directory: url)
        #expect(restored.note(first) == nil)
        #expect(restored.note(second)?.text == "Keep")
        store.delete(second)
        #expect(store.flush())
        #expect(files(url).isEmpty)
    }

    @Test func missingAndFilteredSessionsKeepNotesAndSearchMatchesText() throws {
        let workspace = Workspace(projectDir: "/tmp")
        let session = Session(agent: .claude, id: "session", title: "Fix", cwd: "/tmp", originator: nil,
                              created: Date(), updated: Date(), inProject: true, branch: nil, pr: nil,
                              limit: nil, turnStarted: nil, action: nil, context: nil, model: nil, modelName: nil, effort: nil)
        func scan(_ sessions: [Session]) -> Scan {
            Scan(sessions: sessions, complete: true, shells: [], newSessions: [:], limits: Limits(),
                 worktrees: [], elsewhere: [], leftovers: [])
        }
        workspace.apply(scan([session]), dir: "/tmp")
        let id = try #require(workspace.ensureNote(session.key))
        workspace.notes.update(id, text: "Check reconnect after sleep")
        workspace.filter = "RECONNECT"
        #expect(workspace.rows.map(\.key) == [session.key])
        workspace.filter = "unmatched"
        #expect(workspace.rows.isEmpty)
        #expect(workspace.hasNoteSession(session.key))
        workspace.apply(scan([]), dir: "/tmp")
        #expect(!workspace.hasNoteSession(session.key))
        #expect(workspace.notes.note(id)?.text == "Check reconnect after sleep")
        #expect(workspace.notes.note(id)?.title == "Fix")
        #expect(workspace.notes.note(id)?.matches("sleep") == true)
        #expect(workspace.ensureNote(SessionKey(.shell, "shell")) == nil)
    }

    @Test func emptyDraftStaysEditableButIsNotSaved() throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SessionNotes(directory: url)
        let id = try #require(store.create(for: SessionKey(.claude, "empty"), title: "Empty", folder: "/"))
        store.update(id, text: " \n\t ")
        #expect(store.flush())
        #expect(store.note(id) != nil)
        #expect(SessionNotes(directory: url).notes.isEmpty)
        store.update(id, text: "Kept typing")
        store.finishEditing(id)
        #expect(SessionNotes(directory: url).note(id)?.text == "Kept typing")
        store.update(id, text: "\n ")
        store.finishEditing(id)
        #expect(store.note(id) == nil)
        #expect(SessionNotes(directory: url).notes.isEmpty)
    }

    @Test func finishingEmptyNoteKeepsOtherDraftsAndSavedNotes() throws {
        let store = SessionNotes()
        let empty = try #require(store.create(for: SessionKey(.claude, "empty"), title: "Empty", folder: "/"))
        let draft = try #require(store.create(for: SessionKey(.claude, "draft"), title: "Draft", folder: "/"))
        let saved = try #require(store.create(for: SessionKey(.claude, "saved"), title: "Saved", folder: "/"))
        store.update(saved, text: "Keep this")
        store.finishEditing(empty)
        #expect(store.note(empty) == nil)
        #expect(store.note(draft) != nil)
        #expect(store.note(saved)?.text == "Keep this")
    }
}

@MainActor
struct NoteLiveStyleTests {
    private func styled(_ source: String, active: NSRange? = nil) -> NSMutableAttributedString {
        let text = NSMutableAttributedString(string: source)
        NoteLiveStyle.apply(to: text, active: active)
        return text
    }

    private func font(_ text: NSAttributedString, at word: String) throws -> NSFont {
        try #require(text.attribute(.font, at: (text.string as NSString).range(of: word).location, effectiveRange: nil) as? NSFont)
    }

    private func hidden(_ text: NSAttributedString, at index: Int) -> Bool {
        (text.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize ?? 13 < 1
    }

    @Test func keepsTheSourceAndStylesHeadingsBoldItalicAndCode() throws {
        let source = "# Heading\n\n**Bold** and *italic* and `code`\n\n```swift\nlet x = 1\n```"
        let text = styled(source)
        #expect(text.string == source)
        #expect(try font(text, at: "Heading").pointSize == 22)
        #expect(NSFontManager.shared.traits(of: try font(text, at: "Bold")).contains(.boldFontMask))
        #expect(NSFontManager.shared.traits(of: try font(text, at: "italic")).contains(.italicFontMask))
        #expect(try font(text, at: "code").isFixedPitch)
        #expect(try font(text, at: "let x").isFixedPitch)
        #expect(hidden(text, at: 0))
        #expect(hidden(text, at: (source as NSString).range(of: "**Bold").location))
        #expect(!hidden(text, at: (source as NSString).range(of: "```").location))
    }

    @Test func showsMarksOnlyOnTheLineBeingEdited() {
        let source = "# One\n# Two"
        let text = styled(source, active: NSRange(location: 8, length: 0))
        #expect(hidden(text, at: 0))
        #expect(!hidden(text, at: 6))
    }

    @Test func linksOnlyWebOrMailTargets() {
        let source = "[web](https://example.com) [local](file:///tmp/private) [script](javascript:alert) https://agentz.dev"
        let text = styled(source)
        let ns = source as NSString
        #expect(text.attribute(.noteLink, at: ns.range(of: "web").location, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
        #expect(text.attribute(.noteLink, at: ns.range(of: "local").location, effectiveRange: nil) == nil)
        #expect(text.attribute(.noteLink, at: ns.range(of: "script").location, effectiveRange: nil) == nil)
        #expect(text.attribute(.noteLink, at: ns.range(of: "agentz.dev").location, effectiveRange: nil) as? URL == URL(string: "https://agentz.dev"))
        #expect(text.attribute(.link, at: ns.range(of: "web").location, effectiveRange: nil) == nil)
    }

    @Test func leavesSnakeCaseAndCodeContentsAlone() throws {
        let text = styled("snake_case_name and `**not bold**`")
        #expect(!NSFontManager.shared.traits(of: try font(text, at: "case")).contains(.italicFontMask))
        #expect(!NSFontManager.shared.traits(of: try font(text, at: "not bold")).contains(.boldFontMask))
    }

    @Test func stylesOpenAndCompletedTaskItems() {
        let palette = NoteLiveStyle.Palette(text: .labelColor, faint: .tertiaryLabelColor, accent: .systemBlue)
        let source = "- [ ] Open task\n- [x] Done task"
        let text = NSMutableAttributedString(string: source)
        NoteLiveStyle.apply(to: text, active: nil, palette: palette)
        let ns = source as NSString
        let openBox = ns.range(of: "[ ]")
        let doneBox = ns.range(of: "[x]")
        let doneWord = ns.range(of: "Done")
        let openWord = ns.range(of: "Open")
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == palette.faint)
        for offset in openBox.location..<NSMaxRange(openBox) {
            #expect(text.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor == palette.accent)
        }
        for offset in doneBox.location..<NSMaxRange(doneBox) {
            #expect(text.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor == palette.accent)
        }
        #expect(text.attribute(.strikethroughStyle, at: openWord.location, effectiveRange: nil) == nil)
        #expect(text.attribute(.strikethroughStyle, at: doneWord.location, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue)
    }
}

@MainActor
struct MarkdownEditorTests {
    @Test func tableColumnsAlignWithoutChangingTheSource() throws {
        let editor = NoteSourceTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let source = "| Name | Count |\n| --- | ---: |\n| 🐈 | 2 |\n| **Long name** | 123 |"
        editor.string = source
        let storage = try #require(editor.textStorage)
        NoteLiveStyle.apply(to: storage, active: nil)
        #expect(editor.string == source)
        let layout = try #require(editor.layoutManager)
        let container = try #require(editor.textContainer)
        layout.ensureLayout(for: container)
        func x(_ part: String) -> CGFloat {
            let index = (source as NSString).range(of: part).location
            return layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: index)).x
        }
        #expect(abs(x("| Count") - x("| 2")) < 1.5)
        #expect(abs(x("| 2") - x("| 123")) < 1.5)
        #expect(abs(x("2 |") - x("3 |")) < 1.5)
        let marks = (source as NSString).range(of: "**")
        func markerSize() -> CGFloat {
            (storage.attribute(.font, at: marks.location, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
        }
        #expect(markerSize() < 1)
        NoteLiveStyle.apply(to: storage, active: marks)
        #expect(markerSize() > 1)
    }

    @Test func recognizesUnborderedTablesAndIgnoresCodeAndMismatchedColumns() {
        let source = "A \\| B | C\n--- | ---\nD | E\n\nF | G\n--- | --- | ---\n\n```\nH | I\n--- | ---\n```"
        let text = NSMutableAttributedString(string: source)
        NoteLiveStyle.apply(to: text, active: nil)
        func bold(_ part: String) -> Bool {
            let index = (source as NSString).range(of: part).location
            guard let font = text.attribute(.font, at: index, effectiveRange: nil) as? NSFont else { return false }
            return NSFontManager.shared.traits(of: font).contains(.boldFontMask)
        }
        #expect(bold("A"))
        #expect(!bold("F"))
        #expect(!bold("H"))
    }

    @Test func listToolsToggleSelectedLinesAndPreserveIndentation() {
        let editor = NoteSourceTextView()
        editor.string = "first\n  second\nlast"
        editor.setSelectedRange(NSRange(location: 0, length: 15))
        editor.toggleList(.number)
        #expect(editor.string == "1. first\n  2. second\nlast")
        editor.toggleList(.task)
        #expect(editor.string == "- [ ] first\n  - [ ] second\nlast")
        editor.toggleList(.task)
        #expect(editor.string == "first\n  second\nlast")
    }

    @Test func returnContinuesListsAndExitsAnEmptyItem() {
        for (line, next) in [("  + hello", "  + "), ("9) item", "10) "), ("- [x] done", "- [ ] ")] {
            let editor = NoteSourceTextView()
            editor.string = line
            editor.setSelectedRange(NSRange(location: line.utf16.count, length: 0))
            editor.insertNewline(nil)
            #expect(editor.string == line + "\n" + next)
            editor.insertNewline(nil)
            #expect(editor.string == line + "\n")
        }
    }

    @Test func returnLeavesFencedCodeAlone() throws {
        let editor = NoteSourceTextView()
        editor.string = "```yaml\n- value"
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        let storage = try #require(editor.textStorage)
        NoteLiveStyle.apply(to: storage, active: editor.selectedRange())
        editor.insertNewline(nil)
        #expect(editor.string == "```yaml\n- value\n")
    }

    @Test func insertTableStartsOnItsOwnLineAndSelectsFirstHeader() {
        let editor = NoteSourceTextView()
        editor.string = "Title🙂"
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.insertTable()
        #expect(editor.string.hasPrefix("Title🙂\n| Column 1 |"))
        #expect((editor.string as NSString).substring(with: editor.selectedRange()) == "Column 1")
    }

    @Test func listToolsWorkOnEmptyNoteWithLiveStylingAndCRLF() throws {
        _ = NSApplication.shared
        for kind in [NoteSourceTextView.ListKind.bullet, .number, .task] {
            var bound = ""
            let view = NoteTextEditor(
                text: Binding(get: { bound }, set: { bound = $0 }),
                formatting: NoteFormatting(),
                look: Look.shared,
                readOnly: false
            )
            let coordinator = view.makeCoordinator()
            coordinator.palette = .standard
            let editor = NoteSourceTextView()
            editor.delegate = coordinator
            editor.toggleList(kind)
            #expect(bound == kind.prefix(1))
            let storage = try #require(editor.textStorage)
            NoteLiveStyle.apply(to: storage, active: editor.selectedRange())
            #expect(editor.string == kind.prefix(1))
        }

        let crlf = NoteSourceTextView()
        crlf.string = "first\r\nsecond\r\n"
        crlf.setSelectedRange(NSRange(location: 0, length: 13))
        crlf.toggleList(.bullet)
        #expect(crlf.string == "- first\n- second\r\n")
    }

    @Test func cancelOperationInvokesOnCancel() {
        let editor = NoteSourceTextView()
        var cancelled = false
        editor.onCancel = { cancelled = true }
        editor.cancelOperation(nil)
        #expect(cancelled)
    }

    @Test func resizableSheetSizePersistsAndClamps() {
        let suite = "agentz.test.sheet.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let minSize = CGSize(width: 420, height: 280)
        let defaultSize = CGSize(width: 540, height: 340)

        #expect(ResizableSheetSize.load(storageKey: "k", minSize: minSize, defaultSize: defaultSize, defaults: defaults) == defaultSize)

        // Transient undersized frames must not overwrite saved values.
        ResizableSheetSize.save(CGSize(width: 100, height: 80), storageKey: "k", minSize: minSize, defaults: defaults)
        #expect(ResizableSheetSize.load(storageKey: "k", minSize: minSize, defaultSize: defaultSize, defaults: defaults) == defaultSize)

        let resized = CGSize(width: 720, height: 480)
        ResizableSheetSize.save(resized, storageKey: "k", minSize: minSize, defaults: defaults)
        #expect(ResizableSheetSize.load(storageKey: "k", minSize: minSize, defaultSize: defaultSize, defaults: defaults) == resized)

        // Stored values smaller than minSize are clamped on load.
        defaults.set(200.0, forKey: "kWidth")
        defaults.set(150.0, forKey: "kHeight")
        #expect(ResizableSheetSize.load(storageKey: "k", minSize: minSize, defaultSize: defaultSize, defaults: defaults) == minSize)
    }

    private final class SheetController: ObservableObject {
        @Published var presented = true
    }

    @Test func resizableSheetModifierMakesPresentedSheetResizable() throws {
        _ = NSApplication.shared
        struct Host: View {
            @ObservedObject var controller: SheetController
            @State var text = ""
            @State var formatting = NoteFormatting()
            let key: String
            let defaults: UserDefaults
            var body: some View {
                Color.clear
                    .frame(width: 600, height: 400)
                    .sheet(isPresented: $controller.presented) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Commit")
                            CommitMessageEditor(text: $text, formatting: formatting) {
                                controller.presented = false
                            }
                        }
                        .padding(20)
                        .resizableSheet(
                            minSize: CGSize(width: 420, height: 280),
                            defaultSize: CGSize(width: 540, height: 340),
                            storageKey: key,
                            defaults: defaults
                        )
                        .lookWindowStyle()
                    }
            }
        }

        let suite = "agentz.test.livesheet.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = SheetController()
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        parent.contentViewController = NSHostingController(rootView: Host(controller: controller, key: "sheet", defaults: defaults))
        parent.orderFront(nil)
        defer {
            controller.presented = false
            if let sheet = parent.attachedSheet {
                parent.endSheet(sheet)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            parent.orderOut(nil)
        }

        var sheet: NSWindow?
        for _ in 0..<40 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            if let attached = parent.attachedSheet {
                sheet = attached
                break
            }
        }
        let attachedSheet = try #require(sheet)
        // Give HostingWindowReader's async callback a tick to configure the sheet window.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(attachedSheet.styleMask.contains(.resizable))

        let before = try #require(attachedSheet.contentView?.bounds.size)
        #expect(abs(before.width - 540) < 2)
        #expect(abs(before.height - 340) < 2)

        // Growing works and persists the resized size.
        let larger = NSSize(width: 680, height: 460)
        attachedSheet.setContentSize(larger)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let afterGrow = try #require(attachedSheet.contentView?.bounds.size)
        #expect(abs(afterGrow.width - larger.width) < 2)
        #expect(abs(afterGrow.height - larger.height) < 2)

        let persisted = ResizableSheetSize.load(
            storageKey: "sheet",
            minSize: CGSize(width: 420, height: 280),
            defaultSize: CGSize(width: 540, height: 340),
            defaults: defaults
        )
        #expect(abs(persisted.width - larger.width) < 2)
        // Reopening in a new host restores the resized window height without drift.
        let second = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        second.isReleasedWhenClosed = false
        second.contentViewController = NSHostingController(rootView: Host(controller: SheetController(), key: "sheet", defaults: defaults))
        second.orderFront(nil)
        defer {
            if let sheet = second.attachedSheet {
                second.endSheet(sheet)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            second.orderOut(nil)
        }
        var reopenedSheet: NSWindow?
        for _ in 0..<40 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            if let attached = second.attachedSheet {
                reopenedSheet = attached
                break
            }
        }
        let secondSheet = try #require(reopenedSheet)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let reopenedSize = try #require(secondSheet.contentView?.bounds.size)
        #expect(abs(reopenedSize.width - larger.width) < 2)
        #expect(abs(reopenedSize.height - larger.height) < 2)
    }
}
