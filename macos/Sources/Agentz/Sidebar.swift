import AgentzCore
import AppKit
import SwiftUI

/// Where a menu command wants the keyboard focus in the sidebar.
@MainActor
@Observable
final class SidebarFocus {
    enum Target { case list, filter }
    private(set) var target: Target?
    private(set) var serial = 0

    func request(_ target: Target) {
        self.target = target
        serial += 1
    }
}

/// What the sidebar asks the app to do.
struct SidebarActions {
    var close: (SessionKey) -> Void
    /// Starts a session in `dir`. `repo` is the recent folder it was picked
    /// from, which goes to the top of the recent folders.
    var start: (_ agent: Agent, _ dir: String, _ repo: String) -> Void
    /// Asks for a folder to start the agent in.
    var chooseFolder: (Agent) -> String?
    /// Asks for a name and a place, and makes a new folder to start the
    /// agent in.
    var createFolder: (Agent) -> String?
    var recentFolders: () -> [String]
    var clearRecentFolders: () -> Void
    var notificationSettings: () -> Void
    /// Asks first, then stops these programs that were left running.
    var stopLeftovers: ([Leftover]) -> Void
    /// Asks where, then saves the session's conversation or terminal text.
    var saveContents: (SessionKey) -> Void
    var copyContents: (SessionKey) -> Void
    var editNote: (SessionKey) -> Void
    var allNotes: () -> Void
}

struct SidebarView: View {
    @Bindable var workspace: Workspace
    let look: Look
    let focus: SidebarFocus
    let actions: SidebarActions
    @FocusState private var listFocused: Bool
    @FocusState private var filterFocused: Bool
    @State private var actionLayout = RowActionLayout.onHover
    @State private var hovered: SessionKey?
    /// The row being dragged, to move it around the list.
    @State private var dragged: SessionKey?
    @State private var newWorktree: WorktreeRequest?
    @State private var cleanup: CleanupRequest?

    var body: some View {
        VStack(spacing: 0) {
            header
            list
            footer
        }
        .foregroundStyle(look.text)
        .background(look.sidebar.ignoresSafeArea())
        .tint(look.accent)
        .onGeometryChange(for: RowActionLayout.self, of: { RowActionLayout(width: $0.size.width) }) { actionLayout = $0 }
        .onChange(of: focus.serial) {
            switch focus.target {
            case .list: listFocused = true
            case .filter: filterFocused = true
            case nil: break
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    startButtons(fontSize: 12, chevrons: true)
                    startButtons(fontSize: 12)
                    startButtons(fontSize: 10)
                    startButtons(fontSize: 10, stacked: true)
                }
                // The buttons' hover padding, so the icon lines up with the
                // filter below.
                .padding(.leading, -5)
                PopUpButton(look: look, help: filterHelp, chevron: false, menu: filterMenu) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .foregroundStyle(workspace.repo == nil ? look.text : look.accent)
                }
                .fixedSize()
                .padding(.trailing, -5)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(look.secondary)
                TextField("Filter", text: $workspace.filter)
                    .textFieldStyle(.plain)
                    .focused($filterFocused)
                    .onSubmit { listFocused = true }
                    .onExitCommand {
                        workspace.filter = ""
                        listFocused = true
                    }
                if !workspace.filter.isEmpty {
                    Button { workspace.filter = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(look.secondary)
                }
            }
            .font(look.listFont(12))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(look.fieldBackground, in: RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("\(workspace.rows.count) sessions")
                    if let repo = workspace.repo {
                        Text("in \(repo.name)").foregroundStyle(look.accent)
                    }
                    Text("·")
                    Text("\(workspace.runningCount) running")
                    if !workspace.busyKeys.isEmpty {
                        Text("·")
                        Text("\(workspace.busyKeys.count) working").foregroundStyle(look.yellow)
                    }
                    let attention = workspace.attentionKeys.count
                    if attention > 0 {
                        Text("·")
                        AttentionListButton(workspace: workspace) {
                            Text(attention == 1 ? "1 needs you" : "\(attention) need you")
                                .fontWeight(.semibold)
                                .foregroundStyle(look.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                let bookmarks = workspace.range == .bookmarked
                Button(action: workspace.toggleBookmarkedRange) {
                    Image(systemName: bookmarks ? "bookmark.fill" : "bookmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(bookmarks ? look.accent : look.secondary)
                .help(bookmarks ? "Back to the other sessions" : "Bookmarked Sessions")
                .accessibilityLabel("Bookmarked Sessions")
                Button(action: actions.allNotes) {
                    Label("All Notes", systemImage: "note.text")
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("All Notes (⇧⌘M)")
            }
            .font(look.listFont(11))
            .foregroundStyle(look.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .sheet(item: $newWorktree) { request in
            NewWorktreeView(
                worktrees: request.repo.worktrees,
                current: worktree(containing: workspace.projectDir, in: request.repo.worktrees),
                created: { made in
                    actions.start(request.agent, made.path, request.repo.dir)
                    workspace.worktreeMade(made)
                },
                switchTo: { wt in actions.start(request.agent, wt.path, request.repo.dir) },
                close: { newWorktree = nil }
            )
            .lookWindowStyle()
        }
    }

    /// At the narrowest widths, put the names under the icons so they still fit.
    private func startButtons(fontSize: CGFloat, chevrons: Bool = false, stacked: Bool = false) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 1)) : AnyLayout(HStackLayout(spacing: 3))
        return HStack(spacing: 2) {
            ForEach(StartButtons.shared.shown(in: StartButtons.all), id: \.self) { agent in
                PopUpButton(look: look, help: startHelp(agent), chevron: chevrons, fill: true,
                            horizontalPadding: chevrons ? 5 : 1, menu: { startMenu(agent) }) {
                    layout {
                        agent.icon
                            .font(look.listFont(12, weight: .medium))
                            .foregroundStyle(look.color(for: agent))
                            .accessibilityHidden(true)
                        Text(agent == .antigravity ? "Agy" : agent.displayName)
                            .font(look.listFont(fontSize, weight: .medium))
                            .lineLimit(1)
                    }
                    .fixedSize()
                }
            }
        }
    }

    /// Where to start a new session: a recent folder, or in a git repo one
    /// of its worktrees.

    private func startHelp(_ agent: Agent) -> String {
        agent == .git
            ? "Open a repo's git in a tab of its own. Pick a repo, or a worktree of it."
            : "New \(agent.displayName) session. Pick a folder, or a worktree of a repo."
    }

    private func startMenu(_ agent: Agent) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // Git only opens in a repo.
        let repos = recentRepos(actions.recentFolders()).filter { agent != .git || !$0.worktrees.isEmpty }
        if !repos.isEmpty {
            menu.addItem(.sectionHeader(title: agent == .git ? "Open Git For" : "Start \(agent.displayName) In"))
            for repo in repos {
                let item = MenuAction(repo.name, detail: repo.parent) { actions.start(agent, repo.dir, repo.dir) }
                item.toolTip = tilde(repo.dir)
                if !repo.worktrees.isEmpty {
                    item.submenu = worktreeMenu(agent, repo)
                }
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        menu.addItem(MenuAction("Open Folder…") {
            if let dir = actions.chooseFolder(agent) { actions.start(agent, dir, dir) }
        })
        if agent != .git {
            menu.addItem(MenuAction("Create Folder…") {
                if let dir = actions.createFolder(agent) { actions.start(agent, dir, dir) }
            })
        }
        if !repos.isEmpty {
            menu.addItem(MenuAction("Clear Recent Folders", actions.clearRecentFolders))
        }
        return menu
    }

    private func worktreeMenu(_ agent: Agent, _ repo: RecentRepo) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: "Worktrees"))
        for wt in repo.worktrees where !wt.bare {
            var detail = wt.missing ? "folder is gone" : tilde(wt.path)
            if wt.locked { detail += " · locked" }
            let item = MenuAction(wt.label, detail: detail) { actions.start(agent, wt.path, repo.dir) }
            item.isEnabled = !wt.missing
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(MenuAction("New Worktree…") { newWorktree = WorktreeRequest(agent: agent, repo: repo) })
        if repo.worktrees.count > 1 {
            menu.addItem(MenuAction("Clean Up Worktrees…") { cleanup = CleanupRequest(repo: repo) })
        }
        return menu
    }

    private var filterHelp: String {
        let repo = workspace.repo.map { "Sessions in \($0.name) · \(tilde($0.root))" } ?? "Sessions from all repos"
        return "\(repo)\nWhich sessions to show"
    }

    private func filterMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: "Repos"))
        let all = MenuAction("All Repos") { workspace.repo = nil }
        all.state = workspace.repo == nil ? .on : .off
        menu.addItem(all)
        var repos = recentRepos(actions.recentFolders())
        // Keep a filtered repo that fell off the recent folders.
        if let current = workspace.repo, !repos.contains(where: { $0.root == current.root }) {
            repos.append(RecentRepo(dir: current.root, worktrees: listWorktrees(current.root)))
        }
        for repo in repos {
            let item = MenuAction(repo.name, detail: repo.parent) { workspace.repo = repo.filter }
            item.state = workspace.repo?.root == repo.root ? .on : .off
            item.toolTip = tilde(repo.root)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Sessions"))
        for range in SessionRange.allCases {
            let item = MenuAction(range.title) { workspace.range = range }
            item.state = workspace.range == range ? .on : .off
            if range == .all { item.keyEquivalent = "I" }
            menu.addItem(item)
        }
        return menu
    }

    // MARK: - List

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    // Active rows, then the rest, with a line between them.
                    let dividerAfter = Set(zip(workspace.rows, workspace.rows.dropFirst())
                        .filter { $0.group == 0 && $1.group == 1 }.map(\.0.key))
                    ForEach(workspace.rows) { row in
                        item(row)
                            // The rows of a split share one box.
                            .overlay {
                                if let part = row.box {
                                    BoxPartShape(part: part)
                                        .stroke(row.pane?.shown == true ? look.accent.opacity(0.6) : look.faint, lineWidth: 1)
                                        .padding(.horizontal, -3)
                                        .padding(.top, part == .top ? -3 : -1)
                                        .padding(.bottom, part == .bottom ? -3 : -1)
                                        .allowsHitTesting(false)
                                }
                            }
                            .padding(.top, row.box == .top ? 3 : 0)
                            .padding(.bottom, row.box == .bottom ? 3 : 0)
                            .id(row.key)
                        if dividerAfter.contains(row.key) {
                            Rectangle()
                                .fill(look.faint)
                                .frame(height: 1)
                                .padding(.horizontal, 2)
                                .padding(.vertical, 8)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.automatic)
            .overlay {
                if workspace.rows.isEmpty {
                    Text(emptyMessage)
                        .font(look.listFont(12))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(look.secondary)
                        .padding()
                }
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.pageUp) { move(-10) }
            .onKeyPress(.pageDown) { move(10) }
            .onKeyPress(.home) { move(-workspace.rows.count) }
            .onKeyPress(.end) { move(workspace.rows.count) }
            .onKeyPress(.return) {
                guard let key = workspace.selection else { return .ignored }
                workspace.open(key)
                return .handled
            }
            .onKeyPress(.escape) {
                guard workspace.currentTab != nil else { return .ignored }
                workspace.focusTerminal?()
                return .handled
            }
            .onChange(of: workspace.selection) { _, key in
                if let key { proxy.scrollTo(key) }
            }
        }
        .sheet(item: $cleanup) { request in
            CleanupWorktreesView(repo: request.repo) { removed, problems in
                workspace.requestScan?()
                if let problem = problems.first {
                    workspace.setStatus(problems.count > 1 ? "\(problem) (and \(problems.count - 1) more)" : problem)
                } else if removed > 0 {
                    workspace.setStatus(removed == 1 ? "Removed 1 worktree." : "Removed \(removed) worktrees.")
                }
            }
            .lookWindowStyle()
        }
    }

    private func item(_ row: Row) -> some View {
        let running = workspace.runningKeys.contains(row.key)
        let quit = workspace.quitKeys.contains(row.key)
        let closable = running || quit
        let compact = actionLayout == .menu
        let starts = StartButtons.shared.shown(in: RowButtons.order)
        let showsActions = (hovered == row.key || compact) && (!starts.isEmpty || closable)
        let actionWidth = compact ? RowButtons.size : RowButtons.width(starts.count, closable: closable)
        return RowView(
            row: row,
            look: look,
            selected: workspace.selection == row.key,
            listFocused: listFocused,
            isCurrent: workspace.isCurrent(row.key),
            inOtherPane: workspace.isInOtherPane(row.key),
            running: running,
            elsewhere: running ? nil : workspace.elsewhere[row.key],
            busy: workspace.busyKeys.contains(row.key),
            waiting: workspace.waitingMessages[row.key],
            quit: quit,
            snoozed: workspace.snoozed[row.key],
            reminder: workspace.reminders[row.key],
            reminded: workspace.remindedKeys.contains(row.key),
            limit: workspace.limitStops[row.key],
            continues: workspace.continueAtReset.contains(row.key),
            leftovers: workspace.leftovers[row.key] ?? [],
            messages: workspace.messageCounts[row.key],
            actionWidth: showsActions || actionLayout == .reserved ? actionWidth : 0,
            hovered: hovered == row.key,
            now: workspace.now,
            workspace: workspace,
            toggleContinue: running ? { workspace.setContinueAtReset(row.key, !workspace.continueAtReset.contains(row.key)) } : nil,
            note: workspace.notes.note(for: row.key),
            editNote: { actions.editNote(row.key) }
        )
        // Onto the terminal, to show it in a split, or onto another row
        // to move it there.
        .onDrag {
            dragged = row.key
            return SessionDrag.provider(row.key)
        }
        .onDrop(of: [SessionDrag.utType], delegate: RowDrop(target: row.key, workspace: workspace, dragged: $dragged))
        .onTapGesture(count: 2) { workspace.open(row.key) }
        .simultaneousGesture(TapGesture().onEnded {
            listFocused = true
            workspace.select(row.key)
        })
        .contextMenu { rowMenu(row) }
        // After the row's gestures, so a click on it does not also select
        // the row.
        .overlay(alignment: .trailing) {
            if showsActions {
                RowButtons(
                    look: look,
                    agents: starts,
                    closable: closable,
                    compact: compact,
                    start: { agent in workspace.newSession(agent, cwd: row.cwd) },
                    close: { actions.close(row.key) }
                )
                .padding(.trailing, 28)
            }
        }
        // Around the button too, or moving onto it would leave the row and
        // hide it.
        .onHover { inside in
            if inside {
                hovered = row.key
            } else if hovered == row.key {
                hovered = nil
            }
        }
    }

    /// Moves the selection like arrow keys in a list.
    private func move(_ delta: Int) -> KeyPress.Result {
        let rows = workspace.rows
        guard !rows.isEmpty else { return .ignored }
        let at = rows.firstIndex { $0.key == workspace.selection } ?? (delta > 0 ? -1 : rows.count)
        workspace.select(rows[min(max(at + delta, 0), rows.count - 1)].key, activateDetached: false)
        return .handled
    }

    @ViewBuilder
    private func rowMenu(_ row: Row) -> some View {
        let key = row.key
        if row.missing {
            // Its transcript is gone: there is nothing to resume.
            Button("Remove Bookmark") { workspace.toggleBookmark(key) }
            Button("Copy Session ID") { copy(key.id) }
        } else {
            sessionMenu(row)
        }
    }

    @ViewBuilder
    private func sessionMenu(_ row: Row) -> some View {
        let key = row.key
        let running = workspace.runningKeys.contains(key)
        Button(running ? "Show" : workspace.elsewhere[key] != nil ? "Fork…" : "Resume") { workspace.open(key) }
        if running {
            if workspace.isDetached(key) {
                Button("Dock in Main Window") { workspace.dock(key) }
            } else {
                Button("Pop Out Session") { workspace.popOut(key) }
            }
        }
        if let key = workspace.agentKey(key) {
            Button(workspace.notes.note(for: key) == nil ? "Add Note" : "Edit Note") { actions.editNote(key) }
            Button(workspace.bookmarks.contains(key) ? "Remove Bookmark" : "Bookmark") { workspace.toggleBookmark(key) }
                .disabled(workspace.bookmarks.isReadOnly)
        }
        // A git tab is never in a split.
        if key.agent != .git {
            let splittable = workspace.canOpenInSplit(key)
            Button("Open in Split Right") { workspace.openInSplit(key, .right) }
                .disabled(!splittable)
            Button("Open in Split Down") { workspace.openInSplit(key, .down) }
                .disabled(!splittable)
        }
        if running || workspace.quitKeys.contains(key) {
            Button("Close") { actions.close(key) }
        }
        if workspace.snoozed[key] != nil {
            Button("Remind Me Now") { workspace.endSnooze(key) }
        } else if workspace.wantsUser(key) {
            Menu("Remind Me Later") {
                ForEach(laterTimes(), id: \.0) { title, date in
                    Button(title) { workspace.snooze(key, until: date) }
                }
            }
        } else {
            // Any other session, whatever it does: it wants the user then.
            Menu(workspace.reminders[key] == nil ? "Remind Me" : "Change Reminder") {
                ForEach(laterTimes(), id: \.0) { title, date in
                    Button(title) { workspace.remind(key, at: date) }
                }
            }
        }
        if let date = workspace.reminders[key] {
            Button("Cancel Reminder (\(clockTime(date)))") { workspace.cancelReminder(key) }
        }
        if running, let limit = workspace.limitStops[key], let reset = limit.reset {
            if workspace.continueAtReset.contains(key) {
                Button("Don't Continue When the Rate Limit Resets") { workspace.setContinueAtReset(key, false) }
            } else {
                Button("Continue When the Rate Limit Resets (\(clockTime(reset)))") { workspace.setContinueAtReset(key, true) }
            }
        }
        if let left = workspace.leftovers[key], !left.isEmpty {
            Button("Stop Leftover Processes") { actions.stopLeftovers(left) }
        }
        let threads = workspace.tabs.first { $0.shows(key) && $0.isRunning }
            .flatMap { workspace.mailboxThreads[$0.tabId] } ?? []
        if !threads.isEmpty {
            if threads.count == 1, let thread = threads.first {
                Button(thread.paused ? "Resume Thread" : "Pause Thread") {
                    workspace.setThreadPaused(thread, paused: !thread.paused)
                }
            } else {
                Menu("Message Threads") {
                    ForEach(threads, id: \.threadId) { thread in
                        let action = thread.paused ? "Resume" : "Pause"
                        Button("\(action) #\(thread.latestId) · \(MailboxFormat.oneLine(thread.preview))") {
                            workspace.setThreadPaused(thread, paused: !thread.paused)
                        }
                    }
                }
            }
        }
        if running, let counts = workspace.messageCounts[key], counts.paused > 0,
           threads.count != 1 || threads.first?.paused != true {
            Button("Resume Paused Messages (\(counts.paused))") { workspace.resumePausedMessages(for: key) }
        }
        Divider()
        ForEach([Agent.claude, .codex, .antigravity, .shell, .git], id: \.self) { agent in
            Button(agent.newHere) { workspace.newSession(agent, cwd: row.cwd) }
        }
        Divider()
        Button("Open in Finder") {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: row.cwd)
        }
        Button(EditorSettings.shared.editor.openTitle) {
            let folder = URL(fileURLWithPath: row.cwd)
            Task {
                do { try await EditorLauncher().openRepository(at: folder) }
                catch { workspace.setStatus(error.localizedDescription) }
            }
        }
        if let pr = row.pr, let url = URL(string: pr.url) {
            Button("Open Pull Request #" + String(pr.number)) { NSWorkspace.shared.open(url) }
        }
        Button("Copy Folder Path") { copy(row.cwd) }
        if key.agent != .shell, !key.id.hasPrefix("new-") {
            Button("Copy Session ID") { copy(key.id) }
        }
        if let peerId = workspace.peerId(for: key) {
            Button("Copy Peer ID") { copy(peerId) }
        }
        if let name = row.sessionName {
            Button("Copy Session Name") { copy(name) }
        }
        if workspace.hasContents(key) {
            Divider()
            Button("Save Session Contents…") { actions.saveContents(key) }
            Button("Copy Session Contents") { actions.copyContents(key) }
        }
    }

    /// When "Remind Me Later" can bring a session back, with their titles.
    private var emptyMessage: String {
        if !workspace.loaded { return "Loading sessions…" }
        switch workspace.range {
        case .active: return "No running sessions.\nShow all with ⇧⌘I."
        case .today: return "No sessions today.\nShow all with ⇧⌘I."
        case .week: return "No sessions in the last 7 days.\nShow all with ⇧⌘I."
        case .month: return "No sessions in the last 30 days.\nShow all with ⇧⌘I."
        case .bookmarked:
            if workspace.bookmarks.bookmarks.isEmpty {
                return workspace.bookmarks.problem ?? "No bookmarks yet.\nBookmark a session from its menu, or with ⇧⌘B."
            }
        case .all: break
        }
        if let repo = workspace.repo { return "No sessions in \(repo.name).\nShow all repos from the filter menu." }
        return "No sessions"
    }

    // MARK: - Footer

    private var footer: some View {
        let now = unixNow()
        // An agent whose button is off in Settings hides its limits too.
        let usage = [(Agent.claude, workspace.limits.claude), (Agent.codex, workspace.limits.codex),
                     (Agent.antigravity, workspace.limits.antigravity)]
            .compactMap { agent, u in u.map { (agent, $0) } }
            .filter { StartButtons.shared.isShown($0.0) }
        return VStack(alignment: .leading, spacing: 10) {
            if let status = workspace.status {
                Label(status, systemImage: "info.circle")
                    .font(look.listFont(11))
                    .foregroundStyle(look.yellow)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if workspace.notificationsOff {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "bell.slash")
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Notifications are off for agentz.")
                        Button("Turn On in System Settings…", action: actions.notificationSettings)
                            .buttonStyle(.link)
                    }
                }
                .font(look.listFont(11))
                .foregroundStyle(look.secondary)
            }
            if workspace.messagingPaused {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "pause.circle")
                    Text("Agent messaging is paused.")
                    Button("Resume") { workspace.toggleMessagingPaused() }
                        .buttonStyle(.link)
                }
                .font(look.listFont(11))
                .foregroundStyle(look.yellow)
            }
            if !workspace.leftovers.isEmpty {
                leftoversLine
            }
            if !usage.isEmpty {
                UsageView(usage: usage, now: now, look: look)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) {
            if !usage.isEmpty || workspace.status != nil || workspace.notificationsOff
                || workspace.messagingPaused || !workspace.leftovers.isEmpty
            {
                Rectangle().fill(look.divider).frame(height: 1)
            }
        }
    }

    /// How many programs were left running and how much memory they hold.
    /// A click lists them, to stop one or all.
    private var leftoversLine: some View {
        let all = workspace.leftovers.values.flatMap(\.self)
        let memory = all.reduce(0) { $0 + $1.memory }
        return PopUpButton(
            look: look,
            help: "Programs started in the background in a session's folder, which still run. Click to stop them.",
            menu: leftoversMenu
        ) {
            Image(systemName: "memorychip")
            Text("\(all.count == 1 ? "1 program" : "\(all.count) programs") left running · \(memorySize(memory))")
                .lineLimit(1)
        }
        .font(look.listFont(11))
        .foregroundStyle(look.secondary)
        .padding(.leading, -5)
    }

    private func leftoversMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: "Left Running · Click One to Stop It"))
        let all = workspace.leftovers.flatMap { key, programs in programs.map { (key, $0) } }
            .sorted { $0.1.memory > $1.1.memory }
        for (key, program) in all {
            let title = workspace.rows.first { $0.key == key }?.title
                ?? workspace.sessions.first { $0.key == key }?.title ?? key.agent.displayName
            let item = MenuAction(program.command, detail: "\(memorySize(program.memory)) · \(short(title, 40))") {
                actions.stopLeftovers([program])
            }
            item.toolTip = "In \(tilde(program.cwd)), for \(elapsed(Date().timeIntervalSince(program.started)))"
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(MenuAction(all.count == 1 ? "Stop It…" : "Stop All…") { actions.stopLeftovers(all.map(\.1)) })
        return menu
    }
}

/// One part of the box around the rows of a split's sessions. The top part
/// has no bottom edge, the bottom part no top edge, and a middle part only
/// its sides, so together they make one box.
private struct BoxPartShape: Shape {
    let part: BoxPart

    func path(in rect: CGRect) -> Path {
        // Inside the rect, so the line is not cut off.
        let r = rect.insetBy(dx: 0.5, dy: 0)
        var path = Path()
        guard part != .middle else {
            path.move(to: CGPoint(x: r.minX, y: r.minY))
            path.addLine(to: CGPoint(x: r.minX, y: r.maxY))
            path.move(to: CGPoint(x: r.maxX, y: r.minY))
            path.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            return path
        }
        let radius: CGFloat = 10
        let closed = part == .top ? r.minY + 0.5 : r.maxY - 0.5
        let open = part == .top ? r.maxY : r.minY
        path.move(to: CGPoint(x: r.minX, y: open))
        path.addArc(tangent1End: CGPoint(x: r.minX, y: closed), tangent2End: CGPoint(x: r.maxX, y: closed), radius: radius)
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: closed), tangent2End: CGPoint(x: r.maxX, y: open), radius: radius)
        path.addLine(to: CGPoint(x: r.maxX, y: open))
        return path
    }
}

/// A repo to make a new worktree in, and the agent to start there.
private struct WorktreeRequest: Identifiable {
    let id = UUID()
    let agent: Agent
    let repo: RecentRepo
}

/// A repo whose worktrees to clean up.
private struct CleanupRequest: Identifiable {
    let id = UUID()
    let repo: RecentRepo
}

private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

// MARK: - Row

private struct RowView: View {
    let row: Row
    let look: Look
    let selected: Bool
    let listFocused: Bool
    /// Shown in the pane the user works in.
    let isCurrent: Bool
    /// Shown in the other pane of a split.
    let inOtherPane: Bool
    let running: Bool
    /// It runs in another app, and not here.
    let elsewhere: RunningElsewhere?
    let busy: Bool
    /// What the agent said when it finished or asked something while the
    /// user was away.
    let waiting: String?
    /// The agent quit while the user was away.
    let quit: Bool
    /// It wants the user, put off until then.
    let snoozed: Date?
    /// The user asked to be reminded of it then.
    let reminder: Date?
    /// Its reminder went off, and the user has not looked at it since.
    let reminded: Bool
    /// The agent stopped at the rate limit.
    let limit: LimitInfo?
    /// It gets `continue` once the limit resets.
    let continues: Bool
    /// Programs left running in its folder.
    let leftovers: [Leftover]
    /// Unread and paused inter-agent mailbox messages for this session.
    let messages: TabMessageCounts?
    let actionWidth: CGFloat
    let hovered: Bool
    let now: Date
    let workspace: Workspace
    /// Turns `continues` on or off; nil when no agent of ours runs it.
    let toggleContinue: (() -> Void)?
    var note: SessionNote? = nil
    var editNote: () -> Void = {}

    private var context: ContextWindow? {
        workspace.antigravityContext(for: row.key) ?? row.context
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            row.key.agent.icon
                .font(look.listFont(13))
                .foregroundStyle(look.color(for: row.key.agent))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.title)
                        .font(look.listFont(12.5, weight: isCurrent || inOtherPane || attention != nil ? .semibold : .regular))
                        .foregroundStyle(running || selected || attention != nil ? look.text : look.text.opacity(0.75))
                        .lineLimit(1)
                    if let note {
                        Button(action: editNote) { Image(systemName: "note.text") }
                            .buttonStyle(.plain)
                            .font(look.listFont(10))
                            .foregroundStyle(look.accent)
                            .help(note.preview.isEmpty ? "Edit note" : note.preview)
                            .accessibilityLabel("Edit note")
                    }
                    if let pane = row.pane {
                        SplitPaneIcon(pane: pane, color: pane.shown ? look.accent : look.secondary)
                            .help(pane.help)
                    }
                    if workspace.isDetached(row.key) {
                        Image(systemName: "macwindow.on.rectangle")
                            .foregroundStyle(look.secondary)
                            .help("Open in a separate window")
                            .accessibilityLabel("Open in a separate window")
                    }
                    if let reminder {
                        Image(systemName: "alarm")
                            .font(look.listFont(9.5))
                            .foregroundStyle(look.secondary)
                            .help("Reminds you \(atTime(reminder, now: now))")
                            .accessibilityLabel("Reminds you \(atTime(reminder, now: now))")
                    }
                    if row.bookmarked {
                        Image(systemName: "bookmark.fill")
                            .font(look.listFont(9))
                            .foregroundStyle(look.secondary)
                            .help("Bookmarked")
                    }
                    if let messages, messages.paused > 0 {
                        Button { workspace.resumePausedMessages(for: row.key) } label: {
                            HStack(spacing: 2) {
                                Image(systemName: "envelope.badge")
                                Text("\(messages.paused)")
                            }
                            .font(look.listFont(9.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(look.yellow)
                        }
                        .buttonStyle(.plain)
                        .help(messages.paused == 1
                            ? "1 paused message. Click to resume its thread."
                            : "\(messages.paused) paused messages. Click to resume their threads.")
                        .accessibilityLabel("Resume paused messages")
                    }
                    if let messages, messages.unread > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "envelope.fill")
                            Text("\(messages.unread)")
                        }
                        .font(look.listFont(9.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(look.accent)
                        .help(messages.unread == 1
                            ? "1 unread agent message"
                            : "\(messages.unread) unread agent messages")
                    }
                }
                details
                status
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
            .padding(.trailing, actionWidth)
            Color.clear.frame(width: 16, height: 16)
                .overlay { state }
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(background, in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .leading) {
            if isCurrent || inOtherPane {
                Capsule()
                    .fill(isCurrent ? look.accent : look.faint)
                    .frame(width: 3)
                    .padding(.vertical, 7)
                    .offset(x: -1)
            }
        }
        .contentShape(Rectangle())
        .help(row.help)
    }

    /// Where and when it last ran, its pull request and how full its
    /// context is. Always shown, so the repo and branch of every session
    /// can be seen. The place and branch are cut short first.
    private var details: some View {
        HStack(spacing: 0) {
            Group {
                if let branch = row.branch {
                    Text("\(row.place) · \(Image(systemName: "arrow.triangle.branch")) \(branch)")
                } else {
                    Text(row.place)
                }
            }
            .lineLimit(1)
            if let git = row.git {
                // When a git tab was opened says nothing about the repository.
                if !git.summary.isEmpty {
                    Text(" · \(git.summary)")
                        .fixedSize()
                        .help(git.help)
                }
            } else if !working || row.turnStarted == nil {
                // A working turn tells how long it has gone on below.
                Text(" · \(age(now: now, row.updated))")
                    .fixedSize()
            }
            if let pr = row.pr {
                Text(" · ").fixedSize()
                PullRequestLink(pr: pr, look: look)
            }
            if let context {
                Text(" · ").fixedSize()
                ContextGauge(context: context, agent: row.key.agent, look: look)
            }
            if !leftovers.isEmpty {
                Text(" · ").fixedSize()
                Label(memorySize(leftovers.reduce(0) { $0 + $1.memory }), systemImage: "memorychip")
                    .labelStyle(.titleAndIcon)
                    .fixedSize()
                    .help("Left running in its folder:\n" + leftovers.map {
                        "\($0.command): \(memorySize($0.memory)), for \(elapsed(now.timeIntervalSince($0.started)))"
                    }.joined(separator: "\n"))
            }
        }
        .font(look.listFont(11))
        .foregroundStyle(look.secondary)
    }

    /// Its agent works, here or in another app.
    private var working: Bool {
        row.key.agent != .shell && (busy || elsewhere?.busy == true)
    }

    /// A line under `details` for what goes on now: what it wants from the
    /// user, a stop at the rate limit, or the tool its agent works with.
    /// Left out when nothing goes on, so a quiet session takes two lines.
    @ViewBuilder
    private var status: some View {
        if let attention {
            HStack(spacing: 0) {
                Text(attention.message)
                    .foregroundStyle(attention.color)
                    .lineLimit(1)
                continueLink
            }
            .font(look.listFont(11, weight: .medium))
        } else if let snoozed {
            Text("Reminds you \(atTime(snoozed, now: now))")
                .font(look.listFont(11))
                .foregroundStyle(look.secondary)
                .lineLimit(1)
        } else if let limitText {
            HStack(spacing: 0) {
                Text(limitText)
                    .foregroundStyle(look.yellow)
                    .lineLimit(1)
                continueLink
            }
            .font(look.listFont(11))
        } else if working {
            activity
        } else if row.missing {
            Text("Session unavailable · \(tilde(row.cwd))")
                .font(look.listFont(11))
                .foregroundStyle(look.secondary)
                .lineLimit(1)
        }
    }

    /// What the agent does: the last tool it called and how long the turn
    /// has gone on.
    private var activity: some View {
        HStack(spacing: 0) {
            Group {
                if let action = row.action {
                    Text("\(Image(systemName: action.kind.symbol)) \(action.detail)")
                        .help("\(action.kind.title): \(action.detail)")
                } else {
                    Text("Working")
                }
            }
            .lineLimit(1)
            if let started = row.turnStarted {
                Text(" · \(goingOn(now.timeIntervalSince(started)))")
                    .fixedSize()
                    .help("Working since \(clockTime(started, now: now))")
            }
        }
        .font(look.listFont(11))
        .foregroundStyle(look.secondary)
    }

    /// Why the user should look at it, if they should. A stop at the rate
    /// limit says so, and when the limit resets.
    private var attention: (message: String, color: Color)? {
        if snoozed != nil { return nil }
        if quit { return ("Quit while you were away", look.red) }
        if let waiting { return (limitText ?? waiting, look.accent) }
        if reminded { return (Workspace.reminderMessage, look.accent) }
        return nil
    }

    /// The rate limit it stopped at, while its agent runs.
    private var limitText: String? {
        guard let limit, running || elsewhere != nil else { return nil }
        guard let reset = limit.reset else { return "Stopped at the rate limit" }
        let future = reset > now
        if continues {
            return future ? "Rate limit · continues in \(until(UInt64(reset.timeIntervalSince(now))))"
                : "Rate limit reset · continues soon"
        }
        return future ? "Rate limit · resets in \(until(UInt64(reset.timeIntervalSince(now))))" : "The rate limit reset \(age(now: now, reset))"
    }

    /// Turns `continue` at the reset on or off, after the limit line.
    @ViewBuilder
    private var continueLink: some View {
        if limitText != nil, let reset = limit?.reset, let toggleContinue {
            Text(" · ").foregroundStyle(look.secondary).fixedSize()
            LinkButton(
                title: continues ? "Cancel" : reset > now ? "Continue then" : "Continue now",
                help: continues ? "Don't type “continue” when the rate limit resets"
                    : "Type “continue” into it when the rate limit resets",
                look: look,
                action: toggleContinue
            )
        }
    }

    private var background: Color {
        if selected { return listFocused ? look.selection : look.hover.opacity(1.6) }
        if let attention { return attention.color.opacity(hovered ? 0.2 : 0.14) }
        return hovered ? look.hover : .clear
    }

    /// What wants the user comes first: an agent can ask for permission
    /// while it still reports work.
    @ViewBuilder
    private var state: some View {
        if let snoozed {
            Image(systemName: "moon.zzz")
                .font(look.listFont(11))
                .foregroundStyle(look.secondary)
                .help("Put off until \(clockTime(snoozed, now: now))")
        } else if quit {
            badge("exclamationmark", look.red)
                .help("Quit while you were away. Open it to resume.")
        } else if let waiting {
            badge("bell.fill", look.accent)
                .help(waiting)
        } else if reminded {
            badge("bell.fill", look.accent)
                .help("You asked to be reminded of this session.")
        } else if busy {
            ProgressView()
                .controlSize(.mini)
                .tint(look.yellow)
                .help("Working")
        } else if running {
            Circle()
                .fill(look.green)
                .frame(width: 7, height: 7)
                .help("Running, waiting for you")
        } else if let elsewhere {
            if elsewhere.busy {
                ProgressView()
                    .controlSize(.mini)
                    .tint(look.secondary)
                    .help("Working in \(elsewhere.appName)")
            } else {
                Image(systemName: "macwindow")
                    .font(look.listFont(10))
                    .foregroundStyle(look.secondary)
                    .help("Running in \(elsewhere.appName)")
            }
        }
    }
}

extension ActionKind {
    var symbol: String {
        switch self {
        case .command: "terminal"
        case .read: "doc.text"
        case .edit: "pencil"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .agent: "person.2"
        case .tool: "wrench.and.screwdriver"
        }
    }

    var title: String {
        switch self {
        case .command: "Command"
        case .read: "Read"
        case .edit: "Edit"
        case .search: "Search"
        case .web: "Web"
        case .agent: "Sub-agent"
        case .tool: "Tool"
        }
    }
}

extension RowView {
    /// A symbol in a filled circle.
    fileprivate func badge(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol)
            .font(look.listFont(8.5, weight: .bold))
            .foregroundStyle(look.background)
            .frame(width: 16, height: 16)
            .background(color, in: Circle())
    }
}

/// A small text button in a row, like a link.
private struct LinkButton: View {
    let title: String
    let help: String
    let look: Look
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .underline(hovered)
                .foregroundStyle(hovered ? look.accent : look.secondary)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovered = $0 }
        .help(help)
    }
}

/// How full a session's context window is: a ring and the percent used, or
/// only the tokens when the window's size is not known.
struct ContextGauge: View {
    let context: ContextWindow
    let agent: Agent
    let look: Look

    var body: some View {
        HStack(spacing: 3) {
            if let fraction {
                ZStack {
                    Circle().stroke(look.faint, lineWidth: 1.5)
                    Circle()
                        .trim(from: 0, to: min(fraction, 1))
                        .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 8, height: 8)
                Text("\(percent)%")
            } else {
                Image(systemName: "circle.dashed")
                    .font(look.listFont(8))
                Text(tokenCount(context.used))
            }
        }
        .monospacedDigit()
        .foregroundStyle(color)
        .fixedSize()
        .help(help)
    }

    private var fraction: Double? {
        guard let size = context.size, size > 0 else { return nil }
        return Double(context.used) / Double(size)
    }

    private var percent: Int { Int(((fraction ?? 0) * 100).rounded()) }

    /// Like the rate limits: yellow when 20% is left, red when 10% is.
    private var color: Color {
        guard let fraction else { return look.secondary }
        return fraction >= 0.9 ? look.red : fraction >= 0.8 ? look.yellow : look.secondary
    }

    private var help: String {
        let used = tokenCount(context.used)
        if let size = context.size {
            return "Context: \(used) of \(tokenCount(size)) tokens (\(percent)%)"
        }
        let size = agent == .claude
            ? "Claude tells its size only to agentz's status line, which this session did not run. "
                + "Installing it in Agentz › Settings… › General › Status Line adds it to sessions started outside agentz."
            : "Its size is not known."
        return "Context: \(used) tokens\n\(size)"
    }
}

/// A session's pull request. A click opens it in the browser.
private struct PullRequestLink: View {
    let pr: PullRequest
    let look: Look
    @State private var hovered = false

    var body: some View {
        if let url = URL(string: pr.url) {
            Button { NSWorkspace.shared.open(url) } label: {
                Text(verbatim: "#\(pr.number)")
                    .underline(hovered)
                    .foregroundStyle(hovered ? look.accent : look.secondary)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hovered = $0 }
            .help("Open pull request #\(String(pr.number))\n\(pr.url)")
        }
    }
}

extension SplitPane {
    /// Where the pane is, e.g. "top right": by its edges that are the pane
    /// area's.
    var place: String {
        let f = frames[index]
        let close: CGFloat = 0.0001
        func side(_ low: Bool, _ high: Bool, _ lowName: String, _ highName: String) -> String? {
            switch (low, high) {
            case (true, true): nil
            case (true, false): lowName
            case (false, true): highName
            case (false, false): "middle"
            }
        }
        let horizontal = side(f.minX < close, f.maxX > 1 - close, "left", "right")
        let vertical = side(f.maxY > 1 - close, f.minY < close, "top", "bottom")
        let parts = [vertical, horizontal].compactMap(\.self)
        return parts == ["middle", "middle"] ? "middle" : parts.joined(separator: " ")
    }

    var help: String {
        shown ? "In the \(place) pane of the split on screen" : "In the \(place) pane of a split. Pick it to show the split."
    }
}

/// A small map of a split: each pane's outline, with this row's filled in.
private struct SplitPaneIcon: View {
    let pane: SplitPane
    let color: Color

    var body: some View {
        Canvas { context, size in
            for (i, f) in pane.frames.enumerated() {
                // y goes down here.
                let r = CGRect(x: f.minX * size.width, y: (1 - f.maxY) * size.height,
                               width: f.width * size.width, height: f.height * size.height)
                    .insetBy(dx: 0.75, dy: 0.75)
                let path = Path(roundedRect: r, cornerRadius: 1.5)
                if i == pane.index { context.fill(path, with: .color(color)) }
                context.stroke(path, with: .color(color), lineWidth: 1)
            }
        }
        .frame(width: 14, height: 10)
        .accessibilityHidden(true)
    }
}

private enum RowActionLayout {
    case menu, onHover, reserved

    init(width: CGFloat) {
        // The default 260-point sidebar fits all six buttons on hover.
        // Wider rows can keep that space reserved even before hovering.
        if width < 250 { self = .menu }
        else if width < 380 { self = .onHover }
        else { self = .reserved }
    }
}

/// The buttons on a hovered row: start a new session or open Git in its
/// folder, and stop the session's agent or shell, like File › Close Session.
private struct RowButtons: View {
    let look: Look
    /// What it can start, without those turned off in Settings.
    let agents: [Agent]
    let closable: Bool
    let compact: Bool
    let start: (Agent) -> Void
    let close: () -> Void

    static let size: CGFloat = 22
    static let order: [Agent] = [.claude, .codex, .antigravity, .git, .shell]

    static func width(_ starts: Int, closable: Bool) -> CGFloat {
        size * CGFloat(starts + (closable ? 1 : 0))
    }

    var body: some View {
        if compact {
            Menu {
                ForEach(agents, id: \.self) { agent in
                    Button(agent.newHere) { start(agent) }
                }
                if closable {
                    if !agents.isEmpty { Divider() }
                    Button("Close Session", action: close)
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: Self.size, height: Self.size)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Session actions")
        } else {
            buttons
        }
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            ForEach(agents, id: \.self) { agent in
                RowButton(look: look, help: agent.newHere, action: { start(agent) }) { _ in
                    agent.icon
                        .font(look.listFont(13))
                        .foregroundStyle(look.color(for: agent))
                }
            }
            if closable {
                RowButton(look: look, help: "Close Session", action: close) { hovered in
                    Image(systemName: "xmark")
                        .font(look.listFont(11, weight: .bold))
                        .foregroundStyle(hovered ? look.text : look.secondary)
                }
            }
        }
    }
}

/// Which of the buttons that start Claude, Codex, Antigravity, a shell or
/// Git show above the session list and on a hovered row. Agentz ›
/// Settings… › General turns them on and off; all show at first.
@MainActor
@Observable
final class StartButtons {
    static let shared = StartButtons()
    static let all: [Agent] = [.claude, .codex, .antigravity, .shell, .git]
    private static let hiddenKey = "hiddenStartButtons"

    private(set) var hidden: Set<Agent>

    private init() {
        // The smoke test starts from all of them, and keeps them.
        let names = SmokeTest.logPath == nil ? UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [] : []
        hidden = Set(names.compactMap(Agent.init(name:)))
    }

    func isShown(_ agent: Agent) -> Bool {
        !hidden.contains(agent)
    }

    /// `agents` in their order, without the hidden ones.
    func shown(in agents: [Agent]) -> [Agent] {
        agents.filter(isShown)
    }

    func set(_ agent: Agent, shown: Bool) {
        if shown { hidden.remove(agent) } else { hidden.insert(agent) }
        if SmokeTest.logPath == nil {
            UserDefaults.standard.set(hidden.map(\.name).sorted(), forKey: Self.hiddenKey)
        }
    }
}

private struct RowButton<Label: View>: View {
    let look: Look
    let help: String
    let action: () -> Void
    @ViewBuilder let label: (_ hovered: Bool) -> Label
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            label(hovered)
                .frame(width: RowButtons.size, height: RowButtons.size)
                .background(hovered ? look.selection : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Rate limits

/// The agents' rate limits: a bar per window with what is left, and when
/// it starts over. Each column but the bar's is as wide as its widest
/// text can be, so the bars line up.
///
/// Not a `Grid`: with the agent's name spanning all columns, a Grid laid
/// out wider than the sidebar for some rows, e.g. Codex with only its
/// weekly window, cutting off both sides.
private struct UsageView: View {
    let usage: [(Agent, Usage)]
    let now: UInt64
    let look: Look

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Rate limits · left · resets in")
                .font(look.listFont(10, weight: .medium))
                .foregroundStyle(look.faint)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(usage, id: \.0) { agent, u in
                    HStack(spacing: 5) {
                        agent.icon.foregroundStyle(look.color(for: agent))
                        Text(agent.displayName).fontWeight(.semibold)
                    }
                    .padding(.top, agent == usage.first?.0 ? 0 : 4)
                    if let w = u.session { line("5h", w) }
                    if let w = u.week { line("week", w) }
                }
            }
            .font(look.listFont(11))
        }
    }

    private func line(_ label: String, _ w: AgentzCore.Window) -> some View {
        let left = w.left(now)
        // The window started over after the agent last reported it, so
        // the real numbers are not known until its next reply: gray.
        let stale = w.resetsAt <= now
        let color = stale ? look.faint : left < 10 ? look.red : left < 20 ? look.yellow : look.green
        let reset = stale ? "" : until(w.resetsAt - now)
        let name = label == "5h" ? "5-hour" : "weekly"
        return HStack(spacing: 8) {
            column(widest: "week", alignment: .leading) {
                Text(label).foregroundStyle(look.secondary)
            }
            Bar(fraction: left / 100, color: color, track: look.fieldBackground)
                .frame(height: 5)
            column(widest: "100%", alignment: .trailing) {
                Text("\(Int(left.rounded()))%")
                    .foregroundStyle(stale ? look.faint : left < 20 ? color : look.text)
            }
            // The longest `until` gives for a weekly window.
            column(widest: "23h59m", alignment: .trailing) {
                Text(stale ? "–" : reset)
                    .foregroundStyle(stale ? look.faint : look.secondary)
            }
        }
        .help(stale
            ? "The \(name) limit started over since the agent last reported it. New numbers come with its next reply."
            : "\(Int(left.rounded()))% of the \(name) limit left, starts over in \(reset)")
    }

    /// `content` in a column as wide as `widest`, whatever it shows.
    private func column(widest: String, alignment: Alignment, @ViewBuilder content: () -> some View) -> some View {
        Text(widest)
            .hidden()
            .overlay(alignment: alignment) { content().lineLimit(1) }
            .monospacedDigit()
    }
}

/// What is left of a limit.
private struct Bar: View {
    let fraction: Double
    let color: Color
    let track: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(color)
                    .frame(width: max(geo.size.width * min(max(fraction, 0), 1), fraction > 0 ? 4 : 0))
            }
        }
    }
}

// MARK: - Empty pane

/// Shown in a pane when no terminal is.
struct EmptyPaneView: View {
    let workspace: Workspace
    let look: Look
    /// Which pane it fills, in pane order.
    let pane: Int
    var windowID: UUID? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if windowID == nil, workspace.panes.focused == pane, let key = workspace.selection, !workspace.runningKeys.contains(key),
               let row = workspace.row(for: key)
            {
                let elsewhere = workspace.elsewhere[key]
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        row.key.agent.icon.foregroundStyle(look.color(for: row.key.agent))
                        Text(row.title).font(.title3.weight(.semibold)).lineLimit(2)
                        Spacer(minLength: 4)
                        Button(elsewhere == nil ? "Resume" : "Fork…") { workspace.open(key) }
                            .keyboardShortcut(.defaultAction)
                            .fixedSize()
                    }
                    HStack(spacing: 5) {
                        Text("\(row.key.agent.displayName) · \(tilde(row.cwd))\(row.branch.map { " · \($0)" } ?? "") · \(age(now: workspace.now, row.updated))")
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .help(row.cwd)
                        if let pr = row.pr { PullRequestLink(pr: pr, look: look) }
                    }
                    .font(.callout)
                    .foregroundStyle(look.secondary)
                    if let elsewhere {
                        Label("Running in \(elsewhere.appName). Opening it here starts a fork.", systemImage: "macwindow")
                            .foregroundStyle(look.secondary)
                    }
                    Divider()
                    SessionPreview(row: row, note: workspace.notes.note(for: key))
                        .id(key)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Pick a session on the left. Double-click it or press Return to open it.")
                    .foregroundStyle(look.secondary)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    hint("⌘N", "New Claude session")
                    hint("⇧⌘N", "New Codex session")
                    hint("⌃⌘N", "New Antigravity session")
                    hint("⌘T", "New shell")
                    hint("⌘D / ⇧⌘D", "Split the pane right / down")
                    hint("⌥⌘ arrows", "Go to the pane on that side")
                    hint("⇧⌘I", "Show all sessions, or only today's")
                    hint("⌘O", "Pick the folder these start in")
                }
            }
        }
        .foregroundStyle(look.text)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(look.background)
        // A click in an empty pane of a split works in that pane.
        .contentShape(Rectangle())
        .onTapGesture { workspace.focusPane(pane, in: windowID) }
    }

    private func hint(_ keys: String, _ text: String) -> some View {
        GridRow {
            Text(keys)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(look.accent)
            Text(text).foregroundStyle(look.secondary)
        }
    }
}

extension Agent {
    /// Original brand marks, tinted to match the surrounding controls.
    @ViewBuilder var icon: some View {
        switch self {
        case .claude, .codex, .antigravity:
            Image(displayName, bundle: .module)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 14, height: 14)
                .accessibilityLabel(displayName)
        case .shell: Image(systemName: "terminal")
        case .git: Image(systemName: "arrow.triangle.branch")
        }
    }

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .shell: "Shell"
        case .git: "Git"
        }
    }

    /// Starts one in the folder of the session it is for.
    var newHere: String {
        switch self {
        case .shell: "New Shell Here"
        case .git: "Open Git Here"
        default: "New \(displayName) Session Here"
        }
    }
}

func laterTimes() -> [(String, Date)] {
    let now = Date()
    var times: [(String, Date)] = [
        ("In 15 Minutes", now.addingTimeInterval(15 * 60)),
        ("In 1 Hour", now.addingTimeInterval(3600)),
        ("In 3 Hours", now.addingTimeInterval(3 * 3600)),
    ]
    let calendar = Calendar.current
    if let nine = calendar.nextDate(after: now, matching: DateComponents(hour: 9, minute: 0), matchingPolicy: .nextTime) {
        let when = atTime(nine, now: now)
        times.append((when.prefix(1).uppercased() + when.dropFirst(), nine))
    }
    return times
}

/// Moves the dragged row to where it is over, as the mouse goes. Rows of
/// another group, or with no tab, don't take it.
private struct RowDrop: DropDelegate {
    let target: SessionKey
    let workspace: Workspace
    @Binding var dragged: SessionKey?

    func validateDrop(info _: DropInfo) -> Bool {
        dragged != nil
    }

    func dropEntered(info _: DropInfo) {
        guard let dragged, workspace.canMoveRow(dragged, to: target) else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            workspace.moveRow(dragged, to: target)
        }
    }

    func dropUpdated(info _: DropInfo) -> DropProposal? {
        guard let dragged, dragged == target || workspace.canMoveRow(dragged, to: target) else {
            return DropProposal(operation: .forbidden)
        }
        return DropProposal(operation: .move)
    }

    func performDrop(info _: DropInfo) -> Bool {
        dragged = nil
        return true
    }
}
