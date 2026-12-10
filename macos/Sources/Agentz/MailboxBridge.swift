import AgentzCore
import Foundation

/// Bridges `Workspace` to the local SQLite mailbox (`/tmp/agentz-$UID/mailbox.db`):
/// keeps the `peers` table in sync with open tabs, delivers queued `wake`
/// messages safely into idle agent prompts, and resets hop counts when the user
/// types in a tab.
@MainActor
final class MailboxBridge {
    private let appPid = UInt32(getpid())
    private let ioQueue = DispatchQueue(label: "io.dogan.agentz.mailbox", qos: .utility)

    /// Cached `cwd -> repo_root` so ticks never spawn `git` repeatedly.
    private var repoCache: [String: String] = [:]
    /// Last synced peer snapshot (ignoring timestamps) to skip no-op writes.
    private var lastSynced: [PeerSnapshot] = []
    /// When each tab last became idle (for a brief settle debounce before waking).
    private var idleSince: [String: Date] = [:]
    /// Tabs currently mid-paste so two deliveries never overlap.
    private var delivering: Set<String> = []
    /// Input-box text that recently failed our empty-box check (a real user
    /// draft), so we don't repeatedly paste/undo while the user is typing.
    private var draftGuard: [String: String] = [:]
    private var lastPoll = Date.distantPast
    private var pollInFlight = false
    /// Pause autonomous wake delivery (messages stay queued in SQLite).
    var paused = false
    /// Called on the main actor whenever unread/paused counts by `tabId` change.
    var onCountsChanged: (([String: TabMessageCounts]) -> Void)?
    private var lastCounts: [String: TabMessageCounts] = [:]

    private static let pollInterval: TimeInterval = 0.5
    private static let idleSettle: TimeInterval = 1.0

    /// Avoid writing to the user's shared mailbox during smoke tests unless
    /// `AGENTZ_MAILBOX_DB` is explicitly overridden.
    private var enabled: Bool {
        if SmokeTest.logPath == nil { return true }
        let override = ProcessInfo.processInfo.environment[mailboxDbEnv()] ?? ""
        return !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private struct PeerSnapshot: Equatable {
        let tabId: String
        let agent: Agent
        let sessionId: String?
        let title: String
        let cwd: String
        let repoRoot: String
        let branch: String?
        let status: PeerStatus
        let action: String?
    }

    func tick(tabs: [Tab], sessions: [Session], waiting: [ObjectIdentifier: String]) {
        guard enabled else { return }
        let now = Date()
        syncPeersIfNeeded(tabs: tabs, sessions: sessions, waiting: waiting, now: now)
        updateIdleTracking(tabs: tabs, now: now)
        pollWakesIfNeeded(tabs: tabs, now: now)
    }

    /// Removes this window's peers synchronously on quit.
    func shutdown() {
        guard enabled else { return }
        let pid = appPid
        ioQueue.sync {
            try? mailboxSyncPeers(pid, [])
        }
    }

    /// Resets autonomous hop counters for threads involving `tabId`.
    func userTyped(tabId: String) {
        draftGuard[tabId] = nil
        guard enabled else { return }
        ioQueue.async {
            try? mailboxResetThreadHops(tabId)
        }
    }

    /// Resumes paused messages for `tabId` and triggers an immediate re-poll.
    func resumePaused(tabId: String, completion: @escaping @MainActor (UInt32) -> Void) {
        guard enabled else {
            completion(0)
            return
        }
        let pid = appPid
        ioQueue.async { [weak self] in
            let resumed = (try? mailboxResumePaused(tabId)) ?? 0
            let counts = (try? mailboxTabCounts(pid)) ?? [:]
            Task { @MainActor [weak self] in
                if let self, counts != self.lastCounts {
                    self.lastCounts = counts
                    self.onCountsChanged?(counts)
                }
                self?.lastPoll = .distantPast
                completion(resumed)
            }
        }
    }

    private func repoRoot(for cwd: String) -> String {
        if let cached = repoCache[cwd] { return cached }
        let key = repoKey(cwd)
        repoCache[cwd] = key
        return key
    }

    private func syncPeersIfNeeded(
        tabs: [Tab],
        sessions: [Session],
        waiting: [ObjectIdentifier: String],
        now: Date
    ) {
        var snapshots: [PeerSnapshot] = []
        var peers: [Peer] = []
        let ts = Int64(now.timeIntervalSince1970)

        for tab in tabs {
            guard tab.isRunning else { continue }
            let agentKey = tab.linked ?? tab.key
            guard agentKey.agent.isAgent else { continue }
            let session = sessions.first { $0.key == agentKey }
            let sessionId: String? = agentKey.id.hasPrefix("new-") ? nil : agentKey.id
            let title = session?.title ?? tab.fallbackTitle
            let branch = session?.branch
            let action = tab.isBusy ? session?.action?.detail : nil
            let status: PeerStatus = if tab.isBusy {
                .busy
            } else if waiting[ObjectIdentifier(tab)] != nil {
                .waiting
            } else {
                .idle
            }
            let repo = repoRoot(for: tab.cwd)
            snapshots.append(PeerSnapshot(
                tabId: tab.tabId,
                agent: agentKey.agent,
                sessionId: sessionId,
                title: title,
                cwd: tab.cwd,
                repoRoot: repo,
                branch: branch,
                status: status,
                action: action
            ))
            peers.append(Peer(
                tabId: tab.tabId,
                appPid: appPid,
                agent: agentKey.agent,
                sessionId: sessionId,
                title: title,
                cwd: tab.cwd,
                repoRoot: repo,
                branch: branch,
                status: status,
                action: action,
                updatedAt: ts
            ))
        }

        guard snapshots != lastSynced else { return }
        lastSynced = snapshots
        let pid = appPid
        ioQueue.async {
            try? mailboxSyncPeers(pid, peers)
        }
    }

    private func updateIdleTracking(tabs: [Tab], now: Date) {
        var liveIds = Set<String>()
        for tab in tabs where tab.isRunning {
            let agentKey = tab.linked ?? tab.key
            guard agentKey.agent.isAgent else { continue }
            liveIds.insert(tab.tabId)
            if tab.isBusy {
                idleSince[tab.tabId] = nil
            } else if idleSince[tab.tabId] == nil {
                idleSince[tab.tabId] = now
            }
        }
        idleSince = idleSince.filter { liveIds.contains($0.key) }
        draftGuard = draftGuard.filter { liveIds.contains($0.key) }
    }

    private func pollWakesIfNeeded(tabs: [Tab], now: Date) {
        guard !pollInFlight else { return }
        guard now.timeIntervalSince(lastPoll) >= Self.pollInterval else { return }
        let hasRunningAgent = tabs.contains { tab in
            tab.isRunning && (tab.linked ?? tab.key).agent.isAgent
        }
        guard hasRunningAgent else {
            if !lastCounts.isEmpty {
                lastCounts = [:]
                onCountsChanged?([:])
            }
            return
        }
        let shouldWake = !paused && tabs.contains { tab in
            guard tab.isRunning, !tab.isBusy, !delivering.contains(tab.tabId) else { return false }
            let agentKey = tab.linked ?? tab.key
            guard agentKey.agent.isAgent else { return false }
            guard let since = idleSince[tab.tabId] else { return false }
            return now.timeIntervalSince(since) >= Self.idleSettle
        }

        lastPoll = now
        pollInFlight = true
        let pid = appPid
        ioQueue.async { [weak self] in
            let counts = (try? mailboxTabCounts(pid)) ?? [:]
            let wakes = shouldWake ? ((try? mailboxPendingWakes(pid)) ?? []) : []
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pollInFlight = false
                if counts != self.lastCounts {
                    self.lastCounts = counts
                    self.onCountsChanged?(counts)
                }
                guard !wakes.isEmpty else { return }
                self.dispatch(wakes: wakes, tabs: tabs)
            }
        }
    }

    private func dispatch(wakes: [MailboxMessage], tabs: [Tab]) {
        let grouped = Dictionary(grouping: wakes) { $0.toTabId ?? "" }
        let now = Date()
        for (tabId, messages) in grouped where !tabId.isEmpty && !messages.isEmpty {
            guard !delivering.contains(tabId),
                  let tab = tabs.first(where: { $0.tabId == tabId }),
                  tab.isRunning, !tab.isBusy,
                  let terminal = tab.terminal,
                  let since = idleSince[tabId],
                  now.timeIntervalSince(since) >= Self.idleSettle
            else { continue }

            let agent = (tab.linked ?? tab.key).agent
            guard agent.isAgent else { continue }

            delivering.insert(tabId)
            Task { @MainActor [weak self, weak tab, weak terminal] in
                defer { self?.delivering.remove(tabId) }
                guard let self, let tab, let terminal else { return }
                await self.deliver(messages: messages, to: tab, terminal: terminal, agent: agent)
            }
        }
    }

    private func deliver(
        messages: [MailboxMessage],
        to tab: Tab,
        terminal: Terminal,
        agent: Agent
    ) async {
        guard tab.isRunning, !tab.isBusy else { return }
        // Only inject when the prompt box is visible (nil means a permission
        // prompt or menu is open). Empty boxes in Claude/Codex/Antigravity can
        // still contain dimmed placeholder text in plain screen dumps, so we
        // verify emptiness after pasting (placeholders vanish, drafts stay).
        guard let beforeScreen = terminal.screenText(),
              let beforeInput = AgentInput.text(in: beforeScreen, agent: agent)
        else { return }

        if let blocked = draftGuard[tab.tabId] {
            if beforeInput == blocked { return }
            draftGuard[tab.tabId] = nil
        }

        let (line, inlined) = Self.formatWakeLine(messages)
        let minMatch = min(line.count, 20)
        terminal.paste(line)

        var pasted = false
        for _ in 0 ..< 16 {
            try? await Task.sleep(for: .milliseconds(75))
            guard tab.isRunning, !tab.isBusy else { return }
            if let screen = terminal.screenText(),
               let input = AgentInput.text(in: screen, agent: agent)
            {
                let trimmed = input.trimmingCharacters(in: .whitespaces)
                if trimmed == line || (trimmed.count >= minMatch && line.hasPrefix(trimmed)) {
                    pasted = true
                    break
                }
            }
        }

        guard pasted else {
            terminal.deleteBackward(line.count)
            draftGuard[tab.tabId] = beforeInput
            return
        }

        draftGuard[tab.tabId] = nil
        terminal.pressEnter()
        // Reset idle timer so another wake waits for the new turn to finish.
        idleSince[tab.tabId] = nil
        let ids = messages.map(\.id)
        let pid = appPid
        ioQueue.async { [weak self] in
            try? mailboxMarkInjected(ids, inlined)
            let counts = (try? mailboxTabCounts(pid)) ?? [:]
            Task { @MainActor [weak self] in
                guard let self, counts != self.lastCounts else { return }
                self.lastCounts = counts
                self.onCountsChanged?(counts)
            }
        }
    }

    /// Formats one or more queued wake messages into a single prompt line.
    /// Returns `inlined: true` when the full body was placed directly into the
    /// prompt (so it can be marked read immediately).
    static func formatWakeLine(_ messages: [MailboxMessage]) -> (line: String, inlined: Bool) {
        if messages.count == 1, let m = messages.first {
            let oneLine = m.body
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !oneLine.contains("\n"), !oneLine.contains("\r"), oneLine.count <= 160 {
                let clean = oneLine.replacingOccurrences(of: "\t", with: " ")
                var text = "[agentz msg #\(m.id) from \(m.fromLabel)]: \(clean)"
                if let fromId = m.fromTabId, !fromId.isEmpty {
                    text += " — reply: agentz msg send \(fromId.prefix(8)) --reply-to \(m.id) \"...\""
                }
                return (text, true)
            }
        }
        let summary = messages.prefix(3).map { "#\($0.id) from \($0.fromLabel)" }.joined(separator: ", ")
        let more = messages.count > 3 ? " +\(messages.count - 3) more" : ""
        let noun = messages.count == 1 ? "message" : "messages"
        return ("[agentz] \(messages.count) unread \(noun) (\(summary)\(more)). Run `agentz msg inbox` to read and reply.", false)
    }
}
