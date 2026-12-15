import AgentzCore
import AppKit
import Foundation

// MARK: - Local day splitting

enum UsageDay {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func string(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = comps.year, let m = comps.month, let d = comps.day else {
            return formatter.string(from: date)
        }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Local `YYYY-MM-DD` `daysAgo` calendar days before `now` (0 = today).
    static func daysAgo(_ count: Int, from now: Date = Date(), calendar: Calendar = .current) -> String {
        let start = calendar.startOfDay(for: now)
        let target = calendar.date(byAdding: .day, value: -count, to: start) ?? start
        return string(for: target, calendar: calendar)
    }

    /// Splits `[end - duration, end]` across local midnight boundaries.
    static func split(
        end: Date,
        duration: TimeInterval,
        calendar: Calendar = .current
    ) -> [(day: String, seconds: TimeInterval)] {
        guard duration.isFinite, duration > 0 else { return [] }
        let start = end.addingTimeInterval(-duration)
        var cursor = start
        var slices: [(String, TimeInterval)] = []

        while cursor < end {
            let dayStart = calendar.startOfDay(for: cursor)
            let nextMidnight = calendar.date(byAdding: .day, value: 1, to: dayStart)
                ?? dayStart.addingTimeInterval(86_400)
            let segmentEnd = min(end, nextMidnight)
            let seconds = segmentEnd.timeIntervalSince(cursor)
            if seconds > 0 {
                slices.append((string(for: cursor, calendar: calendar), seconds))
            }
            if segmentEnd <= cursor { break }
            cursor = segmentEnd
        }
        return slices
    }
}

// MARK: - Stable action identifiers (no user data)

enum MenuActionID {
    /// Maps an `AppDelegate` menu action to a stable `(category, name)` pair
    /// without including user data such as repo, folder, or theme names.
    static func resolve(action: Selector, sender: Any?) -> (category: String, name: String)? {
        let tag = (sender as? NSMenuItem)?.tag
        switch action {
        case #selector(AppDelegate.showSettings(_:)): return ("menu", "settings")
        case #selector(AppDelegate.newClaude(_:)): return ("menu", "new_claude")
        case #selector(AppDelegate.newCodex(_:)): return ("menu", "new_codex")
        case #selector(AppDelegate.newAntigravity(_:)): return ("menu", "new_antigravity")
        case #selector(AppDelegate.newShell(_:)): return ("menu", "new_shell")
        case #selector(AppDelegate.openFolder(_:)): return ("menu", "open_folder")
        case #selector(AppDelegate.saveContents(_:)): return ("menu", "save_contents")
        case #selector(AppDelegate.copyContents(_:)): return ("menu", "copy_contents")
        case #selector(AppDelegate.editSessionNote(_:)): return ("menu", "edit_note")
        case #selector(AppDelegate.toggleBookmark(_:)): return ("menu", "toggle_bookmark")
        case #selector(AppDelegate.closeCurrent(_:)): return ("menu", "close_current")
        case #selector(AppDelegate.find(_:)): return ("menu", "find")
        case #selector(AppDelegate.findNext(_:)): return ("menu", "find_next")
        case #selector(AppDelegate.findPrevious(_:)): return ("menu", "find_previous")
        case #selector(AppDelegate.showCommandPalette(_:)): return ("menu", "command_palette")
        case #selector(AppDelegate.showAllNotes(_:)): return ("menu", "all_notes")
        case #selector(AppDelegate.showUsageStats(_:)): return ("menu", "usage_stats")
        case #selector(AppDelegate.focusList(_:)): return ("menu", "focus_list")
        case #selector(AppDelegate.focusTerminal(_:)): return ("menu", "focus_terminal")
        case #selector(AppDelegate.focusOtherPane(_:)): return ("menu", "next_pane")
        case #selector(AppDelegate.focusPreviousPane(_:)): return ("menu", "previous_pane")
        case #selector(AppDelegate.focusPaneSide(_:)):
            guard let tag, PaneSide.allCases.indices.contains(tag) else { return ("menu", "focus_pane") }
            switch PaneSide.allCases[tag] {
            case .left: return ("menu", "focus_pane_left")
            case .right: return ("menu", "focus_pane_right")
            case .up: return ("menu", "focus_pane_up")
            case .down: return ("menu", "focus_pane_down")
            }
        case #selector(AppDelegate.toggleSessionList(_:)): return ("menu", "toggle_sidebar")
        case #selector(AppDelegate.toggleAutoHide(_:)): return ("menu", "auto_hide_sidebar")
        case #selector(AppDelegate.splitRight(_:)): return ("menu", "split_right")
        case #selector(AppDelegate.splitDown(_:)): return ("menu", "split_down")
        case #selector(AppDelegate.unsplit(_:)): return ("menu", "unsplit")
        case #selector(AppDelegate.evenPanes(_:)): return ("menu", "even_panes")
        case #selector(AppDelegate.toggleQuickTerminal(_:)): return ("quick_terminal", "toggle_quick_terminal")
        case #selector(AppDelegate.increaseFontSize(_:)): return ("menu", "font_increase")
        case #selector(AppDelegate.decreaseFontSize(_:)): return ("menu", "font_decrease")
        case #selector(AppDelegate.resetFontSize(_:)): return ("menu", "font_reset")
        case #selector(AppDelegate.selectTheme(_:)): return ("menu", "select_theme")
        case #selector(AppDelegate.showSessionSwitcher(_:)): return ("menu", "session_switcher")
        case #selector(AppDelegate.nextSession(_:)): return ("menu", "next_session")
        case #selector(AppDelegate.previousSession(_:)): return ("menu", "previous_session")
        case #selector(AppDelegate.nextAttention(_:)): return ("menu", "next_attention")
        case #selector(AppDelegate.focusFilter(_:)): return ("menu", "filter_sessions")
        case #selector(AppDelegate.toggleAllSessions(_:)): return ("menu", "range_all")
        case #selector(AppDelegate.showBookmarks(_:)): return ("menu", "range_bookmarked")
        case #selector(AppDelegate.selectRange(_:)):
            guard let tag, SessionRange.allCases.indices.contains(tag) else { return ("menu", "select_range") }
            switch SessionRange.allCases[tag] {
            case .active: return ("menu", "range_active")
            case .today: return ("menu", "range_today")
            case .week: return ("menu", "range_week")
            case .month: return ("menu", "range_month")
            case .all: return ("menu", "range_all")
            case .bookmarked: return ("menu", "range_bookmarked")
            }
        case #selector(AppDelegate.toggleMessagingPaused(_:)): return ("mailbox", "toggle_messaging_paused")
        case #selector(AppDelegate.showMailbox(_:)): return ("mailbox", "show_mailbox")
        case #selector(AppDelegate.openGit(_:)): return ("git", "open_git")
        case #selector(AppDelegate.showGitChanges(_:)): return ("git", "git_changes")
        case #selector(AppDelegate.showGitHistory(_:)): return ("git", "git_history")
        case #selector(AppDelegate.switchBranch(_:)): return ("git", "switch_branch_picker")
        case #selector(AppDelegate.newBranch(_:)): return ("git", "new_branch_sheet")
        case #selector(AppDelegate.pathHistory(_:)): return ("git", "path_history")
        case #selector(AppDelegate.openCommit(_:)): return ("git", "open_commit")
        case #selector(AppDelegate.gitRefresh(_:)): return ("git", "refresh")
        case #selector(AppDelegate.gitCommandLog(_:)): return ("git", "command_log")
        case #selector(AppDelegate.toggleSessionWindow(_:)): return ("menu", "toggle_session_window")
        case #selector(AppDelegate.showShortcuts(_:)): return ("menu", "keyboard_shortcuts")
        default: return nil
        }
    }
}

// MARK: - NSApplication subclass for single-count menu/shortcut/palette logging

@MainActor
final class AgentzApplication: NSApplication {
    /// Set briefly by `PaletteCommand.perform()` around `sendAction` so
    /// palette invocations are counted once with `source = "palette"`.
    static var pendingActionSource: String?
    /// Active source while `super.sendAction` is executing, so handlers that
    /// delegate to another store (such as Git Fetch/Pull/Push) can record one
    /// event with the true trigger source (`palette`, `shortcut`, or `menu`).
    private(set) static var currentActionSource: String?

    override func sendAction(_ action: Selector, to target: Any?, from sender: Any?) -> Bool {
        let overrideSource = Self.pendingActionSource
        Self.pendingActionSource = nil
        let source = overrideSource ?? (currentEvent?.type == .keyDown ? "shortcut" : "menu")
        let previousSource = Self.currentActionSource
        Self.currentActionSource = source
        defer { Self.currentActionSource = previousSource }

        let resolvedTarget: AnyObject? = target as AnyObject?
            ?? self.target(forAction: action, to: nil, from: sender) as AnyObject?
        let handled = super.sendAction(action, to: target, from: sender)
        if handled, let delegate, resolvedTarget === delegate,
           let (category, name) = MenuActionID.resolve(action: action, sender: sender)
        {
            UsageTracker.shared.recordFeature(category: category, source: source, name: name)
        }
        return handled
    }
}

// MARK: - UsageTracker

/// Lightweight view of a running tab, decoupled from `Tab` for unit testing.
struct TabActivitySample {
    let id: ObjectIdentifier
    let kind: Agent
    let project: String
    let isBusy: Bool
    let isRunning: Bool
}

@MainActor
final class UsageTracker {
    static let shared = UsageTracker(enabled: SmokeTest.logPath == nil)

    typealias BatchWriter = @Sendable (String?, StatsBatch) throws -> Void

    private struct ActivityKey: Hashable {
        let day: String
        let kind: Agent
        let project: String
    }

    private struct ActivityAccum {
        var busySecs: Double = 0
        var focusedSecs: Double = 0
        var busySpans: UInt64 = 0
    }

    private struct FeatureKey: Hashable {
        let day: String
        let category: String
        let source: String
        let name: String
        let project: String
    }

    let enabled: Bool
    let dbPath: String?
    /// Supplies the active project path for actions that don't pass one explicitly.
    var currentProject: () -> String = { "" }

    private let monotonicClock: () -> TimeInterval
    private let wallClock: () -> Date
    private let calendar: Calendar
    private let flushInterval: TimeInterval
    private let maxTickDelta: TimeInterval
    private let writer: BatchWriter
    private let writeQueue = DispatchQueue(label: "io.dogan.agentz.stats-writer", qos: .utility)

    private var lastMonotonic: TimeInterval?
    private var lastFlushMonotonic: TimeInterval?
    private var previousBusy: Set<ObjectIdentifier> = []
    private var activityBuffer: [ActivityKey: ActivityAccum] = [:]
    private var featureBuffer: [FeatureKey: UInt64] = [:]

    init(
        enabled: Bool,
        dbPath: String? = nil,
        monotonicClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wallClock: @escaping () -> Date = Date.init,
        calendar: Calendar = .current,
        flushInterval: TimeInterval = 30,
        maxTickDelta: TimeInterval = 2,
        writer: @escaping BatchWriter = { path, batch in try statsRecordBatch(path, batch) }
    ) {
        self.enabled = enabled
        self.dbPath = dbPath
        self.monotonicClock = monotonicClock
        self.wallClock = wallClock
        self.calendar = calendar
        self.flushInterval = flushInterval
        self.maxTickDelta = maxTickDelta
        self.writer = writer
    }

    /// Samples all live tabs from `Workspace.tick()`.
    /// - Focus time is counted only for `activeTab` while `present == true`,
    ///   so split panes never double-count focus.
    /// - Busy time sums across parallel busy agents (agent-seconds) and running
    ///   shell foreground commands, while keeping Git process time separate.
    func tick(tabs: [Tab], activeTab: Tab?, present: Bool) {
        guard enabled else { return }
        let samples = tabs.map { tab -> TabActivitySample in
            let effectiveKind: Agent = (tab.key.agent == .shell ? tab.linked?.agent : nil) ?? tab.key.agent
            let busy: Bool = if effectiveKind == .git {
                false
            } else if tab.key.agent == .shell && tab.linked == nil {
                tab.isRunning && tab.foreground != nil
            } else {
                tab.isBusy
            }
            return TabActivitySample(
                id: ObjectIdentifier(tab),
                kind: effectiveKind,
                project: tab.cwd,
                isBusy: busy,
                isRunning: tab.isRunning
            )
        }
        sample(tabs: samples, activeTabId: activeTab.map(ObjectIdentifier.init), present: present)
    }

    func sample(tabs: [TabActivitySample], activeTabId: ObjectIdentifier?, present: Bool) {
        guard enabled else { return }
        let nowMono = monotonicClock()
        let wallNow = wallClock()

        let currentBusy = Set(tabs.filter { $0.isRunning && $0.isBusy }.map(\.id))
        let today = UsageDay.string(for: wallNow, calendar: calendar)

        if let prevMono = lastMonotonic {
            let rawDelta = nowMono - prevMono
            if rawDelta > 0 {
                let dt = min(rawDelta, maxTickDelta)
                let slices = UsageDay.split(end: wallNow, duration: dt, calendar: calendar)

                // Busy time across all parallel busy tabs.
                for tab in tabs where tab.isRunning && tab.isBusy {
                    for (day, seconds) in slices {
                        let key = ActivityKey(day: day, kind: tab.kind, project: tab.project)
                        activityBuffer[key, default: ActivityAccum()].busySecs += seconds
                    }
                }

                // Focus time for the single active pane while the user is present.
                if present, let activeTabId, let active = tabs.first(where: { $0.id == activeTabId }) {
                    for (day, seconds) in slices {
                        let key = ActivityKey(day: day, kind: active.kind, project: active.project)
                        activityBuffer[key, default: ActivityAccum()].focusedSecs += seconds
                    }
                }
            }
        } else {
            lastFlushMonotonic = nowMono
        }

        // Count busy spans on idle -> busy transitions.
        for tab in tabs where tab.isRunning && tab.isBusy && !previousBusy.contains(tab.id) {
            let key = ActivityKey(day: today, kind: tab.kind, project: tab.project)
            activityBuffer[key, default: ActivityAccum()].busySpans += 1
        }

        lastMonotonic = nowMono
        previousBusy = currentBusy

        if let lastFlush = lastFlushMonotonic, nowMono - lastFlush >= flushInterval {
            flushAsync()
        }
    }

    func recordFeature(
        category: String,
        source: String,
        name: String,
        project: String? = nil,
        count: UInt64 = 1
    ) {
        guard enabled, !name.isEmpty, count > 0 else { return }
        let day = UsageDay.string(for: wallClock(), calendar: calendar)
        let proj = project ?? currentProject()
        let key = FeatureKey(day: day, category: category, source: source, name: name, project: proj)
        featureBuffer[key, default: 0] += count

        let nowMono = monotonicClock()
        if let lastFlush = lastFlushMonotonic {
            if nowMono - lastFlush >= flushInterval { flushAsync() }
        } else {
            lastFlushMonotonic = nowMono
        }
    }

    private nonisolated static let maxBufferedKeys = 4096

    /// Retry state owned exclusively by `writeQueue` so failed async writes are
    /// retried synchronously by the next flush (including `flushSync` on quit)
    /// without waiting for a MainActor hop.
    private final class PendingRetryState: @unchecked Sendable {
        var activity: [ActivityKey: ActivityAccum] = [:]
        var features: [FeatureKey: UInt64] = [:]

        func merge(_ batch: StatsBatch) {
            for item in batch.activity {
                let key = ActivityKey(day: item.day, kind: item.kind, project: item.project)
                if activity[key] == nil, activity.count >= UsageTracker.maxBufferedKeys { continue }
                var acc = activity[key] ?? ActivityAccum()
                acc.busySecs += item.busySecs
                acc.focusedSecs += item.focusedSecs
                acc.busySpans += item.busySpans
                activity[key] = acc
            }
            for item in batch.features {
                let key = FeatureKey(
                    day: item.day,
                    category: item.category,
                    source: item.source,
                    name: item.name,
                    project: item.project
                )
                if features[key] == nil, features.count >= UsageTracker.maxBufferedKeys { continue }
                features[key, default: 0] += item.count
            }
        }

        func snapshot() -> StatsBatch {
            StatsBatch(
                activity: activity.map { key, acc in
                    ActivityDelta(
                        day: key.day,
                        kind: key.kind,
                        project: key.project,
                        busySecs: acc.busySecs,
                        focusedSecs: acc.focusedSecs,
                        busySpans: acc.busySpans
                    )
                },
                features: features.map { key, count in
                    FeatureDelta(
                        day: key.day,
                        category: key.category,
                        source: key.source,
                        name: key.name,
                        project: key.project,
                        count: count
                    )
                }
            )
        }

        func clear() {
            activity.removeAll(keepingCapacity: true)
            features.removeAll(keepingCapacity: true)
        }

        var isEmpty: Bool { activity.isEmpty && features.isEmpty }
    }

    private let retryState = PendingRetryState()

    private nonisolated static func writeWithRetry(
        incoming: StatsBatch,
        retryState: PendingRetryState,
        path: String?,
        writer: BatchWriter
    ) {
        retryState.merge(incoming)
        guard !retryState.isEmpty else { return }
        let combined = retryState.snapshot()
        do {
            try writer(path, combined)
            retryState.clear()
        } catch {
            NSLog("agentz: could not save usage stats: %@", "\(error)")
        }
    }

    /// Drains the in-memory buffer and writes asynchronously on a background serial queue.
    /// Failed writes (e.g. `SQLITE_BUSY`) stay on the writer queue for the next flush or quit.
    func flushAsync() {
        guard enabled else { return }
        lastFlushMonotonic = monotonicClock()
        let batch = drainBatch()
        let path = dbPath
        let write = writer
        let retry = retryState
        writeQueue.async {
            Self.writeWithRetry(incoming: batch, retryState: retry, path: path, writer: write)
        }
    }

    /// Drains pending stats and flushes on `writeQueue`, then dispatches `work`
    /// onto `targetQueue` so long-running reads or token indexing never block
    /// `writeQueue` (or `flushSync` on quit).
    func flushThen<T: Sendable>(
        on targetQueue: DispatchQueue,
        _ work: @escaping @Sendable (String?) throws -> T,
        completion: @escaping @MainActor (Result<T, Error>) -> Void
    ) {
        let batch: StatsBatch
        if enabled {
            lastFlushMonotonic = monotonicClock()
            batch = drainBatch()
        } else {
            batch = StatsBatch(activity: [], features: [])
        }
        let path = dbPath
        let write = writer
        let retry = retryState
        writeQueue.async {
            Self.writeWithRetry(incoming: batch, retryState: retry, path: path, writer: write)
            targetQueue.async {
                let result = Result { try work(path) }
                Task { @MainActor in
                    completion(result)
                }
            }
        }
    }

    /// Flushes any buffered stats (and any earlier failed async batches) synchronously.
    /// Intended only for app quit and tests.
    func flushSync() {
        guard enabled else { return }
        lastFlushMonotonic = monotonicClock()
        let batch = drainBatch()
        let path = dbPath
        let write = writer
        let retry = retryState
        writeQueue.sync {
            Self.writeWithRetry(incoming: batch, retryState: retry, path: path, writer: write)
        }
    }

    /// Drains and returns the current buffered batch without clearing `previousBusy`.
    func drainBatch() -> StatsBatch {
        let activity = activityBuffer.map { key, acc in
            ActivityDelta(
                day: key.day,
                kind: key.kind,
                project: key.project,
                busySecs: acc.busySecs,
                focusedSecs: acc.focusedSecs,
                busySpans: acc.busySpans
            )
        }
        let features = featureBuffer.map { key, count in
            FeatureDelta(
                day: key.day,
                category: key.category,
                source: key.source,
                name: key.name,
                project: key.project,
                count: count
            )
        }
        activityBuffer.removeAll(keepingCapacity: true)
        featureBuffer.removeAll(keepingCapacity: true)
        return StatsBatch(activity: activity, features: features)
    }
}

// MARK: - Human-readable labels for StatsView

enum UsageLabels {
    static func categoryTitle(_ category: String) -> String {
        switch category {
        case "menu": "Menus"
        case "session": "Sessions"
        case "git": "Git"
        case "popup": "Worktrees & Popups"
        case "mailbox": "Mailbox"
        case "quick_terminal": "Quick Terminal"
        default: category.capitalized
        }
    }

    static func sourceTitle(_ source: String) -> String {
        switch source {
        case "menu": "Menu"
        case "shortcut": "Shortcut"
        case "palette": "Palette"
        case "ui": "UI"
        case "hotkey": "Hotkey"
        case "cli": "CLI"
        case "app": "App"
        default: source.capitalized
        }
    }

    static func featureTitle(_ name: String) -> String {
        if let label = featureNames[name] { return label }
        return name
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static let featureNames: [String: String] = [
        // Menus
        "settings": "Settings",
        "new_claude": "New Claude Session",
        "new_codex": "New Codex Session",
        "new_antigravity": "New Antigravity Session",
        "new_shell": "New Shell",
        "open_folder": "Open Folder",
        "save_contents": "Save Session Contents",
        "copy_contents": "Copy Session Contents",
        "edit_note": "Edit Session Note",
        "toggle_bookmark": "Toggle Bookmark",
        "close_current": "Close Session / Window",
        "find": "Find",
        "find_next": "Find Next",
        "find_previous": "Find Previous",
        "command_palette": "All Actions (Command Palette)",
        "all_notes": "All Notes",
        "usage_stats": "Usage Stats",
        "focus_list": "Go to Session List",
        "focus_terminal": "Go to Terminal",
        "next_pane": "Go to Next Pane",
        "previous_pane": "Go to Previous Pane",
        "focus_pane_left": "Focus Pane Left",
        "focus_pane_right": "Focus Pane Right",
        "focus_pane_up": "Focus Pane Up",
        "focus_pane_down": "Focus Pane Down",
        "toggle_sidebar": "Toggle Session List",
        "auto_hide_sidebar": "Auto-Hide Session List",
        "split_right": "Split Right",
        "split_down": "Split Down",
        "unsplit": "Unsplit",
        "even_panes": "Make Panes Even",
        "toggle_quick_terminal": "Quick Terminal",
        "font_increase": "Increase Font Size",
        "font_decrease": "Decrease Font Size",
        "font_reset": "Reset Font Size",
        "select_theme": "Change Theme",
        "session_switcher": "Go to Session",
        "next_session": "Next Session",
        "previous_session": "Previous Session",
        "next_attention": "Next Session That Needs You",
        "filter_sessions": "Filter Sessions",
        "range_active": "Range: Active Sessions",
        "range_today": "Range: Today",
        "range_week": "Range: Last 7 Days",
        "range_month": "Range: Last 30 Days",
        "range_all": "Range: All Sessions",
        "range_bookmarked": "Range: Bookmarked",
        "toggle_session_window": "Pop Out / Dock Session",
        "keyboard_shortcuts": "Keyboard Shortcuts",

        // Sessions
        "start_claude": "Start Claude Session",
        "start_codex": "Start Codex Session",
        "start_antigravity": "Start Antigravity Session",
        "start_shell": "Start Shell",
        "start_git": "Open Git Tab",
        "resume_claude": "Resume Claude Session",
        "resume_codex": "Resume Codex Session",
        "resume_antigravity": "Resume Antigravity Session",
        "fork_claude": "Fork Claude Session",

        // Mailbox
        "toggle_messaging_paused": "Pause / Resume Agent Messaging",
        "show_mailbox": "Agent Mailbox",
        "mailbox_send": "Send Peer Message",
        "mailbox_board_post": "Post to Mailbox Board",
        "mailbox_read": "Read Peer Transcript",

        // Git
        "open_git": "Open Git",
        "git_changes": "Git Changes View",
        "git_history": "Git History View",
        "switch_branch_picker": "Switch Branch Picker",
        "new_branch_sheet": "New Branch Sheet",
        "path_history": "File / Folder History",
        "open_commit": "Open Commit",
        "refresh": "Git Refresh",
        "command_log": "Git Command Log",
        "stage": "Git Stage",
        "unstage": "Git Unstage",
        "stage_all": "Git Stage All",
        "unstage_all": "Git Unstage All",
        "discard": "Git Discard Changes",
        "commit": "Git Commit",
        "fetch": "Git Fetch",
        "pull": "Git Pull",
        "push": "Git Push",
        "checkout": "Git Checkout",
        "create_branch": "Git Create Branch",
        "rename_branch": "Git Rename Branch",
        "delete_ref": "Git Delete Branch / Tag",
        "stash": "Git Stash",
        "stash_apply": "Git Apply Stash",
        "stash_drop": "Git Drop Stash",
        "cherry_pick": "Git Cherry-Pick",
        "revert": "Git Revert Commit",
        "reset": "Git Reset",
        "reword": "Git Reword Commit",
        "fold": "Git Squash / Fixup",
        "delete_commit": "Git Drop Commit",
        "rebase": "Git Rebase",
        "merge": "Git Merge",
        "resolve_conflict": "Git Resolve Conflict",
        "continue_operation": "Git Continue Operation",
        "skip_operation": "Git Skip Operation",
        "abort_operation": "Git Abort Operation",
        "worktree_create": "Create Worktree",
        "worktree_cleanup": "Clean Up Worktrees",
        "worktree_delete": "Delete Worktree",
    ]
}
