import AgentzCore
import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private var workspace: Workspace?
    private var look: Look?
    private var windowController: MainWindowController?
    private var scanner: Scanner?
    /// A folder the app was asked to open before it finished launching.
    private var pendingProject: String?
    private var tickTimer: Timer?
    private var keyMonitor: Any?
    private var shortcutsWindow: ShortcutsWindowController?
    private var settingsWindow: SettingsWindowController?
    /// The menus' shortcuts, as set in Settings.
    private(set) var keyBindings: KeyBindings?
    private var notesWindow: NotesWindowController?
    private var mailboxWindow: MailboxWindowController?
    private var statsWindow: StatsWindowController?
    private var noteWindow: NoteWindowController?
    /// All Actions and Go to Session.
    private let palette = PaletteSheet()
    private var quickTerminal: QuickTerminal?
    /// The quick terminal's global key, from the terminal config.
    private var hotKey: HotKey?
    /// Notices that come at the same moment become one notification.
    private var notices = NoticeBatcher()
    /// View > Theme.
    private var themeMenu: NSMenu?
    /// The same menu, popped up from Settings while it shows.
    private var settingsThemeMenu: NSMenu?
    /// The wait before a theme highlighted in that menu shows.
    private var themePreview: Task<Void, Never>?

    // MARK: - Launch

    func application(_: NSApplication, open urls: [URL]) {
        guard let dir = urls.first(where: { isDirectory($0.path) })?.path else { return }
        if workspace != nil {
            open(dir, recent: true)
            windowController?.showWindow(nil)
        } else {
            pendingProject = dir
        }
    }

    func applicationDidFinishLaunching(_: Notification) {
        // Before any terminal starts: they inherit this environment.
        ShellEnvironment.load()
        _ = GhosttyApp.controller
        let menu = buildMenu()
        NSApp.mainMenu = menu
        let bindings = KeyBindings(menu: menu, store: SmokeTest.logPath == nil ? .standard : nil)
        bindings.onChange = { [weak self] in self?.shortcutsChanged() }
        keyBindings = bindings
        // The git panel's commands, kept for the Git Command Log window.
        if SmokeTest.logPath == nil {
            GitCommandLog.shared.startPersisting(to: GitCommandLogFile(url: GitCommandLogFile.defaultURL))
        }

        var saved: SavedState?
        var problem: String?
        do {
            if SmokeTest.logPath == nil { saved = try takeTabs() }
        } catch {
            saved = nil
            problem = "Could not restore tabs: \(error)"
        }
        let dir = pendingProject
            ?? argumentProject()
            ?? saved?.project
            ?? UserDefaults.standard.string(forKey: "project")
            ?? NSHomeDirectory()
        UserDefaults.standard.set(dir, forKey: "project")

        let notes = SessionNotes(directory: SmokeTest.logPath == nil ? SessionNotes.defaultDirectory : nil)
        let bookmarks = SessionBookmarks(url: SmokeTest.logPath == nil ? SessionBookmarks.defaultURL : nil)
        if let issue = bookmarks.problem { problem = problem ?? issue }
        let workspace = Workspace(projectDir: isDirectory(dir) ? dir : NSHomeDirectory(), notes: notes, bookmarks: bookmarks)
        self.workspace = workspace
        UsageTracker.shared.currentProject = { [weak workspace] in workspace?.shownFolder ?? "" }
        let look = Look.shared
        self.look = look
        let quick = QuickTerminal(settings: GhosttyApp.quickTerminal, look: look)
        quickTerminal = quick
        workspace.quickShellPid = { [weak quick] in quick?.shellPid }
        remember(workspace.projectDir)
        let controller = MainWindowController(
            workspace: workspace,
            look: look,
            actions: SidebarActions(
                close: { [weak self] key in self?.closeSession(key) },
                start: { [weak self] agent, dir, repo in self?.start(agent, in: dir, repo: repo) },
                chooseFolder: { [weak self] agent in
                    agent == .git
                        ? self?.chooseFolder("Open the git of the repository this folder is in.", prompt: "Open")
                        : self?.chooseFolder("Start a new \(agent.displayName) session in this folder.", prompt: "Start")
                },
                createFolder: { [weak self] agent in
                    self?.createFolder("Start a new \(agent.displayName) session in a new folder.")
                },
                recentFolders: { [weak self] in self?.recentFolders ?? [] },
                clearRecentFolders: { UserDefaults.standard.removeObject(forKey: Self.recentsKey) },
                notificationSettings: { [weak self] in self?.notificationSettings(nil) },
                stopLeftovers: { [weak self] leftovers in self?.stopLeftovers(leftovers) },
                saveContents: { [weak self] key in
                    guard let workspace = self?.workspace else { return }
                    Task { await workspace.contents(of: key)?.save(in: workspace) }
                },
                copyContents: { [weak self] key in
                    guard let workspace = self?.workspace else { return }
                    Task { await workspace.contents(of: key)?.copy(in: workspace) }
                },
                editNote: { [weak self] key in self?.editNote(key) },
                allNotes: { [weak self] in self?.showAllNotes(nil) }
            ),
            autoHide: SmokeTest.logPath == nil && UserDefaults.standard.bool(forKey: Self.autoHideKey)
        )
        windowController = controller
        controller.showWindow(nil)

        workspace.notify = { [weak self] heading, title, message, key in
            self?.notify(heading: heading, title: title, message: message, key: key)
        }
        workspace.onSeen = { [weak self] key in self?.seen(key) }
        workspace.confirmFork = { [weak self] title, other in
            self?.confirm(
                "This session is running in \(other.appName).",
                "\(short(title, 200))\n\nIf agentz resumes it too, two Claude processes write to the same conversation. "
                    + "Fork it to start a new session here with a copy of the conversation. The one in \(other.appName) goes on as it is.\n\n"
                    + "To continue the session itself here, quit it in \(other.appName) first.",
                button: "Fork"
            ) ?? false
        }
        if SmokeTest.logPath == nil {
            workspace.keepTabs = { [weak workspace] state in
                do { try keepOpenTabs(state) } catch { workspace?.setStatus("Could not keep open tabs: \(error)") }
            }
            let continues = UserDefaults.standard.stringArray(forKey: Self.continuesKey) ?? []
            workspace.restoreContinues(continues.compactMap { SessionKey(parsing: $0) })
            workspace.saveContinues = { keys in
                UserDefaults.standard.set(keys.map(\.description).sorted(), forKey: Self.continuesKey)
            }
            let reminders = UserDefaults.standard.dictionary(forKey: Self.remindersKey) as? [String: Double] ?? [:]
            workspace.restoreReminders(Dictionary(uniqueKeysWithValues: reminders.compactMap { text, time in
                SessionKey(parsing: text).map { ($0, Date(timeIntervalSince1970: time)) }
            }))
            workspace.saveReminders = { reminders in
                UserDefaults.standard.set(
                    Dictionary(uniqueKeysWithValues: reminders.map { ($0.key.description, $0.value.timeIntervalSince1970) }),
                    forKey: Self.remindersKey
                )
            }
            if UserDefaults.standard.bool(forKey: Self.messagingPausedKey) {
                workspace.setMessagingPaused(true)
            }
            workspace.onMessagingPausedChanged = { paused in
                UserDefaults.standard.set(paused, forKey: Self.messagingPausedKey)
            }
        }
        SmokeTest.prepareAntigravity()
        let scanner = Scanner(workspace)
        self.scanner = scanner
        if !SmokeTest.notesOnly { scanner.start() }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak workspace, weak quick] _ in
            MainActor.assumeIsolated {
                workspace?.tick()
                quick?.poll()
            }
        }
        // Typing into a terminal starts a new turn, so the agent may tell
        // us again when it is done.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak workspace] event in
            let command = event.modifierFlags.contains(.command)
            if !command || event.charactersIgnoringModifiers == "v",
               let view = event.window?.firstResponder as? NSView
            {
                workspace?.userTyped(in: view)
            }
            return event
        }

        if let log = SmokeTest.logPath {
            Task { await SmokeTest(workspace: workspace, window: controller, quick: quick, logPath: log).run() }
        } else if let saved {
            // Kept with the open tabs, for the next launch to try again.
            workspace.unopened = workspace.restore(saved).tabs
            workspace.keepOpenTabs()
        }
        if let issue = setUpHotKey() { problem = issue }
        if let issue = GhosttyApp.configIssue {
            problem = "Your terminal config was not used: \(issue)"
            NSLog("agentz: %@", problem!)
        }
        if let problem { workspace.setStatus(problem) }
        if workspace.currentTab == nil {
            controller.focusSidebar(.list)
        } else {
            controller.focusTerminal()
        }

        if Bundle.main.bundleIdentifier != nil {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in
                Task { @MainActor in self.checkNotifications() }
            }
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkNotifications() }
            }
        }
        NSApp.activate()
    }

    private static let recentsKey = "recentFolders"
    private static let recentsLimitKey = "recentFoldersLimit"
    private static let projectsRootDirKey = "projectsRootDir"
    private static let autoHideKey = "autoHideSessionList"
    private static let continuesKey = "continueAtReset"
    private static let remindersKey = "sessionReminders"
    private static let messagingPausedKey = "messagingPaused"

    /// Shows the project of `dir`, and opens it there on the next launch.
    /// With `recent`, it goes to the top of the recent folders.
    private func open(_ dir: String, recent: Bool) {
        guard let workspace else { return }
        workspace.openProject(dir)
        if SmokeTest.logPath == nil { UserDefaults.standard.set(workspace.projectDir, forKey: "project") }
        if recent { remember(workspace.projectDir) }
    }

    /// Starts a session in `dir`, and makes `repo`, the folder picked from
    /// the recent folders, the most recent one. With `inPlaceOfShell`, an
    /// agent takes the place of the shown shell if it is idle.
    private func start(_ agent: Agent, in dir: String, repo: String, inPlaceOfShell: Bool = false, in windowID: UUID? = nil) {
        guard let workspace else { return }
        open(dir, recent: false)
        remember(repo)
        workspace.newSession(agent, cwd: dir, inPlaceOfShell: inPlaceOfShell, in: windowID)
    }

    private var recentFolders: [String] {
        Array((UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []).prefix(recentFoldersLimit))
    }

    private var recentFoldersLimit: Int {
        max(1, UserDefaults.standard.object(forKey: Self.recentsLimitKey) as? Int ?? 10)
    }

    private func setRecentFoldersLimit(_ limit: Int) {
        UserDefaults.standard.set(max(1, limit), forKey: Self.recentsLimitKey)
        // Drop the oldest entries as soon as the limit is lowered.
        UserDefaults.standard.set(recentFolders, forKey: Self.recentsKey)
    }

    private var projectsRootDir: String? {
        normalizeDirectoryPath(UserDefaults.standard.string(forKey: Self.projectsRootDirKey))
    }

    private func setProjectsRootDir(_ dir: String?) {
        if let path = normalizeDirectoryPath(dir) {
            UserDefaults.standard.set(path, forKey: Self.projectsRootDirKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.projectsRootDirKey)
        }
    }

    private func chooseProjectsRootDir() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the projects root folder to always show below Home."
        let initial = projectsRootDir ?? NSHomeDirectory()
        if isDirectory(initial) {
            panel.directoryURL = URL(fileURLWithPath: initial)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    /// Puts `dir` at the top of the recent folders. Not in the smoke test,
    /// whose folders are gone once it is done.
    private func remember(_ dir: String) {
        guard SmokeTest.logPath == nil else { return }
        UserDefaults.standard.set(addingRecent(dir, to: recentFolders, limit: recentFoldersLimit), forKey: Self.recentsKey)
    }

    /// Takes `repo` out of the recent folders, with any folder in its worktrees.
    private func forgetRecent(_ repo: RecentRepo) {
        UserDefaults.standard.set(removingRecents(of: repo, from: recentFolders), forKey: Self.recentsKey)
    }

    /// `--project <dir>` or a folder argument, for when the binary runs
    /// itself instead of handing the folder to the app, e.g. `agentz /repo`
    /// with stdin redirected, or outside the app bundle.
    private func argumentProject() -> String? {
        let args = Array(CommandLine.arguments.dropFirst())
        if let i = args.firstIndex(of: "--project"), i + 1 < args.count { return args[i + 1] }
        return args.first { !$0.hasPrefix("-") }
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            .flatMap { isDirectory($0) ? $0 : nil }
    }

    /// Notices when the user turned notifications off (or never allowed
    /// them), so the sidebar can say so. Checked again when the app comes
    /// back to the front, e.g. from System Settings.
    private func checkNotifications() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let off = settings.authorizationStatus == .denied
            Task { @MainActor in
                if self.workspace?.notificationsOff != off { self.workspace?.notificationsOff = off }
            }
        }
    }

    /// Sets up the quick terminal's global key: the one picked in Settings,
    /// or else the terminal config's. Says why it could not, if it could not.
    @discardableResult
    private func setUpHotKey() -> String? {
        hotKey?.stop()
        hotKey = nil
        let id = KeyBindings.quickTerminalID
        // Not in the smoke test: the user may be using the key meanwhile.
        guard let quick = quickTerminal, let keyBindings, SmokeTest.logPath == nil else { return nil }
        let picked = keyBindings.isChanged(id) ? keyBindings.combo(id) : nil
        guard let trigger = picked.map(\.trigger) ?? quick.settings.hotKey else {
            let problem = picked.map { $0.isNone ? nil : "\($0.text) can't be a key for every app." } ?? nil
            keyBindings.setProblem(id, problem)
            return problem
        }
        hotKey = HotKey(trigger) { [weak quick] in
            UsageTracker.shared.recordFeature(category: "quick_terminal", source: "hotkey", name: "toggle_quick_terminal")
            quick?.toggle()
        }
        let problem = hotKey == nil ? "The quick terminal's key \(trigger.description) could not be set up." : nil
        keyBindings.setProblem(id, problem)
        return problem
    }

    /// A shortcut changed in Settings.
    private func shortcutsChanged() {
        setUpHotKey()
        if let menu = NSApp.mainMenu { shortcutsWindow?.reload(menu: menu) }
    }

    @objc func showSettings(_: Any?) {
        guard let keyBindings, let look else { return }
        if settingsWindow == nil {
            let general = GeneralSettings(look: look, actions: .init(
                autoHide: { [weak self] in self?.windowController?.autoHide ?? false },
                setAutoHide: { [weak self] on in
                    if self?.windowController?.autoHide != on { self?.toggleAutoHide(nil) }
                },
                projectsRootDir: { [weak self] in self?.projectsRootDir },
                setProjectsRootDir: { [weak self] dir in self?.setProjectsRootDir(dir) },
                chooseProjectsRootDir: { [weak self] in self?.chooseProjectsRootDir() },
                recentProjectsLimit: { [weak self] in self?.recentFoldersLimit ?? 10 },
                setRecentProjectsLimit: { [weak self] limit in self?.setRecentFoldersLimit(limit) },
                showThemeMenu: { [weak self] view in self?.showThemeMenu(under: view) },
                editConfig: { [weak self] in self?.editTerminalConfig() },
                reloadConfig: { [weak self] in self?.reloadTerminalConfig() },
                importConfig: { [weak self] in self?.importGhosttyConfig() },
                syncThemes: { [weak self] in self?.syncGhosttyThemes() },
                notificationSettings: { [weak self] in self?.notificationSettings(nil) },
                statusLine: { [weak self] agent, install in self?.configureStatusLine(agent, install ? "install" : "uninstall") }
            ))
            settingsWindow = SettingsWindowController(bindings: keyBindings, general: general)
        }
        settingsWindow?.show()
    }

    /// Settings or Help › Keyboard Shortcuts, when in front: ⌘W closes it.
    private var keyPanelWindow: NSWindow? {
        [settingsWindow?.window, shortcutsWindow?.window, mailboxWindow?.window, statsWindow?.window].compactMap { $0 }.first { $0.isKeyWindow }
    }

    @objc func notificationSettings(_: Any?) {
        let id = Bundle.main.bundleIdentifier ?? "io.dogan.agentz"
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Quit

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windowController?.showWindow(nil) }
        return true
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace, SmokeTest.logPath == nil else { return .terminateNow }
        var (working, idle, commands) = workspace.quitCounts()
        if quickTerminal?.terminal?.hasForegroundJob == true { commands += 1 }
        if working > 0 {
            guard confirm(
                "\(plural(working, "agent is", "agents are")) working.",
                "Quitting stops \(working == 1 ? "it" : "them"). Agents resume from their transcripts next time.",
                button: "Quit Anyway"
            ) else { return .terminateCancel }
        } else if idle + commands > 0 {
            var what: [String] = []
            if idle > 0 { what.append(plural(idle, "idle agent", "idle agents")) }
            if commands > 0 { what.append(plural(commands, "shell running a command", "shells running a command")) }
            guard confirm(
                "Quit and close \(what.joined(separator: " and "))?",
                "Open tabs come back when you start agentz again.",
                button: "Quit"
            ) else { return .terminateCancel }
        }
        do {
            try saveTabs(workspace.savedState())
            // That removed the copy kept for a crash. If the quit is
            // cancelled, the next change keeps a new one.
            workspace.forgetKeptTabs()
        } catch {
            guard confirm(
                "Could not save open tabs.",
                "\(error)\n\nIf you quit, they will not come back next time.",
                button: "Quit Anyway"
            ) else { return .terminateCancel }
        }
        if !workspace.notes.flush() {
            guard confirm("Could not save notes.",
                          "\(workspace.notes.problem ?? "")\n\nQuitting now loses unsaved note changes.",
                          button: "Quit Anyway") else { return .terminateCancel }
        }
        return .terminateNow
    }

    func applicationWillTerminate(_: Notification) {
        tickTimer?.invalidate()
        UsageTracker.shared.flushSync()
        workspace?.keepTabs = nil
        workspace?.sleepBlocker.setWorking(false)
        workspace?.mailbox.shutdown()
    }

    private func confirm(_ message: String, _ info: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Actions

    private func editNote(_ key: SessionKey) {
        guard let workspace, let look, let id = workspace.ensureNote(key) else { return }
        if noteWindow == nil { noteWindow = NoteWindowController(notes: workspace.notes, look: look) }
        noteWindow?.show(id)
    }

    private var inNotesWindow: Bool {
        notesWindow?.window?.isKeyWindow == true || noteWindow?.window?.isKeyWindow == true
    }

    @objc func editSessionNote(_: Any?) {
        guard let key = workspace?.selectedAgentKey else { return }
        editNote(key)
    }

    /// ⇧⌘B: bookmarks the selected agent session, or removes its bookmark.
    @objc func toggleBookmark(_: Any?) {
        guard let workspace, let key = workspace.selectedAgentKey else { return }
        workspace.toggleBookmark(key)
    }

    @objc func showBookmarks(_: Any?) {
        workspace?.toggleBookmarkedRange()
    }

    @objc func toggleMessagingPaused(_: Any?) {
        workspace?.toggleMessagingPaused()
    }

    /// The inter-agent mailbox: its peers and messages, in their own window.
    @objc func showMailbox(_: Any?) {
        guard let workspace else { return }
        if mailboxWindow == nil { mailboxWindow = MailboxWindowController(bridge: workspace.mailbox) }
        mailboxWindow?.show()
    }

    /// Usage stats: active agent/shell/git time and feature usage, in their own window.
    @objc func showUsageStats(_: Any?) {
        if statsWindow == nil { statsWindow = StatsWindowController() }
        statsWindow?.show()
    }

    @objc func showAllNotes(_: Any?) {
        guard let workspace, let look else { return }
        if notesWindow == nil {
            notesWindow = NotesWindowController(workspace: workspace, look: look) { [weak self] key in
                self?.workspace?.open(key)
                if self?.workspace?.isDetached(key) != true {
                    self?.windowController?.window?.makeKeyAndOrderFront(nil)
                }
            }
        }
        notesWindow?.show()
    }

    @objc func newClaude(_: Any?) { askWhereToStart(.claude) }
    @objc func newCodex(_: Any?) { askWhereToStart(.codex) }
    @objc func newAntigravity(_: Any?) { askWhereToStart(.antigravity) }
    @objc func newShell(_: Any?) { askWhereToStart(.shell) }

    /// ⌘N, ⇧⌘N, ⌃⌘N and ⌘T: asks for a recent folder or a worktree of its repo,
    /// with the shown session's folder picked already. An agent takes the
    /// place of the shown shell if it is idle.
    private func askWhereToStart(_ agent: Agent) {
        guard let workspace, let windowController else { return }
        let root = projectsRootDir
        let (places, picked) = startPlaces(here: workspace.shownFolder, recents: recentFolders, projectsRoot: root)
        let windowID = workspace.focusedSessionWindow
        windowController.showSheet(in: activeSessionWindow) { close in
            StartPicker(
                agent: agent, places: places, picked: picked, projectsRoot: root,
                forget: { [weak self] repo in self?.forgetRecent(repo) },
                close: close
            ) { [weak self] choice in
                close()
                // Once the sheet is gone: what comes next may ask more.
                DispatchQueue.main.async { self?.start(agent, at: choice, in: windowID) }
            }
        }
    }

    private func start(_ agent: Agent, at choice: StartChoice, in windowID: UUID?) {
        switch choice {
        case let .folder(dir, repo):
            start(agent, in: dir, repo: repo, inPlaceOfShell: true, in: windowID)
        case let .newWorktree(repo):
            newWorktree(agent, in: repo, in: windowID)
        case .openFolder:
            if let dir = chooseFolder("Start a new \(agent.displayName) session in this folder.", prompt: "Start") {
                start(agent, in: dir, repo: dir, inPlaceOfShell: true, in: windowID)
            }
        case .createFolder:
            if let dir = createFolder("Start a new \(agent.displayName) session in a new folder.") {
                start(agent, in: dir, repo: dir, inPlaceOfShell: true, in: windowID)
            }
        }
    }

    /// Asks for a branch, makes a worktree of `repo` for it and starts the
    /// agent there.
    private func newWorktree(_ agent: Agent, in repo: RecentRepo, in windowID: UUID? = nil) {
        guard let workspace else { return }
        let parent = sessionWindow(for: windowID)
        windowController?.showSheet(in: parent) { close in
            NewWorktreeView(
                worktrees: repo.worktrees,
                current: worktree(containing: workspace.projectDir, in: repo.worktrees),
                created: { [weak self] made in
                    self?.start(agent, in: made.path, repo: repo.dir, inPlaceOfShell: true, in: windowID)
                    workspace.worktreeMade(made)
                },
                switchTo: { [weak self] wt in self?.start(agent, in: wt.path, repo: repo.dir, inPlaceOfShell: true, in: windowID) },
                close: close
            )
        }
    }

    @objc func openFolder(_: Any?) {
        guard let dir = chooseFolder("New sessions start in this folder.", prompt: "Open") else { return }
        application(NSApp, open: [URL(fileURLWithPath: dir)])
    }

    private func chooseFolder(_ message: String, prompt: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = prompt
        panel.message = message
        if let dir = workspace?.projectDir { panel.directoryURL = URL(fileURLWithPath: dir) }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    /// Asks for a folder name and where to put it, by default next to the
    /// current project, and makes the folder. A folder that is already
    /// there is used as it is: nothing in it is replaced.
    private func createFolder(_ message: String) -> String? {
        let panel = NSSavePanel()
        panel.title = "Create Folder"
        panel.prompt = "Create"
        panel.message = message
        panel.nameFieldLabel = "Folder Name:"
        panel.canCreateDirectories = true
        if let dir = workspace?.projectDir {
            let parent = dir == NSHomeDirectory() ? dir : URL(fileURLWithPath: dir).deletingLastPathComponent().path
            panel.directoryURL = URL(fileURLWithPath: parent)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            workspace?.setStatus("Could not create \(tilde(url.path)): \(error.localizedDescription)")
            return nil
        }
        return url.path
    }

    @objc func closeCurrent(_: Any?) {
        if let window = keyPanelWindow { window.performClose(nil); return }
        if noteWindow?.window?.isKeyWindow == true { noteWindow?.close(); return }
        if notesWindow?.window?.isKeyWindow == true { notesWindow?.close(); return }
        if let quick = quickTerminal, quick.isKey { return quick.closeShell() }
        guard let key = workspace?.activeTab?.key else { return }
        closeSession(key)
    }

    private func closeSession(_ key: SessionKey) {
        guard let workspace, let tab = workspace.tabs.first(where: { $0.shows(key) }) else { return }
        let agent = tab.linked?.agent ?? tab.key.agent
        if tab.isBusy {
            guard confirm("\(agent.displayName) is working.", "Closing stops it.", button: "Close") else { return }
        } else if tab.key.agent == .shell, tab.linked == nil, tab.terminal?.hasForegroundJob == true {
            guard confirm("The shell is running a command.", "Closing stops it.", button: "Close") else { return }
        }
        workspace.close(key)
    }

    /// Asks first, then stops the programs and what they started, off the
    /// main thread: that can take a few seconds.
    private func stopLeftovers(_ leftovers: [Leftover]) {
        guard let workspace, !leftovers.isEmpty else { return }
        let lines = leftovers.map { l in
            "\(l.command): \(memorySize(l.memory)), running for \(elapsed(Date().timeIntervalSince(l.started))) in \(tilde(l.cwd))"
        }
        let what = leftovers.count == 1 ? leftovers[0].command : "\(leftovers.count) programs that were left running"
        guard confirm(
            "Stop \(what)?",
            lines.joined(separator: "\n") + "\n\nThey are asked to quit, and stopped if they still run 3 seconds later. What they started stops too.",
            button: "Stop"
        ) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak workspace] in
            let left = AgentzCore.stopLeftovers(leftovers)
            DispatchQueue.main.async {
                guard let workspace else { return }
                workspace.setStatus(left == 0
                    ? (leftovers.count == 1 ? "Stopped \(leftovers[0].command)." : "Stopped \(leftovers.count) programs.")
                    : "\(left) \(left == 1 ? "process" : "processes") did not stop.")
                workspace.requestScan?()
            }
        }
    }

    /// The contents of the quick terminal while it has the keyboard, or
    /// else of the shown session.
    private func withCurrentContents(_ perform: @escaping (SessionContents, Workspace) async -> Void) {
        guard let workspace else { return }
        if let quick = quickTerminal, quick.isKey {
            guard let terminal = quick.terminal else { return }
            guard let contents = SessionContents(title: "Quick Terminal", terminal: terminal) else {
                workspace.setStatus("The terminal has no text.")
                return
            }
            Task { await perform(contents, workspace) }
        } else if let tab = workspace.activeTab {
            let key = tab.linked ?? tab.key
            Task {
                if let contents = await workspace.contents(of: key) { await perform(contents, workspace) }
            }
        }
    }

    @objc func saveContents(_: Any?) {
        if inNotesWindow || NSApp.keyWindow?.firstResponder is NoteSourceTextView {
            workspace?.notes.flush()
            return
        }
        withCurrentContents { await $0.save(in: $1) }
    }

    @objc func copyContents(_: Any?) {
        withCurrentContents { await $0.copy(in: $1) }
    }

    /// ⇧⌘I: all sessions, or back to today's.
    @objc func toggleAllSessions(_: Any?) {
        guard let workspace else { return }
        workspace.range = workspace.range == .all ? .today : .all
        workspace.setStatus(workspace.range == .all ? "Showing all sessions" : "Showing today's sessions")
    }

    /// The Sessions menu items for the other ranges, by their tag.
    @objc func selectRange(_ sender: NSMenuItem) {
        workspace?.range = SessionRange.allCases[sender.tag]
    }

    @objc func focusList(_: Any?) { windowController?.focusSidebar(.list) }
    @objc func focusFilter(_: Any?) { windowController?.focusSidebar(.filter) }
    private func sessionWindow(for id: UUID?) -> NSWindow? {
        guard let id, let workspace else { return windowController?.window }
        return workspace.tab(in: id)?.content.paneView.window ?? windowController?.window
    }

    private var activeSessionWindow: NSWindow? {
        sessionWindow(for: workspace?.focusedSessionWindow)
    }

    @objc func focusTerminal(_: Any?) {
        if workspace?.focusedSessionWindow != nil {
            workspace?.activeTab?.content.focus()
        } else {
            windowController?.focusTerminal()
        }
    }

    @objc func toggleSessionWindow(_: Any?) {
        guard let workspace, let tab = workspace.activeTab else { return }
        if let id = workspace.focusedSessionWindow {
            workspace.dockWindow(id)
        } else {
            workspace.popOut(tab.key)
        }
    }
    @objc func nextSession(_: Any?) { workspace?.cycle(1) }
    @objc func previousSession(_: Any?) { workspace?.cycle(-1) }
    @objc func nextAttention(_: Any?) { workspace?.showNextAttention() }
    @objc func toggleSessionList(_ sender: Any?) { windowController?.toggleSidebar(sender) }

    @objc func toggleAutoHide(_: Any?) {
        guard let controller = windowController else { return }
        controller.setAutoHide(!controller.autoHide)
        if SmokeTest.logPath == nil { UserDefaults.standard.set(controller.autoHide, forKey: Self.autoHideKey) }
    }

    /// The terminal the user works in: the quick terminal's while it has
    /// the keyboard, or else the shown session's.
    private var activeTerminal: Terminal? {
        if let quick = quickTerminal, quick.isKey { return quick.terminal }
        return workspace?.activeTab?.terminal
    }

    @objc func find(_: Any?) {
        if let quick = quickTerminal, quick.isKey {
            quick.terminal?.showFind()
        } else if workspace?.focusedSessionWindow != nil {
            workspace?.activeTab?.terminal?.showFind()
        } else {
            windowController?.showFind()
        }
    }

    @objc func increaseFontSize(_: Any?) { GhosttyApp.changeFontSize(by: 1) }
    @objc func decreaseFontSize(_: Any?) { GhosttyApp.changeFontSize(by: -1) }
    @objc func resetFontSize(_: Any?) { GhosttyApp.resetFontSize() }

    @objc func findNext(_: Any?) { activeTerminal?.findNext() }
    @objc func findPrevious(_: Any?) { activeTerminal?.findPrevious() }

    @objc func splitRight(_: Any?) { workspace?.split(.right, in: workspace?.focusedSessionWindow) }
    @objc func splitDown(_: Any?) { workspace?.split(.down, in: workspace?.focusedSessionWindow) }
    @objc func unsplit(_: Any?) { workspace?.unsplit(in: workspace?.focusedSessionWindow) }
    @objc func evenPanes(_: Any?) { workspace?.evenPanes(in: workspace?.focusedSessionWindow) }
    /// Go to Next Pane. Its old name keeps a shortcut the user set for it.
    @objc func focusOtherPane(_: Any?) { workspace?.focusNextPane(in: workspace?.focusedSessionWindow) }
    @objc func focusPreviousPane(_: Any?) { workspace?.focusNextPane(-1, in: workspace?.focusedSessionWindow) }
    /// The tag is the side, in `PaneSide.allCases`.
    @objc func focusPaneSide(_ sender: NSMenuItem) {
        guard PaneSide.allCases.indices.contains(sender.tag) else { return }
        workspace?.focusPane(PaneSide.allCases[sender.tag], in: workspace?.focusedSessionWindow)
    }
    @objc func toggleQuickTerminal(_: Any?) { quickTerminal?.toggle() }

    // MARK: - Git

    /// The git tab in the focused pane.
    private var gitTab: GitSession? { workspace?.activeTab?.git }


    /// The git tab of the shown session's repository, or of the one picked
    /// in the list.
    @objc func openGit(_: Any?) {
        guard let workspace else { return }
        if gitTab != nil { return }
        guard let folder = workspace.gitFolder else {
            workspace.setStatus("Show or pick a session in a git repository first.")
            return
        }
        workspace.openGit(folder)
    }

    /// The changes in the git tab, which opens first if needed.
    @objc func showGitChanges(_ sender: Any?) {
        openGit(sender)
        gitTab?.store.selectChanges()
    }

    @objc func showGitHistory(_: Any?) { gitTab?.store.showHistory() }

    @objc func switchBranch(_: Any?) { gitTab?.store.showBranchPicker() }
    @objc func newBranch(_: Any?) { gitTab?.store.showNewBranchSheet() }
    @objc func pathHistory(_: Any?) { gitTab?.store.showPathHistoryPicker() }
    @objc func openCommit(_: Any?) { gitTab?.store.showCommitHashPicker() }
    @objc func gitFetch(_: Any?) { gitTab?.store.fetch() }
    @objc func gitPull(_: Any?) { gitTab?.store.pull() }
    @objc func gitPush(_: Any?) { gitTab?.store.requestPushConfirmation() }
    @objc func gitRefresh(_: Any?) { gitTab?.store.refresh() }

    @objc func gitCommandLog(_: Any?) {
        GitCommandLog.shared.requestFocus(on: gitTab?.store.repositoryURL)
        GitWindows.openCommandLog()
    }

    @objc func showCommandPalette(_: Any?) {
        guard let menu = NSApp.mainMenu,
              let parent = NSApp.keyWindow ?? windowController?.window
        else { return }
        // Themes have their own menu and Settings; hundreds of them would
        // crowd out the commands.
        palette.showCommands(in: parent, menu: menu, owner: self, excluding: #selector(showCommandPalette(_:)),
                             skipping: themeMenu.map { [$0] } ?? [])
    }

    /// Searches every session, also the ones the list's range and filters
    /// hide, and shows or resumes the picked one.
    @objc func showSessionSwitcher(_: Any?) {
        guard let workspace, let parent = activeSessionWindow else { return }
        parent.makeKeyAndOrderFront(nil)
        palette.showSessions(in: parent, workspace: workspace)
    }

    @objc func showShortcuts(_: Any?) {
        guard let menu = NSApp.mainMenu else { return }
        if let shortcutsWindow {
            shortcutsWindow.reload(menu: menu)
        } else {
            shortcutsWindow = ShortcutsWindowController(menu: menu)
        }
        shortcutsWindow?.showWindow(nil)
    }

    private func configureStatusLine(_ agent: Agent, _ action: String) {
        let alert = NSAlert()
        do {
            alert.messageText = try AgentzCore.configureStatusLine(agent, action, Bundle.main.executablePath ?? "agentz")
        } catch {
            alert.alertStyle = .warning
            alert.messageText = "\(error)"
        }
        alert.runModal()
    }

    @objc func selectTheme(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        themePreview?.cancel()
        look?.selectTheme(name)
        reportConfigIssue()
    }

    /// Says on the status line when the terminal config could not be used.
    private func reportConfigIssue() {
        if let issue = GhosttyApp.configIssue {
            workspace?.setStatus("Your terminal config was not used: \(issue)")
        }
    }

    /// Settings › Appearance › Terminal config: opens the file in the app
    /// that opens such files, or else TextEdit.
    private func editTerminalConfig() {
        let url = URL(fileURLWithPath: GhosttyApp.configPath)
        if !FileManager.default.fileExists(atPath: url.path) { GhosttyApp.importGhosttyConfig(replaceSettings: false) }
        let app = NSWorkspace.shared.urlForApplication(toOpen: url)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
        guard let app else { return }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Reads the terminal config file again, for the terminals, the colors,
    /// split panes and the quick terminal.
    private func reloadTerminalConfig() {
        look?.reloadConfig()
        quickTerminal?.settings = GhosttyApp.quickTerminal
        setUpHotKey()
        reportConfigIssue()
    }

    /// Replaces the terminal config file and the theme, font and size with
    /// Ghostty's, after asking.
    private func importGhosttyConfig() {
        let alert = NSAlert()
        alert.messageText = "Import Ghostty's config?"
        alert.informativeText = GhosttyApp.ghosttyConfigPath.map {
            "This replaces your terminal config file with a copy of \(tilde($0)), takes the theme, font and font size from it, and syncs Ghostty's themes."
        } ?? "Ghostty has no config file here. This replaces your terminal config file with an empty one."
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard GhosttyApp.importGhosttyConfig(replaceSettings: true) else {
            workspace?.setStatus("Could not write \(tilde(GhosttyApp.configPath)).")
            return
        }
        Terminal.setFontSize(GhosttyApp.fontSize)
        reloadTerminalConfig()
    }

    /// Copies Ghostty's themes again, and says how it went.
    private func syncGhosttyThemes() {
        guard let count = GhosttyApp.syncGhosttyThemes() else {
            workspace?.setStatus("No Ghostty themes found: Ghostty.app is not installed.")
            return
        }
        look?.refreshThemes()
        workspace?.setStatus("Synced \(count) Ghostty themes.")
    }

    /// Pops up the View > Theme menu under `view`, for Settings.
    private func showThemeMenu(under view: NSView) {
        let menu = NSMenu(title: "Theme")
        menu.delegate = self
        settingsThemeMenu = menu
        defer { settingsThemeMenu = nil }
        let below = view.isFlipped ? view.bounds.maxY + 4 : view.bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: below), in: view)
    }

    private func isThemeMenu(_ menu: NSMenu) -> Bool {
        menu === themeMenu || (settingsThemeMenu != nil && menu === settingsThemeMenu)
    }

    /// View > Theme: a theme from the Light and Dark submenus, without the
    /// ones that look like another.
    /// Filled each time it opens, so new themes show up.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard isThemeMenu(menu), let look else { return }
        look.refreshThemes()
        let selected = look.selectedTheme
        menu.removeAllItems()
        // The picked theme stays, so the menu can show its check mark.
        let shown = look.themes.filter { !$0.isLookalike || $0.name == selected }
        let light = shown.filter { !$0.isDark }
        let dark = shown.filter(\.isDark)
        // Without Ghostty.app there are usually no themes; say so instead
        // of showing empty submenus.
        if light.isEmpty && dark.isEmpty {
            menu.addItem(withTitle: "No Ghostty Themes Found", action: nil, keyEquivalent: "")
        }
        for (title, themes) in [("Light", light), ("Dark", dark)] where !themes.isEmpty {
            let side = submenu(menu, title)
            side.delegate = self
            for theme in themes {
                let item = add(side, theme.name, #selector(selectTheme(_:)))
                item.representedObject = theme.name
                item.state = theme.name == selected ? .on : .off
            }
        }
    }

    /// A highlighted theme shows in the whole app. Anything else in these
    /// menus, or nothing, goes back to the picked theme.
    func menu(_: NSMenu, willHighlight item: NSMenuItem?) {
        if let item, item.action == #selector(selectTheme(_:)) {
            previewTheme(item.representedObject as? String)
        } else {
            previewTheme(GhosttyApp.pickedTheme)
        }
    }

    /// Closing goes back to the picked theme. A click on a theme sends its
    /// action after this, and that cancels going back.
    func menuDidClose(_ menu: NSMenu) {
        if isThemeMenu(menu) { previewTheme(GhosttyApp.pickedTheme) }
    }

    /// Previews `name` after a short wait, so moving across the menu only
    /// loads the theme the pointer stops on.
    private func previewTheme(_ name: String?) {
        themePreview?.cancel()
        themePreview = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            if !Task.isCancelled { self?.look?.previewTheme(name) }
        }
    }

    /// What works on the session list and the shown session. It waits
    /// while the quick terminal has the keyboard.
    private static let sessionActions: Set<Selector> = [
        #selector(editSessionNote(_:)), #selector(toggleBookmark(_:)), #selector(showBookmarks(_:)), #selector(showSessionSwitcher(_:)),
        #selector(newClaude(_:)), #selector(newCodex(_:)), #selector(newAntigravity(_:)), #selector(newShell(_:)),
        #selector(toggleAllSessions(_:)), #selector(selectRange(_:)), #selector(focusList(_:)), #selector(focusFilter(_:)),
        #selector(focusTerminal(_:)), #selector(nextSession(_:)), #selector(previousSession(_:)), #selector(nextAttention(_:)),
        #selector(toggleSessionList(_:)), #selector(toggleAutoHide(_:)), #selector(splitRight(_:)), #selector(splitDown(_:)),
        #selector(unsplit(_:)), #selector(evenPanes(_:)), #selector(focusOtherPane(_:)), #selector(focusPreviousPane(_:)),
        #selector(focusPaneSide(_:)),
        #selector(openGit(_:)), #selector(showGitChanges(_:)), #selector(showGitHistory(_:)),
        #selector(switchBranch(_:)), #selector(newBranch(_:)), #selector(pathHistory(_:)), #selector(openCommit(_:)),
        #selector(gitFetch(_:)), #selector(gitPull(_:)), #selector(gitPush(_:)), #selector(gitRefresh(_:)),
    ]

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let workspace else { return false }
        let inQuickTerminal = quickTerminal?.isKey == true
        let inNotes = inNotesWindow
        let editingNote = inNotes || NSApp.keyWindow?.firstResponder is NoteSourceTextView
        if inQuickTerminal || inNotes, let action = item.action, Self.sessionActions.contains(action) { return false }
        let detached = workspace.focusedSessionWindow != nil
        switch item.action {
        case #selector(toggleSessionWindow(_:)):
            item.title = detached ? "Dock in Main Window" : "Pop Out Session"
            return (detached || windowController?.window?.isKeyWindow == true) && workspace.activeTab?.isRunning == true
        case #selector(showCommandPalette(_:)):
            return !palette.isShown && NSApp.keyWindow?.sheetParent == nil
                && (NSApp.keyWindow ?? windowController?.window)?.attachedSheet == nil
        case #selector(showSessionSwitcher(_:)):
            return !palette.isShown && NSApp.keyWindow?.sheetParent == nil
                && activeSessionWindow?.attachedSheet == nil
        case #selector(newClaude(_:)), #selector(newCodex(_:)), #selector(newAntigravity(_:)), #selector(newShell(_:)):
            // One asks already, or something else does.
            return NSApp.keyWindow?.sheetParent == nil && activeSessionWindow?.attachedSheet == nil
        case #selector(toggleAllSessions(_:)):
            item.state = workspace.range == .all ? .on : .off
        case #selector(selectRange(_:)):
            item.state = workspace.range == SessionRange.allCases[item.tag] ? .on : .off
        case #selector(showBookmarks(_:)):
            item.state = workspace.range == .bookmarked ? .on : .off
        case #selector(toggleMessagingPaused(_:)):
            item.state = workspace.messagingPaused ? .on : .off
        case #selector(closeCurrent(_:)):
            if keyPanelWindow != nil { item.title = "Close Window"; return true }
            if inNotes { item.title = "Close Notes"; return true }
            // ⌘W in the quick terminal ends its shell.
            item.title = inQuickTerminal ? "Close Quick Terminal" : "Close Session"
            return inQuickTerminal || workspace.activeTab != nil
        case #selector(focusTerminal(_:)):
            return workspace.activeTab != nil
        case #selector(editSessionNote(_:)):
            return workspace.selectedAgentKey != nil && !workspace.notes.isReadOnly
        case #selector(toggleBookmark(_:)):
            let key = workspace.selectedAgentKey
            item.title = key.map(workspace.isBookmarked) == true ? "Remove Bookmark" : "Bookmark Session"
            return key != nil && !workspace.bookmarks.isReadOnly
        case #selector(find(_:)):
            return !editingNote && activeTerminal != nil
        case #selector(saveContents(_:)):
            item.title = editingNote ? "Save Notes" : "Save Session Contents…"
            return editingNote || activeTerminal != nil
        case #selector(copyContents(_:)):
            return !editingNote && activeTerminal != nil
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            return !editingNote && activeTerminal?.isFinding == true
        case #selector(splitRight(_:)):
            return workspace.canSplit(.right, in: workspace.focusedSessionWindow)
        case #selector(splitDown(_:)):
            return workspace.canSplit(.down, in: workspace.focusedSessionWindow)
        case #selector(unsplit(_:)), #selector(evenPanes(_:)), #selector(focusOtherPane(_:)), #selector(focusPreviousPane(_:)):
            return workspace.activeLayout.isSplit
        case #selector(focusPaneSide(_:)):
            guard PaneSide.allCases.indices.contains(item.tag) else { return false }
            return workspace.activeLayout.neighbor(of: workspace.activeLayout.focused, PaneSide.allCases[item.tag]) != nil
        case #selector(nextAttention(_:)):
            return !workspace.attentionKeys.isEmpty
        case #selector(toggleAutoHide(_:)):
            item.state = windowController?.autoHide == true ? .on : .off
        case #selector(openGit(_:)), #selector(showGitChanges(_:)):
            return windowController != nil
        case #selector(showGitHistory(_:)), #selector(pathHistory(_:)), #selector(openCommit(_:)):
            // They show the history, which only a git tab has.
            return gitTab?.store.repositoryURL != nil
        case #selector(switchBranch(_:)), #selector(newBranch(_:)), #selector(gitRefresh(_:)):
            return gitTab != nil
        case #selector(gitFetch(_:)), #selector(gitPull(_:)), #selector(gitPush(_:)):
            return gitTab.map { !$0.store.isLoading } ?? false
        case #selector(toggleQuickTerminal(_:)):
            item.state = quickTerminal?.isShown == true ? .on : .off
        case #selector(resetFontSize(_:)):
            return GhosttyApp.fontSize != GhosttyApp.defaultFontSize
        default:
            break
        }
        return true
    }

    // MARK: - Menu

    private func buildMenu() -> NSMenu {
        let main = NSMenu()

        let app = submenu(main, "Agentz")
        app.addItem(withTitle: "About Agentz", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        add(app, "Settings…", #selector(showSettings(_:)), ",")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Agentz", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Agentz", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu(main, "File")
        add(file, "New Claude Session…", #selector(newClaude(_:)), "n")
        add(file, "New Codex Session…", #selector(newCodex(_:)), "N")
        add(file, "New Antigravity Session…", #selector(newAntigravity(_:)), "n").keyEquivalentModifierMask = [.command, .control]
        add(file, "New Shell…", #selector(newShell(_:)), "t")
        file.addItem(.separator())
        add(file, "Open Folder…", #selector(openFolder(_:)), "o")
        file.addItem(.separator())
        add(file, "Save Session Contents…", #selector(saveContents(_:)), "s")
        add(file, "Copy Session Contents", #selector(copyContents(_:)), "c").keyEquivalentModifierMask = [.command, .option]
        add(file, "Edit Session Note", #selector(editSessionNote(_:)), "n").keyEquivalentModifierMask = [.command, .option]
        add(file, "Bookmark Session", #selector(toggleBookmark(_:)), "B")
        file.addItem(.separator())
        add(file, "Close Session", #selector(closeCurrent(_:)), "w")

        let edit = submenu(main, "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        add(edit, "Find…", #selector(find(_:)), "f")
        add(edit, "Find Next", #selector(findNext(_:)), "g")
        add(edit, "Find Previous", #selector(findPrevious(_:)), "G")

        let view = submenu(main, "View")
        add(view, "All Actions…", #selector(showCommandPalette(_:)), "P")
        add(view, "All Notes", #selector(showAllNotes(_:)), "M")
        add(view, "Usage Stats", #selector(showUsageStats(_:)))
        view.addItem(.separator())
        add(view, "Go to Session List", #selector(focusList(_:)), "l")
        add(view, "Go to Terminal", #selector(focusTerminal(_:)), "j")
        add(view, "Go to Next Pane", #selector(focusOtherPane(_:)), "j").keyEquivalentModifierMask = [.command, .option]
        add(view, "Go to Previous Pane", #selector(focusPreviousPane(_:)), "J").keyEquivalentModifierMask = [.command, .option]
        for (i, side) in PaneSide.allCases.enumerated() {
            let (title, key) = switch side {
            case .left: ("Go to Pane on the Left", NSLeftArrowFunctionKey)
            case .right: ("Go to Pane on the Right", NSRightArrowFunctionKey)
            case .up: ("Go to Pane Above", NSUpArrowFunctionKey)
            case .down: ("Go to Pane Below", NSDownArrowFunctionKey)
            }
            let item = add(view, title, #selector(focusPaneSide(_:)), String(Character(UnicodeScalar(key)!)))
            item.keyEquivalentModifierMask = [.command, .option]
            item.tag = i
        }
        view.addItem(.separator())
        let sidebar = add(view, "Toggle Session List", #selector(toggleSessionList(_:)), "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        add(view, "Auto-Hide Session List", #selector(toggleAutoHide(_:)))
        view.addItem(.separator())
        add(view, "Split Right", #selector(splitRight(_:)), "d")
        add(view, "Split Down", #selector(splitDown(_:)), "D")
        add(view, "Unsplit", #selector(unsplit(_:)))
        add(view, "Make Panes Even", #selector(evenPanes(_:)), "=").keyEquivalentModifierMask = [.command, .control]
        view.addItem(.separator())
        let quick = add(view, "Quick Terminal", #selector(toggleQuickTerminal(_:)))
        // Shows the global key. Without the hot key, e.g. when macOS
        // refused it, the menu takes it while agentz is in front.
        if let combo = GhosttyApp.quickTerminal.hotKey.flatMap(KeyCombo.init(trigger:)) {
            combo.apply(to: quick)
        }
        view.addItem(.separator())
        // For every terminal at once. ⌘= does what ⌘+ does, as in Ghostty,
        // since + needs Shift on most keyboards.
        add(view, "Increase Font Size", #selector(increaseFontSize(_:)), "+")
        let equal = add(view, "Increase Font Size", #selector(increaseFontSize(_:)), "=")
        equal.isHidden = true
        equal.allowsKeyEquivalentWhenHidden = true
        add(view, "Decrease Font Size", #selector(decreaseFontSize(_:)), "-")
        add(view, "Reset Font Size", #selector(resetFontSize(_:)), "0")
        view.addItem(.separator())
        let themes = submenu(view, "Theme")
        themes.delegate = self
        themeMenu = themes

        let sessions = submenu(main, "Sessions")
        add(sessions, "Go to Session…", #selector(showSessionSwitcher(_:)), "e")
        add(sessions, "Next Session", #selector(nextSession(_:)), "]")
        add(sessions, "Previous Session", #selector(previousSession(_:)), "[")
        add(sessions, "Next Session That Needs You", #selector(nextAttention(_:)), "A")
        sessions.addItem(.separator())
        add(sessions, "Filter Sessions", #selector(focusFilter(_:)), "F")
        for (i, range) in SessionRange.allCases.enumerated() {
            if range == .all {
                add(sessions, range.title, #selector(toggleAllSessions(_:)), "I")
            } else if range == .bookmarked {
                sessions.addItem(.separator())
                add(sessions, range.title, #selector(showBookmarks(_:)))
            } else {
                add(sessions, range.title, #selector(selectRange(_:))).tag = i
            }
        }
        sessions.addItem(.separator())
        add(sessions, "Pause Agent Messaging", #selector(toggleMessagingPaused(_:)))
        add(sessions, "Agent Mailbox", #selector(showMailbox(_:)))

        // For the git tab in the focused pane. GitFork's keys, where agentz
        // has no other use for them.
        let git = submenu(main, "Git")
        add(git, "Open Git", #selector(openGit(_:)), "g").keyEquivalentModifierMask = [.command, .option]
        add(git, "Changes", #selector(showGitChanges(_:)), "p")
        add(git, "History", #selector(showGitHistory(_:)))
        git.addItem(.separator())
        add(git, "Switch Branch…", #selector(switchBranch(_:)), "b")
        add(git, "New Branch…", #selector(newBranch(_:)))
        add(git, "File or Folder History…", #selector(pathHistory(_:)))
        add(git, "Open Commit…", #selector(openCommit(_:)))
        git.addItem(.separator())
        add(git, "Fetch All", #selector(gitFetch(_:)))
        add(git, "Pull", #selector(gitPull(_:)))
        add(git, "Push…", #selector(gitPush(_:)))
        git.addItem(.separator())
        add(git, "Refresh", #selector(gitRefresh(_:)), "r")
        add(git, "Git Command Log", #selector(gitCommandLog(_:)), "L")

        let window = submenu(main, "Window")
        add(window, "Pop Out Session", #selector(toggleSessionWindow(_:)))
        window.addItem(.separator())
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window

        let help = submenu(main, "Help")
        add(help, "Keyboard Shortcuts", #selector(showShortcuts(_:)), "/")
        NSApp.helpMenu = help
        return main
    }

    @discardableResult
    private func submenu(_ main: NSMenu, _ title: String) -> NSMenu {
        let item = main.addItem(withTitle: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        item.submenu = menu
        return menu
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }
}

// MARK: - Notifications

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// How long a notice waits for others that come at the same moment.
    private static let noticeDelay: TimeInterval = 1.5

    /// Tells the user about a session, e.g. that its agent is waiting.
    /// `message` is what the agent itself said, e.g. Codex's last reply.
    /// Notices that come at the same moment, like several agents finishing
    /// in the same second, become one notification.
    private func notify(heading: String, title: String, message: String?, key: SessionKey) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        if notices.add(SessionNotice(key: key, heading: heading, title: title, message: message)) {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.noticeDelay) { [weak self] in
                MainActor.assumeIsolated { self?.postNotices() }
            }
        }
    }

    private func postNotices() {
        let (post, replaced) = notices.flush()
        let center = UNUserNotificationCenter.current()
        if !replaced.isEmpty { center.removeDeliveredNotifications(withIdentifiers: replaced) }
        guard let post else { return }
        let content = UNMutableNotificationContent()
        content.title = post.title
        content.body = post.body
        content.sound = .default
        if post.keys.count == 1, let key = post.keys.first {
            content.userInfo = ["agent": key.agent.name, "id": key.id]
        }
        // A newer notice about the same session replaces the older one.
        center.add(UNNotificationRequest(identifier: post.id, content: content, trigger: nil))
    }

    /// The user looks at the session: what was said about it goes away,
    /// once nothing else it says is unseen.
    private func seen(_ key: SessionKey) {
        let done = notices.seen(key)
        if !done.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: done) }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // We only notify about tabs the user is not looking at.
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let key = (info["agent"] as? String).flatMap(Agent.init(name:)).flatMap { agent in
            (info["id"] as? String).map { SessionKey(agent, $0) }
        }
        await MainActor.run {
            NSApp.activate()
            self.windowController?.showWindow(nil)
            if let key {
                self.workspace?.selection = key
                self.workspace?.open(key)
            } else {
                // About several sessions.
                self.workspace?.showNextAttention()
            }
        }
    }
}

private func plural(_ n: Int, _ one: String, _ many: String) -> String {
    "\(n) \(n == 1 ? one : many)"
}
