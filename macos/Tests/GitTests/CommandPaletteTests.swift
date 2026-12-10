import AgentzCore
import AppKit
import Testing
@testable import agentz

@MainActor
struct CommandPaletteTests {
    @Test
    func collectsNestedAndDynamicMenusWithShortcutsAndAvailability() {
        _ = NSApplication.shared
        let target = PaletteTestTarget()
        let menu = NSMenu()
        let view = NSMenu(title: "View")
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        viewItem.submenu = view
        menu.addItem(viewItem)

        let split = item("Split Right", key: "d", target: target)
        view.addItem(split)
        let hidden = item("Hidden Alias", target: target)
        hidden.isHidden = true
        view.addItem(hidden)
        view.addItem(.separator())
        let palette = NSMenuItem(title: "All Actions…", action: #selector(PaletteTestTarget.palette(_:)), keyEquivalent: "P")
        palette.target = target
        view.addItem(palette)

        let themes = NSMenu(title: "Theme")
        let themesItem = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        themesItem.submenu = themes
        view.addItem(themesItem)
        themes.delegate = target

        let disabled = item("Unavailable", target: target)
        disabled.tag = -1
        view.addItem(disabled)
        // Standard macOS items, and ones AppKit adds itself, have no target
        // or another one.
        view.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let dictation = NSMenuItem(title: "Start Dictation…", action: #selector(PaletteTestTarget.run(_:)), keyEquivalent: "")
        dictation.target = PaletteTestTarget()
        view.addItem(dictation)
        let selector = #selector(PaletteTestTarget.palette(_:))
        let commands = PaletteCommand.collect(from: menu, owner: target, excluding: selector)

        #expect(commands.map(\.title) == ["Split Right", "Sample Theme", "Unavailable"])
        #expect(commands[0].category == "View")
        #expect(commands[0].keys == "⌘D")
        #expect(commands[1].category == "View › Theme")
        #expect(commands[1].keys.isEmpty)
        #expect(commands[1].isOn)
        #expect(!commands[2].isEnabled)
        #expect(commands[0].item === split)

        let withoutThemes = PaletteCommand.collect(from: menu, owner: target, excluding: selector, skipping: [themes])
        #expect(withoutThemes.map(\.title) == ["Split Right", "Unavailable"])
    }

    @Test
    func searchesWordsAndMenuPathsAndRanksTitleBeforeFuzzyMatches() {
        let target = PaletteTestTarget()
        let commands = [
            PaletteCommand(item: item("Switch Branch…", target: target), category: "Git"),
            PaletteCommand(item: item("Split Right", target: target), category: "View"),
            PaletteCommand(item: item("Café", target: target), category: "View › Theme"),
            PaletteCommand(item: item("Git Command Log", target: target), category: "Git"),
        ]
        #expect(PaletteSearch.filter(commands, query: " \n ").map(\.id) == commands.map(\.id))
        #expect(PaletteSearch.filter(commands, query: "  GIT branch ").map(\.title) == ["Switch Branch…"])
        #expect(PaletteSearch.filter(commands, query: "splr").map(\.title) == ["Split Right"])
        #expect(PaletteSearch.filter(commands, query: "theme cafe").map(\.title) == ["Café"])
        #expect(PaletteSearch.filter(commands, query: "git").map(\.title) == ["Git Command Log", "Switch Branch…"])
        #expect(PaletteSearch.filter(commands, query: "nothing matches").isEmpty)
    }

    @Test
    func ranksAnyItemsByTitleThenDetail() {
        let sessions = [("Fix login bug", "api main"), ("Write docs", "website login"), ("Refactor", "api")]
        func titles(_ query: String) -> [String] {
            PaletteSearch.rank(sessions, query: query, title: \.0, detail: \.1).map(\.0)
        }
        #expect(titles("") == ["Fix login bug", "Write docs", "Refactor"])
        #expect(titles("login") == ["Fix login bug", "Write docs"])
        #expect(titles("api ref") == ["Refactor"])
        #expect(titles("wdocs") == ["Write docs"])
    }

    @Test func sessionIndexRefreshesNotesAndKeepsEqualMatchesInOrder() async {
        let index = SessionSearchIndex()
        func item(_ id: String, title: String, note: String, name: String? = nil) -> SwitcherSession {
            let row = Row(key: SessionKey(.claude, id), title: title, sessionName: name, cwd: "/tmp", place: "Project", updated: Date(), order: Date())
            return SwitcherSession(row: row, state: .notRunning, elsewhere: nil, isCurrent: false,
                                   note: SessionNote(id: UUID(), session: id, title: title, folder: "/tmp", text: note, updated: Date()))
        }
        let a = item("a", title: "Café", note: "first")
        let b = item("b", title: "Coffee", note: "second")
        let snapshot = UUID()
        #expect(await index.search([b, a], snapshot: snapshot, query: "").map(\.id) == [b.id, a.id])
        #expect(await index.search([b, a], snapshot: snapshot, query: "proj").map(\.id) == [b.id, a.id])
        #expect(await index.search([b, a], snapshot: snapshot, query: "cafe").map(\.id) == [a.id])
        let edited = item("a", title: "Café", note: "new task")
        #expect(await index.search([b, edited], snapshot: UUID(), query: "task").map(\.id) == [a.id])
        let named = item("a", title: "Café", note: "new task", name: "my-app-3f")
        #expect(await index.search([b, named], snapshot: UUID(), query: "my-app-3f").map(\.id) == [a.id])
        #expect(await index.search([b, edited], snapshot: UUID(), query: "my-app-3f").isEmpty)
    }

    @Test func sessionRowsRefreshLiveNamesWithoutATranscriptChange() {
        let workspace = Workspace(projectDir: "/tmp")
        let claude = Session(agent: .claude, id: "shared-id", title: "Fix the parser", cwd: "/tmp", originator: nil,
                             created: Date(), updated: Date(), inProject: true, branch: nil, pr: nil, limit: nil,
                             turnStarted: nil, action: nil, context: nil, model: nil, modelName: nil, effort: nil)
        var codex = claude
        codex.agent = .codex
        codex.title = "parser-fix"
        codex.titleIsName = true
        var scan = Scan(sessions: [claude, codex], complete: true, shells: [], newSessions: [:], limits: Limits(),
                        worktrees: [], elsewhere: [], claudeNames: [claude.id: "my-app-3f"], leftovers: [])
        workspace.apply(scan, dir: "/tmp")
        workspace.filter = "my-app-3f"
        #expect(workspace.rows.map(\.key) == [claude.key])
        #expect(workspace.row(for: codex.key)?.sessionName == "parser-fix")

        scan.sessions = nil
        scan.claudeNames = [:]
        workspace.apply(scan, dir: "/tmp")
        #expect(workspace.rows.isEmpty)
        #expect(workspace.row(for: claude.key)?.sessionName == nil)
    }

    @Test
    func keepsShortcutModifiersAndMenuSenderAndRevalidatesBeforeRunning() {
        _ = NSApplication.shared
        let target = PaletteTestTarget()
        let menu = NSMenu()
        let commandItem = item("Choose Theme", key: "P", target: target)
        commandItem.keyEquivalentModifierMask = [.command, .option, .control]
        commandItem.tag = 4
        commandItem.representedObject = "Sample Theme"
        menu.addItem(commandItem)
        let command = PaletteCommand(item: commandItem, category: "View › Theme")
        #expect(command.keys == "⌃⌥⇧⌘P")
        #expect(command.perform())
        #expect(target.received === commandItem)
        #expect(target.received?.tag == 4)
        #expect(target.received?.representedObject as? String == "Sample Theme")

        target.received = nil
        target.enabled = false
        #expect(!command.perform())
        #expect(target.received == nil)
    }

    private func item(_ title: String, key: String = "", target: PaletteTestTarget) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(PaletteTestTarget.run(_:)), keyEquivalent: key)
        item.target = target
        return item
    }
}

@MainActor
private final class PaletteTestTarget: NSObject, NSMenuItemValidation, NSMenuDelegate {
    var enabled = true
    var received: NSMenuItem?

    @objc func run(_ sender: NSMenuItem) { received = sender }
    @objc func palette(_: NSMenuItem) {}

    func validateMenuItem(_ item: NSMenuItem) -> Bool { enabled && item.tag != -1 }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let item = NSMenuItem(title: "Sample Theme", action: #selector(run(_:)), keyEquivalent: "")
        item.target = self
        item.state = .on
        menu.addItem(item)
    }
}

