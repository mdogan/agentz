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
    /// Last successfully synced peer snapshot (ignoring timestamps).
    private var lastSynced: [PeerSnapshot] = []
    private var lastSyncAt = Date.distantPast
    private var syncInFlight = false
    /// When each tab last became idle (for a brief settle debounce before waking).
    private var idleSince: [String: Date] = [:]
    /// Tabs currently mid-paste so two deliveries never overlap.
    private var delivering: Set<String> = []
    /// Per-tab generation counter bumped on every user keystroke so in-flight
    /// pastes abort cleanly instead of clobbering or mixing with user input.
    private var typingGen: [String: UInt64] = [:]
    private var lastTypedAt: [String: Date] = [:]
    private var lastHopResetAt: [String: Date] = [:]
    /// Input-box text that recently failed our empty-box check (a real user
    /// draft), with a TTL so slow rendering never blocks wakes indefinitely.
    private var draftGuard: [String: DraftBlock] = [:]
    private var lastPoll = Date.distantPast
    private var pollInFlight = false
    private var lastThreadPoll = Date.distantPast
    var onThreadsChanged: (([MailboxThread]) -> Void)?
    private var threadRevision = 0

    func setThreadPaused(_ id: String, paused: Bool, completion: @escaping @MainActor (String?) -> Void) {
        updateThreads({
            try mailboxSetThreadPaused(id, paused)
        }) { result in
            switch result {
            case .success: completion(nil)
            case .failure(let error): completion(errorMessage(error))
            }
        }
    }

    /// Pause autonomous wake delivery (messages stay queued in SQLite).
    var paused = false
    /// Called on the main actor whenever unread/paused counts by `tabId` change.
    var onCountsChanged: (([String: TabMessageCounts]) -> Void)?
    /// Called once per distinct mailbox error so DB failures are not silent.
    var onError: ((String) -> Void)?
    private var lastCounts: [String: TabMessageCounts] = [:]
    private var lastErrors: [String: String] = [:]

    private static let pollInterval: TimeInterval = 0.5
    private static let resyncInterval: TimeInterval = 15.0
    private static let idleSettle: TimeInterval = 1.0
    private static let typingQuietWindow: TimeInterval = 3.0
    private static let hopResetDebounce: TimeInterval = 2.0
    private static let draftGuardBackoffs: [TimeInterval] = [30.0, 120.0, 600.0]

    /// Avoid writing to the user's shared mailbox during smoke tests unless
    /// `AGENTZ_MAILBOX_DB` is explicitly overridden.
    private var enabled: Bool { Self.isEnabled }

    static var isEnabled: Bool {
        if SmokeTest.logPath == nil { return true }
        let override = ProcessInfo.processInfo.environment[mailboxDbEnv()] ?? ""
        return !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private struct DraftBlock {
        let text: String
        let until: Date
        let attempts: Int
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
        let splitGroup: String?
    }

    func tick(
        tabs: [Tab],
        sessions: [Session],
        waiting: [ObjectIdentifier: String],
        splitGroups: [String: String] = [:]
    ) {
        guard enabled else { return }
        let now = Date()
        syncPeersIfNeeded(
            tabs: tabs,
            sessions: sessions,
            waiting: waiting,
            splitGroups: splitGroups,
            now: now
        )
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

    /// Records a user keystroke in `tabId` and resets autonomous hop counters
    /// (debounced per tab so rapid typing doesn't hammer SQLite).
    func userTyped(tabId: String) {
        let now = Date()
        typingGen[tabId, default: 0] &+= 1
        lastTypedAt[tabId] = now
        draftGuard[tabId] = nil
        guard enabled else { return }
        if let last = lastHopResetAt[tabId], now.timeIntervalSince(last) < Self.hopResetDebounce {
            return
        }
        lastHopResetAt[tabId] = now
        ioQueue.async { [weak self] in
            do {
                try mailboxResetThreadHops(tabId)
                Task { @MainActor [weak self] in self?.clearError(for: "reset") }
            } catch {
                let message = errorMessage(error)
                Task { @MainActor [weak self] in self?.reportError(message, for: "reset") }
            }
        }
    }

    /// Resumes paused messages for `tabId` and triggers an immediate re-poll.
    func resumePaused(tabId: String, completion: @escaping @MainActor (UInt32) -> Void) {
        updateThreads({ try mailboxResumePaused(tabId) }) { [weak self] result in
            switch result {
            case .success(let resumed):
                self?.clearError(for: "resume")
                completion(resumed)
            case .failure(let error):
                self?.reportError(errorMessage(error), for: "resume")
                completion(0)
            }
        }
    }

    // Serialize both windows' controls with delivery. Publish the updated menus
    // before completing the action, without waiting for the next periodic poll.
    private func updateThreads<T: Sendable>(
        _ change: @escaping @Sendable () throws -> T,
        completion: @escaping @MainActor (Result<T, Error>) -> Void
    ) {
        guard enabled else { return }
        let pid = appPid
        ioQueue.async { [weak self] in
            let result = Result { try change() }
            let snapshot = Result { try (mailboxTabThreads(pid), mailboxTabCounts(pid)) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                threadRevision &+= 1
                lastPoll = .distantPast
                switch snapshot {
                case let .success((threads, counts)):
                    lastThreadPoll = Date()
                    onThreadsChanged?(threads)
                    if counts != lastCounts {
                        lastCounts = counts
                        onCountsChanged?(counts)
                    }
                    clearError(for: "threads")
                case .failure(let error):
                    lastThreadPoll = .distantPast
                    reportError(errorMessage(error), for: "threads")
                }
                completion(result)
            }
        }
    }

    private func reportError(_ message: String, for op: String) {
        guard lastErrors[op] != message else { return }
        lastErrors[op] = message
        NSLog("agentz mailbox (%@): %@", op, message)
        onError?(message)
    }

    private func clearError(for op: String) {
        lastErrors[op] = nil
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
        splitGroups: [String: String],
        now: Date
    ) {
        guard !syncInFlight else { return }
        var snapshots: [PeerSnapshot] = []
        var peers: [Peer] = []
        let ts = Int64(now.timeIntervalSince1970)

        for tab in tabs {
            guard tab.isRunning else { continue }
            let agentKey = tab.linked ?? tab.key
            guard agentKey.agent.isAgent else { continue }
            let session = sessions.first { $0.key == agentKey }
            let sessionId: String? = agentKey.id.hasPrefix("new-") ? nil : agentKey.id
            let title = session?.title ?? tab.linked.map { "New \($0.agent.name) session" } ?? tab.fallbackTitle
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
            let splitGroup = splitGroups[tab.tabId].map { "\(appPid):\($0)" }
            snapshots.append(PeerSnapshot(
                tabId: tab.tabId,
                agent: agentKey.agent,
                sessionId: sessionId,
                title: title,
                cwd: tab.cwd,
                repoRoot: repo,
                branch: branch,
                status: status,
                action: action,
                splitGroup: splitGroup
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
                updatedAt: ts,
                splitGroup: splitGroup
            ))
        }

        let dueForResync = !snapshots.isEmpty && now.timeIntervalSince(lastSyncAt) >= Self.resyncInterval
        guard snapshots != lastSynced || dueForResync else { return }
        syncInFlight = true
        let pid = appPid
        ioQueue.async { [weak self] in
            do {
                try mailboxSyncPeers(pid, peers)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncInFlight = false
                    self.lastSynced = snapshots
                    self.lastSyncAt = Date()
                    self.clearError(for: "sync")
                }
            } catch {
                let message = errorMessage(error)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncInFlight = false
                    self.reportError(message, for: "sync")
                }
            }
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
        typingGen = typingGen.filter { liveIds.contains($0.key) }
        lastTypedAt = lastTypedAt.filter { liveIds.contains($0.key) }
        lastHopResetAt = lastHopResetAt.filter { liveIds.contains($0.key) }
    }

    private func isQuietForWake(_ tab: Tab, now: Date) -> Bool {
        guard tab.isRunning, !tab.isBusy, !delivering.contains(tab.tabId) else { return false }
        let agentKey = tab.linked ?? tab.key
        guard agentKey.agent.isAgent else { return false }
        guard let since = idleSince[tab.tabId], now.timeIntervalSince(since) >= Self.idleSettle else {
            return false
        }
        if let typed = lastTypedAt[tab.tabId], now.timeIntervalSince(typed) < Self.typingQuietWindow {
            return false
        }
        return true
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
        let shouldWake = !paused && tabs.contains { isQuietForWake($0, now: now) }

        let revision = threadRevision
        let refreshThreads = now.timeIntervalSince(lastThreadPoll) >= 2
        lastPoll = now
        pollInFlight = true
        let pid = appPid
        ioQueue.async { [weak self] in
            do {
                let counts = try mailboxTabCounts(pid)
                let wakes = shouldWake ? try mailboxPendingWakes(pid) : []
                let threads = refreshThreads ? try mailboxTabThreads(pid) : nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pollInFlight = false
                    guard revision == self.threadRevision else { return }
                    self.clearError(for: "poll")
                    if let threads {
                        self.lastThreadPoll = now
                        self.onThreadsChanged?(threads)
                    }
                    if counts != self.lastCounts {
                        self.lastCounts = counts
                        self.onCountsChanged?(counts)
                    }
                    guard !wakes.isEmpty else { return }
                    self.dispatch(wakes: wakes, tabs: tabs)
                }
            } catch {
                let message = errorMessage(error)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pollInFlight = false
                    self.reportError(message, for: "poll")
                }
            }
        }
    }

    private func dispatch(wakes: [MailboxMessage], tabs: [Tab]) {
        let grouped = Dictionary(grouping: wakes) { $0.toTabId ?? "" }
        let now = Date()
        for (tabId, messages) in grouped where !tabId.isEmpty && !messages.isEmpty {
            guard let tab = tabs.first(where: { $0.tabId == tabId }),
                  isQuietForWake(tab, now: now),
                  let terminal = tab.terminal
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
        let now = Date()
        guard tab.isRunning, !tab.isBusy else { return }
        if let typed = lastTypedAt[tab.tabId], now.timeIntervalSince(typed) < Self.typingQuietWindow {
            return
        }
        // Only inject when the prompt box is visible (nil means a permission
        // prompt or menu is open). Empty boxes in Claude/Codex/Antigravity can
        // still contain dimmed placeholder text in plain screen dumps, so we
        // verify emptiness after pasting (placeholders vanish, drafts stay).
        guard let beforeScreen = terminal.screenText(),
              let beforeInput = AgentInput.text(in: beforeScreen, agent: agent)
        else { return }

        let previousBlock = draftGuard[tab.tabId]
        if let previousBlock, previousBlock.text == beforeInput, previousBlock.until > now {
            return
        }
        if let previousBlock, previousBlock.text != beforeInput {
            draftGuard[tab.tabId] = nil
        }

        let gen = typingGen[tab.tabId] ?? 0
        let (line, inlined) = Self.formatWakeLine(messages)
        let ids = messages.map(\.id)
        let minMatch = min(line.count, 20)
        terminal.paste(line)

        var pasted = false
        for _ in 0 ..< 16 {
            try? await Task.sleep(for: .milliseconds(75))
            // User started typing during verification: abort without deleting
            // their keys or pressing Enter, and mark injected (unread) since
            // the pasted line is already visible in front of the user.
            if (typingGen[tab.tabId] ?? 0) != gen {
                markInjected(ids: ids, markRead: false)
                return
            }
            guard tab.isRunning else { return }
            if tab.isBusy {
                terminal.deleteBackward(line.count)
                return
            }
            if let screen = terminal.screenText(),
               let input = AgentInput.text(in: screen, agent: agent)
            {
                let trimmed = input.trimmingCharacters(in: .whitespaces)
                if AgentInput.matchesPasted(trimmed, expected: line)
                    || (!trimmed.contains("\n") && trimmed.count >= minMatch && line.hasPrefix(trimmed))
                {
                    pasted = true
                    break
                }
            }
        }

        if (typingGen[tab.tabId] ?? 0) != gen {
            markInjected(ids: ids, markRead: false)
            return
        }
        guard tab.isRunning else { return }

        guard pasted else {
            terminal.deleteBackward(line.count)
            let attempts = (previousBlock?.text == beforeInput ? previousBlock?.attempts ?? 0 : 0) + 1
            let ttl = Self.draftGuardBackoffs[min(attempts - 1, Self.draftGuardBackoffs.count - 1)]
            draftGuard[tab.tabId] = DraftBlock(
                text: beforeInput,
                until: Date().addingTimeInterval(ttl),
                attempts: attempts
            )
            return
        }

        if tab.isBusy {
            terminal.deleteBackward(line.count)
            return
        }

        // Claim the whole batch before Enter. A later pause can hold future
        // replies but cannot put this paste back in the delivery queue.
        let claimed: Bool = await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                do {
                    continuation.resume(returning: try mailboxClaimWakes(ids))
                    Task { @MainActor [weak self] in self?.clearError(for: "claim") }
                } catch {
                    let message = errorMessage(error)
                    Task { @MainActor [weak self] in self?.reportError(message, for: "claim") }
                    continuation.resume(returning: false)
                }
            }
        }
        guard tab.isRunning else {
            if claimed { releaseWakes(ids) }
            return
        }
        guard (typingGen[tab.tabId] ?? 0) == gen else {
            if !claimed { markInjected(ids: ids, markRead: false) }
            return
        }
        guard claimed, !paused, !tab.isBusy else {
            terminal.deleteBackward(line.count)
            if claimed { releaseWakes(ids) }
            return
        }
        draftGuard[tab.tabId] = nil
        terminal.pressEnter()
        // Reset idle timer so another wake waits for the new turn to finish.
        idleSince[tab.tabId] = nil
        if inlined { markInjected(ids: ids, markRead: true) }
    }

    private func releaseWakes(_ ids: [Int64]) {
        ioQueue.async { [weak self] in
            do {
                try mailboxReleaseWakes(ids)
                Task { @MainActor [weak self] in self?.clearError(for: "release") }
            } catch {
                let message = errorMessage(error)
                Task { @MainActor [weak self] in self?.reportError(message, for: "release") }
            }
        }
    }

    private func markInjected(ids: [Int64], markRead: Bool) {
        let pid = appPid
        ioQueue.async { [weak self] in
            do {
                try mailboxMarkInjected(ids, markRead)
                let counts = try mailboxTabCounts(pid)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.clearError(for: "mark")
                    if counts != self.lastCounts {
                        self.lastCounts = counts
                        self.onCountsChanged?(counts)
                    }
                }
            } catch {
                let message = errorMessage(error)
                Task { @MainActor [weak self] in self?.reportError(message, for: "mark") }
            }
        }
    }

    /// Removes control (`Cc`), format/bidi (`Cf`), and line/paragraph separator
    /// scalars so untrusted text cannot emit escape sequences or break out of
    /// bracketed paste.
    nonisolated static func sanitizeForPTY(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if scalar == "\t" {
                out.append(" ")
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                continue
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Formats one or more queued wake messages into a single prompt line.
    /// Returns `inlined: true` when the full body was placed directly into the
    /// prompt (so it can be marked read immediately).
    nonisolated static func formatWakeLine(_ messages: [MailboxMessage]) -> (line: String, inlined: Bool) {
        if messages.count == 1, let m = messages.first {
            let raw = m.body
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.contains("\n"), !raw.contains("\r"), raw.count <= 160 {
                let cleanBody = sanitizeForPTY(raw)
                let cleanFrom = sanitizeForPTY(m.fromLabel)
                var text = "[agentz msg #\(m.id) from \(cleanFrom)]: \(cleanBody)"
                if let fromId = m.fromTabId, !fromId.isEmpty {
                    let cleanId = sanitizeForPTY(String(fromId.prefix(8)))
                    text += " — reply: agentz msg send \(cleanId) --reply-to \(m.id) \"...\""
                }
                return (text, true)
            }
        }
        let summary = messages.prefix(3).map { "#\($0.id) from \(sanitizeForPTY($0.fromLabel))" }.joined(separator: ", ")
        let more = messages.count > 3 ? " +\(messages.count - 3) more" : ""
        let noun = messages.count == 1 ? "message" : "messages"
        return ("[agentz] \(messages.count) unread \(noun) (\(summary)\(more)). Run `agentz msg inbox` to read and reply.", false)
    }
}
