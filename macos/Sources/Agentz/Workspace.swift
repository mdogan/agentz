import AgentzCore
import AppKit
import Observation

/// What a tab shows in its pane: a terminal running an agent or a shell,
/// or a repository's git client.
@MainActor
protocol PaneContent: AnyObject {
    var paneView: NSView { get }
    /// False once its program ended. A git client runs until its tab closes.
    var isRunning: Bool { get }
    /// It, or something in it, has the keyboard.
    var isFocused: Bool { get }
    func focus()
    /// Only the views in a pane show; the others keep their size.
    func setVisible(_ visible: Bool)
    /// Ends it, when its tab goes away.
    func close()
}

extension Terminal: PaneContent {
    var paneView: NSView { view }
}

/// An agent, shell or git client we started, keyed by the session it
/// belongs to.
@MainActor
final class Tab {
    /// Stable UUID passed into the launched process via `$AGENTZ_TAB_ID` for
    /// inter-agent messaging, even before Codex/Antigravity gets a session ID.
    let tabId: String
    var key: SessionKey
    /// What its pane shows.
    let content: PaneContent
    var cwd: String
    let spawnedAt: Date
    /// Where its row is in the list, newest first: when it started, until
    /// the user drags the row somewhere else.
    var order: Date
    var fallbackTitle: String
    /// Started by resuming an existing transcript.
    let resumed: Bool
    /// A shell we opened by ourselves after an agent quit, and that the user
    /// has not typed into yet. It is closed when the user switches away.
    var placeholder = false
    /// For a shell: the session of the agent the user started inside it.
    var linked: SessionKey?
    /// Last scanned foreground job: process group and command name.
    var foreground: Foreground?
    let turns = TurnTracker()
    var antigravitySignal: TerminalSignal?
    /// What `turns` said on the last tick.
    var busy = false
    /// When it last became the tab the user works in, for the session
    /// switcher's order.
    var shownAt: Date?

    init(
        tabId: String = UUID().uuidString.lowercased(),
        key: SessionKey,
        content: PaneContent,
        cwd: String,
        title: String,
        resumed: Bool
    ) {
        self.tabId = tabId
        self.key = key
        self.content = content
        self.cwd = cwd
        let now = Date()
        spawnedAt = now
        order = now
        fallbackTitle = title
        self.resumed = resumed
    }

    /// The terminal of an agent or shell; nil for a git client.
    var terminal: Terminal? { content as? Terminal }
    var git: GitSession? { content as? GitSession }

    /// True if this tab shows `key`: its own session, or the session of the
    /// agent running inside it.
    func shows(_ key: SessionKey) -> Bool {
        self.key == key || linked == key
    }

    /// A shell is named after the command it runs, e.g. `vim`, and a git
    /// client after the branch it is on.
    var title: String {
        if let git { return git.title }
        if key.agent == .shell, let fg = foreground, terminal?.foregroundGroup == fg.group {
            return fg.name
        }
        return fallbackTitle
    }

    var isRunning: Bool { content.isRunning }
    var isBusy: Bool { isRunning && busy }
}

/// One row in the sidebar.
struct Row: Identifiable, Equatable {
    var key: SessionKey
    var title: String
    var sessionName: String?
    var cwd: String
    /// `repo`, or `repo/worktree` outside the main checkout.
    var place: String
    /// The branch it last worked on, unless `place` says it.
    var branch: String?
    var pr: PullRequest?
    var updated: Date
    /// When its agent's last turn started, and the last tool it called
    /// since then.
    var turnStarted: Date?
    var action: Action?
    /// How full its agent's context window is.
    var context: ContextWindow?
    /// What the list sorts by, newest first. For a session with a tab of
    /// ours, when the tab started: new and resumed sessions go to the top
    /// and stay there, instead of moving up each time the agent writes.
    /// The user can drag those rows to another place.
    var order: Date
    /// The user bookmarked it.
    var bookmarked = false
    /// A bookmark whose session is gone: its transcript was deleted.
    var missing = false
    /// Has a tab of ours: a running agent or shell, or one that just
    /// ended. Active rows come before the rest, whatever their time.
    var active = false
    /// Where it is in a split, on screen or not.
    var pane: SplitPane?
    /// A git tab's repository, in place of when it last ran.
    var git: GitRowStatus?
    /// The list draws the rows of a split's sessions in one box: this
    /// row's part of it, when another of them is right next to it.
    var box: BoxPart?
    var id: SessionKey { key }

    var help: String {
        [title, sessionName == title ? nil : sessionName, "\(key.agent.name) · \(tilde(cwd))"]
            .compactMap { $0 }.joined(separator: "\n")
    }

    /// The list's groups, in order: active, the rest.
    var group: Int { active ? 0 : 1 }
}

/// Where a session is in a split.
struct SplitPane: Equatable {
    /// Which split: 0 for the one on screen, if any, then the hidden ones.
    var group: Int
    /// Which pane, in the order of `frames`.
    var index: Int
    /// Where each of the split's panes is, as shares of the pane area,
    /// with y going up.
    var frames: [CGRect]
    /// The split is on screen.
    var shown: Bool

    var count: Int { frames.count }
}

/// What a session's tab does, for the session switcher.
enum TabState: Equatable {
    /// No tab of ours runs it.
    case notRunning
    case running
    case busy
    /// The agent finished or asks something; what it said.
    case waiting(String)
    /// The agent quit while the user was away.
    case quit
}

/// A part of the box around the rows of a split's sessions.
enum BoxPart {
    case top, middle, bottom
}

/// Which sessions the list shows, by when they were last used, or the
/// bookmarked ones. Sessions with a running agent or shell show in all of
/// them but the bookmarked one.
enum SessionRange: CaseIterable {
    case active, today, week, month, all, bookmarked

    var title: String {
        switch self {
        case .active: "Only Active Sessions"
        case .today: "Today's Sessions"
        case .week: "Last 7 Days' Sessions"
        case .month: "Last 30 Days' Sessions"
        case .all: "All Sessions"
        case .bookmarked: "Bookmarked Sessions"
        }
    }

    func includes(_ updated: Date, now: Date) -> Bool {
        guard self != .active, self != .bookmarked else { return false }
        return since(now: now).map { updated >= $0 } ?? true
    }

    /// The oldest a session in the range can be, nil for no limit. Active
    /// sessions get today's, as most of them ran today: the first scan
    /// reads only sessions this new. Bookmarks get today's too: until the
    /// scan reads the older ones, their rows show what the bookmark kept.
    func since(now: Date) -> Date? {
        switch self {
        case .active, .today, .bookmarked: Calendar.current.startOfDay(for: now)
        case .week: now.addingTimeInterval(-7 * 86400)
        case .month: now.addingTimeInterval(-30 * 86400)
        case .all: nil
        }
    }
}

/// A session's stop at its plan's rate limit.
struct LimitInfo: Equatable {
    var stop: LimitStop
    /// When the limit resets: what the agent said, or what the rate limits
    /// show. Nil if neither tells.
    var reset: Date?
}

/// How to bring back a session no tab of ours runs.
enum ResumeMode {
    case resume
    /// Start a new session with a copy of its conversation, because it
    /// runs in another app.
    case fork
}

/// The repo the list is limited to: all its worktrees, or one folder
/// outside a repo.
struct RepoFilter: Equatable {
    let name: String
    /// The main checkout, or the folder outside a repo.
    let root: String
    /// The worktrees' folders, and their real paths.
    private(set) var dirs: [String]

    init(name: String, root: String, worktrees: [Worktree]) {
        self.name = name
        self.root = root
        let paths = worktrees.isEmpty ? [root] : worktrees.map(\.path)
        var dirs: [String] = []
        for p in paths + paths.compactMap(realPath) where !dirs.contains(p) {
            dirs.append(p)
        }
        self.dirs = dirs
    }

    func contains(_ cwd: String) -> Bool {
        dirs.contains { pathStarts(cwd, with: $0) }
    }
}

@MainActor
@Observable
final class Workspace {
    private(set) var sessions: [Session] = []
    private(set) var loaded = false
    /// `sessions` has all of them, not only the recent ones the first scan
    /// reads.
    private(set) var allLoaded = false
    /// The folder the user last started a session in. ⌘N and friends
    /// offer it when no session is shown.
    private(set) var projectDir: String
    /// The worktrees of the project's repo, main first. Empty outside a
    /// repo.
    private(set) var worktrees: [Worktree] = []
    /// Show only this repo's sessions; nil shows all repos.
    var repo: RepoFilter? { didSet { rebuildRows() } }
    /// At start, today's sessions.
    var range = SessionRange.today {
        didSet {
            if range == .bookmarked, oldValue != .bookmarked { rangeBeforeBookmarks = oldValue }
            rebuildRows()
        }
    }
    var filter = "" { didSet { rebuildRows() } }
    private(set) var rows: [Row] = []
    private var tabRows: [Row] = []
    @ObservationIgnored private var visibleTabRows: [Row] = []
    /// The row the user picked in the list.
    var selection: SessionKey?
    private(set) var sessionWindows: [UUID: PaneLayout] = [:] {
        didSet {
            rebuildRows()
            notifyLayout()
        }
    }
    var focusedSessionWindow: UUID?
    @ObservationIgnored var activateDetachedWindow: ((UUID) -> Void)?
    @ObservationIgnored private var sessionWindowSizes: [UUID: CGSize] = [:]
    @ObservationIgnored private var deferringLayout = false
    @ObservationIgnored private var layoutDeferred = false

    /// The tabs in the main window.
    private(set) var panes = PaneLayout() {
        didSet {
            if panes.current != oldValue.current, let r = tabs.first(where: { $0.key == panes.current }) {
                r.shownAt = Date()
            }
            // The list marks the sessions of each split, and where their
            // panes are.
            if panes.isSplit || oldValue.isSplit, panes.root != oldValue.root {
                rebuildRows()
            }
            notifyLayout()
            scheduleKeep()
        }
    }
    /// Splits off screen, because the user picked a session outside them.
    /// Picking one of their sessions shows them again. They never hold a
    /// tab that ended.
    private(set) var hiddenSplits: [PaneLayout] = [] {
        didSet {
            rebuildRows()
            scheduleKeep()
        }
    }
    /// The tab shown in the focused pane, by its own key.
    private(set) var current: SessionKey? {
        get { panes.current }
        set { panes.current = newValue }
    }
    /// The session of the agent running inside the shown shell.
    private(set) var currentLinked: SessionKey?
    /// The same for the shells in the other panes.
    private(set) var otherLinked: [SessionKey] = []
    private(set) var runningKeys: Set<SessionKey> = []
    /// Claude sessions running outside agentz, as of the last scan.
    private(set) var elsewhere: [SessionKey: RunningElsewhere] = [:]
    private var claudeNames: [String: String] = [:]
    private(set) var busyKeys: Set<SessionKey> = []
    /// Rows whose agent finished or asked something while the user was not
    /// looking, until the user looks, with what it said.
    private(set) var waitingMessages: [SessionKey: String] = [:]
    /// Rows whose agent quit while the user was not looking.
    private(set) var quitKeys: Set<SessionKey> = []
    /// Every session that waits for the user or quit while the user was
    /// away, in list order, then the ones the list's filters hide. Not the
    /// ones put off for later.
    private(set) var attentionKeys: [SessionKey] = []
    private(set) var attentionSince: [SessionKey: Date] = [:]
    /// Sessions that want the user, put off until a time the user picked.
    /// Their row looks like any other until then.
    private(set) var snoozed: [SessionKey: Date] = [:]
    /// Reminders the user set on sessions that did not want them, by when
    /// they go off. Kept for the next launch.
    private(set) var reminders: [SessionKey: Date] = [:]
    /// Sessions whose reminder went off, until the user looks at them.
    /// They want the user like an agent that is waiting.
    private(set) var remindedKeys: Set<SessionKey> = []
    /// Sessions whose agent stopped at the rate limit.
    private(set) var limitStops: [SessionKey: LimitInfo] = [:]
    /// Sessions that get `continue` typed in once their rate limit resets.
    private(set) var continueAtReset: Set<SessionKey> = []
    /// Programs left running in the background, by the session that ran
    /// in their folder when they started.
    private(set) var leftovers: [SessionKey: [Leftover]] = [:]
    /// Unread and paused inter-agent mailbox messages per running session.
    private(set) var mailboxThreads: [String: [MailboxThread]] = [:]
    private(set) var messageCounts: [SessionKey: TabMessageCounts] = [:]
    /// Auto-wake delivery for inter-agent messages is paused.
    private(set) var messagingPaused = false
    /// macOS does not let agentz show notifications.
    var notificationsOff = false
    private(set) var runningCount = 0
    private(set) var status: String?
    private(set) var limits = Limits()
    /// Updated every few seconds, for the "5m ago" labels.
    private(set) var now = Date()

    @ObservationIgnored private(set) var tabs: [Tab] = [] {
        didSet {
            // However a tab goes away, its terminal goes with it, and a
            // hidden split it was in ends.
            for old in oldValue where !tabs.contains(where: { $0 === old }) {
                removeFromSessionWindow(old.key)
                old.content.close()
                waiting[ObjectIdentifier(old)] = nil
                quit.remove(ObjectIdentifier(old))
                endHiddenSplit(with: old.key)
                // A shell or git tab is not resumed: its reminder ends.
                if !old.key.agent.isAgent {
                    cancelReminder(old.key)
                    remindedKeys.remove(old.key)
                }
            }
            notifyLayout()
            scheduleKeep()
        }
    }
    @ObservationIgnored let sleepBlocker = SleepBlocker()
    @ObservationIgnored let mailbox = MailboxBridge()
    @ObservationIgnored private var rawMessageCounts: [String: TabMessageCounts] = [:]
    @ObservationIgnored var onMessagingPausedChanged: ((Bool) -> Void)?
    /// The top of the project's git worktree.
    @ObservationIgnored private(set) var root: String
    @ObservationIgnored private var statusAt = Date.distantPast
    @ObservationIgnored private var nextNewId = 1
    /// Tabs whose agent wants attention, with what to tell the user.
    @ObservationIgnored private var waiting: [ObjectIdentifier: String] = [:]
    /// Tabs whose agent quit while the user was not looking. They stay,
    /// without a process, until the user resumes or closes the session.
    @ObservationIgnored private var quit = Set<ObjectIdentifier>()
    /// `Row.place` by folder.
    @ObservationIgnored private var places: [String: String] = [:]

    /// The tabs or the shown tab changed.
    @ObservationIgnored var onLayout: (() -> Void)?
    @ObservationIgnored var onTick: (() -> Void)?
    @ObservationIgnored var focusTerminal: (() -> Void)?
    /// Shows a notification: `heading`, then the session's `title` and
    /// `message`. Clicking it opens `key`.
    @ObservationIgnored var notify: ((_ heading: String, _ title: String, _ message: String?, _ key: SessionKey) -> Void)?
    /// The user looks at the session `key`: its notifications can go.
    @ObservationIgnored var onSeen: ((SessionKey) -> Void)?
    /// False while the window is in the background, or nobody used the
    /// keyboard or mouse for `awayAfter`: then the user is away, though the
    /// window may still be in front.
    @ObservationIgnored var isUserPresent: () -> Bool = { true }
    static let awayAfter: TimeInterval = 5 * 60
    /// `continueAtReset` changed, and should be kept for the next launch.
    @ObservationIgnored var saveContinues: (([SessionKey]) -> Void)?
    /// `reminders` changed, and should be kept for the next launch. Only
    /// agent sessions: a shell's id is not the same on the next launch.
    @ObservationIgnored var saveReminders: (([SessionKey: Date]) -> Void)?
    /// The stop each session got `continue` for, so each stop gets it once.
    @ObservationIgnored private var continuedFor: [SessionKey: Date] = [:]
    /// How long after the reset time the agent named `continue` is typed:
    /// it names the minute, not the second.
    static let resetGrace: TimeInterval = 60
    /// How long an agent runs before `continue` is typed into it. One that
    /// was just resumed, e.g. at launch, may not read what is typed yet.
    static let settleTime: TimeInterval = 8
    @ObservationIgnored var requestScan: (() -> Void)?
    /// The quick terminal's shell, while it runs. A Claude in it is not in
    /// a tab, so it counts as running elsewhere.
    @ObservationIgnored var quickShellPid: () -> Int32? = { nil }
    /// Asks whether to fork the session `title`, which runs in another
    /// app, instead of resuming it. True to fork.
    @ObservationIgnored var confirmFork: ((_ title: String, _ elsewhere: RunningElsewhere) -> Bool)?
    /// The open tabs changed, and should be kept, so they come back after
    /// a crash.
    @ObservationIgnored var keepTabs: ((SavedState) -> Void)?
    /// What `keepTabs` got last.
    @ObservationIgnored private var keptTabs: SavedState?
    @ObservationIgnored private var keepPending = false
    /// Saved tabs the last launch could not open, e.g. as their session ran
    /// in another app. They are saved with the open tabs, so a later launch
    /// tries them again.
    @ObservationIgnored var unopened: [SavedTab] = []

    let notes: SessionNotes
    let bookmarks: SessionBookmarks

    init(projectDir: String, notes: SessionNotes? = nil, bookmarks: SessionBookmarks? = nil) {
        self.notes = notes ?? SessionNotes()
        self.bookmarks = bookmarks ?? SessionBookmarks()
        let dir = URL(fileURLWithPath: projectDir).standardizedFileURL.path
        self.projectDir = dir
        root = dir
        self.notes.onChange = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.rebuildRows()
                self?.onLayout?()
            }
        }
        self.bookmarks.onChange = { [weak self] in self?.rebuildRows() }
        mailbox.onThreadsChanged = { [weak self] threads in
            let grouped = Dictionary(grouping: threads, by: \.tabId)
            if self?.mailboxThreads != grouped { self?.mailboxThreads = grouped }
        }
        mailbox.onCountsChanged = { [weak self] counts in
            self?.rawMessageCounts = counts
            self?.syncMessageCounts()
        }
        mailbox.onError = { [weak self] msg in
            self?.setStatus("Agent messaging error: \(msg)")
        }
        findRoot()
    }

    func setMessagingPaused(_ paused: Bool, announce: Bool = false) {
        guard messagingPaused != paused else { return }
        messagingPaused = paused
        mailbox.paused = paused
        onMessagingPausedChanged?(paused)
        if announce {
            setStatus(paused ? "Agent messaging paused." : "Agent messaging resumed.")
        }
    }

    func toggleMessagingPaused() {
        setMessagingPaused(!messagingPaused, announce: true)
    }

    func setThreadPaused(_ thread: MailboxThread, paused: Bool) {
        mailbox.setThreadPaused(thread.threadId, paused: paused) { [weak self] error in
            self?.setStatus(error ?? (paused ? "Thread paused." : "Thread resumed."))
        }
    }

    func resumePausedMessages(for key: SessionKey) {
        guard let tab = tabs.first(where: { $0.shows(key) && $0.isRunning }) else { return }
        mailbox.resumePaused(tabId: tab.tabId) { [weak self] resumed in
            guard let self else { return }
            if resumed == 0 {
                self.setStatus("No paused messages for this session.")
            } else {
                let noun = resumed == 1 ? "message" : "messages"
                self.setStatus("Resumed \(resumed) paused \(noun).")
            }
        }
    }

    /// Short peer ID for `agentz msg send <id>`, for a running agent tab.
    func peerId(for key: SessionKey) -> String? {
        guard let tab = tabs.first(where: { $0.shows(key) && $0.isRunning }),
              (tab.linked ?? tab.key).agent.isAgent
        else { return nil }
        return String(tab.tabId.prefix(8))
    }

    private func currentSplitGroups() -> [String: String] {
        var groups: [String: String] = [:]
        if panes.isSplit {
            for key in panes.keys.compactMap(\.self) {
                if let tab = tabs.first(where: { $0.shows(key) && $0.isRunning }) {
                    groups[tab.tabId] = "shown"
                }
            }
        }
        for (id, layout) in sessionWindows where layout.isSplit {
            for key in layout.keys.compactMap(\.self) {
                if let tab = tabs.first(where: { $0.shows(key) && $0.isRunning }) {
                    groups[tab.tabId] = id.uuidString
                }
            }
        }
        for (i, layout) in hiddenSplits.enumerated() {
            for key in layout.keys.compactMap(\.self) {
                if let tab = tabs.first(where: { $0.shows(key) && $0.isRunning }) {
                    groups[tab.tabId] = "hidden-\(i)"
                }
            }
        }
        return groups
    }

    private func syncMessageCounts() {
        var mapped: [SessionKey: TabMessageCounts] = [:]
        for tab in tabs where tab.isRunning {
            guard let count = rawMessageCounts[tab.tabId], count.unread > 0 || count.paused > 0 else { continue }
            mapped[tab.key] = count
            if let linked = tab.linked { mapped[linked] = count }
        }
        if messageCounts != mapped { messageCounts = mapped }
    }

    /// Resolve a shell to the agent currently running inside it. Bare shells
    /// and Git tabs have no agent session, for notes or bookmarks.
    func agentKey(_ key: SessionKey) -> SessionKey? {
        let key = tabs.first(where: { $0.key == key })?.linked ?? key
        return key.agent.isAgent ? key : nil
    }

    /// The agent session of the selected row, else of the shown tab.
    var selectedAgentKey: SessionKey? { (selection ?? currentLinked ?? current).flatMap(agentKey) }

    func isBookmarked(_ key: SessionKey) -> Bool {
        agentKey(key).map(bookmarks.contains) ?? false
    }

    /// Bookmarks the agent session of `key`, or removes its bookmark.
    func toggleBookmark(_ key: SessionKey) {
        guard let key = agentKey(key) else { return }
        if bookmarks.contains(key) {
            bookmarks.remove(key)
        } else {
            let session = sessions.first { $0.key == key }
            let tab = tabs.first { $0.shows(key) }
            bookmarks.add(key, title: session?.title ?? tab?.title ?? key.agent.displayName,
                          folder: session?.cwd ?? tab?.cwd ?? projectDir)
        }
        if let problem = bookmarks.problem { setStatus(problem) }
    }

    /// The range the list showed before the bookmarked sessions.
    @ObservationIgnored private var rangeBeforeBookmarks = SessionRange.today

    /// Shows the bookmarked sessions, or goes back to the range before.
    func toggleBookmarkedRange() {
        range = range == .bookmarked ? rangeBeforeBookmarks : .bookmarked
    }

    func hasNoteSession(_ key: SessionKey) -> Bool {
        sessions.contains { $0.key == key } || tabs.contains { $0.shows(key) }
    }

    func ensureNote(_ key: SessionKey) -> UUID? {
        guard let key = agentKey(key) else { return nil }
        let session = sessions.first { $0.key == key }
        let tab = tabs.first { $0.shows(key) }
        return notes.create(for: key, title: session?.title ?? tab?.title ?? key.agent.displayName,
                            folder: session?.cwd ?? tab?.cwd ?? projectDir)
    }

    var currentTab: Tab? {
        tabs.first { $0.key == current }
    }

    var activeTab: Tab? { tab(in: focusedSessionWindow) }
    var activeLayout: PaneLayout { layout(in: focusedSessionWindow) }

    func layout(in windowID: UUID?) -> PaneLayout {
        guard let windowID else { return panes }
        return sessionWindows[windowID] ?? PaneLayout()
    }

    func tab(in windowID: UUID?) -> Tab? {
        let key = layout(in: windowID).current
        return tabs.first { $0.key == key }
    }

    func sessionWindow(for key: SessionKey) -> UUID? {
        sessionWindows.first { $0.value.keys.contains(key) }?.key
    }

    func isDetached(_ key: SessionKey) -> Bool {
        guard !sessionWindows.isEmpty, let tab = tabs.first(where: { $0.shows(key) }) else { return false }
        return sessionWindow(for: tab.key) != nil
    }

    private func notifyLayout() {
        if deferringLayout {
            layoutDeferred = true
        } else {
            onLayout?()
        }
    }

    private func batchLayout(_ body: () -> Void) {
        let wasDeferring = deferringLayout
        deferringLayout = true
        defer {
            deferringLayout = wasDeferring
            if !wasDeferring, layoutDeferred {
                layoutDeferred = false
                onLayout?()
            }
        }
        body()
    }

    private func hasWindow(_ windowID: UUID?) -> Bool {
        windowID.map { sessionWindows[$0] != nil } ?? true
    }

    private func setLayout(_ layout: PaneLayout, in windowID: UUID?) {
        if let windowID {
            guard sessionWindows[windowID] != nil, sessionWindows[windowID] != layout else { return }
            sessionWindows[windowID] = layout
        } else {
            panes = layout
        }
    }

    private func removeFromSessionWindow(_ key: SessionKey) {
        guard let id = sessionWindow(for: key), var layout = sessionWindows[id],
              let pane = layout.keys.firstIndex(of: key) else { return }
        layout.remove(pane)
        if layout.count == 1, layout.current == key || layout.current == nil {
            sessionWindowSizes[id] = nil
            sessionWindows[id] = nil
        } else {
            sessionWindows[id] = layout
        }
    }

    func popOut(_ key: SessionKey) {
        guard let tab = tabs.first(where: { $0.shows(key) && $0.isRunning }) else { return }
        if sessionWindow(for: tab.key) != nil {
            show(tab)
            return
        }
        tab.placeholder = false
        endHiddenSplit(with: tab.key)
        let id = UUID()
        batchLayout {
            if let pane = panes.keys.firstIndex(of: tab.key) {
                if panes.isSplit { panes.remove(pane) } else { current = nil }
            }
            sessionWindows[id] = PaneLayout(keys: [tab.key])
        }
        activateDetachedWindow?(id)
    }

    func dock(_ key: SessionKey) {
        guard let tab = tabs.first(where: { $0.shows(key) }), sessionWindow(for: tab.key) != nil else { return }
        batchLayout {
            removeFromSessionWindow(tab.key)
            show(tab)
        }
        selection = tab.linked ?? tab.key
        focusTerminal?()
    }

    func dockWindow(_ id: UUID) {
        guard let layout = sessionWindows[id], let tab = tab(in: id) else { return }
        if !layout.isSplit {
            dock(tab.key)
            return
        }
        batchLayout {
            sessionWindowSizes[id] = nil
            sessionWindows[id] = nil
            if panes.isSplit { hiddenSplits.append(panes) }
            panes = layout
            prune()
        }
        selection = tab.linked ?? tab.key
        focusTerminal?()
    }

    private func isInFocusedWindow(_ tab: Tab) -> Bool {
        activeLayout.keys.contains(tab.key)
    }

    /// The tabs in the panes the user does not work in, while split.
    var otherTabs: [Tab] {
        panes.others.compactMap { key in tabs.first { $0.key == key } }
    }

    /// Pids of our running shells, for the process scan.
    var shellPids: [Int32] {
        tabs.filter { $0.key.agent == .shell && $0.isRunning }.compactMap { $0.terminal?.pid }
    }

    /// Pids of the Codex processes we started whose session id we don't know.
    var newAgentPids: [Int32] {
        tabs.filter { $0.key.id.hasPrefix("new-") && $0.key.agent == .codex && $0.isRunning }
            .compactMap { $0.terminal?.pid }
    }

    var antigravityPids: [Int32] {
        tabs.filter { $0.key.agent == .antigravity && $0.isRunning }
            .compactMap { $0.terminal?.pid }
    }

    private(set) var antigravityStatuses: [String: LiveStatus] = [:]

    func setStatus(_ message: String) {
        status = message
        statusAt = Date()
    }

    /// The worktree the open folder is in.
    var currentWorktree: Worktree? {
        worktree(containing: projectDir, in: worktrees)
    }

    func openProject(_ dir: String) {
        let dir = URL(fileURLWithPath: dir).standardizedFileURL.path
        guard dir != projectDir else { return }
        projectDir = dir
        // Another worktree of the same repo keeps the list until the scan.
        if worktree(containing: dir, in: worktrees) == nil { worktrees = [] }
        root = dir
        findRoot()
        rebuildRows()
        requestScan?()
    }

    /// Asks git for the top of the worktree off the main thread. Until it
    /// answers, new sessions start in the folder itself.
    private func findRoot() {
        let dir = projectDir
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let root = projectRoot(dir)
            DispatchQueue.main.async {
                guard let self, self.projectDir == dir else { return }
                self.root = root
            }
        }
    }

    // MARK: - Saving and restoring

    /// Save only tabs that still have a process, and the
    /// split. The screen and shell history are transient; agents continue
    /// from their transcripts.
    func savedState() -> SavedState {
        var state = SavedState(project: projectDir)
        var index: [SessionKey: UInt32] = [:]
        let open = tabs.sorted(by: { $0.order < $1.order }).filter(\.isRunning).map { ($0, saved($0)) }
        // Older than the open tabs. Not the ones opened since.
        state.tabs = unopened.filter { tab in
            tab.id == nil || !open.contains { $0.1.agent == tab.agent && $0.1.id == tab.id }
        }
        // In the list's order, oldest first, as `restore` starts them.
        for (r, tab) in open {
            index[r.key] = UInt32(state.tabs.count)
            state.tabs.append(tab)
        }
        state.active = current.flatMap { index[$0] }
        func savedSplit(_ layout: PaneLayout) -> SavedSplit? {
            layout.split.map { direction in
                SavedSplit(
                    direction: direction,
                    panes: layout.keys.map { $0.flatMap { index[$0] } },
                    focused: UInt32(layout.focused),
                    layout: layout.root.saved
                )
            }
        }
        state.split = savedSplit(panes)
        state.hiddenSplits = hiddenSplits.compactMap(savedSplit)
        return state
    }

    private func saved(_ r: Tab) -> SavedTab {
        let linked = r.linked.flatMap { key in sessions.first { $0.key == key } }
        let session = linked ?? sessions.first { $0.key == r.key }
        let agent = linked?.agent ?? r.key.agent
        let id = session?.id ?? (r.resumed && r.key.agent != .shell ? r.key.id : nil)
        let cwd: String = if let linked {
            linked.cwd
        } else if agent == .shell {
            r.terminal?.pid.flatMap(workingDirectory) ?? r.cwd
        } else {
            r.cwd
        }
        let title = session?.title ?? (agent == .shell ? Launch.shellName : r.title)
        return SavedTab(agent: agent, id: id, cwd: cwd, title: title, tabId: r.tabId)
    }

    /// Hands the open tabs to `keepTabs` soon, once for all changes made
    /// until then.
    private func scheduleKeep() {
        guard keepTabs != nil, !keepPending else { return }
        keepPending = true
        DispatchQueue.main.async { [weak self] in
            self?.keepPending = false
            self?.keepOpenTabs()
        }
    }

    /// Hands the open tabs to `keepTabs` when they changed: opened, closed,
    /// moved, split, or their session or folder moved on.
    func keepOpenTabs() {
        guard let keepTabs else { return }
        let state = savedState()
        guard state != keptTabs else { return }
        keptTabs = state
        keepTabs(state)
    }

    /// The open tabs were saved on quit, which removed the copy kept for a
    /// crash.
    func forgetKeptTabs() {
        keptTabs = nil
    }

    /// Recreates saved tabs in their original order, then shows the tab that
    /// was selected on quit, or the split, and keeps the hidden splits.
    /// Returns tabs that could not be opened so the next launch can try them
    /// again.
    func restore(_ saved: SavedState) -> SavedState {
        // The new tabs' keys, by their index in `saved.tabs`.
        var started: [Int: SessionKey] = [:]
        var failed = SavedState(project: saved.project)
        var skipped = 0
        for (i, tab) in saved.tabs.enumerated() {
            // Resuming it here too would make two processes write to it. The
            // next launch tries again.
            let elsewhere = tab.agent == .claude ? tab.id.flatMap { claudeRunningElsewhere($0, quickShellPid()) } : nil
            if elsewhere != nil { skipped += 1 }
            if elsewhere == nil, start(tab.agent, resume: tab.id, cwd: tab.cwd, title: tab.title, focus: false, tabId: tab.tabId) {
                started[i] = current
            } else {
                if saved.active.map(Int.init) == i { failed.active = UInt32(failed.tabs.count) }
                failed.tabs.append(tab)
            }
        }
        func layout(_ split: SavedSplit) -> PaneLayout? {
            let keys = split.panes.map { $0.flatMap { started[Int($0)] } }
            // Not if all its tabs are gone. Not with a git tab either,
            // which an earlier version let into splits.
            guard keys.count >= 2, split.focused < keys.count, keys.contains(where: { $0 != nil }),
                  !keys.contains(where: { $0?.agent == .git })
            else { return nil }
            // Saved before there could be more than two panes: two, even.
            if split.layout.isEmpty {
                guard keys.count == 2 else { return nil }
                return PaneLayout(keys: keys, split: split.direction, focused: Int(split.focused))
            }
            return PaneNode(saved: split.layout, keys: keys).map { PaneLayout(root: $0, focused: Int(split.focused)) }
        }
        hiddenSplits += saved.hiddenSplits.compactMap(layout)
        if let layout = saved.split.flatMap(layout) {
            panes = layout
            // Nil leaves an empty focused pane as it is.
            selection = current
        } else if let selected = saved.active.flatMap({ started[Int($0)] }) {
            selection = selected
            current = selected
        } else if let last = current, hiddenSplits.contains(where: { $0.keys.contains(last) }) {
            // The last tab started is in a hidden split, not on its own.
            current = nil
        }
        rebuildRows()
        if skipped > 0 {
            setStatus(skipped == 1
                ? "A saved session runs in another app, so agentz did not resume it."
                : "\(skipped) saved sessions run in other apps, so agentz did not resume them.")
        }
        return failed
    }

    // MARK: - Updates

    /// Runs a few times a second. Reads what every program signaled, and
    /// tells the user about agents that want attention while the user is
    /// away or working in another pane. Only the focused pane counts as seen.
    func tick() {
        var cwdChanged = false
        let present = isUserPresent()
        for r in tabs {
            r.terminal?.poll()
        }
        for r in tabs {
            if updateTurn(r, present: present) { cwdChanged = true }
        }
        UsageTracker.shared.tick(tabs: tabs, activeTab: activeTab, present: present)
        let rowChanged = tabs.contains { r in
            (r.key.agent == .shell && r.linked == nil || r.key.agent == .git)
                && tabRows.contains { $0.key == r.key && ($0.title != r.title || $0.git != r.git?.status) }
        }
        if cwdChanged || rowChanged {
            rebuildRows()
        } else {
            refreshStates()
        }
        endSnoozes()
        fireReminders()
        seeReminded(present: present)
        continueAfterLimits()
        mailbox.tick(tabs: tabs, sessions: sessions, waiting: waiting, splitGroups: currentSplitGroups())
        syncMessageCounts()
        if status != nil, Date().timeIntervalSince(statusAt) > 6 { status = nil }
        if Date().timeIntervalSince(now) >= 10 { now = Date() }
        onTick?()
    }

    private func updateTurn(_ tab: Tab, present: Bool) -> Bool {
        let looking = present && activeLayout.current == tab.key
        let update = tab.turns.update(tab.isRunning)
        tab.busy = update.busy
        if looking {
            waiting[ObjectIdentifier(tab)] = nil
            onSeen?(tab.key)
            if let linked = tab.linked { onSeen?(linked) }
        } else if let notice = update.notice,
                  let key = tab.key.agent == .shell ? tab.linked : tab.key {
            let title = sessions.first { $0.key == key }?.title ?? tab.fallbackTitle
            waiting[ObjectIdentifier(tab)] = notice.message ?? "Finished"
            notify?("\(key.agent.displayName) is waiting", title, notice.message, key)
        }
        if let cwd = update.cwd, tab.key.agent == .shell, cwd != tab.cwd {
            tab.cwd = cwd
            return true
        }
        return false
    }

    /// Results of a background scan of `dir`.
    @ObservationIgnored private var nextRangeChange = Date.distantPast

    func apply(_ scan: Scan, dir: String) {
        let limitsChanged = scan.limits != limits
        var rowsChanged = scan.sessions != nil || Date() >= nextRangeChange
        // Nil when nothing changed since the last scan.
        if let scanned = scan.sessions { sessions = scanned }
        if !loaded { loaded = true }
        if scan.complete && !allLoaded { allLoaded = true }
        if scan.limits != limits { limits = scan.limits }
        if dir == projectDir, scan.worktrees != worktrees {
            rowsChanged = true
            worktrees = scan.worktrees
            places = [:]
            // A worktree was added or removed in the filtered repo.
            if let r = repo, r.root == worktrees.first?.path {
                repo = RepoFilter(name: r.name, root: r.root, worktrees: worktrees)
            }
        }
        let elsewhere = Dictionary(scan.elsewhere.map { (SessionKey(.claude, $0.id), $0) }) { a, b in a.busy ? a : b }
        if elsewhere != self.elsewhere { self.elsewhere = elsewhere; rowsChanged = true }
        if claudeNames != scan.claudeNames { claudeNames = scan.claudeNames; rowsChanged = true }
        let shellsChanged = linkShells(scan.shells)
        let newChanged = bindNewSessions(scan.newSessions)
        if shellsChanged || newChanged {
            syncAntigravityBusy()
        }
        if let scanned = scan.sessions {
            notes.refreshMetadata(scanned)
            bookmarks.refreshMetadata(scanned)
        }
        if scan.sessions != nil || limitsChanged || limitStops.values.contains(where: { Date().timeIntervalSince($0.stop.at) >= 7 * 86400 }) {
            let stops = limitInfo()
            if stops != limitStops { limitStops = stops }
        }
        // Ownership can change as tabs open or close, even for the same PID.
        if !scan.leftovers.isEmpty || !leftovers.isEmpty {
            let left = owners(of: scan.leftovers)
            if left != leftovers { leftovers = left }
        }
        if rowsChanged || shellsChanged || newChanged { rebuildRows() }
        else { refreshStates() }
        keepOpenTabs()
    }

    /// Forwards Antigravity's status-line busy state to each running tab's
    /// turn tracker, covering both Agentz-launched and manually started `agy`.
    func applyAntigravityStatuses(_ statuses: [String: LiveStatus], ids: Set<String>?) {
        if let ids {
            for id in ids where antigravityStatuses[id] != statuses[id] {
                antigravityStatuses[id] = statuses[id]
            }
        } else if antigravityStatuses != statuses {
            antigravityStatuses = statuses
        }
        let changes = syncAntigravityBusy(ids: ids)
        if changes.cwd { rebuildRows() }
        else if changes.status { refreshStates() }
    }

    @discardableResult
    private func syncAntigravityBusy(ids: Set<String>? = nil) -> (status: Bool, cwd: Bool) {
        var changed = false
        var cwdChanged = false
        let present = isUserPresent()
        for tab in tabs where tab.isRunning {
            let agentKey = tab.linked ?? tab.key
            guard agentKey.agent == .antigravity, ids?.contains(agentKey.id) != false else { continue }
            let status = antigravityStatuses[agentKey.id]
            let signal: TerminalSignal? = status?.needsApproval == true
                ? .needsApproval : status?.busy.map { .progress($0) }
            guard signal != tab.antigravitySignal else { continue }
            if tab.antigravitySignal == .needsApproval {
                waiting[ObjectIdentifier(tab)] = nil
            }
            tab.antigravitySignal = signal
            if let signal { tab.turns.receive(signal) }
            else { tab.turns.forgetReportedBusy() }
            if updateTurn(tab, present: present) { cwdChanged = true }
            changed = true
        }
        return (changed, cwdChanged)
    }

    func antigravityContext(for key: SessionKey) -> ContextWindow? {
        guard key.agent == .antigravity, let status = antigravityStatuses[key.id],
              let used = status.used else { return nil }
        return ContextWindow(used: used, size: status.size)
    }

    /// The sessions that stopped at the rate limit this week, and when
    /// their limit resets.
    private func limitInfo() -> [SessionKey: LimitInfo] {
        let week = Date().addingTimeInterval(-7 * 86400)
        var out: [SessionKey: LimitInfo] = [:]
        for s in sessions {
            guard let stop = s.limit, stop.at > week else { continue }
            let usage = switch s.agent {
            case .codex: limits.codex
            case .antigravity: limits.antigravity
            default: limits.claude
            }
            out[s.key] = LimitInfo(stop: stop, reset: limitReset(stop.message, at: stop.at) ?? limitReset(usage, after: stop.at))
        }
        return out
    }

    /// Which session each program left running came from: the one that
    /// ran in its folder when it started, the deepest folder first, then
    /// the latest. A program no session ran by is left out.
    private func owners(of found: [Leftover]) -> [SessionKey: [Leftover]] {
        guard !found.isEmpty else { return [:] }
        let now = Date()
        let home = Paths.home
        var out: [SessionKey: [Leftover]] = [:]
        for program in found {
            var best: (key: SessionKey, depth: Int, until: Date)?
            func consider(_ key: SessionKey, _ dir: String, from: Date, until: Date) {
                guard program.started >= from.addingTimeInterval(-5), program.started <= until.addingTimeInterval(60),
                      dir != "/", dir != home,
                      pathStarts(program.cwd, with: dir) || realPath(dir).map({ pathStarts(program.cwd, with: $0) }) == true
                else { return }
                if let b = best, b.depth > dir.count || (b.depth == dir.count && b.until >= until) { return }
                best = (key, dir.count, until)
            }
            for r in tabs {
                consider(r.linked ?? r.key, r.cwd, from: r.spawnedAt, until: now)
            }
            for s in sessions {
                consider(s.key, s.cwd, from: s.created, until: s.updated)
            }
            if let key = best?.key { out[key, default: []].append(program) }
        }
        return out
    }

    /// Attaches each shell to the session of the agent the user started in
    /// it, so that session's row opens the shell instead of a second copy.
    private func linkShells(_ shells: [ShellProcess]) -> Bool {
        var changed = false
        for r in tabs where r.key.agent == .shell {
            let found = r.terminal?.pid.flatMap { pid in shells.first { $0.pid == pid } }
            if r.foreground != found?.foreground { changed = true }
            r.foreground = found?.foreground
            let linked = found?.agent
            if linked != nil {
                // The shell's row is about to be hidden behind the session's.
                if selection == r.key { selection = linked }
                r.placeholder = false
            } else if let old = r.linked, selection == old {
                selection = r.key
            }
            if let old = r.linked, old != linked {
                let boundFromProvisional = linked.map {
                    old.id.hasPrefix("new-") && !$0.id.hasPrefix("new-") && old.agent == $0.agent
                } ?? false
                if boundFromProvisional, let linked {
                    notes.rebind(from: old, to: linked)
                    bookmarks.rebind(from: old, to: linked)
                } else {
                    r.turns.forgetReportedBusy()
                    r.antigravitySignal = nil
                    r.busy = false
                    waiting[ObjectIdentifier(r)] = nil
                }
                if selection == old { selection = linked ?? r.key }
            }
            if r.linked != linked { changed = true }
            r.linked = linked
        }
        // Pane actions follow the linked agent when a shell is reused.
        if changed { onLayout?() }
        return changed
    }

    /// Codex and Antigravity do not let us choose the id of a new session.
    /// Once the process we started has one open (`found`, by pid), the tab
    /// takes that session's id.
    private func bindNewSessions(_ found: [Int32: String]) -> Bool {
        var changed = false
        for r in tabs where r.isRunning && (r.key.agent == .antigravity || (r.key.agent == .codex && r.key.id.hasPrefix("new-"))) {
            guard let id = r.terminal?.pid.flatMap({ found[$0] }) else { continue }
            let key = SessionKey(r.key.agent, id)
            guard key != r.key else { continue }
            guard !tabs.contains(where: { $0 !== r && $0.shows(key) }) else { continue }
            let old = r.key
            changed = true
            r.key = key
            if old.id.hasPrefix("new-") {
                notes.rebind(from: old, to: key)
                bookmarks.rebind(from: old, to: key)
                if let date = reminders.removeValue(forKey: old) { remind(key, at: date) }
                if remindedKeys.remove(old) != nil { remindedKeys.insert(key) }
            } else {
                r.turns.forgetReportedBusy()
                r.antigravitySignal = nil
                r.busy = false
                waiting[ObjectIdentifier(r)] = nil
            }
            if let pane = panes.keys.firstIndex(of: old) { panes.keys[pane] = key }
            if let id = sessionWindow(for: old), var layout = sessionWindows[id],
               let pane = layout.keys.firstIndex(of: old) {
                layout.keys[pane] = key
                setLayout(layout, in: id)
            }
            for i in hiddenSplits.indices {
                if let pane = hiddenSplits[i].keys.firstIndex(of: old) { hiddenSplits[i].keys[pane] = key }
            }
            if selection == old { selection = key }
        }
        return changed
    }

    /// A row for each session, in the range unless `all`, and for each tab
    /// with no session, in no order.
    private func makeRows(all: Bool) -> [Row] {
        // Rows with a process of ours stay visible whatever the range, so a
        // running agent can't get lost, and so do sessions running elsewhere.
        let now = Date()
        let cutoff = range.since(now: now)
        if !all {
            nextRangeChange = range == .today ? Calendar.current.dateInterval(of: .day, for: now)?.end ?? now : .distantFuture
        }
        let onlyBookmarks = !all && range == .bookmarked
        var rows: [Row] = sessions.compactMap { s in
            let key = s.key
            let tab = tabs.first { $0.shows(key) }
            if onlyBookmarks {
                guard bookmarks.contains(key) else { return nil }
            } else {
                guard all || tab != nil || elsewhere[key] != nil || (range != .active && cutoff.map { s.updated >= $0 } != false) else { return nil }
            }
            if !all, tab == nil, elsewhere[key] == nil, range == .week || range == .month {
                nextRangeChange = min(nextRangeChange, s.updated.addingTimeInterval(range == .week ? 7 * 86400 : 30 * 86400))
            }
            let order = tab?.order ?? s.updated
            let place = place(s.cwd)
            return Row(
                key: key, title: s.title, sessionName: sessionName(for: key, transcript: s),
                cwd: s.cwd, place: place, branch: shownBranch(s.branch, place: place), pr: s.pr,
                updated: s.updated, turnStarted: s.turnStarted, action: s.action, context: s.context, order: order,
                bookmarked: bookmarks.contains(key), active: tab != nil
            )
        }
        // Sessions we started that have no transcript yet, and shells. A
        // shell running an agent is shown as that agent's session.
        for r in tabs where !rows.contains(where: { r.shows($0.key) }) {
            let key = r.linked ?? r.key
            guard !onlyBookmarks || bookmarks.contains(key) else { continue }
            let title = r.linked.map { newTitle($0.agent) } ?? r.title
            rows.append(Row(key: key, title: title, sessionName: sessionName(for: key),
                            cwd: r.cwd, place: place(r.cwd), updated: r.spawnedAt, order: r.order,
                            bookmarked: bookmarks.contains(key), active: true, git: r.git?.status))
        }
        // Bookmarks the scan has not read yet, or whose session is gone,
        // from what the bookmark kept.
        if onlyBookmarks {
            for b in bookmarks.bookmarks {
                guard let key = b.key, !rows.contains(where: { $0.key == key }) else { continue }
                rows.append(Row(key: key, title: b.title, cwd: b.folder, place: place(b.folder), updated: b.added, order: b.added,
                                bookmarked: true, missing: allLoaded))
            }
        }
        return rows
    }

    private func sessionName(for key: SessionKey, transcript: Session? = nil) -> String? {
        if key.agent == .claude, let live = claudeNames[key.id] { return live }
        if let transcript, transcript.titleIsName { return transcript.title }
        return nil
    }

    /// A selected session can be outside the current sidebar filter.
    func row(for key: SessionKey) -> Row? {
        if let row = tabRows.first(where: { $0.key == key }) { return row }
        if let session = sessions.first(where: { $0.key == key }) {
            let place = place(session.cwd)
            return Row(key: key, title: session.title, sessionName: sessionName(for: key, transcript: session),
                       cwd: session.cwd, place: place,
                       branch: shownBranch(session.branch, place: place), pr: session.pr,
                       updated: session.updated, order: session.updated, bookmarked: bookmarks.contains(key))
        }
        guard let tab = tabs.first(where: { $0.shows(key) }) else { return nil }
        let title = tab.linked.map { newTitle($0.agent) } ?? tab.title
        return Row(key: key, title: title, sessionName: sessionName(for: tab.linked ?? key),
                   cwd: tab.cwd, place: place(tab.cwd), updated: tab.spawnedAt, order: tab.order)
    }

    /// Every session, whatever the range, repository and filter, for the
    /// session switcher. The ones shown here most recently come first, so
    /// the one before the current is second; then the list's order.
    func switcherRows() -> [Row] {
        let shown = makeRows(all: true).map { row in
            (row, tabs.first { $0.shows(row.key) }?.shownAt ?? .distantPast)
        }
        return shown.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            return a.0.group != b.0.group ? a.0.group < b.0.group : a.0.order > b.0.order
        }
        .map(\.0)
    }

    func rebuildRows() {
        var rows = makeRows(all: false)
        let splitPanes = splitPanesBySession()
        if !splitPanes.isEmpty {
            for i in rows.indices where rows[i].active { rows[i].pane = splitPanes[rows[i].key] }
        }
        let active = rows.filter(\.active)
        if active != tabRows { tabRows = active }
        if let repo {
            rows = rows.filter { repo.contains($0.cwd) }
        }
        if !filter.isEmpty {
            let q = filter.lowercased()
            rows = rows.filter {
                $0.title.lowercased().contains(q) || $0.sessionName?.localizedStandardContains(filter) == true
                    || $0.cwd.lowercased().contains(q) || $0.key.agent.name.contains(q)
                    || notes.note(for: $0.key)?.text.localizedStandardContains(filter) == true
            }
        }
        rows.sort { $0.group != $1.group ? $0.group < $1.group : $0.order > $1.order }
        rows = groupSplits(rows)
        visibleTabRows = rows.filter(\.active)
        if rows != self.rows { self.rows = rows }
        refreshStates()
    }

    /// Each split's pane positions, for its rows in the session list.
    private func splitPanesBySession() -> [SessionKey: SplitPane] {
        let detached = sessionWindows.sorted { $0.key.uuidString < $1.key.uuidString }.map(\.value)
        let shown = ([panes] + detached).filter(\.isSplit)
        var positions: [SessionKey: SplitPane] = [:]
        for (group, layout) in (shown + hiddenSplits).enumerated() {
            let frames = layout.unitFrames
            for (index, key) in layout.keys.enumerated() {
                guard let key, let tab = tabs.first(where: { $0.key == key }) else { continue }
                let pane = SplitPane(group: group, index: index, frames: frames, shown: group < shown.count)
                positions[key] = pane
                if let linked = tab.linked { positions[linked] = pane }
            }
        }
        return positions
    }

    /// Puts the sessions of each split next to each other, in pane order,
    /// where the first of them is in the list, and boxes them together.
    private func groupSplits(_ rows: [Row]) -> [Row] {
        guard rows.contains(where: { $0.pane != nil }) else { return rows }
        var placed = Set<SessionKey>()
        var grouped: [Row] = []
        for row in rows where !placed.contains(row.key) {
            var group = [row]
            if let pane = row.pane {
                group = rows.filter { $0.pane?.group == pane.group && !placed.contains($0.key) }
                    .sorted { $0.pane!.index < $1.pane!.index }
            }
            for r in group {
                placed.insert(r.key)
                grouped.append(r)
            }
        }
        var start = 0
        while start < grouped.count {
            var end = start
            if let group = grouped[start].pane?.group {
                while end + 1 < grouped.count, grouped[end + 1].pane?.group == group { end += 1 }
            }
            if end > start {
                grouped[start].box = .top
                for i in start + 1 ..< end { grouped[i].box = .middle }
                grouped[end].box = .bottom
            }
            start = end + 1
        }
        return grouped
    }

    private func place(_ cwd: String) -> String {
        if let p = places[cwd] { return p }
        let p = placeName(cwd)
        places[cwd] = p
        return p
    }

    /// Which rows run and work, for the list. Only assigned when it changed,
    /// so the list does not redraw on every tick.
    private func refreshStates() {
        var running = Set<SessionKey>()
        var busy = Set<SessionKey>()
        var waitingRows: [SessionKey: String] = [:]
        var quitRows = Set<SessionKey>()
        var attention: [SessionKey] = []
        for row in visibleTabRows {
            guard let r = tabs.first(where: { $0.shows(row.key) && $0.isRunning }) else {
                if tabs.contains(where: { $0.shows(row.key) && quit.contains(ObjectIdentifier($0)) }) {
                    quitRows.insert(row.key)
                    attention.append(row.key)
                }
                continue
            }
            running.insert(row.key)
            if r.isBusy { busy.insert(row.key) }
            if let message = waiting[ObjectIdentifier(r)] {
                waitingRows[row.key] = message
                attention.append(row.key)
            }
        }
        // A session the filters hide still wants the user.
        for r in tabs where r.isRunning ? waiting[ObjectIdentifier(r)] != nil : quit.contains(ObjectIdentifier(r)) {
            let key = r.linked ?? r.key
            if !attention.contains(where: r.shows) { attention.append(key) }
        }
        // A reminder that went off, in list order, then the hidden ones.
        if !remindedKeys.isEmpty {
            let shown = rows.map(\.key).filter(remindedKeys.contains)
            for key in shown + remindedKeys.subtracting(shown).sorted(by: { $0.description < $1.description })
                where !attention.contains(key) {
                attention.append(key)
            }
        }
        // Put off for later, until the user looks at it or it ends.
        var dates = attentionSince.filter { attention.contains($0.key) }
        for key in attention where dates[key] == nil { dates[key] = Date() }
        if dates != attentionSince { attentionSince = dates }
        let snoozes = snoozed.filter { attention.contains($0.key) }
        if snoozes != snoozed { snoozed = snoozes }
        attention.removeAll { snoozed[$0] != nil }
        if running != runningKeys { runningKeys = running }
        if busy != busyKeys { busyKeys = busy }
        if waitingRows != waitingMessages { waitingMessages = waitingRows }
        if quitRows != quitKeys { quitKeys = quitRows }
        if attention != attentionKeys { attentionKeys = attention }
        let count = tabs.filter(\.isRunning).count
        if count != runningCount { runningCount = count }
        let linked = currentTab?.linked
        if linked != currentLinked { currentLinked = linked }
        let other = otherTabs.compactMap(\.linked)
        if other != otherLinked { otherLinked = other }
        // All agents count, even outside the shown panes or list filters.
        // Shell commands and programs left running do not count as agents.
        sleepBlocker.setWorking(tabs.contains {
            $0.isBusy && ($0.key.agent != .shell || $0.linked != nil)
        } || elsewhere.values.contains { $0.busy })
    }

    /// What the session's tab does, also when the list's filters hide it.
    func tabState(_ key: SessionKey) -> TabState {
        guard let r = tabs.first(where: { $0.shows(key) && $0.isRunning }) else {
            return tabs.contains { $0.shows(key) && quit.contains(ObjectIdentifier($0)) } ? .quit : .notRunning
        }
        if let message = waiting[ObjectIdentifier(r)] { return .waiting(message) }
        return r.isBusy ? .busy : .running
    }

    func isCurrent(_ key: SessionKey) -> Bool {
        if let id = focusedSessionWindow { return tab(in: id)?.shows(key) == true }
        return key == current || key == currentLinked
    }

    /// True if the session shows in a pane on screen the user does not
    /// work in.
    func isInOtherPane(_ key: SessionKey) -> Bool {
        if let id = focusedSessionWindow {
            return layout(in: id).others.contains { paneKey in tabs.first { $0.key == paneKey }?.shows(key) == true }
        }
        return panes.others.contains(key) || otherLinked.contains(key)
    }

    // MARK: - Starting and switching

    /// Shows the session. If its agent is already running we just switch to
    /// it; otherwise we resume it in a new terminal. A split on screen stays
    /// as it is, unless the session goes into its empty pane.
    func open(_ key: SessionKey) {
        if let r = tabs.first(where: { $0.shows(key) && $0.isRunning }) {
            show(r, focus: true)
            return
        }
        if rows.first(where: { $0.key == key })?.missing == true {
            setStatus("This session's transcript is gone. Its bookmark is kept until you remove it.")
            return
        }
        guard let mode = resumeMode(key) else { return }
        makeRoom()
        resume(key, mode)
    }

    /// How to bring back the session `key`, which no tab of ours runs. A
    /// Claude session that runs in another app is forked if the user agrees,
    /// since resuming it too would make two processes write to it. Nil if
    /// the user would rather not.
    private func resumeMode(_ key: SessionKey) -> ResumeMode? {
        guard key.agent == .claude, let other = claudeRunningElsewhere(key.id, quickShellPid()) else { return .resume }
        let title = rows.first { $0.key == key }?.title ?? sessions.first { $0.key == key }?.title ?? key.id
        return confirmFork?(title, other) == true ? .fork : nil
    }

    /// Resumes or forks the session in the focused pane, in place of the
    /// idle shell there if there is one.
    private func resume(_ key: SessionKey, _ mode: ResumeMode, in windowID: UUID? = nil) {
        // From a notification, the session may not be listed any more.
        guard let (cwd, title) = rows.first(where: { $0.key == key }).map({ ($0.cwd, $0.title) })
            ?? sessions.first(where: { $0.key == key }).map({ ($0.cwd, $0.title) })
        else { return }
        if mode == .fork {
            // A new session. The original, and a tab of ours it had, stay as
            // they are.
            UsageTracker.shared.recordFeature(category: "session", source: "app", name: "fork_\(key.agent.name)", project: cwd)
            startFromActiveShell(.claude, resume: key.id, fork: true, cwd: cwd, title: title, in: windowID)
            return
        }
        // The tab of an agent that quit makes way for the resumed one.
        tabs.removeAll { $0.shows(key) && !$0.isRunning }
        // A Codex or Antigravity session that never got its id starts fresh.
        let resume = key.id.hasPrefix("new-") || key.agent == .shell ? nil : key.id
        UsageTracker.shared.recordFeature(
            category: "session",
            source: "app",
            name: resume == nil ? "start_\(key.agent.name)" : "resume_\(key.agent.name)",
            project: cwd
        )
        startFromActiveShell(key.agent, resume: resume, cwd: cwd, title: title, in: windowID)
    }

    /// The row of `key` can be dragged to where the row of `target` is:
    /// both have a tab. Other rows keep their place by time.
    func canMoveRow(_ key: SessionKey, to target: SessionKey) -> Bool {
        guard let a = tabs.first(where: { $0.shows(key) }), let b = tabs.first(where: { $0.shows(target) }) else { return false }
        return a !== b
    }

    /// Puts the row of `key` where the row of `target` is: above it when it
    /// moves up, below it when it moves down. The tabs keep their times,
    /// in the new order, so rows the filters hide stay put.
    func moveRow(_ key: SessionKey, to target: SessionKey) {
        guard canMoveRow(key, to: target),
              let moved = tabs.first(where: { $0.shows(key) }),
              let onto = tabs.first(where: { $0.shows(target) }) else { return }
        var group = tabs.sorted { $0.order > $1.order }
        let times = group.map(\.order)
        guard let from = group.firstIndex(where: { $0 === moved }),
              let to = group.firstIndex(where: { $0 === onto }) else { return }
        group.remove(at: from)
        group.insert(moved, at: to)
        for (tab, time) in zip(group, times) {
            tab.order = time
        }
        rebuildRows()
        scheduleKeep()
    }

    /// The list selection moved. Running sessions are shown right away;
    /// others wait for `open`, since resuming starts a process. Until then
    /// the pane offers to resume them.
    func select(_ key: SessionKey?, activateDetached: Bool = true) {
        selection = key
        guard let key else { return }
        guard let r = tabs.first(where: { $0.shows(key) && $0.isRunning }) else {
            makeRoom()
            current = nil
            return
        }
        show(r, activateDetached: activateDetached)
    }

    /// Shows a detached tab in its window. A docked tab already on
    /// screen stays in its pane, which gets the focus, and one in a hidden
    /// split brings that split back. Any other is shown on its own; a git
    /// tab also when the split on screen has an empty pane.
    private func show(_ r: Tab, focus: Bool = false, activateDetached: Bool = true) {
        if let id = sessionWindow(for: r.key), var layout = sessionWindows[id],
           let pane = layout.keys.firstIndex(of: r.key) {
            selection = r.linked ?? r.key
            guard activateDetached else { return }
            layout.focused = pane
            setLayout(layout, in: id)
            activateDetachedWindow?(id)
            return
        }
        defer { if focus { focusTerminal?() } }

        if let pane = panes.keys.firstIndex(of: r.key) {
            panes.focused = pane
            return
        }
        if let i = hiddenSplits.firstIndex(where: { $0.keys.contains(r.key) }) {
            var split = hiddenSplits[i]
            split.focused = split.keys.firstIndex(of: r.key) ?? split.focused
            var hidden = hiddenSplits
            hidden.remove(at: i)
            if panes.isSplit { hidden.append(panes) }
            hiddenSplits = hidden
            panes = split
        } else {
            makeRoom(alone: r.git != nil)
            current = r.key
        }
        prune()
    }

    /// Frees the focused pane for a session from outside the split on
    /// screen: the split is hidden, as it is, and one pane takes its place.
    /// An empty pane of a split is free already, except for a git tab
    /// (`alone`), which never goes into a split: the split is hidden
    /// without that empty pane, or ends if one pane is left, whose tab runs
    /// on in the list.
    private func makeRoom(alone: Bool = false) {
        guard panes.isSplit else { return }
        if current == nil {
            guard alone else { return }
            var rest = panes
            rest.remove(rest.focused)
            if rest.isSplit { hiddenSplits.append(rest) }
            panes = PaneLayout()
            return
        }
        hiddenSplits.append(panes)
        panes = PaneLayout()
    }

    // MARK: - Later

    /// True if the session wants the user, now or once its snooze ends.
    func wantsUser(_ key: SessionKey) -> Bool {
        attentionKeys.contains(key) || snoozed[key] != nil
    }

    /// Puts off a session that wants the user until `date`: until then it
    /// does not count as wanting the user, and then it does again, with a
    /// notification. Looking at it ends that, as for any other.
    func snooze(_ key: SessionKey, until date: Date) {
        guard wantsUser(key) else { return }
        snoozed[key] = date
        refreshStates()
    }

    /// Ends the snooze now, without a notification.
    func endSnooze(_ key: SessionKey) {
        guard snoozed[key] != nil else { return }
        snoozed[key] = nil
        refreshStates()
    }

    /// Brings back the sessions whose snooze is over, and tells the user.
    private func endSnoozes() {
        let now = Date()
        let due = snoozed.filter { $0.value <= now }.map(\.key)
        guard !due.isEmpty else { return }
        for key in due {
            snoozed[key] = nil
        }
        refreshStates()
        for key in due where attentionKeys.contains(key) {
            let title = rows.first { $0.key == key }?.title ?? sessions.first { $0.key == key }?.title ?? key.agent.displayName
            let message = quitKeys.contains(key) ? "It quit while you were away." : waitingMessages[key]
            notify?("Reminder: \(key.agent.displayName) needs you", title, message, key)
        }
    }

    /// Reminds the user of any session at `date`: then it wants the user,
    /// with a notification, as when its agent finishes. A later reminder
    /// for the same session takes the place of this one.
    func remind(_ key: SessionKey, at date: Date) {
        reminders[key] = date
        saveReminders?(reminders.filter { $0.key.agent.isAgent })
    }

    func cancelReminder(_ key: SessionKey) {
        guard reminders.removeValue(forKey: key) != nil else { return }
        saveReminders?(reminders.filter { $0.key.agent.isAgent })
    }

    /// The reminders saved by `saveReminders` on an earlier launch. Those
    /// due while agentz was not running go off on the next tick.
    func restoreReminders(_ saved: [SessionKey: Date]) {
        reminders = saved
    }

    /// The text of a reminder that went off, for its row and the list of
    /// sessions that need the user.
    static let reminderMessage = "Reminder"

    /// Makes the sessions whose reminder is due want the user, and tells
    /// the user. One the user looks at right then is seen at once.
    private func fireReminders() {
        let now = Date()
        let due = reminders.filter { $0.value <= now }.map(\.key)
        guard !due.isEmpty else { return }
        for key in due {
            reminders[key] = nil
        }
        saveReminders?(reminders.filter { $0.key.agent.isAgent })
        remindedKeys.formUnion(due)
        refreshStates()
        for key in due {
            let title = rows.first { $0.key == key }?.title ?? sessions.first { $0.key == key }?.title ?? key.agent.displayName
            // Its note, if it has one, says what it was about.
            let note = notes.note(for: key)?.preview
            notify?("Reminder", title, note?.isEmpty == false ? note : nil, key)
        }
    }

    /// A session whose reminder went off no longer wants the user once
    /// the user looks at it: it is in the pane they work in, or, with no
    /// tab running it, picked in the list.
    private func seeReminded(present: Bool) {
        guard present, !remindedKeys.isEmpty else { return }
        let seen = remindedKeys.filter { key in
            isCurrent(key) || selection == key && focusedSessionWindow == nil
                && !tabs.contains { $0.shows(key) && $0.isRunning }
        }
        guard !seen.isEmpty else { return }
        remindedKeys.subtract(seen)
        for key in seen {
            onSeen?(key)
        }
        refreshStates()
    }

    // MARK: - Rate limits

    /// Types `continue` into the session once its rate limit resets, or
    /// stops doing so. A session that already goes on, or has no time it
    /// resets, is left as it is. Asking for it deals with the session, so
    /// it no longer wants the user.
    func setContinueAtReset(_ key: SessionKey, _ on: Bool) {
        var keys = continueAtReset
        if on {
            guard limitStops[key]?.reset != nil else { return }
            keys.insert(key)
            for r in tabs where r.shows(key) {
                waiting[ObjectIdentifier(r)] = nil
            }
            snoozed[key] = nil
        } else {
            keys.remove(key)
        }
        guard keys != continueAtReset else { return }
        continueAtReset = keys
        saveContinues?(Array(keys))
        refreshStates()
    }

    /// The sessions saved by `saveContinues` on an earlier launch.
    func restoreContinues(_ keys: [SessionKey]) {
        continueAtReset = Set(keys)
    }

    /// Types `continue` into each session that asked for it once its limit
    /// resets, once per stop, when its agent runs here, has settled in and
    /// is not working. One that went on is done with. Waits for the full
    /// list: a session the first scan left out has not gone on.
    private func continueAfterLimits() {
        guard allLoaded, !continueAtReset.isEmpty else { return }
        let now = Date()
        var keys = continueAtReset
        for key in continueAtReset {
            guard let info = limitStops[key] else {
                keys.remove(key)
                continuedFor[key] = nil
                continue
            }
            guard let reset = info.reset, now >= reset.addingTimeInterval(Self.resetGrace), continuedFor[key] != info.stop.at,
                  let r = tabs.first(where: { $0.shows(key) && $0.isRunning }), !r.isBusy,
                  now.timeIntervalSince(r.spawnedAt) >= Self.settleTime
            else { continue }
            continuedFor[key] = info.stop.at
            r.terminal?.run("continue")
            r.turns.userInput()
            waiting[ObjectIdentifier(r)] = nil
            let title = sessions.first { $0.key == key }?.title ?? r.fallbackTitle
            setStatus("The rate limit reset. agentz told “\(short(title, 40))” to continue.")
        }
        if keys != continueAtReset {
            continueAtReset = keys
            saveContinues?(Array(keys))
        }
    }

    // MARK: - Moving around

    /// Goes to the next session that wants the user, in list order. One
    /// that runs is shown; one whose agent quit is picked, so its pane
    /// offers to resume it.
    func showNextAttention() {
        guard let key = attentionKeys.first(where: { !isCurrent($0) }) ?? attentionKeys.first else { return }
        showAttention(key)
    }

    func showAttention(_ key: SessionKey) {
        selection = key
        if tabs.contains(where: { $0.shows(key) && $0.isRunning }) {
            open(key)
        } else {
            let fromDetached = focusedSessionWindow != nil
            select(key)
            if fromDetached { focusTerminal?() }
        }
    }

    /// Shows the next (or previous) running session in list order. A split
    /// comes back when one of its sessions is next.
    func cycle(_ delta: Int) {
        let keys = rows.map(\.key).filter { runningKeys.contains($0) }
        guard !keys.isEmpty else { return }
        let at = keys.firstIndex { isCurrent($0) } ?? (delta > 0 ? -1 : 0)
        let key = keys[(at + delta + keys.count) % keys.count]
        selection = key
        open(key)
    }

    /// Starts a new session in `cwd`, e.g. the folder of another session.
    /// With `inPlaceOfShell`, an agent takes the place of the idle shell in
    /// the focused pane, even in a split. Anything else starts on its own,
    /// and a split on screen stays as it is.
    func newSession(_ agent: Agent, cwd: String, inPlaceOfShell: Bool = false, in windowID: UUID? = nil) {
        if agent == .git {
            openGit(cwd)
            return
        }
        guard checkFolder(cwd) else { return }
        UsageTracker.shared.recordFeature(category: "session", source: "app", name: "start_\(agent.name)", project: cwd)
        if inPlaceOfShell, agent != .shell, activeIdleShell(in: windowID) != nil {
            startFromActiveShell(agent, resume: nil, cwd: cwd, title: newTitle(agent), in: windowID)
            return
        }
        makeRoom()
        start(agent, resume: nil, cwd: cwd, title: newTitle(agent))
        prune()
    }

    /// The folder of the session in the focused pane: where a shell is now,
    /// or where an agent started. Without one, where the project is.
    var shownFolder: String {
        activeTab.map(folder(of:)) ?? root
    }

    /// The folder whose repository Open Git opens: the shown session's, or
    /// with none shown, the one picked in the list. Nil with neither.
    var gitFolder: String? {
        if let r = activeTab { return folder(of: r) }
        guard let key = selection else { return nil }
        return rows.first { $0.key == key }?.cwd
    }

    /// The agents working right now in the worktree at `root`, here or in
    /// another app, e.g. `Claude “Fix the parser”`. An agent that waits for
    /// the user does not count, and neither does a shell's own command. A
    /// worktree inside `root` is a place of its own.
    func agentsWorking(in root: String) -> [String] {
        let root = realPath(root) ?? root
        func isThere(_ folder: String) -> Bool {
            let top = projectRoot(folder)
            return (realPath(top) ?? top) == root
        }
        var agents = tabs.compactMap { r -> String? in
            guard r.isBusy, r.key.agent != .git, r.key.agent != .shell || r.linked != nil,
                  isThere(folder(of: r)) else { return nil }
            let title = rows.first { r.shows($0.key) }?.title ?? r.title
            return "\((r.linked ?? r.key).agent.displayName) “\(title)”"
        }
        for (key, running) in elsewhere where running.busy && !tabs.contains(where: { $0.shows(key) }) {
            guard let session = sessions.first(where: { $0.key == key }), isThere(session.cwd) else { continue }
            agents.append("\(key.agent.displayName) “\(session.title)” in \(running.appName)")
        }
        return agents.sorted()
    }

    /// Where the tab works now: a shell's current folder, else where its
    /// agent started.
    private func folder(of r: Tab) -> String {
        r.key.agent == .shell ? r.terminal?.pid.flatMap(workingDirectory) ?? r.cwd : r.cwd
    }

    func folder(for key: SessionKey) -> String {
        tabs.first { $0.shows(key) }.map(folder(of:)) ?? root
    }

    /// False, with a status line, if the folder is gone.
    private func checkFolder(_ cwd: String) -> Bool {
        guard isDirectory(cwd) else {
            setStatus("Folder no longer exists: \(tilde(cwd))")
            return false
        }
        return true
    }

    private func newTitle(_ agent: Agent) -> String {
        agent == .shell ? Launch.shellName : "New \(agent.name) session"
    }

    /// The shell shown in the pane can be replaced only when it is at its
    /// prompt.
    private func activeIdleShell(in windowID: UUID? = nil) -> SessionKey? {
        guard let r = tab(in: windowID), r.key.agent == .shell, r.isRunning, r.linked == nil,
              r.terminal?.hasForegroundJob == false
        else { return nil }
        return r.key
    }

    /// Starts an agent in `cwd`, in place of the idle shell shown in the
    /// pane if there is one. Returns false if it could not start.
    @discardableResult
    private func startFromActiveShell(_ agent: Agent, resume: String?, fork: Bool = false, cwd: String, title: String, in windowID: UUID? = nil) -> Bool {
        let shell = agent != .shell ? activeIdleShell(in: windowID) : nil
        guard start(agent, resume: resume, fork: fork, cwd: cwd, title: title, in: windowID) else { return false }
        if let key = shell {
            tabs.removeAll { $0.key == key }
            rebuildRows()
        }
        prune()
        return true
    }

    /// Placeholder shells are kept only until the user moves on. Drops
    /// them and ended tabs that are in no pane, on screen or in a hidden
    /// split, except agents that quit while the user was
    /// away.
    private func prune() {
        let count = tabs.count
        tabs.removeAll { r in
            !isLaidOut(r.key) && !quit.contains(ObjectIdentifier(r)) && (!r.isRunning || r.placeholder)
        }
        if tabs.count != count { rebuildRows() }
    }

    /// True if the tab `key` is in a pane, on screen or in a hidden split.
    private func isLaidOut(_ key: SessionKey) -> Bool {
        panes.keys.contains(key) || sessionWindow(for: key) != nil || hiddenSplits.contains { $0.keys.contains(key) }
    }

    /// Takes the tab `key` out of the hidden split that holds it. The other
    /// panes take its room; with one left, or none with a tab, the split
    /// ends, and its tab runs on, on its own.
    private func endHiddenSplit(with key: SessionKey) {
        guard hiddenSplits.contains(where: { $0.keys.contains(key) }) else { return }
        hiddenSplits = hiddenSplits.compactMap { layout in
            guard let i = layout.keys.firstIndex(of: key) else { return layout }
            var rest = layout
            rest.remove(i)
            return rest.isSplit && rest.keys.contains { $0 != nil } ? rest : nil
        }
    }

    // MARK: - Splitting

    /// How big the pane area is on screen, for `canSplit`. Zero until it
    /// is laid out.
    @ObservationIgnored var paneAreaSize = CGSize.zero
    /// The least a pane can be after a split, header included.
    static let minPaneSize = CGSize(width: 160, height: 110)

    /// Splits the focused pane in two, as Ghostty and iTerm2 do. The new
    /// pane, right of or below it, gets the focus and a new shell in the
    /// folder of the shown tab; ⌘N there starts an agent in its place. A
    /// git tab is not split: it always shows on its own. Nor is a pane too
    /// small for two.
    func split(_ direction: SplitDirection, in windowID: UUID? = nil) {
        guard !showsGit(in: windowID) else { return }
        guard canSplit(direction, in: windowID) else {
            setStatus("The pane is too small to split \(direction == .right ? "right" : "down").")
            return
        }
        let cwd = tab(in: windowID).map(folder(of:)) ?? root
        let old = layout(in: windowID)
        var split = old
        split.split(split.focused, direction)
        setLayout(split, in: windowID)
        if start(.shell, resume: nil, cwd: cwd, title: Launch.shellName, in: windowID) {
            tabs.last?.placeholder = true
        } else {
            setLayout(old, in: windowID)
        }
    }

    var showsGitTab: Bool { showsGit(in: nil) }

    func showsGit(in windowID: UUID?) -> Bool {
        layout(in: windowID).keys.contains { $0?.agent == .git }
    }

    func recordPaneSize(_ size: CGSize, in windowID: UUID?) {
        if let windowID {
            if sessionWindows[windowID] != nil { sessionWindowSizes[windowID] = size }
        } else {
            paneAreaSize = size
        }
    }

    func canSplit(_ direction: SplitDirection, in windowID: UUID? = nil) -> Bool {
        hasWindow(windowID) && !showsGit(in: windowID) && hasRoom(toSplit: layout(in: windowID).focused, direction, in: windowID)
    }

    /// Minimum size for all panes that would occupy the new part of a split.
    func hasRoom(toSplit i: Int, _ direction: SplitDirection, in windowID: UUID? = nil,
                 layout: PaneLayout? = nil, inserting incoming: PaneNode = .pane(nil)) -> Bool {
        let area = windowID.map { sessionWindowSizes[$0] ?? .zero } ?? paneAreaSize
        let frames = (layout ?? self.layout(in: windowID)).unitFrames
        guard frames.indices.contains(i) else { return false }
        guard area.width > 0, area.height > 0 else { return true }
        let frame = frames[i]
        let rect = CGRect(x: 0, y: 0, width: frame.width * area.width, height: frame.height * area.height)
        let split = PaneNode.pane(nil).inserting(incoming, beside: 0, direction: direction, before: false)
        return split.frames(in: rect, line: PaneDivider.thickness).allSatisfy {
            $0.width >= Self.minPaneSize.width && $0.height >= Self.minPaneSize.height
        }
    }

    func canOpenInSplit(_ key: SessionKey, beside pane: Int? = nil, in windowID: UUID? = nil) -> Bool {
        guard hasWindow(windowID), key.agent != .git, !showsGit(in: windowID) else { return false }
        let layout = layout(in: windowID)
        let pane = pane ?? layout.focused
        guard layout.keys.indices.contains(pane) else { return false }
        guard let shown = layout.keys[pane] else { return true }
        return tabs.first { $0.key == shown }?.shows(key) != true
    }

    /// Dropping from one pop-out into another brings its whole pane layout.
    func splitInsertion(for key: SessionKey, merging source: UUID?) -> (node: PaneNode, focus: Int) {
        let tabKey = tabs.first { $0.shows(key) && $0.isRunning }?.key
        if let source, let layout = sessionWindows[source] {
            return (layout.root, layout.focused)
        }
        return (.pane(tabKey), 0)
    }

    /// Opens a session beside a pane, or merges two pop-out windows at that edge.
    func openInSplit(_ key: SessionKey, _ direction: SplitDirection, before: Bool = false,
                     beside pane: Int? = nil, in windowID: UUID? = nil, merging source: UUID? = nil) {
        guard canOpenInSplit(key, beside: pane, in: windowID) else { return }
        let running = tabs.first { $0.shows(key) && $0.isRunning }
        var mode = ResumeMode.resume
        if running == nil {
            guard let chosen = resumeMode(key) else { return }
            mode = chosen
        }
        let old = layout(in: windowID)
        var layout = old
        if let pane { layout.focused = pane }
        if let r = running, let i = layout.keys.firstIndex(of: r.key) { layout.remove(i) }
        if let source {
            guard let windowID, source != windowID, sessionWindow(for: running?.key ?? key) == source else { return }
        }
        let incoming = splitInsertion(for: key, merging: source)
        guard hasRoom(toSplit: layout.focused, direction, in: windowID, layout: layout, inserting: incoming.node) else {
            setStatus("The pane is too small to split \(direction == .right ? "right" : "down").")
            return
        }
        let target = layout.focused
        layout.root = layout.root.inserting(incoming.node, beside: target, direction: direction, before: before)
        layout.focused = target + (before ? 0 : 1) + incoming.focus
        if let windowID, let source {
            var windows = sessionWindows
            windows[windowID] = layout
            windows[source] = nil
            sessionWindowSizes[source] = nil
            sessionWindows = windows
        } else {
            batchLayout {
                if let r = running {
                    if sessionWindow(for: r.key) != windowID { removeFromSessionWindow(r.key) }
                    endHiddenSplit(with: r.key)
                    if windowID != nil, let source = panes.keys.firstIndex(of: r.key) {
                        if panes.isSplit { dropPane(source) } else { current = nil }
                    }
                }
                setLayout(layout, in: windowID)
            }
        }
        if running == nil {
            resume(key, mode, in: windowID)
            guard tab(in: windowID) != nil else {
                setLayout(old, in: windowID)
                return
            }
        }
        prune()
        if tab(in: windowID)?.shows(key) == true { selection = key }
        if let windowID { activateDetachedWindow?(windowID) }
    }

    /// Shows the session in pane `pane` of the split on screen, which gets
    /// the focus. One in another pane trades places with that pane's tab;
    /// any other running session moves there, and the tab that was there
    /// runs on in the list. Others are resumed there.
    func openInPane(_ key: SessionKey, _ pane: Int, in windowID: UUID? = nil) {
        if let windowID, var layout = sessionWindows[windowID],
           canOpenInSplit(key, beside: pane, in: windowID),
           let tab = tabs.first(where: { $0.shows(key) && $0.isRunning }),
           let source = layout.keys.firstIndex(of: tab.key) {
            layout.keys.swapAt(pane, source)
            layout.focused = pane
            setLayout(layout, in: windowID)
            selection = tab.linked ?? tab.key
            activateDetachedWindow?(windowID)
            return
        }
        guard windowID == nil else { return }
        guard panes.isSplit, canOpenInSplit(key, beside: pane) else { return }
        let running = tabs.first { $0.shows(key) && $0.isRunning }
        if let r = running, let other = panes.keys.firstIndex(of: r.key) {
            var layout = panes
            var keys = layout.keys
            keys.swapAt(pane, other)
            layout.keys = keys
            layout.focused = pane
            panes = layout
        } else if let r = running {
            batchLayout {
                removeFromSessionWindow(r.key)
                endHiddenSplit(with: r.key)
                panes.focused = pane
                current = r.key
            }
        } else {
            guard let mode = resumeMode(key) else { return }
            panes.focused = pane
            resume(key, mode)
        }
        prune()
        if currentTab?.shows(key) == true { selection = key }
    }

    /// Back to one pane, with the focused pane's tab, or with the first
    /// tab if the focused pane is empty. The tabs that go off screen keep
    /// running, in the list.
    func unsplit(in windowID: UUID? = nil) {
        let layout = layout(in: windowID)
        guard layout.isSplit else { return }
        let hadFocus = layout.keys.contains { key in tabs.first { $0.key == key }?.content.isFocused == true }
        let keep = layout.current ?? layout.keys.compactMap(\.self).first
        setLayout(PaneLayout(keys: [keep]), in: windowID)
        if let tab = tab(in: windowID), windowID != nil || keep != layout.current {
            selection = tab.linked ?? tab.key
        }
        prune()
        if hadFocus { focusContent(in: windowID) }
    }

    func setRatio(_ ratio: CGFloat, at path: [Int] = [], in windowID: UUID? = nil) {
        var layout = layout(in: windowID)
        guard layout.isSplit else { return }
        layout.root = layout.root.setting(ratio: min(max(ratio, 0.1), 0.9), at: path)
        setLayout(layout, in: windowID)
    }

    func evenPanes(in windowID: UUID? = nil) {
        var layout = layout(in: windowID)
        guard layout.isSplit else { return }
        layout.root = layout.root.evened
        setLayout(layout, in: windowID)
    }

    private func focusContent(in windowID: UUID?) {
        if let windowID {
            if sessionWindows[windowID] != nil { activateDetachedWindow?(windowID) }
        } else {
            focusTerminal?()
        }
    }

    /// Drops pane `i` from the split. The other panes fill the space, and
    /// its neighbor gets the focus if it had it.
    private func dropPane(_ i: Int) {
        let moved = panes.focused == i
        panes.remove(i)
        if moved, let r = currentTab { selection = r.linked ?? r.key }
    }

    /// Makes pane `i` the one the user works in, and moves the keyboard to
    /// its terminal, or to the list if it has none.
    func focusPane(_ i: Int, in windowID: UUID? = nil) {
        var layout = layout(in: windowID)
        guard layout.isSplit, layout.keys.indices.contains(i) else { return }
        if layout.focused != i {
            layout.focused = i
            setLayout(layout, in: windowID)
            if let tab = tab(in: windowID) { selection = tab.linked ?? tab.key }
        }
        focusContent(in: windowID)
    }

    func focusNextPane(_ delta: Int = 1, in windowID: UUID? = nil) {
        let layout = layout(in: windowID)
        guard layout.isSplit else { return }
        focusPane((layout.focused + delta + layout.count) % layout.count, in: windowID)
    }

    func focusPane(_ side: PaneSide, in windowID: UUID? = nil) {
        let layout = layout(in: windowID)
        guard let i = layout.neighbor(of: layout.focused, side) else { return }
        focusPane(i, in: windowID)
    }

    /// Clicking a terminal selects its pane, in whichever window hosts it.
    private func terminalFocused(_ tab: Tab) {
        let id = sessionWindow(for: tab.key)
        var layout = layout(in: id)
        guard let pane = layout.keys.firstIndex(of: tab.key), pane != layout.focused else { return }
        layout.focused = pane
        setLayout(layout, in: id)
        selection = tab.linked ?? tab.key
        tab.shownAt = Date()
    }

    /// Spawns an agent or shell, in the focused pane unless `pane` says
    /// another. A git client shows on its own instead, whatever `pane`
    /// says. `resume` is the session id to resume, or nil for a new
    /// session. With `fork`, Claude starts a new session with a copy of
    /// that one's conversation. Returns false if it could not start.
    @discardableResult
    func start(
        _ agent: Agent, resume: String?, fork: Bool = false, cwd: String, title: String, focus: Bool = true, pane: Int? = nil, tabId: String? = nil, in windowID: UUID? = nil
    ) -> Bool {
        guard hasWindow(windowID), checkFolder(cwd) else { return false }
        if agent == .git { return startGit(cwd, focus: focus) }
        let key: SessionKey
        var args: [String] = []
        switch (agent, resume) {
        case let (.claude, id?) where fork:
            // Claude takes our id for the copy only together with
            // --fork-session.
            let copy = UUID().uuidString.lowercased()
            key = SessionKey(.claude, copy)
            args = ["--resume", id, "--fork-session", "--session-id", copy]
        case let (.claude, id?):
            key = SessionKey(.claude, id)
            args = ["--resume", id]
        case (.claude, nil):
            let id = UUID().uuidString.lowercased()
            key = SessionKey(.claude, id)
            args = ["--session-id", id]
        case let (.codex, id?):
            key = SessionKey(.codex, id)
            args = ["resume", id]
        case (.codex, nil):
            // Draft notes may outlive the process, so provisional IDs must
            // not be reused on the next app launch.
            key = SessionKey(.codex, "new-\(UUID().uuidString.lowercased())")
        case let (.antigravity, id?):
            key = SessionKey(.antigravity, id)
            args = ["--conversation", id]
        case (.antigravity, nil):
            // Like Codex, it picks the id itself.
            key = SessionKey(.antigravity, "new-\(UUID().uuidString.lowercased())")
        case (.shell, _):
            key = SessionKey(.shell, "shell-\(nextNewId)")
            nextNewId += 1
        case (.git, _):
            return false
        }
        let resolvedTabId: String = if let tabId, !tabId.isEmpty, !mailboxTabIdInUse(tabId, UInt32(getpid())) {
            tabId
        } else {
            UUID().uuidString.lowercased()
        }
        let launch = agent == .shell ? Launch.shell(tabId: resolvedTabId) : Launch.agent(agent, args: args, cwd: cwd, tabId: resolvedTabId)
        let terminal = Terminal(command: launch.command, cwd: cwd, env: launch.env)
        // A fork's own id has no transcript to resume until Claude writes it.
        let tab = Tab(tabId: resolvedTabId, key: key, content: terminal, cwd: cwd, title: title, resumed: resume != nil && agent != .shell && !fork)
        terminal.onSignal = { [weak tab] signal in tab?.turns.receive(signal) }
        terminal.onExit = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.exited(tab)
        }
        if agent == .shell {
            terminal.onCommandFinished = { [weak self, weak tab] exitCode, seconds in
                guard let self, let tab else { return }
                self.commandFinished(tab, exitCode: exitCode, seconds: seconds)
            }
        }
        terminal.onFocus = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.terminalFocused(tab)
        }
        // The pane first, so the terminal starts at the pane's size.
        var layout = layout(in: windowID)
        let pane = pane ?? layout.focused
        layout.keys[pane] = key
        setLayout(layout, in: windowID)
        tabs.append(tab)
        if pane == layout.focused { selection = key }
        rebuildRows()
        if focus { focusContent(in: windowID) }
        return true
    }

    // MARK: - Git

    /// Shows the git client of the repository `cwd` is in, in a tab of its
    /// own: the one there is for that worktree, or a new one. It shows on
    /// its own, never in a split; a split on screen waits, as it is. With
    /// `change`, it shows that changed file's diff. False, with a status
    /// line, outside a repository.
    @discardableResult
    func openGit(_ cwd: String) -> Bool {
        guard checkFolder(cwd) else { return false }
        let root = projectRoot(cwd)
        if let r = tabs.first(where: { $0.key == SessionKey(.git, root) && $0.isRunning }) {
            selection = r.key
            open(r.key)
            return true
        }
        guard isGitWorktree(root) else {
            setStatus("\(tilde(cwd)) is not in a git repository.")
            return false
        }
        let started = startGit(root, focus: true)
        if started {
            UsageTracker.shared.recordFeature(category: "session", source: "app", name: "start_git", project: root)
        }
        prune()
        return started
    }

    /// Adds a git client for the worktree `cwd` is in, on its own: a split
    /// on screen makes room for it.
    private func startGit(_ cwd: String, focus: Bool) -> Bool {
        let root = projectRoot(cwd)
        guard isGitWorktree(root) else {
            setStatus("\(tilde(cwd)) is not in a git repository.")
            return false
        }
        let key = SessionKey(.git, root)
        // One per worktree.
        tabs.removeAll { $0.key == key }
        let session = GitSession(root: URL(fileURLWithPath: root, isDirectory: true))
        // Opening another worktree there starts a session in it.
        session.store.startSession = { [weak self] agent, folder in
            if agent == .git { self?.openGit(folder.path) } else { self?.newSession(agent, cwd: folder.path) }
        }
        session.store.worktreeMade = { [weak self] made in
            self?.worktreeMade(made)
        }
        session.store.agentsWorking = { [weak self] root in
            self?.agentsWorking(in: root.path) ?? []
        }
        let tab = Tab(key: key, content: session, cwd: root, title: "Git", resumed: false)
        makeRoom(alone: true)
        current = key
        tabs.append(tab)
        selection = key
        rebuildRows()
        if focus { focusTerminal?() }
        return true
    }

    /// A worktree's top folder has `.git`: a folder, or a file in a linked
    /// worktree.
    private func isGitWorktree(_ root: String) -> Bool {
        FileManager.default.fileExists(atPath: root + "/.git")
    }

    private func exited(_ tab: Tab) {
        guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
        let key = tab.key
        let id = sessionWindow(for: key)
        let pane = panes.keys.firstIndex(of: key)
        let hadFocus = tab.content.isFocused && tab.content.paneView.window?.isKeyWindow == true
        let early = Date().timeIntervalSince(tab.spawnedAt) < 3
        if key.agent != .shell, early {
            setStatus("\(key.agent.name) quit right after starting. Is it installed and in your login shell's PATH?")
        }
        // An agent only quits when told to, in its own tab. Quitting while
        // nobody looks means it crashed or something killed it.
        let unexpected = key.agent != .shell && !early && !(isUserPresent() && isInFocusedWindow(tab))
        // A hidden split ends, as it would on screen. The other tab runs on.
        if pane == nil { endHiddenSplit(with: key) }
        if unexpected {
            let title = sessions.first { $0.key == key }?.title ?? tab.fallbackTitle
            notify?("\(key.agent.displayName) quit", title, "It quit while you were away. Open the session to resume it.", key)
        }
        if let pane {
            tabs.remove(at: i)
            if key.agent == .shell {
                // Like closing a terminal tab, or a split.
                if panes.isSplit {
                    dropPane(pane)
                    if hadFocus { focusTerminal?() }
                } else {
                    panes.keys[pane] = nil
                }
            } else {
                // The shown agent quit. A fresh shell takes its place, in
                // the same pane and folder, so the user can start `claude`
                // or `codex` by hand.
                panes.keys[pane] = nil
                if start(.shell, resume: nil, cwd: tab.cwd, title: Launch.shellName, focus: hadFocus, pane: pane) {
                    tabs.last?.placeholder = true
                }
            }
        } else if let id, key.agent != .shell, !unexpected, !early,
                  let pane = sessionWindows[id]?.keys.firstIndex(of: key),
                  start(.shell, resume: nil, cwd: tab.cwd, title: Launch.shellName, focus: hadFocus, pane: pane, in: id) {
            tabs.last?.placeholder = true
            tabs.removeAll { $0 === tab }
        } else if unexpected {
            removeFromSessionWindow(key)
            quit.insert(ObjectIdentifier(tab))
        } else {
            tabs.remove(at: i)
        }
        prune()
        rebuildRows()
        if let id, hadFocus { focusContent(in: id) }
    }

    /// A command the user ran in a shell ended. Tells the user as the
    /// terminal config's `notify-on-command-finish` settings say.
    private func commandFinished(_ tab: Tab, exitCode: Int?, seconds: TimeInterval) {
        let settings = GhosttyApp.commandFinish
        let looking = isUserPresent() && isInFocusedWindow(tab)
        guard settings.applies(seconds: seconds, looking: looking), settings.bell || settings.notify else { return }
        // The scan saw the command if it ran for a few seconds.
        let command = tab.foreground?.name
        let failed = exitCode.map { $0 != 0 } ?? false
        let heading = "\(command ?? "Command") \(failed ? "failed" : "finished")"
        var message = "Took \(elapsed(seconds))"
        if failed, let exitCode { message = "Exit code \(exitCode) after \(elapsed(seconds))" }
        if !looking {
            waiting[ObjectIdentifier(tab)] = "\(heading) · \(message)"
            refreshStates()
        }
        // Ghostty's bell bounces the Dock icon; it does nothing while the
        // app is in front.
        if settings.bell { NSApp.requestUserAttention(.informationalRequest) }
        guard settings.notify else { return }
        notify?(heading, tilde(tab.cwd), message, tab.linked ?? tab.key)
    }

    /// Stops the session's agent or shell and closes its tab, then shows the
    /// next running one. In a split, the other pane takes the space instead;
    /// a hidden split ends.
    func close(_ key: SessionKey) {
        guard let i = tabs.firstIndex(where: { $0.shows(key) }) else { return }
        let detached = sessionWindow(for: tabs[i].key)
        let closedFocusedPane = detached != nil && focusedSessionWindow == detached && activeTab === tabs[i]
        let pane = panes.keys.firstIndex(of: tabs[i].key)
        let wasShown = pane == panes.focused
        // Nothing types into it any more.
        for shown in [tabs[i].key, tabs[i].linked].compactMap(\.self) {
            setContinueAtReset(shown, false)
            // Closing it deals with a reminder that went off.
            remindedKeys.remove(shown)
        }
        // Dropping the terminal frees Ghostty's surface, which hangs up on
        // the program.
        tabs.remove(at: i)
        // With a hidden split, the shell it opened if nobody typed in it.
        prune()
        if let pane, panes.isSplit {
            dropPane(pane)
            rebuildRows()
            if wasShown { focusTerminal?() }
            return
        }
        rebuildRows()
        if let detached, closedFocusedPane { focusContent(in: detached) }
        if wasShown {
            let next = rows.lazy.compactMap { row in
                self.tabs.first { tab in
                    tab.shows(row.key) && tab.isRunning && self.sessionWindow(for: tab.key) == nil
                }.map { (row: row.key, tab: $0) }
            }.first
            if let next { show(next.tab) } else { current = nil }
            selection = next?.row
            if next != nil { focusTerminal?() }
        }
    }

    /// The user typed into a terminal: a new turn starts, and a placeholder
    /// shell becomes a real one.
    func userTyped(in view: NSView) {
        guard let r = tabs.first(where: { $0.content.paneView === view }) else { return }
        r.turns.userInput()
        r.placeholder = false
        waiting[ObjectIdentifier(r)] = nil
        mailbox.userTyped(tabId: r.tabId)
    }

    /// What quitting would stop. Agents started by hand in a shell count as
    /// agents; a shell counts only while it runs a command.
    func quitCounts() -> (working: Int, idle: Int, commands: Int) {
        var working = 0, idle = 0, commands = 0
        // A git client stops nothing.
        for r in tabs where r.isRunning && !r.placeholder && r.key.agent != .git {
            if r.key.agent != .shell || r.linked != nil {
                if r.isBusy { working += 1 } else { idle += 1 }
            } else if r.terminal?.hasForegroundJob == true {
                commands += 1
            }
        }
        return (working, idle, commands)
    }
}

/// Scans transcripts, processes and rate limits every few seconds, off the
/// main thread.
@MainActor
final class Scanner {
    private let queue = DispatchQueue(label: "agentz.scan", qos: .utility)
    private let statusQueue = DispatchQueue(label: "agentz.antigravity-status", qos: .utility)
    private let scanner = SessionScanner()
    private weak var workspace: Workspace?
    private var watcher: FolderWatcher?
    private var changedPaths = Set<String>()
    private var lastFull = Date.distantPast
    private var scanning = false
    private var again = false

    init(_ workspace: Workspace) {
        self.workspace = workspace
        workspace.requestScan = { [weak self] in
            self?.lastFull = .distantPast
            self?.scan()
        }
    }

    func scan() {
        guard let workspace else { return }
        if scanning {
            again = true
            return
        }
        scanning = true
        let dir = workspace.projectDir
        let pids = ScanPids(shells: workspace.shellPids, newCodex: workspace.newAgentPids,
                            antigravity: workspace.antigravityPids, quickShell: workspace.quickShellPid())
        let since = workspace.range.since(now: Date())
        let full = !workspace.allLoaded || Date().timeIntervalSince(lastFull) >= 60
        let changes = full ? nil : Array(changedPaths)
        if full {
            lastFull = Date()
            readAntigravityStatuses()
        }
        changedPaths.removeAll()
        let scanner = self.scanner
        queue.async {
            let scan = scanner.scan(dir, pids, since, changes)
            DispatchQueue.main.async {
                self.scanning = false
                self.workspace?.apply(scan, dir: dir)
                // The first scan left out old sessions; read them now.
                if self.again || !scan.complete {
                    self.again = false
                    self.scan()
                }
            }
        }
    }

    private func readAntigravityStatuses(_ ids: Set<String>? = nil) {
        statusQueue.async { [weak self] in
            let statuses = antigravityStatuses(ids.map(Array.init))
            DispatchQueue.main.async { [weak self] in
                self?.workspace?.applyAntigravityStatuses(statuses, ids: ids)
            }
        }
    }

    func start() {
        let roots = archiveWatchPaths().map { path in
            (logical: path, real: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        }
        let statusDirectory = antigravityStatusPath().map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }
        // Watch the cache parent so the first hook write and a recreated
        // status directory are both visible.
        var directories = Set(roots.map { root in
            root.real.hasSuffix(".jsonl") || root.real.hasSuffix(".db")
                ? (root.real as NSString).deletingLastPathComponent : root.real
        })
        if let statusDirectory {
            let parent = (statusDirectory as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            directories.insert(parent)
        }
        watcher = FolderWatcher(Array(directories), ignoring: [], fileEvents: true) { [weak self] paths in
            guard let self else { return }
            guard let paths else {
                lastFull = .distantPast
                readAntigravityStatuses()
                return
            }
            var statusIDs = Set<String>()
            var reloadStatuses = false
            for path in paths {
                if let statusDirectory, pathStarts(path, with: statusDirectory) {
                    if path == statusDirectory {
                        reloadStatuses = reloadStatuses || !isDirectory(statusDirectory)
                    } else if (path as NSString).deletingLastPathComponent == statusDirectory {
                        let id = (path as NSString).lastPathComponent
                        if !id.contains(".") { statusIDs.insert(id) }
                    }
                    continue
                }
                guard let root = roots.first(where: {
                    pathStarts(path, with: $0.real) || ($0.real.hasSuffix(".db") && path == $0.real + "-wal")
                }) else { continue }
                if path.hasSuffix(".jsonl") || root.logical.hasSuffix("/claude-context")
                    || root.logical.hasSuffix("/conversation_summaries.db")
                    || (root.logical.hasSuffix("/conversations") && (path.hasSuffix(".db") || path.hasSuffix(".db-wal"))) {
                    changedPaths.insert(root.logical + path.dropFirst(root.real.count))
                } else if root.logical.hasSuffix("/conversations"), path != root.real || isDirectory(path) {
                    continue
                } else if isDirectory(path) || (path as NSString).pathExtension.isEmpty {
                    lastFull = .distantPast
                }
            }
            if reloadStatuses { readAntigravityStatuses() }
            else if !statusIDs.isEmpty { readAntigravityStatuses(statusIDs) }
        }
        scan()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
    }
}
