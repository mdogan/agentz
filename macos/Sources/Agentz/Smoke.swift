import AgentzCore
import AppKit
import SwiftUI

/// A scripted check of the real app with real Ghostty terminals, started by
/// `make smoke`. It opens shells and stand-ins for coding agents, types commands and
/// checks what agentz sees, then writes PASS or FAIL lines to
/// `AGENTZ_SMOKE_LOG` and quits. It neither restores nor saves tabs.
@MainActor
final class SmokeTest {
    private let workspace: Workspace
    private let window: MainWindowController
    private let quick: QuickTerminal
    private let logPath: String
    private var lines: [String] = []
    private var failed = false
    private var notices: [(key: SessionKey, heading: String, message: String?)] = []

    static var logPath: String? {
        ProcessInfo.processInfo.environment["AGENTZ_SMOKE_LOG"]
    }

    static var notesOnly: Bool {
        logPath != nil && ProcessInfo.processInfo.environment["AGENTZ_SMOKE_NOTES"] == "1"
    }

    private static var tempDirectory: String { "/private/tmp/codex-501/agentz-smoke-\(getpid())" }

    static func prepareAntigravity() {
        guard let logPath, !notesOnly, let exe = Bundle.main.executablePath else { return }
        let dir = tempDirectory + "/antigravity"
        let bin = tempDirectory + "/bin"
        setenv("AGENTZ_SMOKE_AGY_DIR", dir, 1)
        for folder in [bin, dir + "/conversations", dir + "/presence"] {
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let script = """
        #!/bin/sh
        export AGENTZ_SMOKE_LOG=\(shellQuote(logPath))
        export AGENTZ_SMOKE_AGY_DIR=\(shellQuote(dir))
        AGENTZ_SMOKE_EXE=\(shellQuote(exe))
        \(fakeAntigravity)
        """
        FileManager.default.createFile(atPath: bin + "/agy", contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
    }

    init(workspace: Workspace, window: MainWindowController, quick: QuickTerminal, logPath: String) {
        self.workspace = workspace
        self.window = window
        self.quick = quick
        self.logPath = logPath
    }

    /// Stands in for Claude: writes its arguments to `claude-args` next to
    /// its folder, one per line, waits for a line and writes it to
    /// `claude-input`. Terminals keep the environment the first one got, so
    /// a variable set later would not reach it.
    private static let fakeClaude = #"""
    #!/bin/sh
    printf '%s\n' "$@" > "$(dirname "$0")/../claude-args"
    read line
    printf '%s\n' "$line" > "$(dirname "$0")/../claude-input"
    """#

    /// Stands in for Codex: a title spinner while "working", a notification
    /// after the next Enter, and an exit after the one after that.
    private static let fakeCodex = #"""
    #!/bin/sh
    printf '\033]2;\342\240\213 Working\007'
    sleep 1
    printf '\033]2;Codex\007'
    read line
    printf '\033]777;notify;Codex;Done: OK\033\\'
    read line
    exit 0
    """#

    /// Holds the same kind of presence file as `agy` and sends status
    /// payloads through the app's real status-line command.
    private static let fakeAntigravity = #"""
    set -eu
    fixture=$AGENTZ_SMOKE_AGY_DIR
    printf '%s\n' "$@" > "$fixture/launch-args"
    id=smoke-agy-first
    switch_to() {
        id=$1
        exec 3< "$fixture/presence/$id.lock"
    }
    report() {
        printf '{"product":"antigravity","conversation_id":"%s","agent_state":"%s","tool_confirmation_pending":%s,"model":{"id":"smoke-model"},"context_window":{"context_window_size":1000,"used_percentage":20}}\n' "$id" "$1" "$2" |
            "$AGENTZ_SMOKE_EXE" statusline 3<&-
    }
    switch_to "$id"
    report idle false
    while IFS= read -r line; do
        case "$line" in
            '/resume smoke-agy-second') switch_to smoke-agy-second; report idle false ;;
            work|approve) report working false ;;
            confirm) report tool_use true ;;
            done) report idle false ;;
            exit) exit 0 ;;
        esac
    done
    """#

    func run() async {
        let ws = workspace
        let notify = ws.notify
        ws.notify = { [weak self] heading, title, message, key in
            self?.notices.append((key, heading, message))
            notify?(heading, title, message, key)
        }
        let tmp = "/tmp/codex-501/agentz-smoke-\(getpid())"
        let bin = tmp + "/bin"
        try? FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        FileManager.default.createFile(atPath: bin + "/codex", contents: Data(Self.fakeCodex.utf8), attributes: [.posixPermissions: 0o755])
        FileManager.default.createFile(atPath: bin + "/claude", contents: Data(Self.fakeClaude.utf8), attributes: [.posixPermissions: 0o755])
        setenv("PATH", bin + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""), 1)
        let envFile = tmp + "/env"

        if Self.notesOnly {
            workspace.requestScan = nil
            await sessionNotes(in: tmp)
            finish(nil)
            return
        }
        if ProcessInfo.processInfo.environment["AGENTZ_SMOKE_AGY_ONLY"] == "1" {
            await antigravity(in: tmp)
            finish(nil)
            return
        }

        lines.append("info terminal config: \(GhosttyApp.configIssue.map { "not used: \($0)" } ?? "used")")

        // `make smoke` opens this repo.
        check("worktrees of the repo are listed", await wait(10) { ws.currentWorktree != nil }, "\(ws.worktrees.count) worktrees")

        // A shell: its pid, environment, folder and foreground job.
        ws.newSession(.shell, cwd: ws.shownFolder)
        guard let shell = ws.currentTab else { return finish("no tab after newSession") }
        let shellKey = shell.key
        let t = shell.terminal!
        check("shell pid found", await wait(10) { t.pid != nil })
        let name = t.pid.flatMap(processName)
        check("pid is the login shell", name.map { $0.hasSuffix(Launch.shellName) } ?? false, "name=\(name ?? "nil") shell=\(Launch.shellName)")
        check("idle shell has no foreground job", await wait(5) { !t.hasForegroundJob && t.foregroundGroup != nil })

        t.run("printf '%s %s %s' \"$TERM_PROGRAM\" \"$TERM\" \"$CLAUDECODE\" > \(shellQuote(envFile)) && cd \(shellQuote(tmp))")
        check("environment", await wait(5) {
            (try? String(contentsOfFile: envFile, encoding: .utf8)) == "ghostty xterm-ghostty "
        }, (try? String(contentsOfFile: envFile, encoding: .utf8)) ?? "no file")

        check("folder follows cd (OSC 7)", await wait(5) { shell.cwd == tmp || realPath(shell.cwd) == realPath(tmp) }, shell.cwd)

        // Only shells that mark their commands (OSC 133) report their end.
        var finished: (exitCode: Int?, seconds: TimeInterval)?
        let onCommandFinished = t.onCommandFinished
        t.onCommandFinished = { exitCode, seconds in
            finished = (exitCode, seconds)
            onCommandFinished?(exitCode, seconds)
        }
        t.run("sleep 3")
        check("sees the foreground job", await wait(5) { t.hasForegroundJob })
        check("quit counts a shell running a command", ws.quitCounts().commands == 1)
        ws.requestScan?()
        check("shell named after its job", await wait(5) { shell.title == "sleep" }, shell.title)
        check("job ends", await wait(8) { !t.hasForegroundJob })
        _ = await wait(2) { finished != nil }
        lines.append("info command finished: " + (finished.map { "exit \($0.exitCode.map(String.init) ?? "?") after \(elapsed($0.seconds))" } ?? "not reported by \(Launch.shellName)"))
        check("shell name back", await wait(8) { shell.title == Launch.shellName }, shell.title)

        let app = NSApp.delegate as! AppDelegate
        await commandPalette(app)
        await settings(app)

        // ⌘T asks where to start; ⎋ starts nothing.
        let tabCount = ws.tabs.count
        app.newShell(nil)
        check("⌘T asks where to start", await pickerField() != nil)
        if let sheet = window.window?.attachedSheet { press(.escape, in: sheet) }
        check("⎋ closes it", await wait(3) { self.window.window?.attachedSheet == nil })
        check("and starts nothing", ws.tabs.count == tabCount && ws.currentTab === shell)

        // ⇧⌘N picks the idle shell's folder at first, and ↩ starts the agent
        // there, in place of the shell. The temporary folder does not go to
        // the user's recent folders.
        let recents = UserDefaults.standard.stringArray(forKey: "recentFolders")
        app.newCodex(nil)
        check("⇧⌘N asks where to start", await pickerField() != nil)
        if let sheet = window.window?.attachedSheet { press(.return, in: sheet) }
        check("↩ closes it", await wait(3) { self.window.window?.attachedSheet == nil })
        _ = await wait(3) { ws.currentTab?.key.agent == .codex }
        guard let codex = ws.currentTab, codex.key.agent == .codex else { return finish("no codex tab") }
        let codexKey = codex.key
        codex.turns.userInput()
        check("agent replaces the idle shell", !ws.tabs.contains { $0.key == shellKey })
        check("agent starts in the shell's folder", codex.cwd == tmp || realPath(codex.cwd) == realPath(tmp), codex.cwd)
        check("the recent folders stay as they were", UserDefaults.standard.stringArray(forKey: "recentFolders") == recents)
        check("agent busy from its title", await wait(5) { codex.isBusy })
        check("quit counts a working agent", ws.quitCounts().working == 1)

        // Another tab, so the agent is not looked at and may notify.
        ws.newSession(.shell, cwd: tmp)
        guard let other = ws.currentTab, other.key.agent == .shell else { return finish("no second shell") }
        check("notice when the agent is done", await wait(8) { self.notices.contains { $0.key == codexKey && $0.message == nil } })
        check("one notice per turn", notices.filter { $0.key == codexKey }.count == 1)
        codex.turns.userInput()
        codex.terminal!.run("")
        check("agent's own notification text", await wait(5) { self.notices.contains { $0.key == codexKey && $0.message == "Done: OK" } })
        check("the agent wants the user, with what it said", await wait(2) {
            ws.attentionKeys == [codexKey] && ws.waitingMessages[codexKey] == "Done: OK"
        }, "\(ws.attentionKeys) \(ws.waitingMessages)")

        snapshot()

        let state = ws.savedState()
        check("saved state has both tabs", state.tabs.count == 2, "\(state.tabs.count)")
        check("saved active tab", state.active == 1)

        // Going to the session that needs the user shows it, and then it
        // no longer does. The shown agent quits: a shell takes its place.
        ws.showNextAttention()
        check("switch to the agent", ws.current == codexKey)
        check("looking at it ends the attention", await wait(2) { ws.attentionKeys.isEmpty && ws.waitingMessages.isEmpty })
        await sessionSwitcher(back: other.key, then: codexKey)
        ws.split(.right)
        guard let sibling = ws.currentTab, sibling !== codex else { return finish("no pane beside Codex") }
        codex.turns.userInput()
        codex.turns.receive(.notify(title: "Codex", body: "Split done"))
        check("Codex in an unfocused pane sends a notice", await wait(2) {
            self.notices.contains { $0.key == codexKey && $0.message == "Split done" }
        })
        ws.setRatio(0.4)
        ws.tick()
        check("resizing keeps the notice", ws.waitingMessages[codexKey] == "Split done")
        ws.focusPane(0)
        check("focusing Codex clears the notice", await wait(2) { ws.waitingMessages[codexKey] == nil })
        ws.close(sibling.key)
        codex.terminal!.run("")
        check("quit agent is replaced by a shell", await wait(5) {
            ws.currentTab?.key.agent == .shell && ws.currentTab?.placeholder == true && !ws.tabs.contains { $0.key == codexKey }
        })

        // Exiting a shell closes its tab.
        other.terminal!.run("exit")
        check("exited shell tab is removed", await wait(5) { !ws.tabs.contains { $0 === other } })

        // Closing a tab hangs up on its program.
        let placeholderPid = ws.currentTab?.terminal!.pid
        weak let closedView = ws.currentTab?.terminal!.view
        weak let closedTerminal = ws.currentTab?.terminal
        if let key = ws.currentTab?.key { ws.close(key) }
        check("closed tab is removed", ws.tabs.isEmpty, "\(ws.tabs.count) left")
        check("closed terminal is freed", await wait(3) { closedTerminal == nil })
        check("closed terminal view is freed", await wait(3) { closedView == nil })
        check("closed shell's process ends", await wait(5) {
            placeholderPid.map { kill($0, 0) != 0 } ?? false
        }, "pid \(placeholderPid.map(String.init) ?? "nil")")

        await antigravity(in: tmp)

        // Restoring starts saved tabs and hands back the ones it could not.
        let missing = tmp + "/missing"
        let failed = ws.restore(SavedState(tabs: [
            SavedTab(agent: .shell, id: nil, cwd: tmp, title: "restored"),
            SavedTab(agent: .shell, id: nil, cwd: missing, title: "missing"),
        ], active: 0))
        check("restore starts saved tabs", ws.tabs.count == 1 && ws.currentTab?.cwd == tmp)
        check("restore returns tabs it could not open", failed.tabs.map(\.cwd) == [missing])
        if let key = ws.currentTab?.key { ws.close(key) }

        // An agent that quits while the user looks at another tab: the user
        // is told, and its row stays until closed.
        ws.newSession(.shell, cwd: tmp)
        guard let shown = ws.currentTab else { return finish("no shell to look at") }
        ws.newSession(.codex, cwd: tmp)
        guard let quitter = ws.currentTab, quitter.key.agent == .codex else { return finish("no codex tab to quit") }
        let quitKey = quitter.key
        // As a click in the list does; the list follows its selection.
        ws.selection = shown.key
        ws.open(shown.key)
        check("back on the shell", ws.current == shown.key)
        // Past the first seconds, where a quit means it failed to start.
        _ = await wait(3.5) { false }
        quitter.terminal!.run("")
        _ = await wait(0.3) { false }
        quitter.terminal!.run("")
        check("notice when an agent quits while away", await wait(5) {
            self.notices.contains { $0.key == quitKey && $0.message?.hasPrefix("It quit") == true }
        })
        check("quit agent's row stays, marked", ws.quitKeys.contains(quitKey) && ws.attentionKeys == [quitKey]
            && ws.tabs.contains { $0 === quitter })
        ws.cycle(1)
        check("moving around keeps the quit agent's row", ws.quitKeys.contains(quitKey))
        ws.close(quitKey)
        check("closing the quit agent's row removes it", !ws.quitKeys.contains(quitKey) && ws.tabs.count == 1)
        ws.close(shown.key)

        // The open tabs are kept as they change, so they come back after a
        // crash.
        var kept: [SavedState] = []
        ws.keepTabs = { kept.append($0) }
        ws.newSession(.shell, cwd: tmp)
        guard let keptShell = ws.currentTab else { return finish("no shell to keep") }
        check("opening a tab keeps the open tabs", await wait(2) { kept.last?.tabs.count == 1 }, "\(kept.map(\.tabs.count))")
        ws.close(keptShell.key)
        check("closing a tab keeps the open tabs", await wait(2) { kept.last?.tabs.isEmpty == true }, "\(kept.map(\.tabs.count))")
        ws.keepTabs = nil

        // Only an agent session can be bookmarked. The bookmarked sessions
        // show on their own.
        ws.newSession(.shell, cwd: tmp)
        guard let plain = ws.currentTab else { return finish("no shell to bookmark") }
        ws.toggleBookmark(plain.key)
        check("a shell can't be bookmarked", !ws.isBookmarked(plain.key) && ws.bookmarks.bookmarks.isEmpty)
        ws.newSession(.codex, cwd: tmp)
        guard let marked = ws.currentTab, marked.key.agent == .codex else { return finish("no codex tab to bookmark") }
        ws.toggleBookmark(marked.key)
        check("an agent session can be bookmarked", ws.rows.first { $0.key == marked.key }?.bookmarked == true)
        ws.toggleBookmarkedRange()
        check("the bookmarked sessions show only bookmarks", ws.range == .bookmarked && ws.rows.map(\.key) == [marked.key],
              "\(ws.rows.map(\.key))")
        snapshot("bookmarks")
        ws.toggleBookmarkedRange()
        check("back to the range before", ws.range == .today)
        ws.toggleBookmark(marked.key)
        check("a bookmark can be removed", ws.bookmarks.bookmarks.isEmpty)
        ws.close(marked.key)
        ws.close(plain.key)
        check("bookmark tabs close", ws.tabs.isEmpty, "\(ws.tabs.count) left")

        // Rows with a tab can be dragged to another place among them, and
        // the saved tabs keep that order.
        let shells = (0 ..< 3).compactMap { _ -> Tab? in
            ws.newSession(.shell, cwd: tmp)
            return ws.currentTab
        }
        guard shells.count == 3 else { return finish("no shells to move") }
        let (oldest, middle, newest) = (shells[0], shells[1], shells[2])
        check("tab rows start newest first", ws.rows.prefix(3).map(\.key) == [newest.key, middle.key, oldest.key])
        ws.moveRow(oldest.key, to: newest.key)
        check("a row dragged up goes above the row it is dropped on",
              ws.rows.prefix(3).map(\.key) == [oldest.key, newest.key, middle.key], "\(ws.rows.prefix(3).map(\.key))")
        ws.moveRow(oldest.key, to: middle.key)
        check("a row dragged down goes below the row it is dropped on",
              ws.rows.prefix(3).map(\.key) == [newest.key, middle.key, oldest.key], "\(ws.rows.prefix(3).map(\.key))")
        ws.moveRow(newest.key, to: middle.key)
        // Saved oldest first, which `restore` starts in turn.
        check("tabs are saved in the list's order", ws.savedState().tabs.count == 3
            && ws.tabs.sorted { $0.order < $1.order }.map(\.key) == [oldest.key, newest.key, middle.key]
            && ws.rows.prefix(3).map(\.key) == [middle.key, newest.key, oldest.key])
        for tab in shells {
            ws.close(tab.key)
        }

        await sessionWindows(in: tmp)
        await mergeSessionWindows(in: tmp)

        // A split shows two tabs. The new pane gets the focus and a shell in
        // the shown tab's folder.
        ws.newSession(.shell, cwd: tmp)
        guard let left = ws.currentTab else { return finish("no shell to split") }
        ws.split(.right)
        guard let right = ws.currentTab, right !== left else { return finish("no shell in the new pane") }
        let leftView = left.terminal!.view, rightView = right.terminal!.view
        check("split shows both tabs", ws.panes.keys == [left.key, right.key] && ws.panes.focused == 1)
        check("both terminals are visible", !leftView.isHidden && !rightView.isHidden)
        check("panes side by side", leftView.frame.maxX < rightView.frame.minX && leftView.frame.height == rightView.frame.height
            && abs(leftView.frame.width - rightView.frame.width) <= 1, "\(leftView.frame) \(rightView.frame)")
        check("new pane starts in the shown tab's folder", right.cwd == tmp || realPath(right.cwd) == tmp, right.cwd)

        // A click into a terminal works in its pane.
        left.terminal!.focus()
        check("focus follows the terminal", ws.panes.focused == 0 && ws.selection == left.key)

        // The list puts the split's two sessions together and marks them.
        let at = ws.rows.firstIndex { $0.key == left.key }
        check("the list shows the split", at.map { ws.rows.indices.contains($0 + 1) && ws.rows[$0 + 1].key == right.key } ?? false
            && ws.rows[at!].pane?.index == 0 && ws.rows[at!].pane?.count == 2 && ws.rows[at!].pane?.shown == true
            && ws.rows[at!].pane?.place == "left"
            && ws.rows[at!].box == .top && ws.rows[at! + 1].box == .bottom, "\(ws.rows.map(\.key))")

        // A new session opens on its own. The split waits off screen, as it
        // was, divider and all.
        ws.setRatio(0.3)
        ws.newSession(.shell, cwd: tmp)
        guard let third = ws.currentTab, third !== left, third !== right else { return finish("no shell to show on its own") }
        let thirdView = third.terminal!.view
        check("a new session opens on its own", ws.panes == PaneLayout(keys: [third.key])
            && ws.hiddenSplits == [PaneLayout(keys: [left.key, right.key], split: .right, focused: 0, ratio: 0.3)],
            "\(ws.panes) \(ws.hiddenSplits)")
        check("the split's tabs run on, hidden", left.isRunning && right.isRunning && leftView.isHidden && rightView.isHidden
            && thirdView.frame == underHeader(thirdView.superview?.bounds), "\(thirdView.frame)")
        let hiddenPane = ws.rows.first { $0.key == right.key }?.pane
        check("the list marks the hidden split", hiddenPane?.index == 1 && hiddenPane?.shown == false && hiddenPane?.place == "right",
            "\(String(describing: hiddenPane))")

        // Picking one of its sessions brings it back. Picking another hides
        // it again; its panes never change.
        pick(right.key)
        check("picking a split's session brings the split back",
            ws.panes == PaneLayout(keys: [left.key, right.key], split: .right, focused: 1, ratio: 0.3) && ws.hiddenSplits.isEmpty,
            "\(ws.panes)")
        check("as it was", !leftView.isHidden && !rightView.isHidden && thirdView.isHidden
            && leftView.frame.width < rightView.frame.width, "\(leftView.frame) \(rightView.frame)")
        pick(third.key)
        check("picking another session hides it again", ws.panes == PaneLayout(keys: [third.key])
            && ws.hiddenSplits.map(\.keys) == [[left.key, right.key]])
        var intact = true
        for _ in 0 ..< 6 {
            ws.cycle(1)
            let splits = (ws.panes.split != nil ? [ws.panes] : []) + ws.hiddenSplits
            intact = intact && splits.map(\.keys) == [[left.key, right.key]]
        }
        check("cycling leaves the split as it is", intact)

        // Opening the session in the other pane moves there.
        pick(left.key)
        ws.open(right.key)
        check("opening a shown session focuses its pane", ws.panes.focused == 1 && ws.panes.keys == [left.key, right.key])

        // ⇧⌘D splits the focused pane again, as in Ghostty: the right one,
        // into a top and a bottom pane.
        ws.split(.down)
        guard let extra = ws.currentTab, extra !== right, extra !== left else { return finish("no shell in the nested split") }
        let extraView = extra.terminal!.view
        check("a pane splits again", ws.panes.keys == [left.key, right.key, extra.key] && ws.panes.focused == 2
            && ws.panes.split == .right, "\(ws.panes)")
        check("the right pane is cut in two", !extraView.isHidden && leftView.frame.maxX < rightView.frame.minX
            && rightView.frame.minX == extraView.frame.minX && rightView.frame.minY > extraView.frame.maxY
            && leftView.frame.height > rightView.frame.height + extraView.frame.height, "\(leftView.frame) \(rightView.frame) \(extraView.frame)")
        let rowAt = ws.rows.firstIndex { $0.key == left.key }
        check("the list boxes all three", rowAt.map { i in
            ws.rows.count > i + 2 && ws.rows[i ... i + 2].map(\.key) == [left.key, right.key, extra.key]
                && ws.rows[i ... i + 2].map(\.box) == [.top, .middle, .bottom]
        } ?? false, "\(ws.rows.map(\.key))")
        check("and says where each one is", ws.rows.first { $0.key == extra.key }?.pane?.place == "bottom right")
        // Moving between panes by side, and around.
        ws.focusPane(.left)
        let wentLeft = ws.panes.focused == 0
        ws.focusPane(.left)
        let stayed = ws.panes.focused == 0
        ws.focusPane(.right)
        let wentRight = ws.panes.focused == 1
        ws.focusPane(.down)
        let wentDown = ws.panes.focused == 2
        ws.focusNextPane()
        let around = ws.panes.focused == 0
        ws.focusNextPane(-1)
        check("moving between panes", wentLeft && stayed && wentRight && wentDown && around && ws.panes.focused == 2
            && ws.selection == extra.key, "focused=\(ws.panes.focused)")
        ws.focusPane(.up)
        // Even: the left pane is as wide as the two on the right.
        ws.evenPanes()
        check("even panes", abs(leftView.frame.width - rightView.frame.width) <= 1
            && abs(rightView.frame.height - extraView.frame.height) <= 2, "\(leftView.frame) \(rightView.frame) \(extraView.frame)")
        ws.setRatio(0.7, at: [1])
        check("a nested line moves on its own", rightView.frame.height > extraView.frame.height
            && abs(leftView.frame.width - rightView.frame.width) <= 1, "\(rightView.frame) \(extraView.frame)")

        // A second split, while the first waits off screen.
        pick(third.key)
        ws.split(.right)
        guard let fourth = ws.currentTab, fourth !== third else { return finish("no shell in the second split") }
        check("a second split", ws.panes.keys == [third.key, fourth.key]
            && ws.hiddenSplits.map(\.keys) == [[left.key, right.key, extra.key]])
        let nested = ws.hiddenSplits.first
        // Saved with the tabs: the shown split with `fourth` focused, and the
        // hidden one, three panes, with `right` focused.
        let splitState = ws.savedState()
        let savedKeys = { (split: SavedSplit?) in
            split?.panes.map { $0.flatMap { i in ws.tabs.indices.contains(Int(i)) ? ws.tabs[Int(i)].key : nil } }
        }
        check("saved state keeps both splits", splitState.split?.direction == .right && splitState.split?.focused == 1
            && savedKeys(splitState.split) == [third.key, fourth.key] && splitState.active == splitState.split?.panes[1]
            && splitState.hiddenSplits.map(\.direction) == [.right] && splitState.hiddenSplits.first?.focused == 1
            && savedKeys(splitState.hiddenSplits.first) == [left.key, right.key, extra.key]
            && splitState.hiddenSplits.first?.layout.count == 5,
            "\(String(describing: splitState.split)) \(splitState.hiddenSplits) active=\(String(describing: splitState.active))")

        // Unsplitting keeps the focused pane's tab; the other one runs on.
        ws.unsplit()
        check("unsplit keeps the focused tab", ws.panes == PaneLayout(keys: [fourth.key]))
        check("it fills the pane again, under its header", fourth.terminal!.view.frame == underHeader(fourth.terminal!.view.superview?.bounds), "\(fourth.terminal!.view.frame)")
        check("the other tab runs on, hidden", third.isRunning && thirdView.isHidden)
        check("the hidden split stays", ws.hiddenSplits.map(\.keys) == [[left.key, right.key, extra.key]])

        // A shell a split opened, that nobody typed in, goes once it is in
        // no split and the user moves on.
        pick(left.key)
        check("the untouched shell goes when the user moves on", !ws.tabs.contains { $0 === fourth })
        ws.unsplit()
        check("unsplitting drops the split's untouched shells", ws.panes == PaneLayout(keys: [left.key])
            && !ws.tabs.contains { $0 === right || $0 === extra })

        // Closing a pane's tab, or exiting its shell, ends the split.
        ws.split(.right)
        guard let fifth = ws.currentTab, fifth !== left else { return finish("no shell in the third split") }
        ws.close(fifth.key)
        check("closing a pane's tab ends the split", ws.panes == PaneLayout(keys: [left.key]) && !ws.tabs.contains { $0 === fifth })
        ws.split(.down)
        guard let sixth = ws.currentTab, sixth !== left else { return finish("no shell in the fourth split") }
        _ = await wait(5) { sixth.terminal!.pid != nil }
        sixth.terminal!.run("exit")
        check("an exited shell ends the split", await wait(5) { ws.panes == PaneLayout(keys: [left.key]) }, "\(ws.panes.keys)")
        // The same off screen.
        ws.split(.right)
        guard let seventh = ws.currentTab, seventh !== left else { return finish("no shell in the fifth split") }
        pick(third.key)
        ws.close(left.key)
        check("closing a session of a hidden split ends it", ws.hiddenSplits.isEmpty && !ws.tabs.contains { $0 === seventh })
        for tab in ws.tabs {
            ws.close(tab.key)
        }
        check("split tabs close", ws.tabs.isEmpty, "\(ws.tabs.count) left")

        // Restoring brings both splits back, each tab in its pane.
        _ = ws.restore(splitState)
        let restoredKeys = { (split: SavedSplit?) in
            split?.panes.map { $0.flatMap { i in ws.tabs.indices.contains(Int(i)) ? ws.tabs[Int(i)].key : nil } }
        }
        // The nested split, with the lines where they were.
        let restoredNested = ws.hiddenSplits.first.map { $0.root.with(keys: nested?.keys ?? []) == nested?.root } ?? false
        let restoredOK = ws.tabs.count == 5 && ws.panes.split == .right && ws.panes.focused == 1
            && restoredKeys(splitState.split) == ws.panes.keys
            && ws.hiddenSplits.map(\.count) == [3] && ws.hiddenSplits.first?.focused == 1 && restoredNested
            && restoredKeys(splitState.hiddenSplits.first) == ws.hiddenSplits.first?.keys
        check("restore brings both splits back", restoredOK, "\(ws.panes) \(ws.hiddenSplits) of \(ws.tabs.map(\.key))")
        if let first = ws.panes.keys[0].flatMap({ key in ws.tabs.first { $0.key == key } }),
           let second = ws.panes.keys.last?.flatMap({ key in ws.tabs.first { $0.key == key } })
        {
            check("restored panes are laid out", !first.terminal!.view.isHidden && !second.terminal!.view.isHidden
                && first.terminal!.view.frame.maxX < second.terminal!.view.frame.minX,
                "\(first.terminal!.view.frame) \(second.terminal!.view.frame)")
        }
        for tab in ws.tabs {
            ws.close(tab.key)
        }
        // A split whose tabs can't open is not restored.
        _ = ws.restore(SavedState(
            tabs: [SavedTab(agent: .shell, id: nil, cwd: missing, title: "missing")],
            split: SavedSplit(direction: .right, panes: [0, nil], focused: 0)
        ))
        check("no split without its tabs", ws.panes.split == nil && ws.tabs.isEmpty, "\(ws.panes)")

        // A session from the list opens next to the shown one.
        ws.newSession(.shell, cwd: tmp)
        guard let offScreen = ws.currentTab else { return finish("no shell to open in a split") }
        ws.newSession(.shell, cwd: tmp)
        guard let onScreen = ws.currentTab, onScreen !== offScreen else { return finish("no shell to split from") }
        check("the shown session can't split off from itself", !ws.canOpenInSplit(onScreen.key) && ws.canOpenInSplit(offScreen.key))
        ws.openInSplit(offScreen.key, .right)
        check("a session opens in the right pane", ws.panes == PaneLayout(keys: [onScreen.key, offScreen.key], split: .right, focused: 1)
            && ws.selection == offScreen.key, "\(ws.panes)")
        ws.openInSplit(onScreen.key, .down)
        check("the other pane's session trades places", ws.panes == PaneLayout(keys: [offScreen.key, onScreen.key], split: .down, focused: 1),
            "\(ws.panes)")
        ws.unsplit()
        check("unsplit keeps the focused session", ws.panes == PaneLayout(keys: [onScreen.key]), "\(ws.panes)")
        // Out of a hidden split, which ends.
        ws.split(.right)
        guard let untouched = ws.currentTab, untouched !== onScreen else { return finish("no shell in the split to hide") }
        pick(offScreen.key)
        ws.openInSplit(onScreen.key, .down)
        check("a session moves out of a hidden split, which ends",
            ws.panes == PaneLayout(keys: [offScreen.key, onScreen.key], split: .down, focused: 1) && ws.hiddenSplits.isEmpty
                && !ws.tabs.contains { $0 === untouched }, "\(ws.panes) \(ws.hiddenSplits)")
        for tab in ws.tabs {
            ws.close(tab.key)
        }
        if let main = window.window, let frame = main.contentView?.superview, let buttons = window.windowButtons {
            main.layoutIfNeeded()
            check("no title bar accessories", main.titlebarAccessoryViewControllers.isEmpty)
            let header = descendants(of: frame).compactMap { $0 as? PaneHeaderView }.first { !$0.isHidden }
            let top = header.map { $0.convert($0.bounds, to: nil) }
            check("the pane header reaches the window's top", top.map { abs($0.maxY - frame.bounds.height) < 0.5 } ?? false, "\(top.map { "\($0)" } ?? "none")")
            // What a click at the top of the window, in the header, reaches.
            if let header, let top {
                let hit = frame.hitTest(frame.convert(NSPoint(x: top.midX, y: top.maxY - 6), from: nil))
                check("a click at the window's top reaches the pane header", hit.map { $0 === header || $0.isDescendant(of: header) } ?? false,
                      "\(hit.map { String(describing: type(of: $0)) } ?? "nothing")")
            }
            let place = buttons.convert(buttons.bounds, to: nil)
            check("the window's buttons sit at the header's right end", !buttons.isHidden && top.map {
                abs(place.maxX - $0.maxX) < 0.5 && abs(place.maxY - $0.maxY) < 0.5
            } ?? false, "\(place)")
            let mid = frame.convert(NSPoint(x: place.midX, y: place.midY), from: nil)
            let hit = frame.hitTest(mid)
            check("a click reaches the window's buttons", hit.map { $0 === buttons || $0.isDescendant(of: buttons) } ?? false,
                  "\(hit.map { String(describing: type(of: $0)) } ?? "nothing")")
        } else {
            check("the window's buttons exist", false)
        }

        // Dragging a session from the list onto the pane area.
        guard let pane = NSApp.windows.first(where: { $0.isVisible })?.contentView.flatMap(paneContainer)
        else { return finish("no pane area to drag to") }
        ws.newSession(.shell, cwd: tmp)
        guard let dragged = ws.currentTab else { return finish("no shell to drag") }
        ws.newSession(.shell, cwd: tmp)
        guard let target = ws.currentTab, target !== dragged else { return finish("no shell to drag onto") }
        // `x` and `y` are shares of the pane area, from its top left.
        func drag(_ key: SessionKey, _ x: CGFloat, _ y: CGFloat) -> FakeDrag {
            let b = pane.bounds
            return FakeDrag(key, at: pane.convert(NSPoint(x: b.width * x, y: b.height * (1 - y)), to: nil))
        }
        check("the shown session can't be dropped on itself", pane.draggingEntered(drag(target.key, 0.9, 0.5)) == [])
        pane.draggingExited(nil)
        let toLeft = drag(dragged.key, 0.1, 0.5)
        check("near the left edge, the left half lights up", pane.draggingEntered(toLeft) != [] && !pane.highlight.isHidden
            && pane.highlight.frame.maxX < pane.bounds.midX, "\(pane.highlight.frame)")
        check("dropping it there", pane.performDragOperation(toLeft))
        pane.draggingEnded(toLeft)
        check("the session lands on the left", ws.panes == PaneLayout(keys: [dragged.key, target.key], split: .right, focused: 0), "\(ws.panes)")
        check("the highlight goes away", pane.highlight.isHidden)
        ws.unsplit()
        let toBottom = drag(target.key, 0.5, 0.95)
        check("near the bottom edge, the bottom half lights up", pane.draggingEntered(toBottom) != []
            && pane.highlight.frame.maxY < pane.bounds.midY, "\(pane.highlight.frame)")
        _ = pane.performDragOperation(toBottom)
        pane.draggingEnded(toBottom)
        check("the session lands below", ws.panes == PaneLayout(keys: [dragged.key, target.key], split: .down, focused: 1), "\(ws.panes)")
        let onto = drag(dragged.key, 0.5, 0.75)
        check("in a split, the pane under it lights up", pane.draggingEntered(onto) != [] && pane.highlight.frame.maxY < pane.bounds.midY)
        _ = pane.performDragOperation(onto)
        pane.draggingEnded(onto)
        check("dropped on the other pane, they trade places", ws.panes == PaneLayout(keys: [target.key, dragged.key], split: .down, focused: 1),
            "\(ws.panes)")
        // Near the edge of a pane of a split, that pane splits.
        ws.newSession(.shell, cwd: tmp)
        guard let third = ws.currentTab, third !== target, third !== dragged else { return finish("no third shell to drag") }
        pick(target.key)
        let toTopRight = drag(third.key, 0.95, 0.25)
        check("near a pane's edge, half of that pane lights up", pane.draggingEntered(toTopRight) != []
            && pane.highlight.frame.minX > pane.bounds.midX && pane.highlight.frame.minY > pane.bounds.midY, "\(pane.highlight.frame)")
        _ = pane.performDragOperation(toTopRight)
        pane.draggingEnded(toTopRight)
        check("the session splits that pane", ws.panes.keys == [target.key, third.key, dragged.key] && ws.panes.focused == 1
            && ws.panes.split == .down, "\(ws.panes)")
        let fromElsewhere = FakeDrag(dragged.key, at: .zero, source: nil)
        check("drags from other apps are refused", pane.draggingEntered(fromElsewhere) == [])
        pane.draggingExited(nil)
        ws.unsplit()
        for tab in ws.tabs {
            ws.close(tab.key)
        }

        // A click into the other pane works in it, and ends: moving the
        // mouse afterwards does not select text.
        ws.newSession(.shell, cwd: tmp)
        guard let first = ws.currentTab else { return finish("no shell to click") }
        first.terminal!.view.window?.makeFirstResponder(nil)
        click(first.terminal!.view, at: NSPoint(x: 40, y: 40))
        check("a click reaches the only terminal", first.terminal!.isFocused)
        ws.split(.right)
        guard let second = ws.currentTab, second !== first else { return finish("no second pane to click from") }
        _ = await wait(5) { first.terminal!.pid != nil && second.terminal!.pid != nil }
        first.terminal!.run("echo one two three four five six seven eight nine ten")
        second.terminal!.run("echo one two three four five six seven eight nine ten")
        _ = await wait(1) { false }
        let firstView = first.terminal!.view
        click(firstView, at: NSPoint(x: 40, y: firstView.bounds.height - 10))
        _ = await wait(0.5) { false }
        check("a click focuses the other pane", ws.panes.focused == 0 && firstView.window?.firstResponder === firstView,
            "focused=\(ws.panes.focused) responder=\(String(describing: firstView.window?.firstResponder))")
        move(firstView, to: NSPoint(x: 300, y: firstView.bounds.height - 10))
        _ = await wait(0.3) { false }
        check("the click ends with the mouse up", firstView.selectionMenuPoint(at: .zero) == nil)
        move(second.terminal!.view, to: NSPoint(x: 300, y: firstView.bounds.height - 10))
        _ = await wait(0.3) { false }
        check("the pane left behind has no click stuck either", second.terminal!.view.selectionMenuPoint(at: .zero) == nil)
        // A mouse-up that another window got, e.g. another app's that came
        // to the front in the middle of a drag, ends the click here too.
        press(firstView, at: NSPoint(x: 40, y: firstView.bounds.height - 10))
        let held = firstView.isLeftButtonDown
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: firstView.window)
        move(firstView, to: NSPoint(x: 300, y: firstView.bounds.height - 10))
        _ = await wait(0.3) { false }
        check("a mouse-up lost to another window ends the click too",
              held && !firstView.isLeftButtonDown && firstView.selectionMenuPoint(at: .zero) == nil)
        click(second.terminal!.view, at: NSPoint(x: 40, y: firstView.bounds.height - 10))
        _ = await wait(0.5) { false }
        check("a click focuses the first pane again", ws.panes.focused == 1 && firstView.window?.firstResponder === second.terminal!.view)
        // ⌘N starts an agent in place of the split's idle shell. ⌘T opens a
        // shell on its own.
        ws.newSession(.codex, cwd: ws.shownFolder, inPlaceOfShell: true)
        check("an agent takes the idle shell's pane", ws.panes.split == .right && ws.panes.keys[0] == first.key
            && ws.currentTab?.key.agent == .codex && !ws.tabs.contains { $0 === second }, "\(ws.panes)")
        ws.newSession(.shell, cwd: tmp, inPlaceOfShell: true)
        check("a new shell leaves the split as it is", ws.panes.split == nil && ws.hiddenSplits.first?.keys.first == first.key)
        for tab in ws.tabs {
            ws.close(tab.key)
        }

        // Auto-hide: the list leaves the split and slides in over the
        // terminal, which keeps its size. A point stands in for the mouse.
        ws.newSession(.shell, cwd: tmp)
        guard let under = ws.currentTab else { return finish("no shell for auto-hide") }
        let underView = under.terminal!.view
        let overlay = window.overlay
        let narrow = underView.frame.width
        window.setAutoHide(true)
        check("auto-hide gives the terminal the whole window", await wait(2) { underView.frame.width > narrow } && overlay.panel.isHidden,
            "\(narrow) -> \(underView.frame.width)")
        let wide = underView.frame.width
        lines.append("info list width: \(overlay.panel.frame.width), terminal \(narrow) -> \(wide)")
        // The window's close, minimize and zoom buttons now lie over the
        // pane header, which starts its text after them.
        if let zoom = window.window?.standardWindowButton(.zoomButton) {
            let controls = zoom.convert(zoom.bounds, to: nil)
            check("the header leaves room for the window's controls", await wait(2) {
                PaneChrome.shared.leading[0] >= controls.maxX
            }, "\(PaneChrome.shared.leading[0]) < \(controls.maxX)")
            snapshot("auto-hide")
        }
        window.focusSidebar(.list)
        check("⌘L shows the list over the terminal", overlay.isShown && overlay.held && !overlay.panel.isHidden && underView.frame.width == wide)
        check("the list gets the keyboard", await wait(2) { overlay.hasFocus })
        window.focusTerminal()
        check("going to the terminal hides it", !overlay.isShown && under.terminal!.isFocused)
        check("it slides away", await wait(1) { overlay.panel.isHidden })
        let mouse = overlay.mouseLocation
        var pointer = NSPoint(x: 2, y: 200)
        overlay.mouseLocation = { pointer }
        overlay.edgeEntered()
        check("resting the mouse at the left edge shows it", await wait(1) { overlay.isShown } && !overlay.held)
        pointer = NSPoint(x: overlay.panel.frame.width + 100, y: 200)
        check("moving the mouse off it hides it", await wait(2) { !overlay.isShown })
        pointer = NSPoint(x: 2, y: 200)
        overlay.edgeEntered()
        _ = await wait(1) { overlay.isShown }
        window.sidebarFocus.request(.filter)
        check("its filter can be typed in", await wait(2) { overlay.editingFilter })
        pointer = NSPoint(x: overlay.panel.frame.width + 100, y: 200)
        check("typing in the filter holds it", await wait(1.5) { overlay.held } && overlay.isShown)
        click(underView, at: NSPoint(x: underView.bounds.width - 40, y: 40))
        check("a click outside hides it", !overlay.isShown && under.terminal!.isFocused)
        overlay.mouseLocation = mouse
        window.setAutoHide(false)
        check("off again, the list is back in the split", await wait(2) { abs(underView.frame.width - narrow) <= 1 }
            && overlay.panel.superview == nil, "\(narrow) -> \(underView.frame.width)")
        check("beside the list, the header needs no room for them", await wait(2) { PaneChrome.shared.leading[0] == 8 },
              "\(PaneChrome.shared.leading[0])")

        for tab in ws.tabs {
            ws.close(tab.key)
        }

        await awayAndLater(tmp)
        await leftRunning(tmp)
        await continueAtReset(tmp)
        await sleepWhileWorking(tmp)
        await runningElsewhere(tmp)
        await wheelWithoutClick(tmp)
        await find(tmp)
        await selectAndCopyAll(tmp)
        await fontSize(tmp)
        await quickTerminal(tmp)
        await gitChanges(tmp)
        await gitTab(tmp)
        await gitSwitchWithAgent(tmp)
        finish(nil)
    }

    /// Drives busy/idle signals through real terminals and the workspace:
    /// hidden and filtered agents still count, ordinary shells do not.
    private func sleepWhileWorking(_ tmp: String) async {
        let ws = workspace
        let oldElsewhere = ws.elsewhere
        // Ignore real agents outside this smoke run for these checks.
        func applyElsewhere(_ elsewhere: [RunningElsewhere]) {
            ws.apply(Scan(sessions: nil, complete: true, shells: [], newSessions: [:], limits: ws.limits,
                          worktrees: ws.worktrees, elsewhere: elsewhere, leftovers: []), dir: tmp)
        }
        applyElsewhere([])
        defer {
            applyElsewhere(Array(oldElsewhere.values))
            ws.filter = ""
            for tab in ws.tabs { ws.close(tab.key) }
        }
        ws.newSession(.shell, cwd: tmp)
        guard let shell = ws.currentTab else { return check("shell for sleep checks", false) }
        shell.turns.receive(.progress(true))
        ws.tick()
        check("shell progress does not block sleep", !ws.sleepBlocker.isBlocking)
        shell.linked = SessionKey(.claude, "sleep-linked")
        ws.tick()
        check("an agent linked to a shell blocks sleep", ws.sleepBlocker.isBlocking)
        shell.linked = nil
        ws.tick()

        ws.start(.claude, resume: nil, cwd: tmp, title: "Sleep check 1")
        guard let first = ws.currentTab else { return check("first agent for sleep checks", false) }
        first.turns.receive(.progress(true))
        ws.tick()
        check("a working agent blocks sleep", ws.sleepBlocker.isBlocking)
        ws.start(.claude, resume: nil, cwd: tmp, title: "Sleep check 2")
        guard let second = ws.currentTab else { return check("second agent for sleep checks", false) }
        second.turns.receive(.progress(true))
        ws.tick()
        first.turns.receive(.progress(false))
        ws.tick()
        check("one idle agent does not release another's sleep blocker", ws.sleepBlocker.isBlocking)
        ws.open(shell.key)
        ws.filter = "no session matches this sleep check"
        ws.tick()
        check("an agent off screen and filtered out still blocks sleep", ws.rows.isEmpty && ws.sleepBlocker.isBlocking)
        second.turns.receive(.progress(false))
        ws.tick()
        check("all agents idle releases the sleep blocker", !ws.sleepBlocker.isBlocking)
        second.turns.receive(.progress(true))
        ws.tick()
        ws.close(second.key)
        check("closing the last working agent releases the sleep blocker", !ws.sleepBlocker.isBlocking)

        first.turns.receive(.progress(true))
        ws.tick()
        check("another turn blocks sleep again", ws.sleepBlocker.isBlocking)
        first.terminal!.run("")
        check("an agent exiting releases the sleep blocker", await wait(5) {
            applyElsewhere([])
            return !first.isRunning && !ws.sleepBlocker.isBlocking
        })
        applyElsewhere([RunningElsewhere(id: "sleep-elsewhere", busy: true, app: nil)])
        check("a working agent in another app blocks sleep", ws.sleepBlocker.isBlocking)
        applyElsewhere([RunningElsewhere(id: "sleep-elsewhere", busy: false, app: nil)])
        check("an idle agent in another app releases the sleep blocker", !ws.sleepBlocker.isBlocking)
        applyElsewhere([RunningElsewhere(id: "sleep-elsewhere", busy: true, app: nil)])
        applyElsewhere([])
        check("an outside agent exiting releases the sleep blocker", !ws.sleepBlocker.isBlocking)
    }

    /// Away from the Mac, an agent in front of the user still tells them
    /// it is done; looking at it ends that. A session put off for later
    /// does not count until then, and then comes back with a reminder.
    private func awayAndLater(_ tmp: String) async {
        let ws = workspace
        var seen: [SessionKey] = []
        let onSeen = ws.onSeen
        ws.onSeen = { key in
            seen.append(key)
            onSeen?(key)
        }
        // Not the window's real state: the user may use another app while
        // this runs.
        let present = ws.isUserPresent
        var away = true
        ws.isUserPresent = { !away }
        defer {
            ws.isUserPresent = present
            ws.onSeen = onSeen
        }

        ws.newSession(.codex, cwd: tmp)
        guard let codex = ws.currentTab, codex.key.agent == .codex else { return check("start an agent to be away from", false) }
        let key = codex.key
        codex.turns.userInput()
        check("away, the agent in front still says it is done", await wait(8) {
            self.notices.contains { $0.key == key } && ws.attentionKeys == [key]
        }, "\(ws.attentionKeys)")
        check("away, it is not seen", !seen.contains(key))
        away = false
        check("back, looking at it ends that", await wait(2) { ws.attentionKeys.isEmpty && seen.contains(key) })

        away = true
        codex.turns.userInput()
        codex.terminal!.run("")
        check("it wants the user again", await wait(5) { ws.attentionKeys == [key] && ws.waitingMessages[key] == "Done: OK" })
        let before = notices.count
        ws.snooze(key, until: Date().addingTimeInterval(1.5))
        check("put off, it does not count", ws.attentionKeys.isEmpty && ws.snoozed[key] != nil && ws.wantsUser(key))
        check("then it is back, with a reminder", await wait(4) {
            ws.attentionKeys == [key] && ws.snoozed.isEmpty
                && self.notices.dropFirst(before).contains { $0.key == key && $0.heading.hasPrefix("Reminder") && $0.message == "Done: OK" }
        }, "\(ws.attentionKeys) \(notices.dropFirst(before).map(\.heading))")
        ws.snooze(key, until: Date().addingTimeInterval(60))
        away = false
        check("looking at it ends the snooze too", await wait(2) { ws.snoozed.isEmpty && ws.attentionKeys.isEmpty })

        // Any session can get a reminder, not only one that wants the user.
        away = true
        let beforeReminder = notices.count
        ws.remind(key, at: Date().addingTimeInterval(1.5))
        check("a reminder waits until its time", ws.attentionKeys.isEmpty && ws.reminders[key] != nil)
        check("then the session wants the user, with a notification", await wait(4) {
            ws.attentionKeys == [key] && ws.remindedKeys == [key] && ws.reminders.isEmpty
                && self.notices.dropFirst(beforeReminder).contains { $0.key == key && $0.heading == "Reminder" }
        }, "\(ws.attentionKeys) \(notices.dropFirst(beforeReminder).map(\.heading))")
        away = false
        check("looking at it ends the reminder", await wait(2) { ws.remindedKeys.isEmpty && ws.attentionKeys.isEmpty })
        ws.remind(key, at: Date().addingTimeInterval(60))
        ws.cancelReminder(key)
        check("a cancelled reminder is gone", ws.reminders.isEmpty)
        ws.newSession(.shell, cwd: tmp)
        if let shell = ws.currentTab, shell.key.agent == .shell {
            ws.remind(shell.key, at: Date().addingTimeInterval(60))
            ws.close(shell.key)
            check("a shell's reminder ends with the shell", ws.reminders[shell.key] == nil)
        } else {
            check("start a shell to remind of", false)
        }
        // Not in its first seconds, where quitting means it failed to start.
        _ = await wait(max(3.5 - Date().timeIntervalSince(codex.spawnedAt), 0)) { false }
        codex.terminal!.run("")
        _ = await wait(5) { !codex.isRunning }
        for tab in ws.tabs {
            ws.close(tab.key)
        }
    }

    /// A program started in the background in a session's folder, that
    /// runs on after the shell that started it ended, is found and can be
    /// stopped.
    private func leftRunning(_ tmp: String) async {
        let ws = workspace
        let dir = tmp + "/left"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        ws.newSession(.shell, cwd: dir)
        guard let shell = ws.currentTab else { return check("start a shell to leave something running", false) }
        _ = await wait(5) { shell.terminal!.pid != nil }
        shell.terminal!.run("sh -c 'sleep 301 >/dev/null 2>&1 &'")
        check("what was left running is found, for the session in its folder", await wait(12) {
            ws.leftovers[shell.key]?.contains { $0.command == "sleep 301" && $0.processes == 1 } == true
        }, "\(ws.leftovers)")
        let found = ws.leftovers[shell.key] ?? []
        check("stopping it stops it", !found.isEmpty && stopLeftovers(found) == 0)
        ws.requestScan?()
        check("then it is gone", await wait(8) { ws.leftovers[shell.key] == nil }, "\(ws.leftovers)")
        ws.close(shell.key)
    }

    /// A Claude session that stopped at the rate limit gets `continue`
    /// typed in once the limit resets, if the user asked for it.
    private func continueAtReset(_ tmp: String) async {
        let ws = workspace
        let id = UUID().uuidString.lowercased()
        let key = SessionKey(.claude, id)
        let config = tmp + "/claude-limit"
        let input = tmp + "/claude-input"
        let files = FileManager.default
        try? files.createDirectory(atPath: config + "/projects/smoke", withIntermediateDirectories: true)
        // It stopped ten minutes ago, and the limit reset three minutes ago.
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "h:mma"
        let reset = clock.string(from: Date().addingTimeInterval(-180)).lowercased()
        let at = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-600))
        let transcript = #"{"type":"user","cwd":"\#(tmp)","message":{"content":"smoke limit"}}"# + "\n"
            + #"{"type":"assistant","timestamp":"\#(at)","isApiErrorMessage":true,"error":"rate_limit","message":{"model":"<synthetic>","content":[{"type":"text","text":"You've hit your session limit · resets \#(reset)"}]}}"#
            + "\n"
        files.createFile(atPath: config + "/projects/smoke/\(id).jsonl", contents: Data(transcript.utf8))
        let oldConfig = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        setenv("CLAUDE_CONFIG_DIR", config, 1)
        defer {
            if let oldConfig { setenv("CLAUDE_CONFIG_DIR", oldConfig, 1) } else { unsetenv("CLAUDE_CONFIG_DIR") }
        }

        ws.requestScan?()
        check("a stop at the rate limit is found, with when it resets", await wait(10) {
            ws.limitStops[key].map { $0.reset != nil && $0.reset! < Date() } == true
        }, "\(String(describing: ws.limitStops[key]))")
        ws.open(key)
        guard let tab = ws.currentTab, tab.key == key else { return check("resume the session that stopped", false) }
        ws.setContinueAtReset(key, true)
        _ = await wait(Workspace.settleTime - 1) { false }
        check("not before it settled in", (try? String(contentsOfFile: input, encoding: .utf8)) == nil)
        check("it is told to continue", await wait(8) {
            (try? String(contentsOfFile: input, encoding: .utf8)) == "continue\n"
        }, (try? String(contentsOfFile: input, encoding: .utf8)) ?? "no input")
        check("once", ws.continueAtReset.contains(key) && ws.status?.contains("continue") == true)
        ws.setContinueAtReset(key, false)
        for tab in ws.tabs {
            ws.close(tab.key)
        }
    }

    /// A Claude session open in another app is listed and marked. Opening it
    /// here forks it, if the user agrees, and restoring leaves it alone.
    private func runningElsewhere(_ tmp: String) async {
        let ws = workspace
        let id = UUID().uuidString.lowercased()
        let key = SessionKey(.claude, id)
        let config = tmp + "/claude-config"
        let argsFile = tmp + "/claude-args"
        let files = FileManager.default
        try? files.createDirectory(atPath: config + "/projects/smoke", withIntermediateDirectories: true)
        try? files.createDirectory(atPath: config + "/sessions", withIntermediateDirectories: true)
        let transcript = #"{"type":"user","cwd":"\#(tmp)","gitBranch":"fix/smoke","message":{"content":"smoke elsewhere"}}"#
            + "\n" + #"{"type":"pr-link","prNumber":7,"prUrl":"https://github.com/o/r/pull/7"}"# + "\n"
        files.createFile(atPath: config + "/projects/smoke/\(id).jsonl", contents: Data(transcript.utf8))
        // Its shell exits at once, so launchd adopts it: not under agentz.
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "sleep 60 >/dev/null 2>&1 & echo $!"]
        let out = Pipe()
        sh.standardOutput = out
        guard (try? sh.run()) != nil else { return check("start a process outside agentz", false) }
        sh.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return check("start a process outside agentz", false, text)
        }
        defer { kill(pid, SIGTERM) }
        let startedAt = Int(Date().timeIntervalSince1970 * 1000)
        files.createFile(
            atPath: config + "/sessions/\(pid).json",
            contents: Data(#"{"pid":\#(pid),"sessionId":"\#(id)","startedAt":\#(startedAt),"status":"busy"}"#.utf8)
        )
        let oldConfig = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        setenv("CLAUDE_CONFIG_DIR", config, 1)
        defer {
            if let oldConfig { setenv("CLAUDE_CONFIG_DIR", oldConfig, 1) } else { unsetenv("CLAUDE_CONFIG_DIR") }
        }

        ws.requestScan?()
        check("a session running elsewhere is listed and marked", await wait(10) {
            ws.elsewhere[key]?.busy == true && ws.rows.contains { $0.key == key }
        }, "\(ws.elsewhere)")
        let row = ws.rows.first { $0.key == key }
        let working = ws.agentsWorking(in: tmp)
        check("it counts as an agent working in its folder", row.map { row in working.contains { $0.contains(row.title) } } ?? false, "\(working)")
        check("its row has the branch and the pull request", row?.branch == "fix/smoke" && row?.pr?.number == 7,
            "\(String(describing: row?.branch)) \(String(describing: row?.pr))")

        ws.confirmFork = { _, _ in false }
        ws.open(key)
        check("opening it asks first; no means nothing starts", ws.tabs.isEmpty, "\(ws.tabs.map(\.key))")
        var asked: RunningElsewhere?
        ws.confirmFork = { _, other in
            asked = other
            return true
        }
        ws.open(key)
        let fork = ws.currentTab
        check("yes forks it into a new session", asked?.id == id && fork.map { $0.key.agent == .claude && $0.key != key } == true,
            "\(String(describing: fork?.key))")
        if let fork {
            let wanted = "--resume\n\(id)\n--fork-session\n--session-id\n\(fork.key.id)\n"
            check("with Claude's fork flags", await wait(5) {
                (try? String(contentsOfFile: argsFile, encoding: .utf8))?.contains(wanted) == true
            }, (try? String(contentsOfFile: argsFile, encoding: .utf8)) ?? "no file")
            ws.close(fork.key)
        }

        let left = ws.restore(SavedState(tabs: [SavedTab(agent: .claude, id: id, cwd: tmp, title: "elsewhere")]))
        check("restore leaves a session running elsewhere alone", ws.tabs.isEmpty && left.tabs.map(\.id) == [id]
            && ws.status?.contains("another app") == true, "\(String(describing: ws.status))")
    }

    /// The wheel over a terminal reaches its program without a click, also
    /// when the mouse never moved over it: here it is picked in the list
    /// from the keyboard, as with the arrow keys.
    private func wheelWithoutClick(_ tmp: String) async {
        let ws = workspace
        ws.newSession(.shell, cwd: tmp)
        guard let other = ws.currentTab else { return check("start a shell to pick first", false) }
        ws.newSession(.shell, cwd: tmp)
        guard let shell = ws.currentTab, shell !== other else { return check("start a shell to scroll in", false) }
        _ = await wait(5) { shell.terminal!.pid != nil }
        // Takes the mouse, as Claude Code does, and writes down what it gets.
        let file = tmp + "/mouse"
        shell.terminal!.run("printf '\\033[?1000h\\033[?1006h'; stty raw -echo; cat > \(shellQuote(file))")
        let view = shell.terminal!.view
        check("the program takes the mouse", await wait(5) { view.isMouseCaptured })
        pick(other.key)
        window.focusSidebar(.list)
        pick(shell.key)
        check("the list keeps the keyboard", await wait(2) { !view.isHidden && !shell.terminal!.isFocused && !other.terminal!.isFocused })
        scroll(view)
        let got = { (try? String(contentsOfFile: file, encoding: .utf8)) ?? "" }
        // An SGR report of button 64: the wheel turned up.
        check("the wheel reaches it without a click", await wait(3) { got().contains("\u{1B}[<64;") }, got().debugDescription)
        ws.close(shell.key)
        ws.close(other.key)
    }

    /// ⌘F: the find bar takes the keyboard, ↩ scrolls up to a match in the
    /// scrollback, clicks go to the terminal or the bar, and ⎋ closes it.
    private func find(_ tmp: String) async {
        let ws = workspace
        ws.newSession(.shell, cwd: tmp)
        guard let shell = ws.currentTab else { return check("start a shell to find in", false) }
        let t = shell.terminal!
        _ = await wait(5) { t.pid != nil }
        // A line to find, with more than a screen of lines under it.
        t.run("echo find-me; seq 300")
        check("the output scrolls", await wait(5) { (t.scrollbar?.total ?? 0) > 300 }, "\(String(describing: t.scrollbar))")
        let app = NSApp.delegate as! AppDelegate
        let findNext = NSMenuItem(title: "", action: #selector(AppDelegate.findNext(_:)), keyEquivalent: "")
        check("Find Next waits for the find bar", !app.validateMenuItem(findNext))
        app.find(nil)
        let editor = t.view.window?.firstResponder as? NSTextView
        check("⌘F shows the find bar, with the keyboard", t.isFinding && t.isFocused && editor != nil)
        check("Find Next works while it shows", app.validateMenuItem(findNext))
        editor?.insertText("find-me", replacementRange: NSRange(location: NSNotFound, length: 0))
        let atBottom = { t.scrollbar.map { $0.offset + $0.len >= $0.total } ?? true }
        // Ghostty searches on its own thread, so the first ↩ can come before
        // it has found the match. Press again every half second until then.
        var polls = 0
        check("↩ scrolls up to the match", await wait(3) {
            if !atBottom() { return true }
            if polls % 5 == 0 { editor?.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
            polls += 1
            return false
        }, "\(String(describing: t.scrollbar))")
        // Clicks reach the terminal under the bar, and the bar's field.
        click(t.view, at: NSPoint(x: 40, y: 40))
        check("a click in the terminal takes the keyboard, and the bar stays", t.view.window?.firstResponder === t.view && t.isFinding)
        let bar = t.view.subviews.first { $0 is FindBar }
        click(t.view, at: NSPoint(x: (bar?.frame.minX ?? 0) + 40, y: bar?.frame.midY ?? 0))
        check("a click in the bar's field takes the keyboard back",
              bar.map { (t.view.window?.firstResponder as? NSView)?.isDescendant(of: $0) == true } ?? false,
              String(describing: t.view.window?.firstResponder))
        (t.view.window?.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        check("⎋ closes it, and the terminal has the keyboard again",
              !t.isFinding && t.view.window?.firstResponder === t.view && !app.validateMenuItem(findNext))
        ws.close(shell.key)
    }

    /// ⌘A selects the scrollback too, not only the lines on screen, and ⌘C
    /// copies all of it. ⌥⌘C copies it all with no selection.
    private func selectAndCopyAll(_ tmp: String) async {
        let ws = workspace
        ws.newSession(.shell, cwd: tmp)
        guard let shell = ws.currentTab else { return check("start a shell to select in", false) }
        let t = shell.terminal!
        _ = await wait(5) { t.pid != nil }
        t.focus()
        _ = await wait(1) { t.isFocused }
        t.run("echo select-me-first; seq 300; echo select-me-last")
        check("the output scrolls past the screen", await wait(5) { (t.scrollbar?.total ?? 0) > 300 }, "\(String(describing: t.scrollbar))")
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }
        pasteboard.clearContents()
        func key(_ chars: String, _ code: UInt16, option: Bool = false) {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: option ? [.command, .option] : [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: t.view.window?.windowNumber ?? 0,
                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
            ) else { return }
            NSApp.sendEvent(event)
        }
        key("a", 0)
        key("c", 8)
        let copied = { pasteboard.string(forType: .string) ?? "" }
        _ = await wait(2) { !copied().isEmpty }
        let text = copied()
        check("⌘A then ⌘C copies the lines above the screen too",
              text.contains("select-me-first") && text.contains("select-me-last"),
              "\(text.split(separator: "\n").count) lines, starting \(text.prefix(40).debugDescription)")

        // ⌥⌘C: File › Copy Session Contents, with no selection needed. A
        // shell gives its terminal's text, and Ghostty's file of it is gone
        // after.
        pasteboard.clearContents()
        key("c", 8, option: true)
        _ = await wait(3) { !copied().isEmpty }
        let all = pasteboard.string(forType: .string) ?? ""
        check("⌥⌘C copies the terminal's text, scrollback too",
              all.contains("select-me-first") && all.contains("select-me-last") && all.contains("\n300\n"),
              "\(all.split(separator: "\n").count) lines")
        let file: String? = t.withScreenFile { path in
            FileManager.default.fileExists(atPath: path) ? path : nil
        }
        check("and leaves no file behind", file.map {
            !FileManager.default.fileExists(atPath: $0) &&
                !FileManager.default.fileExists(atPath: ($0 as NSString).deletingLastPathComponent)
        } == true)
        let exported = await ws.contents(of: shell.key)
        check("the shell's row has the same", ws.hasContents(shell.key) && exported?.text == all)
        ws.close(shell.key)
    }

    /// ⌘+ (or ⌘=), ⌘- and ⌘0 from the View menu change the font of every
    /// terminal, also with a terminal focused, and new ones start at it.
    private func fontSize(_ tmp: String) async {
        let ws = workspace
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "terminalFontSize")
        defer {
            defaults.set(saved, forKey: "terminalFontSize")
            Terminal.setFontSize(GhosttyApp.fontSize)
        }
        GhosttyApp.resetFontSize()
        ws.newSession(.shell, cwd: tmp)
        guard let first = ws.currentTab, let a = first.terminal else { return check("start a shell for the font size", false) }
        _ = await wait(5) { a.view.fontSize != nil }
        guard let base = a.view.fontSize else { return check("the terminal has a font size", false) }
        check("it starts at the default size", base == GhosttyApp.defaultFontSize, "\(base)")
        a.focus()
        _ = await wait(1) { a.isFocused }
        func key(_ chars: String, _ code: UInt16, shift: Bool = false) {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: a.view.window?.windowNumber ?? 0,
                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
            ) else { return }
            NSApp.sendEvent(event)
        }
        key("=", 24)
        check("⌘= makes the focused terminal's font bigger", await wait(2) { a.view.fontSize == base + 1 }, "\(base) → \(String(describing: a.view.fontSize))")
        key("+", 24, shift: true)
        check("⌘+ too", await wait(2) { a.view.fontSize == base + 2 }, "\(String(describing: a.view.fontSize))")
        ws.newSession(.shell, cwd: tmp)
        guard let second = ws.currentTab, let b = second.terminal else { return check("start a second shell", false) }
        check("a new terminal starts at that size", await wait(5) { b.view.fontSize == base + 2 }, "\(String(describing: b.view.fontSize))")
        key("-", 27)
        check("⌘- makes every terminal's font smaller", await wait(2) { a.view.fontSize == base + 1 && b.view.fontSize == base + 1 },
              "\(String(describing: a.view.fontSize)) \(String(describing: b.view.fontSize))")
        check("the size is kept", GhosttyApp.fontSize == base + 1)
        key("0", 29)
        check("⌘0 puts every terminal back at the default size", await wait(2) {
            a.view.fontSize == base && b.view.fontSize == base && GhosttyApp.fontSize == GhosttyApp.defaultFontSize
        }, "\(base) \(String(describing: a.view.fontSize))")
        let shortcuts = shortcutGroups(NSApp.mainMenu!).flatMap(\.rows).filter { $0.action == "Increase Font Size" }
        check("the shortcuts list ⌘+ once", shortcuts.map(\.keys) == ["⌘+"], "\(shortcuts.map(\.keys))")
        ws.close(second.key)
        ws.close(first.key)
    }

    /// The quick terminal: a shell of its own, in no tab, that slides in
    /// and away and runs on meanwhile.
    private func quickTerminal(_ tmp: String) async {
        let ws = workspace
        let quick = quick
        quick.show()
        check("quick terminal shows", quick.isShown && quick.isOnScreen)
        check("quick terminal's shell starts", await wait(10) { quick.shellPid != nil })
        guard let pid = quick.shellPid, let shell = quick.terminal else { return }
        check("it is in no tab, and scans know it", !ws.tabs.contains { $0.terminal === shell } && ws.quickShellPid() == pid)
        check("it gets the keyboard", await wait(2) { quick.isKey && shell.isFocused })
        let newClaude = NSApp.mainMenu?.items.lazy.compactMap { menu in
            menu.submenu?.items.first { $0.action == #selector(AppDelegate.newClaude(_:)) }
        }.first
        check("menu items for sessions wait", newClaude.map { !(NSApp.delegate as! AppDelegate).validateMenuItem($0) } ?? false)
        if let screen = quick.screen {
            let shown = quick.settings.shownFrame(visible: screen.visibleFrame)
            check("it slides to its place", await wait(2) { quick.frame == shown }, "\(quick.frame) not \(shown)")
        }
        let out = tmp + "/quick-pwd"
        shell.run("pwd > \(shellQuote(out))")
        check("it starts in the home folder", await wait(5) {
            (try? String(contentsOfFile: out, encoding: .utf8)) == NSHomeDirectory() + "\n"
        }, (try? String(contentsOfFile: out, encoding: .utf8)) ?? "no file")

        quick.toggle()
        check("it slides away", await wait(2) { !quick.isShown && !quick.isOnScreen })
        check("its shell runs on", kill(pid, 0) == 0)
        quick.toggle()
        check("it comes back with the same shell", await wait(2) { quick.isOnScreen } && quick.shellPid == pid)
        shell.run("exit")
        check("its shell exiting hides it", await wait(5) { quick.terminal == nil && !quick.isOnScreen })
        quick.show()
        check("the next show starts a new shell", await wait(10) { quick.shellPid.map { $0 != pid } ?? false })
        // An idle shell closes without asking.
        _ = await wait(5) { quick.terminal.map { !$0.hasForegroundJob && $0.foregroundGroup != nil } ?? false }
        quick.closeShell()
        check("closing ends it", quick.terminal == nil && !quick.isShown)

        // As with its key, from another app: it comes in front of that app
        // and takes the keyboard, and the other app gets it back after.
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            return lines.append("info no Finder to come from")
        }
        NSApp.yieldActivation(to: other)
        other.activate()
        guard await wait(3, { !NSApp.isActive }) else { return lines.append("info Finder did not come to the front") }
        quick.show()
        try? await Task.sleep(for: .seconds(1))
        check("from another app, it takes the keyboard and stays", quick.isShown && quick.isKey && quick.isOnScreen,
              "shown \(quick.isShown) key \(quick.isKey) active \(NSApp.isActive)")
        check("the main window stays behind", window.window?.isKeyWindow == false)
        quick.toggle()
        check("the other app gets the keyboard back", await wait(3) {
            NSWorkspace.shared.frontmostApplication == other && !quick.isOnScreen
        }, NSWorkspace.shared.frontmostApplication?.localizedName ?? "none")
        NSApp.activate()
    }

    /// `AGENTZ_SMOKE_SNAPSHOT=<file.png>` saves how the window looks. The
    /// app draws it itself, so no screen recording permission is needed;
    /// Metal terminals come out blank.
    /// A git tab reads its repository again by itself when files change,
    /// and stages, commits and branches there. ⌘P opens it on its changes.
    private func gitChanges(_ tmp: String) async {
        let ws = workspace
        let repo = tmp + "/git"
        try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        func run(_ args: String...) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        func write(_ name: String, _ text: String) {
            FileManager.default.createFile(atPath: repo + "/" + name, contents: Data(text.utf8))
        }
        run("init", "-q", "-b", "main")
        run("config", "user.email", "t@t")
        run("config", "user.name", "t")
        run("config", "commit.gpgsign", "false")
        write("a.txt", "one\n")
        run("add", ".")
        run("commit", "-q", "-m", "first")

        let app = NSApp.delegate as! AppDelegate
        ws.newSession(.shell, cwd: repo)
        guard let shell = ws.currentTab else { return check("start a shell for the git changes", false) }
        _ = await wait(5) { shell.terminal!.pid != nil }
        app.showGitChanges(nil)
        guard let tab = ws.currentTab, let git = tab.git else {
            return check("⌘P opens a git tab", false, ws.currentTab?.key.description ?? "none")
        }
        let store = git.store
        check("⌘P opens a git tab on its changes", await wait(8) {
            store.selectedSection == .changes && store.repositoryURL.map { realPath($0.path) == realPath(repo) } == true
                && store.branch == "main" && store.changes.isEmpty
        }, "\(String(describing: store.repositoryURL)) \(store.branch)")

        write("a.txt", "one\ntwo\n")
        write("b.txt", "new\n")
        check("changed files show without asking", await wait(6) {
            Set(store.changes.map(\.path)) == ["a.txt", "b.txt"]
        }, "\(store.changes.map(\.path))")
        snapshot("git-changes")

        if let a = store.changes.first(where: { $0.path == "a.txt" }) { store.stage(a) }
        check("a file can be staged", await wait(5) {
            store.changes.contains { $0.path == "a.txt" && $0.isStaged && !$0.isUnstaged }
        }, "\(store.changes)")
        if let a = store.changes.first(where: { $0.path == "a.txt" }) { store.unstage(a) }
        check("and unstaged", await wait(5) {
            store.changes.contains { $0.path == "a.txt" && !$0.isStaged && $0.isUnstaged }
        }, "\(store.changes)")

        store.stageAll()
        _ = await wait(5) { store.changes.allSatisfy { $0.isStaged && !$0.isUnstaged } }
        store.commitMessage = "second"
        store.createCommit()
        check("a commit empties the changes, and shows in the history", await wait(6) {
            store.changes.isEmpty && store.commits.first?.subject == "second"
        }, "\(store.changes.count) \(store.commits.first?.subject ?? "none")")

        store.createBranch(named: "feature")
        check("a new branch is checked out", await wait(5) { store.branch == "feature" }, store.branch)
        ws.close(tab.key)
        ws.close(shell.key)
    }

    private func sessionWindows(in folder: String) async {
        let ws = workspace
        let app = NSApp.delegate as! AppDelegate
        ws.newSession(.codex, cwd: folder)
        guard let agent = ws.currentTab else { return check("start agent for pop-out", false) }
        ws.split(.right)
        guard let shell = ws.currentTab, let terminal = shell.terminal else { return check("split for pop-out", false) }
        defer {
            ws.close(shell.key)
            ws.close(agent.key)
        }
        let output = folder + "/pop-out-shell"
        func fileText(_ path: String) -> String {
            (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        }
        let before = output + "-before"
        let command = "sh -c 'echo \"$PPID\"' > "
        _ = await wait(5) { terminal.pid != nil }
        terminal.run(command + shellQuote(before))
        check("shell records its process ID before pop-out", await wait(5) {
            Int32(fileText(before).trimmingCharacters(in: .whitespacesAndNewlines)) != nil
        })
        app.toggleSessionWindow(nil)
        guard let floating = terminal.view.window, floating !== window.window else {
            return check("shell opens in its own window", false)
        }
        if let main = window.window {
            check("pop-out from a split uses 75% of the main window's width and height",
                  abs(floating.frame.width - main.frame.width * 0.75) <= 1
                  && abs(floating.frame.height - main.frame.height * 0.75) <= 1,
                  "main \(main.frame.size), pop-out \(floating.frame.size)")
        }
        check("pop-out keeps the split neighbor and the session row", ws.currentTab === agent
            && !ws.panes.isSplit && ws.rows.contains { $0.key == shell.key } && ws.isDetached(shell.key))
        ws.popOut(agent.key)
        let agentWindow = agent.content.paneView.window
        check("agent and shell have separate windows", agentWindow !== floating && agentWindow !== window.window
            && ws.activeTab === agent)
        floating.miniaturize(nil)
        window.showWindow(nil)
        _ = await wait(3) { floating.isMiniaturized && window.window?.isKeyWindow == true }
        ws.select(shell.key, activateDetached: false)
        check("keyboard selection over a detached row keeps focus in the main window",
              ws.selection == shell.key && window.window?.isKeyWindow == true && floating.isMiniaturized
              && ws.focusedSessionWindow == nil)
        ws.select(shell.key)
        check("selecting the detached shell restores its existing window", await wait(3) {
            floating.isKeyWindow && !floating.isMiniaturized && terminal.view.window === floating
        })
        app.find(nil)
        check("Find targets the detached terminal", terminal.isFinding && agent.terminal?.isFinding == false)
        terminal.hideFind()
        paneButtons("popout", in: floating.contentView).first?.performClick(nil)
        check("docking returns focus and the same terminal to the main window", await wait(3) {
            window.window?.isKeyWindow == true && ws.currentTab === shell && terminal.view.window === window.window
                && !floating.isVisible
        })
        terminal.run(command + shellQuote(output))
        check("the same shell accepts input after both moves", await wait(5) {
            !fileText(output).isEmpty && fileText(output) == fileText(before)
        })
        ws.open(agent.key)
        paneButtons("popout", in: agentWindow?.contentView).first?.performClick(nil)
        check("the dock icon returns the live agent to the main window", ws.currentTab === agent
            && agent.isRunning && agent.content.paneView.window === window.window && ws.sessionWindows.isEmpty)

        // Dropping a detached row onto an empty main pane docks it there.
        ws.popOut(agent.key)
        let detachedAgentID = ws.sessionWindow(for: agent.key)
        ws.close(shell.key)
        if let mainContent = window.window?.contentView, let mainContainer = paneContainer(in: mainContent) {
            let center = NSPoint(x: mainContainer.bounds.midX, y: mainContainer.bounds.midY)
            let drag = FakeDrag(agent.key, at: mainContainer.convert(center, to: nil))
            let op = mainContainer.draggingEntered(drag)
            let dropped = mainContainer.performDragOperation(drag)
            mainContainer.draggingEnded(drag)
            check("dropping a detached row on an empty main pane docks it",
                  op == .move && dropped && !ws.isDetached(agent.key) && ws.currentTab === agent
                  && agent.content.paneView.window === window.window)
        } else {
            check("main window has a pane container for drag-to-dock", false)
        }
        if let staleID = detachedAgentID {
            let tabCount = ws.tabs.count
            check("a dismissed window ID cannot be split", !ws.canSplit(.right, in: staleID))
            ws.split(.right, in: staleID)
            check("splitting a dismissed window ID spawns no orphaned tab", ws.tabs.count == tabCount)
        }
        // Attention for a non-running session surfaces the main window from a pop-out.
        ws.popOut(agent.key)
        _ = await wait(3) { ws.focusedSessionWindow != nil }
        let missing = SessionKey(.claude, "smoke-missing-attention")
        ws.showAttention(missing)
        check("showing non-running attention from a pop-out brings the main window forward", await wait(3) {
            window.window?.isKeyWindow == true && ws.selection == missing && ws.current == nil
        })
        // Docking the last pop-out re-shows the main window if it was closed.
        window.window?.orderOut(nil)
        ws.dock(agent.key)
        check("docking the last pop-out restores a closed main window",
              window.window?.isVisible == true && ws.currentTab === agent
              && agent.content.paneView.window === window.window && ws.sessionWindows.isEmpty)
        ws.popOut(agent.key)
        guard let busyWindow = agent.content.paneView.window else { return check("pop out busy agent", false) }
        for response in [NSApplication.ModalResponse.alertSecondButtonReturn, .alertFirstButtonReturn] {
            agent.busy = true
            let answer = Timer(timeInterval: 0.1, repeats: false) { _ in
                MainActor.assumeIsolated { NSApp.stopModal(withCode: response) }
            }
            RunLoop.main.add(answer, forMode: .modalPanel)
            busyWindow.performClose(nil)
            let prompted = !answer.isValid
            answer.invalidate()
            if response == .alertSecondButtonReturn {
                check("canceling the close prompt keeps the busy agent in its pop-out",
                      prompted && ws.isDetached(agent.key) && busyWindow.isVisible && agent.isRunning)
            } else {
                check("confirming closes the busy agent and its pop-out",
                      prompted && !busyWindow.isVisible && !ws.tabs.contains { $0 === agent })
            }
        }
        let extra = NSApp.windows.filter { $0.isVisible && $0 !== window.window }
        check("no pop-out windows remain visible after sessionWindows", extra.isEmpty,
              extra.map { "\($0.title) mini=\($0.isMiniaturized) ctrl=\(String(describing: $0.windowController))" }.joined(separator: "; "))
    }

    private func mergeSessionWindows(in folder: String) async {
        let ws = workspace
        let app = NSApp.delegate as! AppDelegate
        ws.newSession(.shell, cwd: folder)
        guard let destination = ws.currentTab else { return check("start destination shell", false) }
        defer { ws.close(destination.key) }
        _ = await wait(5) { destination.terminal?.pid != nil }
        paneButtons("popout", in: window.window?.contentView).first { $0.tag == ws.panes.focused }?.performClick(nil)
        check("a shell's Pop Out button pops it out", ws.isDetached(destination.key))
        guard let target = destination.content.paneView.window, let content = target.contentView,
              let container = paneContainer(in: content) else { return check("destination has a pane area", false) }
        let dock = paneButtons("popout", in: content).first
        check("a single pane shows the dock icon at the top of the pop-out",
              dock?.toolTip == "Dock in Main Window" && dock?.imagePosition == .imageOnly
              && dock.map { target.frame.height - $0.convert($0.bounds, to: nil).midY <= PaneViewController.headerHeight } == true
              && target.titlebarAccessoryViewControllers.isEmpty)
        target.setContentSize(NSSize(width: 840, height: 560))

        ws.newSession(.shell, cwd: folder)
        guard let source = ws.currentTab else { return check("start source shell", false) }
        defer { ws.close(source.key) }
        ws.popOut(source.key)
        guard let sourceID = ws.focusedSessionWindow, let sourceWindow = source.content.paneView.window else {
            return check("activate source pop-out", false)
        }
        sourceWindow.setContentSize(NSSize(width: 720, height: 460))
        app.splitDown(nil)
        guard let lower = ws.activeTab, lower !== source, let terminal = lower.terminal else {
            return check("Split Down opens a shell in the pop-out", false)
        }
        defer { ws.close(lower.key) }
        check("the pop-out split has two panes while the main window stays empty",
              ws.activeLayout.keys == [source.key, lower.key] && ws.currentTab == nil
              && source.content.paneView.window === sourceWindow && terminal.view.window === sourceWindow)
        check("the split shell starts in the source session's folder", realPath(lower.cwd) == realPath(folder))

        let up = NSMenuItem(title: "", action: #selector(AppDelegate.focusPaneSide(_:)), keyEquivalent: "")
        up.tag = PaneSide.allCases.firstIndex(of: .up)!
        app.focusPaneSide(up)
        check("pane navigation works in a pop-out", ws.activeTab === source)
        let docks = paneButtons("popout", in: sourceWindow.contentView)
        check("each pane of a split pop-out has a Dock button",
              docks.count == 2 && docks.allSatisfy { $0.toolTip == "Dock in Main Window" })

        let point = NSPoint(x: container.bounds.maxX - 10, y: container.bounds.midY)
        let drag = FakeDrag(source.key, at: container.convert(point, to: nil), windowID: sourceID)
        let highlight = container.draggingEntered(drag)
        let dropped = container.performDragOperation(drag)
        container.draggingEnded(drag)
        check("dropping a pop-out on a pane edge merges both windows", highlight == .move && dropped
              && !sourceWindow.isVisible && ws.sessionWindows.count == 1 && target.isKeyWindow)
        let layout = ws.activeLayout
        check("the merge keeps the source split and focuses its selected pane",
              layout.split == .right && layout.keys == [destination.key, source.key, lower.key]
              && layout.current == source.key && terminal.view.window === target
              && source.content.paneView.window === target && ws.rows.contains { $0.key == lower.key && $0.pane?.count == 3 })
        let targetID = ws.sessionWindow(for: source.key)
        window.showWindow(nil)
        _ = await wait(3) { window.window?.isKeyWindow == true }
        ws.select(lower.key, activateDetached: false)
        check("keyboard selection over a split pop-out keeps its focused pane unchanged",
              ws.selection == lower.key && window.window?.isKeyWindow == true && ws.tab(in: targetID) === source)
        target.makeKeyAndOrderFront(nil)
        check("bringing the split pop-out forward keeps its focused pane and first responder aligned", await wait(3) {
            target.isKeyWindow && ws.activeTab === source && source.content.isFocused
        })
        ws.select(lower.key)
        check("selecting a merged row focuses its pane", ws.activeTab === lower)
        // Wait for the fresh shell's startup/prompt command to finish so ⌘W
        // does not pop up the "running a command" confirmation alert.
        _ = await wait(5) { terminal.pid != nil && !terminal.hasForegroundJob }
        target.performClose(nil)
        check("the red close button closes only the focused pop-out pane", ws.sessionWindows.count == 1
              && ws.activeLayout.keys == [destination.key, source.key] && !lower.isRunning)
        app.toggleSessionWindow(nil)
        check("docking a split window keeps both live panes", ws.sessionWindows.isEmpty
              && ws.panes.keys == [destination.key, source.key] && source.content.paneView.window === window.window)
        let extra = NSApp.windows.filter { $0.isVisible && $0 !== window.window }
        check("no pop-out windows remain visible after mergeSessionWindows", extra.isEmpty,
              extra.map { "\($0.title) mini=\($0.isMiniaturized) ctrl=\(String(describing: $0.windowController))" }.joined(separator: "; "))
    }

    /// A git tab: GitFork's whole client for a worktree, in a pane like a
    /// terminal, one per worktree, kept across launches.
    private func gitTab(_ tmp: String) async {
        let ws = workspace
        let repo = tmp + "/tab"
        try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "t"],
                     ["commit", "-q", "--allow-empty", "-m", "first"], ["branch", "other"]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        let root = realPath(repo) ?? repo
        let key = SessionKey(.git, root)
        ws.newSession(.shell, cwd: repo)
        guard let shell = ws.currentTab else { return check("start a shell for the git tab", false) }
        let before = ws.quitCounts()
        let app = NSApp.delegate as! AppDelegate
        let item = NSMenuItem(title: "", action: #selector(AppDelegate.openGit(_:)), keyEquivalent: "")
        check("Open Git works from a shell in a repository", app.validateMenuItem(item))
        app.openGit(nil)
        guard let tab = ws.tabs.first(where: { $0.key == key }), let git = tab.git else {
            return check("Open Git opens a git tab for the shell's worktree", false, "\(ws.tabs.map(\.key))")
        }
        check("Open Git opens a git tab for the shell's worktree", ws.current == key && tab.terminal == nil)
        check("a git tab has no pane header", await wait(3) {
            tab.content.paneView.frame == tab.content.paneView.superview?.bounds
        }, "\(tab.content.paneView.frame)")
        check("it reads the repository, and its row is named after the branch", await wait(8) {
            git.store.branch == "main" && ws.rows.contains { $0.key == key && $0.title == "main" }
        }, "\(git.store.branch) \(ws.rows.map(\.title))")
        check("its view shows, and it reads while it shows", !git.paneView.isHidden && git.paneView.window != nil)
        _ = await wait(5) { git.store.operationLabel == nil && !git.store.commits.isEmpty }
        ws.popOut(key)
        app.showGitHistory(nil)
        check("Git commands target the detached repository", ws.activeTab === tab
            && git.store.selectedSection == .history && git.paneView.window !== window.window)
        ws.openGit(repo)
        check("opening the same worktree activates its window", ws.activeTab === tab && ws.current != key)
        paneButtons("popout", in: git.paneView.window?.contentView).first?.performClick(nil)
        check("docking preserves Git history selection", ws.currentTab === tab && git.paneView.window === window.window
            && git.store.selectedSection == .history)
        git.store.selectChanges()
        snapshot("git-tab")

        // The history keeps its branch while the changes show.
        if let other = git.store.references.first(where: { $0.name == "other" }) {
            git.store.selectReference(other)
            _ = await wait(3) { git.store.operationLabel == nil }
            snapshot("git-tab-branch")
            git.store.selectChanges()
            git.store.showHistory()
            check("the history keeps its branch across the changes", git.store.selectedSection == .history
                && git.store.historyScope == .revision(other.fullName) && git.store.selectedReference?.name == "other")
            git.store.selectReference(nil)
            _ = await wait(3) { git.store.operationLabel == nil }
        }

        // The list keeps the width it was dragged to, whichever tab it shows.
        do {
            let defaults = UserDefaults.standard
            let saved = defaults.object(forKey: "gitListWidth")
            defaults.set(360.0, forKey: "gitListWidth")
            defer { defaults.set(saved, forKey: "gitListWidth") }
            git.store.selectChanges()
            _ = await wait(0.5) { false }
            drag(git.paneView, from: NSPoint(x: 360, y: 500), to: NSPoint(x: 430, y: 500))
            _ = await wait(0.3) { false }
            let width = defaults.double(forKey: "gitListWidth")
            check("the list can be made wider by its line", abs(width - 430) < 2, "width \(width)")
            git.store.showHistory()
            _ = await wait(0.5) { false }
            git.store.selectReference(nil)
            _ = await wait(3) { git.store.operationLabel == nil }
        }

        // The sheet that asks where to start wears the theme, not the system's white.
        let startApp = NSApp.delegate as! AppDelegate
        startApp.newShell(nil)
        check("the new session sheet shows", await wait(3) { self.window.window?.attachedSheet != nil })
        if let sheet = window.window?.attachedSheet {
            _ = await wait(0.5) { false }
            let theme = NSColor(Look.shared.colors.background).usingColorSpace(.sRGB)
            check("the new session sheet has the theme's background",
                  sheet.backgroundColor.usingColorSpace(.sRGB) == theme, String(describing: sheet.backgroundColor))
            sheet.contentViewController?.dismiss(nil)
            _ = await wait(1) { self.window.window?.attachedSheet == nil }
        }

        // The button in the bar opens the log, showing this repository. It
        // comes third from the right, before Zed, Finder and the name "tab",
        // and the window's buttons at the bar's end.
        click(git.paneView, at: NSPoint(x: git.paneView.bounds.width - git.barInsets.trailing - 102, y: 18))
        check("the bar's button opens the git command log", await wait(3) {
            NSApp.windows.contains { $0.title == "Git Command Log" && $0.isVisible }
        })
        let shownRepository = GitCommandLog.shared.focusRequest?.repositoryPath
        check("for this repository", shownRepository.flatMap(realPath) == root, shownRepository ?? "none")
        NSApp.windows.first { $0.title == "Git Command Log" }?.close()
        window.window?.makeKeyAndOrderFront(nil)
        _ = await wait(0.3) { false }
        ws.openGit(repo + "/.")
        check("one git tab per worktree", ws.tabs.filter { $0.key.agent == .git }.count == 1 && ws.current == key)

        // Next to the history, a click on a branch shows its commits. The row
        // of `other`, under the bar, All Branches, the section's header and
        // `main`:
        git.store.showHistory()
        _ = await wait(0.5) { false }
        let other = NSPoint(x: 120, y: 37 + 6 + 24 + 29 + 23 + 11)
        click(git.paneView, at: other)
        check("a click on a branch shows its commits, without switching to it", await wait(3) {
            git.store.selectedReference?.name == "other" && git.store.operationLabel == nil
        } && git.store.branch == "main", "\(git.store.selectedReference?.name ?? "none") on \(git.store.branch)")
        check("and the history stays", git.store.selectedSection == .history)
        click(git.paneView, at: other)
        click(git.paneView, at: other)
        _ = await wait(0.5) { false }
        check("a double-click doesn't switch to it", git.store.branch == "main" && git.store.errorMessage == nil,
              "\(git.store.branch) \(git.store.errorMessage ?? "")")
        if let other = git.store.references.first(where: { $0.name == "other" }) {
            git.store.createBranch(named: "made-from-other", from: other, checkout: false)
            check("a new branch can start at another branch, without a switch", await wait(5) {
                git.store.operationLabel == nil && git.store.references.contains { $0.name == "made-from-other" }
            } && git.store.branch == "main", git.store.branch)
            git.store.createBranch(named: "switched-from-other", from: other)
            check("or with one", await wait(5) {
                git.store.branch == "switched-from-other" && git.store.operationLabel == nil
            }, git.store.branch)
            if let main = git.store.references.first(where: { $0.name == "main" }) { git.store.checkout(main) }
            _ = await wait(5) { git.store.branch == "main" && git.store.operationLabel == nil }
        }
        git.store.selectReference(nil)
        _ = await wait(3) { git.store.operationLabel == nil }

        FileManager.default.createFile(atPath: repo + "/wip.txt", contents: Data("wip\n".utf8))
        check("it sees new files", await wait(6) { !git.store.changes.isEmpty })
        ws.tick()
        check("and its row counts them", await wait(3) {
            ws.rows.first { $0.key == key }?.git?.summary == "1 change"
        }, "\(String(describing: ws.rows.first { $0.key == key }?.git))")
        git.store.stash(message: "wip")
        check("a stash takes the changes away", await wait(6) {
            git.store.changes.isEmpty && git.store.stashes.count == 1
        }, "\(git.store.changes.count) changes, \(git.store.stashes.count) stashes")
        check("quitting stops nothing in it", ws.quitCounts() == before)

        // A git tab always shows on its own: it can't be split, go into a
        // split, or get a session next to it.
        check("it can't be split, or go into a split", !ws.canSplit(.right) && !ws.canOpenInSplit(key) && !ws.canOpenInSplit(shell.key))
        ws.split(.right)
        ws.openInSplit(shell.key, .right)
        check("so it stays on its own", ws.panes.split == nil && ws.current == key, "\(ws.panes)")
        check("it is saved with the tabs", ws.savedState().tabs.contains { $0.agent == .git && realPath($0.cwd) == root })

        // Opened from a split, it hides the split, which comes back as it
        // was, without it.
        ws.open(shell.key)
        ws.split(.right)
        let split = ws.panes
        check("the shell can be split", split.split == .right && split.keys.contains(shell.key), "\(split)")
        ws.openGit(repo)
        check("opened from a split, it shows on its own", ws.panes.split == nil && ws.current == key
            && ws.hiddenSplits.contains(split), "\(ws.panes)")
        check("and can't go into the split", !ws.canOpenInSplit(key))
        ws.open(shell.key)
        check("the split comes back without it", ws.panes.split == .right && ws.panes.keys == split.keys, "\(ws.panes)")
        // A hidden git tab stays over the terminals, where SwiftUI took the
        // clicks even then.
        let shellView = shell.terminal!.view
        _ = await wait(1.5) { false }
        let missed = missedClick(shellView)
        check("hidden, it takes no clicks meant for the terminals", git.paneView.isHidden && missed == nil, missed.map { "at \($0)" } ?? "")
        ws.unsplit()

        ws.close(key)
        check("closing it removes it", !ws.tabs.contains { $0.key == key } && !git.isRunning)
        // An earlier version let git tabs into splits. Such a saved split
        // comes back as its tabs on their own.
        var saved = SavedState(tabs: [
            SavedTab(agent: .git, id: nil, cwd: root, title: "main"),
            SavedTab(agent: .shell, id: nil, cwd: root, title: Launch.shellName),
        ], project: ws.projectDir)
        saved.split = SavedSplit(direction: .right, panes: [0, 1], focused: 0)
        let tabsBefore = ws.tabs.map(\.key)
        _ = ws.restore(saved)
        check("a saved git tab comes back", ws.tabs.contains { $0.key == key && $0.git != nil })
        check("but not in the split it was saved in", ws.panes.split == nil
            && !ws.hiddenSplits.contains { $0.keys.contains(key) }, "\(ws.panes)")
        ws.close(key)
        for r in ws.tabs where !tabsBefore.contains(r.key) {
            ws.close(r.key)
        }

        check("outside a repository there is none", !ws.openGit(tmp) && !ws.tabs.contains { $0.key == SessionKey(.git, tmp) })
        ws.close(shell.key)
    }

    /// Switching a worktree's branch asks first while an agent works there.
    private func gitSwitchWithAgent(_ tmp: String) async {
        let ws = workspace
        let repo = tmp + "/agents"
        let nestedPath = repo + "/.claude/worktrees/nested"
        try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "t"],
                     ["commit", "-q", "--allow-empty", "-m", "first"], ["branch", "other"],
                     ["worktree", "add", "-q", "-b", "nested", nestedPath]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        let root = realPath(repo) ?? repo
        let tabsBefore = ws.tabs.map(\.key)
        ws.openGit(repo)
        guard let git = ws.currentTab?.git else { return check("a git tab to switch in", false) }
        let store = git.store
        _ = await wait(8) { store.branch == "main" && store.operationLabel == nil && !store.references.isEmpty }
        ws.start(.claude, resume: nil, cwd: repo, title: "Busy here")
        guard let here = ws.currentTab else { return check("an agent in the worktree", false) }
        ws.start(.claude, resume: nil, cwd: nestedPath, title: "Busy nested")
        guard let nested = ws.currentTab else { return check("an agent in a nested worktree", false) }
        ws.newSession(.shell, cwd: repo)
        guard let shell = ws.currentTab else { return check("a shell in the worktree", false) }
        _ = await wait(5) { shell.terminal?.pid != nil }

        check("agents that wait for the user don't count", ws.agentsWorking(in: root).isEmpty, "\(ws.agentsWorking(in: root))")
        shell.turns.receive(.progress(true))
        ws.tick()
        check("a shell's own command doesn't count", ws.agentsWorking(in: root).isEmpty, "\(ws.agentsWorking(in: root))")
        shell.linked = SessionKey(.claude, "agent-in-shell")
        check("an agent inside a shell counts", ws.agentsWorking(in: root).first?.hasPrefix("Claude") == true, "\(ws.agentsWorking(in: root))")
        shell.linked = nil
        shell.turns.receive(.progress(false))
        ws.tick()
        nested.turns.receive(.progress(true))
        ws.tick()
        check("an agent in a worktree inside it doesn't count", ws.agentsWorking(in: root).isEmpty, "\(ws.agentsWorking(in: root))")
        check("but counts for that worktree", ws.agentsWorking(in: realPath(nestedPath) ?? nestedPath) == ["Claude “Busy nested”"],
              "\(ws.agentsWorking(in: nestedPath))")
        here.turns.receive(.progress(true))
        ws.tick()
        let agents = ws.agentsWorking(in: root)
        check("a working agent counts", agents == ["Claude “Busy here”"], "\(agents)")

        guard let other = store.references.first(where: { $0.name == "other" }) else {
            return check("a branch to switch to", false, "\(store.references.map(\.name))")
        }
        store.checkout(other)
        check("switching asks first", store.pendingCheckout == PendingCheckout(reference: other, reason: .agentsWorking(agents)) && store.branch == "main",
              "\(String(describing: store.pendingCheckout)) on \(store.branch)")
        store.cancelCheckout()
        here.turns.receive(.progress(false))
        nested.turns.receive(.progress(false))
        ws.tick()
        store.checkout(other)
        check("once it is done, it just switches", await wait(5) {
            store.branch == "other" && store.operationLabel == nil
        } && store.pendingCheckout == nil, "\(store.branch) \(String(describing: store.pendingCheckout))")
        for r in ws.tabs where !tabsBefore.contains(r.key) {
            ws.close(r.key)
        }
    }

    /// Settings › Appearance: the session list and the terminals each take
    /// their own font, kept across launches. Put back as they were after.
    private func fonts(_ settings: NSWindow, _ controller: SettingsWindowController) async {
        let look = Look.shared
        let (listFamily, listSize) = (look.listFontFamily, look.listFontSize)
        let termFamily = UserDefaults.standard.string(forKey: "terminalFontFamily")
        let savedTermOptions = GhosttyApp.fontOptions
        defer {
            look.setListFontFamily(listFamily)
            look.setListFontSize(listSize == Look.defaultListFontSize ? nil : listSize)
            UserDefaults.standard.set(termFamily, forKey: "terminalFontFamily")
            GhosttyApp.setFontOptions(savedTermOptions)
        }
        look.setListFontFamily("Menlo")
        look.setListFontSize(15)
        check("the session list takes its own font", look.listFontFamily == "Menlo" && look.listFontSize == 15
            && UserDefaults.standard.string(forKey: "sessionListFontFamily") == "Menlo")
        look.setListFontSize(99)
        check("the session list's font size stays within bounds", look.listFontSize == 24, "\(look.listFontSize)")
        look.setListFontSize(15)

        let mono = GhosttyApp.monospacedFamilies
        check("monospaced font families are found, and the built-in one",
              mono.contains("Menlo") && mono.contains(GhosttyApp.defaultFontFamily) && !mono.contains("Helvetica"), "\(mono.prefix(8))")
        let size = Terminal.fontSize
        let pick = mono.first { $0 != GhosttyApp.fontFamily } ?? "Menlo"
        GhosttyApp.setFontFamily(pick)
        check("the terminals take their own font", GhosttyApp.fontFamily == pick && GhosttyApp.configIssue == nil,
              GhosttyApp.configIssue ?? "")
        check("the session list keeps its font", look.listFontFamily == "Menlo")
        check("a terminal keeps its font size", await wait(2) { Terminal.fontSize == size },
              "\(String(describing: size)) → \(String(describing: Terminal.fontSize))")
        // Every font option, and back: Ghostty takes them all.
        let savedOptions = GhosttyApp.fontOptions
        var options = TerminalFontOptions()
        options.regularStyle = .named("Bold")
        options.synthesize = false
        options.ligatures = false
        options.thicken = true
        options.cellHeight = 20
        GhosttyApp.setFontOptions(options)
        check("every font option is taken", GhosttyApp.configIssue == nil && GhosttyApp.fontOptions == options, GhosttyApp.configIssue ?? "")
        GhosttyApp.setFontOptions(TerminalFontOptions())
        check("the default font options are taken", GhosttyApp.configIssue == nil, GhosttyApp.configIssue ?? "")
        GhosttyApp.setFontOptions(savedOptions)
        GhosttyApp.setFontFamily("Menlo")
        check("a new family puts its styles back to automatic", GhosttyApp.fontOptions.regularStyle == .automatic)
        GhosttyApp.setFontOptions(savedOptions)
        GhosttyApp.setFontFamily(pick)

        let colors = look.colors
        look.reloadConfig()
        check("reloading the terminal config keeps the theme and fonts", GhosttyApp.configIssue == nil && look.colors == colors
            && GhosttyApp.fontFamily == pick, GhosttyApp.configIssue ?? "")
        check("the terminal config is Agentz's own", GhosttyApp.configPath.hasSuffix("/Agentz/terminal.conf")
            && FileManager.default.fileExists(atPath: GhosttyApp.configPath))
        if GhosttyApp.ghosttyThemeDirectories.isEmpty {
            check("without Ghostty.app, sync finds nothing", GhosttyApp.syncGhosttyThemes() == nil)
        } else {
            let synced = GhosttyApp.syncGhosttyThemes()
            look.refreshThemes()
            check("Ghostty's themes sync, and show in the menu", (synced ?? 0) > 0
                && look.themes.count >= synced!, "\(String(describing: synced)) \(look.themes.count)")
        }
        check("the picked theme is found without Ghostty's folders", look.selectedTheme != nil, GhosttyApp.pickedTheme ?? "none")
        controller.show(.appearance)
        try? await Task.sleep(for: .milliseconds(400))
        snapshot("settings-fonts", of: settings)
        snapshot("list-font")
    }

    /// Agentz › Settings: ⌘, opens it, a shortcut typed in it goes to the
    /// menu and Help › Keyboard Shortcuts, ⌫ removes it, ⌘W closes it.
    private func settings(_ app: AppDelegate) async {
        guard let parent = window.window, let bindings = app.keyBindings else { return check("key bindings", false) }
        NSApp.activate()
        parent.makeKeyAndOrderFront(nil)
        _ = await wait(3) { NSApp.isActive && parent.isKeyWindow }
        window.focusTerminal()
        let tabs = workspace.tabs.count
        if let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber,
            context: nil, characters: ",", charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43
        ) {
            NSApp.sendEvent(event)
        }
        check("⌘, opens Settings", await wait(3) { NSApp.keyWindow?.windowController is SettingsWindowController })
        guard let settings = NSApp.keyWindow, let controller = settings.windowController as? SettingsWindowController else { return }
        try? await Task.sleep(for: .milliseconds(300))
        snapshot("settings-general", of: settings)
        for tab in [SettingsTabs.Tab.appearance, .agents] {
            controller.show(tab)
            try? await Task.sleep(for: .milliseconds(300))
            snapshot("settings-\(tab.rawValue.lowercased())", of: settings)
        }
        await fonts(settings, controller)
        controller.show(.shortcuts)
        try? await Task.sleep(for: .milliseconds(500))
        snapshot("settings-shortcuts", of: settings)

        let id = "focusList:"
        let rows = { shortcutGroups(NSApp.mainMenu!).flatMap(\.rows).filter { $0.action == "Go to Session List" }.map(\.keys) }
        check("Go to Session List starts at ⌘L", rows() == ["⌘L"], "\(rows())")
        let recorder = KeyRecorder()
        recorder.record = { bindings.set($0, $1) }
        func type(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: settings.windowNumber,
                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
            ) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        recorder.start(id)
        type("k", 40, [])
        try? await Task.sleep(for: .milliseconds(200))
        check("a key without ⌘ or ⌃ is not taken", recorder.id == id && !bindings.isChanged(id))
        type("k", 40, [.control, .option])
        check("a typed shortcut goes to the menu", await wait(2) { rows() == ["⌃⌥K"] }, "\(rows())")
        recorder.start(id)
        type("\u{7f}", 51, [])
        check("⌫ removes it from the menu", await wait(2) { rows().isEmpty && bindings.combo(id).isNone }, "\(rows())")
        bindings.resetAll()
        check("Reset All brings ⌘L back", rows() == ["⌘L"], "\(rows())")
        recorder.stop()

        check("⌘W in Settings says Close Window", {
            let item = NSMenuItem(title: "Close", action: #selector(AppDelegate.closeCurrent(_:)), keyEquivalent: "w")
            return app.validateMenuItem(item) && item.title == "Close Window"
        }())
        app.closeCurrent(nil)
        check("⌘W closes Settings, not a session", await wait(2) { !settings.isVisible } && workspace.tabs.count == tabs)

        controller.show(.general)
        _ = await wait(2) { settings.isKeyWindow }
        controller.show(.shortcuts)
        try? await Task.sleep(for: .milliseconds(200))
        type("\u{1b}", 53, [])
        check("⎋ closes Settings, not a session", await wait(2) { !settings.isVisible } && workspace.tabs.count == tabs)
    }

    private func commandPalette(_ app: AppDelegate) async {
        guard let parent = window.window else { return }
        window.focusTerminal()
        let responder = parent.firstResponder
        let tabs = workspace.tabs.count
        if let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber,
            context: nil, characters: "P", charactersIgnoringModifiers: "P", isARepeat: false, keyCode: 35
        ) {
            NSApp.sendEvent(event)
        }
        guard let field = await pickerField(), field.placeholderString == "Search commands…",
              let sheet = parent.attachedSheet
        else {
            check("⇧⌘P opens All Actions with the search field focused", false)
            return
        }
        check("⇧⌘P opens All Actions with the search field focused", true)
        snapshot("command-palette", of: sheet)
        app.showCommandPalette(nil)
        check("the palette cannot open over itself", parent.attachedSheet === sheet && sheet.attachedSheet == nil)

        func search(_ text: String) {
            field.stringValue = text
            (field.currentEditor() as? NSTextView)?.string = text
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        search("no command has this name")
        try? await Task.sleep(for: .milliseconds(100))
        press(.return, in: sheet)
        check("Return with no matches keeps the palette open", parent.attachedSheet === sheet)
        search("unsplit")
        try? await Task.sleep(for: .milliseconds(100))
        press(.return, in: sheet)
        check("an unavailable command cannot run", parent.attachedSheet === sheet && workspace.panes.split == nil)
        press(.escape, in: sheet)
        check("Escape returns focus to the original view", await wait(3) {
            parent.attachedSheet == nil && parent.firstResponder === responder
        })
        check("closing the palette runs nothing", workspace.tabs.count == tabs)

        app.showCommandPalette(nil)
        if let field = await pickerField(), let sheet = parent.attachedSheet {
            field.stringValue = "new shell"
            (field.currentEditor() as? NSTextView)?.string = "new shell"
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            try? await Task.sleep(for: .milliseconds(100))
            press(.return, in: sheet)
            check("a command can open its own sheet after the palette closes", await wait(3) {
                guard let next = parent.attachedSheet else { return false }
                return next !== sheet
            })
            if let next = parent.attachedSheet { press(.escape, in: next) }
            _ = await wait(3) { parent.attachedSheet == nil && parent.isKeyWindow }
        } else {
            check("the palette can open again", false)
        }

        // Only agentz's own commands: none of the standard macOS ones, nor
        // the ones AppKit adds by itself, such as Start Dictation.
        if let menu = NSApp.mainMenu {
            let titles = Set(PaletteCommand.collect(from: menu, owner: app, excluding: #selector(AppDelegate.showCommandPalette(_:))).map(\.title))
            let standard: Set = ["About Agentz", "Hide Agentz", "Quit Agentz", "Cut", "Copy", "Paste", "Select All",
                                 "Start Dictation…", "Emoji & Symbols", "Minimize", "Zoom", "Bring All to Front"]
            check("the palette lists no standard macOS commands", titles.isDisjoint(with: standard) && titles.contains("Split Right"),
                  "\(titles.intersection(standard).sorted())")
        }
    }

    /// ⌘E then Return goes to the session shown before, `back`, and again
    /// to `then`, the one shown now.
    private func sessionSwitcher(back: SessionKey, then: SessionKey) async {
        guard let parent = window.window else { return }
        func open() async -> NSWindow? {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber,
                context: nil, characters: "e", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14
            ) {
                NSApp.sendEvent(event)
            }
            guard let field = await pickerField(), field.placeholderString == "Search sessions…" else { return nil }
            return parent.attachedSheet
        }
        guard let sheet = await open() else { return check("⌘E opens Go to Session", false) }
        check("⌘E opens Go to Session", true)
        snapshot("session-switcher", of: sheet)
        press(.escape, in: sheet)
        check("closing Go to Session switches nothing", await wait(3) { parent.attachedSheet == nil } && workspace.current == then)
        for (key, name) in [(back, "goes to the session shown before"), (then, "goes back to the first one")] {
            guard let sheet = await open() else { return check("Go to Session opens again", false) }
            try? await Task.sleep(for: .milliseconds(100))
            press(.return, in: sheet)
            check("Return in Go to Session \(name)", await wait(3) {
                parent.attachedSheet == nil && workspace.current == key
            }, "\(String(describing: workspace.current))")
        }
    }

    private func sessionNotes(in folder: String) async {
        let ws = workspace
        let app = NSApp.delegate as! AppDelegate
        func editors(in view: NSView?) -> [NoteSourceTextView] {
            guard let view, !view.isHidden else { return [] }
            return (view as? NoteSourceTextView).map { [$0] } ?? view.subviews.flatMap { editors(in: $0) }
        }
        func buttons(_ kind: String = "note") -> [NSButton] { paneButtons(kind, in: window.window?.contentView) }
        func popup() -> NSWindow? { NSApp.windows.first { $0.identifier?.rawValue == "session-note-window" } }
        func escape(_ target: NSWindow?) {
            guard let target, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { return }
            target.sendEvent(event)
        }
        func scan(_ sessions: [Session], threads: [Int32: String] = [:], shells: [ShellProcess] = []) -> Scan {
            Scan(sessions: sessions, complete: true, shells: shells, newSessions: threads, limits: Limits(), worktrees: [], elsewhere: [], leftovers: [])
        }
        // Git actions use disposable repositories, never the user's checkout.
        let otherFolder = folder + "/other"
        try? FileManager.default.createDirectory(atPath: otherFolder, withIntermediateDirectories: true)
        for path in [folder, otherFolder] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = ["init", "-q", path]
            try? git.run()
            git.waitUntilExit()
        }
        ws.newSession(.codex, cwd: folder)
        guard let tab = ws.currentTab else { check("created note session", false); return }
        check("fake Codex starts", await wait(5) { tab.terminal?.pid != nil })
        let provisional = tab.key
        let terminalFrame = tab.content.paneView.frame
        check("agent pane offers Add Note without creating a note", buttons().count == 1 && buttons().first?.toolTip == "Add Note" && ws.notes.notes.isEmpty)
        check("Editor and Git buttons sit next to Note", buttons("editor").count == 1 && buttons("git").count == 1
              && buttons().first!.frame.maxX < buttons("editor").first!.frame.minX
              && buttons("editor").first!.frame.maxX < buttons("git").first!.frame.minX)
        check("Remind Me sits left of Note", buttons("remind").count == 1 && buttons("remind").first?.toolTip == "Remind Me"
              && buttons("remind").first!.frame.maxX < buttons().first!.frame.minX)
        check("Pop Out sits right of Git", buttons("popout").count == 1 && buttons("popout").first?.toolTip == "Pop Out Session"
              && buttons("git").first!.frame.maxX < buttons("popout").first!.frame.minX)
        ws.remind(tab.key, at: Date().addingTimeInterval(3600))
        check("a set reminder shows on its button", await wait(2) {
            buttons("remind").first?.toolTip?.hasPrefix("Reminds you") == true
        }, buttons("remind").first?.toolTip ?? "none")
        ws.cancelReminder(tab.key)
        check("a cancelled reminder leaves its button", await wait(2) { buttons("remind").first?.toolTip == "Remind Me" })
        let paneFrame = tab.content.paneView.frame
        // Then a line, and the window's buttons at the right end.
        let windowButtons = window.windowButtons?.frame ?? .zero
        check("the buttons sit at the top right, above the terminal, before the window's", buttons("popout").first.map {
            $0.frame.minY >= paneFrame.maxY && abs(windowButtons.minX - $0.frame.maxX - (2 * PaneViewController.buttonsLineGap + 1)) < 0.5
                && abs(windowButtons.maxX - paneFrame.maxX) < 0.5
        } ?? false, "\(buttons("popout").first?.frame ?? .zero) \(windowButtons) \(paneFrame)")
        buttons().first?.performClick(nil)
        check("note opens in a separate popup", await wait(3) { popup()?.isKeyWindow == true && !editors(in: popup()?.contentView).isEmpty })
        check("opening a note preserves the terminal's size", editors(in: window.window?.contentView).isEmpty && tab.content.paneView.frame == terminalFrame)
        popup()?.performClose(nil)
        check("closing an untouched note removes it", ws.notes.note(for: provisional) == nil)
        buttons().first?.performClick(nil)
        check("an empty note can be opened again", await wait(3) { !editors(in: popup()?.contentView).isEmpty })
        guard let editor = editors(in: popup()?.contentView).first,
              let note = ws.notes.note(for: provisional) else { check("note editor exists", false); return }
        popup()?.makeFirstResponder(editor)
        let markdown = "# Reconnect checks\n\n**Ready for review**\n\n- Test reconnect after sleep\n- Check timeout handling\n\n```swift\nlet retries = 3\n```\n"
        editor.insertText(markdown, replacementRange: NSRange(location: 0, length: 0))
        check("editor changes reach the note store", ws.notes.note(note.id)?.text == markdown)
        try? await Task.sleep(for: .milliseconds(150))
        editor.breakUndoCoalescing()
        editor.undoManager?.undo()
        check("native undo updates the note", ws.notes.note(note.id)?.text == "")
        editor.undoManager?.redo()
        check("native redo restores Markdown", ws.notes.note(note.id)?.text == markdown)
        escape(popup())
        check("Escape saves and closes from the text editor, keeping the session", popup()?.isVisible == false && ws.tabs.contains { $0 === tab } && ws.notes.note(note.id)?.text == markdown && !ws.notes.isDirty)
        buttons().first?.performClick(nil)
        check("pane button reopens the existing note", await wait(3) { editors(in: popup()?.contentView).first?.string == markdown })
        let real = SessionKey(.codex, "notes-smoke-thread")
        let session = Session(agent: .codex, id: real.id, title: "Reconnect after sleep", cwd: folder, originator: nil,
                              created: Date(), updated: Date(), inProject: true, branch: nil, pr: nil,
                              limit: nil, turnStarted: nil, action: nil, context: nil, model: nil, modelName: nil, effort: nil)
        if let pid = tab.terminal?.pid { ws.apply(scan([session], threads: [pid: real.id]), dir: ws.projectDir) }
        check("Codex discovery migrates the draft", ws.notes.note(for: real)?.id == note.id && ws.notes.note(for: provisional) == nil)
        check("the popup editor survives Codex discovery", editors(in: popup()?.contentView).first === editor)
        ws.filter = "timeout handling"
        check("session search includes notes", ws.rows.contains { $0.key == real })
        ws.filter = ""
        try? await Task.sleep(for: .milliseconds(300))
        snapshot("note-popup", of: popup())
        app.closeCurrent(nil)
        ws.split(.right)
        ws.newSession(.claude, cwd: otherFolder, inPlaceOfShell: true)
        guard let claude = ws.currentTab, let second = ws.ensureNote(claude.key) else { check("second note session", false); return }
        ws.notes.update(second, text: "# Review\n\nCheck the retry limit.")
        check("each split pane has Note, Editor and Git buttons", buttons().count == 2 && buttons("editor").count == 2 && buttons("git").count == 2)
        buttons().first { $0.tag == 1 }?.performClick(nil)
        check("second pane opens its own note", await wait(3) { editors(in: popup()?.contentView).first?.string == ws.notes.note(second)?.text })
        buttons().first { $0.tag == 0 }?.performClick(nil)
        check("other pane opens and focuses the correct session's note", await wait(3) { ws.panes.focused == 0 && editors(in: popup()?.contentView).first?.string == markdown })
        check("switching notes keeps both texts", ws.notes.note(second)?.text == "# Review\n\nCheck the retry limit." && ws.notes.note(note.id)?.text == markdown)
        snapshot("pane-split")
        app.closeCurrent(nil)
        snapshot("pane-actions")
        let orphan = ws.notes.create(for: SessionKey(.claude, "missing-session"), title: "Archived investigation", folder: folder)!
        ws.notes.update(orphan, text: "# Findings\n\nThis note remains after the session is gone.\n\n> Keep the retry delay bounded.\n\n[Reference](https://example.com)\n")
        ws.selection = SessionKey(.claude, "missing-session")
        app.editSessionNote(nil)
        check("unavailable session opens its note without resuming an agent", await wait(3) { editors(in: popup()?.contentView).first?.string == ws.notes.note(orphan)?.text && ws.tabs.count == 2 })
        app.closeCurrent(nil)
        app.showAllNotes(nil)
        check("All Notes opens separately", await wait(3) { NSApp.keyWindow?.title == "All Notes" })
        (NSApp.keyWindow?.windowController as? NotesWindowController)?.show(orphan)
        check("All Notes opens the selected orphan note", await wait(3) { editors(in: NSApp.keyWindow?.contentView).first?.string == ws.notes.note(orphan)?.text })
        check("All Notes includes unavailable sessions", ws.notes.notes.count == 3 && !ws.hasNoteSession(SessionKey(.claude, "missing-session")))
        check("All Notes close command is enabled", app.validateMenuItem(NSMenuItem(title: "Close", action: #selector(AppDelegate.closeCurrent(_:)), keyEquivalent: "w")))
        try? await Task.sleep(for: .milliseconds(300))
        snapshot("all-notes", of: NSApp.keyWindow)
        let library = NSApp.keyWindow?.windowController as? NotesWindowController
        let empty = ws.notes.create(for: SessionKey(.claude, "empty-library-note"), title: "Empty", folder: folder)!
        library?.show(empty)
        check("All Notes opens an empty draft", await wait(3) { editors(in: NSApp.keyWindow?.contentView).first?.string == "" })
        ws.notes.update(empty, text: " \n\t")
        library?.show(orphan)
        check("switching notes removes a whitespace-only draft", await wait(3) { ws.notes.note(empty) == nil })
        app.closeCurrent(nil)
        check("closing All Notes keeps both agent tabs", ws.tabs.contains { $0 === tab } && ws.tabs.contains { $0 === claude })
        app.showMailbox(nil)
        check("Agent Mailbox opens separately", await wait(3) { NSApp.keyWindow?.title == "Agent Mailbox" })
        check("Agent Mailbox close command is enabled", app.validateMenuItem(NSMenuItem(title: "Close", action: #selector(AppDelegate.closeCurrent(_:)), keyEquivalent: "w")))
        try? await Task.sleep(for: .milliseconds(1500))
        snapshot("mailbox", of: NSApp.keyWindow)
        app.closeCurrent(nil)
        check("closing Agent Mailbox keeps both agent tabs", await wait(3) { NSApp.keyWindow?.title != "Agent Mailbox" } && ws.tabs.contains { $0 === tab } && ws.tabs.contains { $0 === claude })
        ws.newSession(.shell, cwd: folder)
        guard let shell = ws.currentTab else { check("shell for linked notes", false); return }
        check("shell for linked notes starts", await wait(5) { shell.terminal?.pid != nil })
        check("bare shell has every pane button but Note", !buttons().contains { $0.tag == ws.panes.focused }
              && ["popout", "git", "editor", "remind"].allSatisfy { kind in buttons(kind).contains { $0.tag == ws.panes.focused } })
        if let pid = shell.terminal?.pid {
            let linked = SessionKey(.claude, "missing-session")
            ws.apply(scan([session], shells: [ShellProcess(pid: pid, agent: linked, foreground: nil)]), dir: ws.projectDir)
            buttons().first { $0.tag == ws.panes.focused }?.performClick(nil)
            check("shell button opens its linked agent's note", await wait(3) { editors(in: popup()?.contentView).first?.string == ws.notes.note(orphan)?.text })
            app.closeCurrent(nil)
            let next = SessionKey(.claude, "another-session")
            ws.apply(scan([session], shells: [ShellProcess(pid: pid, agent: next, foreground: nil)]), dir: ws.projectDir)
            check("shell reuse updates the note button", buttons().first { $0.tag == ws.panes.focused }?.toolTip == "Add Note")
            buttons().first { $0.tag == ws.panes.focused }?.performClick(nil)
            check("shell reuse opens a separate note for the new agent", await wait(3) { editors(in: popup()?.contentView).first?.string == "" && ws.notes.note(for: next) != nil })
            check("shell reuse keeps the original note", ws.notes.note(for: linked)?.id == orphan)
            popup()?.makeFirstResponder(nil)
            escape(popup())
            check("Escape outside the editor closes and removes the empty note", popup()?.isVisible == false && ws.notes.note(for: next) == nil)
        }
        ws.open(real)
        ws.focusPane(1)
        buttons("git").first { $0.tag == 0 }?.performClick(nil)
        check("Git button opens the clicked pane's repository", await wait(5) {
            ws.currentTab?.key.agent == .git && ws.currentTab?.git?.store.repositoryURL?.standardizedFileURL.resolvingSymlinksInPath().path
                == URL(fileURLWithPath: folder).standardizedFileURL.resolvingSymlinksInPath().path
        })
    }

    /// The shown buttons of one kind in the pane headers, e.g. "note".
    private func paneButtons(_ kind: String, in view: NSView?) -> [NSButton] {
        guard let view, !view.isHidden else { return [] }
        if let button = view as? NSButton, button.identifier?.rawValue.hasPrefix("session-\(kind)-") == true { return [button] }
        return view.subviews.flatMap { paneButtons(kind, in: $0) }
    }

    private func snapshot(_ name: String? = nil, of target: NSWindow? = nil) {
        guard var path = ProcessInfo.processInfo.environment["AGENTZ_SMOKE_SNAPSHOT"],
              let view = (target ?? window.window)?.contentView?.superview,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        if let name { path = (path as NSString).deletingPathExtension + "-\(name).png" }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// What a click on the session's row does.
    private func pick(_ key: SessionKey) {
        workspace.selection = key
        workspace.select(key)
    }

    /// `bounds` without the pane header on top, where a lone terminal goes.
    private func underHeader(_ bounds: NSRect?) -> NSRect? {
        bounds.map { NSRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height - PaneViewController.headerHeight) }
    }

    private func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failed = true }
        lines.append("\(ok ? "ok  " : "FAIL") \(name)\(ok || detail.isEmpty ? "" : " (\(detail))")")
    }

    private func wait(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let end = Date() + seconds
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
            workspace.tick()
        }
        return condition()
    }

    private func antigravity(in tmp: String) async {
        let ws = workspace
        let dir = Self.tempDirectory + "/antigravity"
        let first = SessionKey(.antigravity, "smoke-agy-first")
        let second = SessionKey(.antigravity, "smoke-agy-second")
        let files = FileManager.default
        defer { try? files.removeItem(atPath: dir) }
        for key in [first, second] {
            files.createFile(atPath: dir + "/presence/" + key.id + ".lock", contents: Data())
        }
        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        let cwd = URL(fileURLWithPath: tmp).absoluteString
        sqlite.arguments = [dir + "/conversation_summaries.db", """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT, title TEXT, preview TEXT, workspace_uris TEXT,
                raw_summary BLOB, parent_conversation_id TEXT, nesting_depth INTEGER
            );
            INSERT INTO conversation_summaries VALUES
                ('\(first.id)', 'First conversation', '', '["\(cwd)"]', NULL, '', 0),
                ('\(second.id)', 'Second conversation', '', '["\(cwd)"]', NULL, '', 0);
            """]
        do {
            try sqlite.run()
            sqlite.waitUntilExit()
        } catch {
            check("Antigravity fixture database", false, error.localizedDescription)
            return
        }
        guard sqlite.terminationStatus == 0 else {
            check("Antigravity fixture database", false)
            return
        }
        check("Antigravity discovers a summary-only database update", await wait(6) {
            ws.sessions.contains { $0.key == first } && ws.sessions.contains { $0.key == second }
        })

        ws.newSession(.antigravity, cwd: tmp)
        guard let tab = ws.currentTab, tab.key.agent == .antigravity, let terminal = tab.terminal else {
            check("Antigravity launches in Ghostty", false)
            return
        }
        defer { if ws.tabs.contains(where: { $0 === tab }) { ws.close(tab.key) } }
        let linked = await wait(6) {
            tab.key == first && ws.antigravityContext(for: first)?.used == 200
        }
        check("Antigravity links its first conversation and receives status", linked,
              "key=\(tab.key.id), running=\(tab.isRunning), screen=\(terminal.screenText()?.suffix(400) ?? "")")
        let arguments = try? String(contentsOfFile: dir + "/launch-args", encoding: .utf8)
        check("Antigravity launch installs the status line", arguments?.contains("--settings\n") == true
            && arguments?.contains("statusline") == true)
        guard linked else { return }
        terminal.run("/resume " + second.id)
        check("Antigravity follows /resume in the same terminal", await wait(6) {
            ws.currentTab === tab && tab.key == second && ws.antigravityContext(for: second)?.used == 200
        })
        ws.newSession(.shell, cwd: tmp)
        let other = ws.currentTab
        defer { if let other, other !== tab { ws.close(other.key) } }
        tab.turns.userInput()
        terminal.run("work")
        check("Antigravity becomes busy via its status line", await wait(3) { tab.isBusy })
        terminal.run("confirm")
        check("Antigravity asks for approval while the tab is hidden", await wait(3) {
            !tab.isBusy && ws.waitingMessages[second] == "Needs tool approval"
        })
        check("Antigravity has not reported completion at approval", !notices.contains {
            $0.key == second && $0.message == nil
        })
        terminal.run("approve")
        check("Antigravity resumes work after approval", await wait(3) { tab.isBusy })
        terminal.run("done")
        check("Antigravity posts one completion after approval", await wait(3) {
            !tab.isBusy && self.notices.filter { $0.key == second && $0.message == nil }.count == 1
        })
        ws.open(second)
        terminal.run("exit")
        check("Antigravity exits and leaves a shell", await wait(5) {
            !ws.tabs.contains { $0 === tab } && ws.currentTab?.placeholder == true
        })
        if let current = ws.currentTab, current.placeholder { ws.close(current.key) }
    }

    /// The field of the sheet that asks where to start, once it has the
    /// keyboard.
    private func pickerField() async -> NSTextField? {
        var field: NSTextField?
        _ = await wait(3) {
            let editor = self.window.window?.attachedSheet?.firstResponder as? NSTextView
            field = editor?.delegate as? NSTextField
            return field != nil
        }
        return field
    }

    private func finish(_ error: String?) {
        if let error {
            failed = true
            lines.append("FAIL \(error)")
        }
        lines.append(failed ? "FAIL" : "PASS")
        try? (lines.joined(separator: "\n") + "\n").write(toFile: logPath, atomically: true, encoding: .utf8)
        exit(failed ? 1 : 0)
    }
}

/// A left click at `point` in `view`, sent through the app like a real one.
@MainActor
private func click(_ view: NSView, at point: NSPoint) {
    guard let window = view.window else { return }
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let event = NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
        ) else { continue }
        NSApp.sendEvent(event)
    }
}

/// Presses the mouse at `start`, moves it to `end` and lets go.
@MainActor
private func drag(_ view: NSView, from start: NSPoint, to end: NSPoint) {
    guard let window = view.window else { return }
    let steps: [(NSEvent.EventType, NSPoint)] = [
        (.leftMouseDown, start), (.leftMouseDragged, NSPoint(x: (start.x + end.x) / 2, y: end.y)),
        (.leftMouseDragged, end), (.leftMouseUp, end),
    ]
    for (type, point) in steps {
        guard let event = NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        ) else { continue }
        NSApp.sendEvent(event)
    }
}

/// A point of `view` where a click would go to another view, if there is
/// one. Not at its edges, where the line between two panes takes clicks.
@MainActor
private func missedClick(_ view: NSView) -> NSPoint? {
    guard let content = view.window?.contentView else { return .zero }
    let b = view.bounds
    for y in [b.height * 0.25, b.midY, b.height * 0.75] {
        for x in stride(from: 6, through: b.width - 6, by: 8) {
            let p = view.convert(NSPoint(x: x, y: y), to: nil)
            let hit = content.hitTest(content.superview?.convert(p, from: nil) ?? p)
            if hit?.isDescendant(of: view) != true { return NSPoint(x: x, y: y) }
        }
    }
    return nil
}

/// One turn of the mouse wheel, up, over the middle of `view`, sent
/// through its window like a real one.
@MainActor
private func scroll(_ view: NSView) {
    guard let window = view.window,
          let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)
    else { return }
    // An event made this way has no window, so its place on the screen is
    // its place in the window. The screen's y runs down from the top.
    let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    cg.location = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
    guard let event = NSEvent(cgEvent: cg) else { return }
    window.sendEvent(event)
}

/// A key without user modifiers, sent to `window` like a real one.
@MainActor
private func press(_ key: Key, in window: NSWindow) {
    guard let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: key == .up || key == .down ? [.function, .numericPad] : [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: key.characters,
        charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.code
    ) else { return }
    window.sendEvent(event)
}

private enum Key {
    case `return`, escape, up, down

    var characters: String {
        switch self {
        case .return: "\r"
        case .escape: "\u{1b}"
        case .up: "\u{f700}"
        case .down: "\u{f701}"
        }
    }

    var code: UInt16 {
        switch self {
        case .return: 36
        case .escape: 53
        case .up: 126
        case .down: 125
        }
    }
}

/// The mouse moving to `point` in `view`, with no button down.
@MainActor
private func move(_ view: NSView, to point: NSPoint) {
    guard let window = view.window, let event = NSEvent.mouseEvent(
        with: .mouseMoved, location: view.convert(point, to: nil), modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        eventNumber: 0, clickCount: 0, pressure: 0
    ) else { return }
    view.mouseMoved(with: event)
}

/// The left button going down at `point` in `view`, and not coming up.
@MainActor
private func press(_ view: NSView, at point: NSPoint) {
    guard let window = view.window, let event = NSEvent.mouseEvent(
        with: .leftMouseDown, location: view.convert(point, to: nil), modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1
    ) else { return }
    NSApp.sendEvent(event)
}

@MainActor
private func descendants(of view: NSView) -> [NSView] {
    view.subviews + view.subviews.flatMap(descendants)
}

private func paneContainer(in view: NSView) -> PaneContainer? {
    if let pane = view as? PaneContainer { return pane }
    return view.subviews.lazy.compactMap(paneContainer).first
}

/// A session dragged from the list, as the pane area sees it, without the
/// mouse.
private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingLocation: NSPoint
    let draggingSource: Any?
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    /// `location` is in the window. A nil `source` is a drag from another app.
    init(_ key: SessionKey, at location: NSPoint, source: Any? = "agentz", windowID: UUID? = nil) {
        draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("agentz-smoke-drag-\(getpid())"))
        draggingPasteboard.clearContents()
        draggingPasteboard.setData(Data(SessionDrag.encoded(key, windowID: windowID).utf8), forType: SessionDrag.type)
        draggingLocation = location
        draggingSource = source
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .every }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to _: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options _: NSDraggingItemEnumerationOptions,
        for _: NSView?,
        classes _: [AnyClass],
        searchOptions _: [NSPasteboard.ReadingOptionKey: Any],
        using _: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

private func processName(_ pid: Int32) -> String? {
    var buf = [CChar](repeating: 0, count: 256)
    guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    return String(cString: buf)
}
