import AgentzCore
import AppKit
import SwiftUI

extension Peer: Identifiable {
    public var id: String { tabId }
}

extension MailboxMessage: Identifiable {}

/// Reads the whole mailbox database (`agentz msg`'s peers and messages) on a
/// background queue, once a second while the viewer window is open.
@MainActor @Observable
final class MailboxViewerStore {
    private let bridge: MailboxBridge

    init(bridge: MailboxBridge) {
        self.bridge = bridge
    }

    private(set) var peers: [Peer] = []
    private(set) var messages: [MailboxMessage] = []
    private(set) var pausedThreads = Set<String>()
    private(set) var actionError: String?
    private(set) var error: String?
    private(set) var loadedAt: Date?

    /// The newest messages read each time; older ones are not shown.
    nonisolated static let messageLimit: UInt32 = 1000
    private static let interval: TimeInterval = 1

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var reloadAfterChange = false
    @ObservationIgnored private let queue = DispatchQueue(label: "io.dogan.agentz.mailbox-viewer", qos: .utility)

    func start() {
        guard timer == nil else { return }
        reload()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func setThreadPaused(_ id: String, paused: Bool) {
        bridge.setThreadPaused(id, paused: paused) { [weak self] error in
            guard let self else { return }
            actionError = error
            if loading { reloadAfterChange = true } else { reload() }
        }
    }

    func reload() {
        guard !loading else { return }
        // Smoke tests keep away from the user's shared database, as the bridge does.
        guard MailboxBridge.isEnabled else { return }
        loading = true
        queue.async { [weak self] in
            let result = Result { try (mailboxListPeers(nil, true), mailboxListMessages(Self.messageLimit), Set(mailboxPausedThreads())) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                loading = false
                if reloadAfterChange {
                    reloadAfterChange = false
                    reload()
                    return
                }
                loadedAt = Date()
                switch result {
                case let .success((peers, messages, paused)):
                    if pausedThreads != paused { pausedThreads = paused }
                    if peers != self.peers { self.peers = peers }
                    if messages != self.messages { self.messages = messages }
                    error = nil
                case let .failure(failure):
                    error = errorMessage(failure)
                }
            }
        }
    }

    func peer(_ tabId: String?) -> Peer? {
        guard let tabId else { return nil }
        return peers.first { $0.tabId == tabId }
    }
}

/// The inter-agent mailbox: every peer agentz windows have registered, and
/// the newest messages between them, read straight from the SQLite file.
/// Selecting a peer shows only the messages it sent or received.
struct MailboxView: View {
    let store: MailboxViewerStore
    private let look = Look.shared
    @State private var peerSelection: Peer.ID?
    @State private var messageSelection: MailboxMessage.ID?
    @State private var searchText = ""

    var body: some View {
        let messages = visibleMessages
        VStack(spacing: 0) {
            header
            Divider()
            VSplitView {
                section("Peers", count: store.peers.count) { peersTable }
                    .frame(minHeight: 120, idealHeight: 200)
                section("Messages", count: messages.count, filter: filterChip) { messagesTable(messages) }
                    .frame(minHeight: 160, idealHeight: 280)
                if let message = selectedMessage {
                    MailboxMessageDetail(message: message, store: store)
                        .frame(minHeight: 120, idealHeight: 180)
                }
            }
        }
        .frame(minWidth: 880, minHeight: 520)
        .searchable(text: $searchText, placement: .toolbar, prompt: "Filter messages")
        .toolbar {
            ToolbarItem {
                Button { store.reload() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Read the mailbox again")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.2")
                .foregroundStyle(look.secondary)
            Text(tilde(mailboxDefaultPath()))
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(look.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let error = store.actionError ?? store.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(look.red)
                    .lineLimit(1)
                    .help(error)
            } else if !MailboxBridge.isEnabled {
                Text("Mailbox is off in smoke tests")
                    .font(.caption)
                    .foregroundStyle(look.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(look.sidebar)
    }

    private func section<Content: View>(
        _ title: String,
        count: Int,
        filter: AnyView? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text("\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(look.secondary)
                if let filter { filter }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(look.sidebar)
            Divider()
            content()
        }
    }

    /// Names the peer the messages are limited to, with a way back to all.
    private var filterChip: AnyView? {
        guard let peer = store.peer(peerSelection) else { return nil }
        return AnyView(
            Button {
                peerSelection = nil
            } label: {
                HStack(spacing: 4) {
                    Text("to or from \(peer.title)")
                        .lineLimit(1)
                    Image(systemName: "xmark.circle.fill")
                }
                .font(.caption)
                .foregroundStyle(look.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(look.accent.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .help("Show the messages of every peer")
        )
    }

    private var peersTable: some View {
        Table(store.peers, selection: $peerSelection) {
            TableColumn("Agent") { peer in
                HStack(spacing: 5) {
                    peer.agent.icon
                    Text(peer.agent.displayName)
                }
                .foregroundStyle(look.color(for: peer.agent))
            }
            .width(min: 80, ideal: 100, max: 130)
            TableColumn("Title") { peer in
                Text(peer.title).help(peer.title)
            }
            .width(min: 120, ideal: 240)
            TableColumn("Status") { peer in
                MailboxPeerStatusLabel(peer: peer)
            }
            .width(min: 70, ideal: 90, max: 220)
            TableColumn("Branch") { peer in
                Text(peer.branch ?? "–").foregroundStyle(peer.branch == nil ? look.secondary : look.text)
            }
            .width(min: 60, ideal: 120)
            TableColumn("Folder") { peer in
                Text(tilde(peer.cwd))
                    .truncationMode(.head)
                    .help(peer.repoRoot == peer.cwd ? tilde(peer.cwd) : "\(tilde(peer.cwd))\nRepository: \(tilde(peer.repoRoot))")
            }
            .width(min: 100, ideal: 200)
            TableColumn("Tab") { peer in
                Text(String(peer.tabId.prefix(8)))
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(look.secondary)
                    .help(peer.tabId)
            }
            .width(min: 70, ideal: 80, max: 100)
            TableColumn("Window") { peer in
                let own = peer.appPid == UInt32(getpid())
                Text(own ? "This" : "\(peer.appPid)")
                    .foregroundStyle(own ? look.text : look.secondary)
                    .help(own ? "This agentz window, process \(peer.appPid)" : "Another agentz window, process \(peer.appPid)")
            }
            .width(min: 50, ideal: 60, max: 80)
            TableColumn("Updated") { peer in
                Text(MailboxFormat.relative(peer.updatedAt))
                    .foregroundStyle(look.secondary)
                    .help(MailboxFormat.full(peer.updatedAt))
            }
            .width(min: 60, ideal: 80, max: 100)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .lookListBackground(look.background)
        .contextMenu(forSelectionType: Peer.ID.self) { ids in
            if let peer = store.peer(ids.first) {
                Button("Copy Tab ID") { copy(peer.tabId) }
                if let session = peer.sessionId { Button("Copy Session ID") { copy(session) } }
                Button("Copy Folder Path") { copy(peer.cwd) }
            }
        }
        .overlay {
            if store.peers.isEmpty {
                ContentUnavailableView("No Peers", systemImage: "person.2",
                                       description: Text("Running agent sessions in every agentz window appear here."))
            }
        }
    }

    private func messagesTable(_ messages: [MailboxMessage]) -> some View {
        Table(messages, selection: $messageSelection) {
            TableColumn("#") { message in
                Text("\(message.id)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(look.secondary)
            }
            .width(min: 36, ideal: 50, max: 70)
            TableColumn("Time") { message in
                Text(MailboxFormat.time(message.createdAt))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(look.secondary)
                    .help(MailboxFormat.full(message.createdAt))
            }
            .width(min: 60, ideal: 110, max: 140)
            TableColumn("From") { message in
                Text(message.fromLabel).help(message.fromTabId ?? message.fromLabel)
            }
            .width(min: 80, ideal: 150)
            TableColumn("To") { message in
                Text(recipient(message))
                    .foregroundStyle(message.channel == nil ? look.text : look.magenta)
                    .help(message.toTabId ?? message.channel ?? "")
            }
            .width(min: 80, ideal: 150)
            TableColumn("Status") { message in
                MailboxMessageStatusLabel(message: message)
            }
            .width(min: 60, ideal: 80, max: 100)
            TableColumn("Hops") { message in
                Text("\(message.hopCount)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(message.hopCount >= mailboxMaxHops() ? look.red : look.secondary)
            }
            .width(min: 36, ideal: 40, max: 60)
            TableColumn("Message") { message in
                Text(MailboxFormat.oneLine(message.body)).help(message.body)
            }
            .width(min: 160, ideal: 360)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .lookListBackground(look.background)
        .contextMenu(forSelectionType: MailboxMessage.ID.self) { ids in
            if let message = store.messages.first(where: { $0.id == ids.first }) {
                if message.channel == nil {
                    MailboxThreadButton(message: message, store: store)
                    Divider()
                }
                Button("Copy Message") { copy(message.body) }
                Button("Copy Thread ID") { copy(message.threadId) }
            }
        }
        .overlay {
            if messages.isEmpty {
                ContentUnavailableView(
                    store.messages.isEmpty ? "No Messages" : "No Matching Messages",
                    systemImage: "envelope",
                    description: Text(store.messages.isEmpty
                        ? "Messages agents send with `agentz msg` appear here."
                        : "Clear the filter or pick another peer to see more.")
                )
            }
        }
    }

    private var visibleMessages: [MailboxMessage] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        return store.messages.filter { message in
            if let peer = peerSelection, message.fromTabId != peer, message.toTabId != peer { return false }
            guard !query.isEmpty else { return true }
            return message.body.localizedCaseInsensitiveContains(query)
                || message.fromLabel.localizedCaseInsensitiveContains(query)
                || recipient(message).localizedCaseInsensitiveContains(query)
                || message.threadId.hasPrefix(query)
        }
    }

    private var selectedMessage: MailboxMessage? {
        guard let messageSelection else { return nil }
        return store.messages.first { $0.id == messageSelection }
    }

    private func recipient(_ message: MailboxMessage) -> String {
        MailboxFormat.recipient(message, peer: store.peer(message.toTabId))
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct MailboxPeerStatusLabel: View {
    let peer: Peer
    private let look = Look.shared

    var body: some View {
        let (title, color): (String, Color) = switch peer.status {
        case .idle: ("Idle", look.green)
        case .busy: ("Busy", look.yellow)
        case .waiting: ("Waiting", look.accent)
        case .closed: ("Closed", look.secondary)
        }
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(peer.action.map { "\(title): \($0)" } ?? title)
                .lineLimit(1)
        }
        .help(peer.action ?? title)
    }
}

private struct MailboxMessageStatusLabel: View {
    let message: MailboxMessage
    private let look = Look.shared

    var body: some View {
        let (title, color): (String, Color) = switch message.status {
        case .queued: ("Queued", look.yellow)
        case .injected: ("Delivered", look.accent)
        case .read: ("Read", look.secondary)
        case .paused: ("Paused", look.red)
        }
        Text(title)
            .foregroundStyle(color)
            .help(message.status == .injected ? "Pasted into the agent's prompt, not read yet" : title)
    }
}

private struct MailboxThreadButton: View {
    let message: MailboxMessage
    let store: MailboxViewerStore

    var body: some View {
        let paused = store.pausedThreads.contains(message.threadId)
        Button {
            store.setThreadPaused(message.threadId, paused: !paused)
        } label: {
            Label(paused ? "Resume Thread" : "Pause Thread", systemImage: paused ? "play.fill" : "pause.fill")
        }
        .help(paused ? "Resume delivery in both directions" : "Hold queued messages and future replies in both directions")
    }
}

private struct MailboxMessageDetail: View {
    let message: MailboxMessage
    let store: MailboxViewerStore
    private let look = Look.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    row("From") { Text(message.fromLabel + (message.fromTabId.map { "  ·  \($0)" } ?? "")) }
                    row("To") {
                        Text(MailboxFormat.recipient(message, peer: store.peer(message.toTabId))
                            + (message.toTabId.map { "  ·  \($0)" } ?? ""))
                    }
                    row("Thread") {
                        HStack(spacing: 12) {
                            Text(message.threadId + (message.replyTo.map { "  ·  reply to #\($0)" } ?? ""))
                                .font(.system(.callout, design: .monospaced))
                            if message.channel == nil {
                                MailboxThreadButton(message: message, store: store)
                                    .controlSize(.small)
                            }
                        }
                    }
                    row("Sent") { Text(MailboxFormat.full(message.createdAt)) }
                    if let delivered = message.deliveredAt {
                        row("Delivered") { Text(MailboxFormat.full(delivered)) }
                    }
                    if let read = message.readAt {
                        row("Read") { Text(MailboxFormat.full(read)) }
                    }
                }
                .font(.callout)
                .textSelection(.enabled)

                Text(message.body)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(look.fieldBackground))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(look.sidebar)
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(look.secondary)
                .gridColumnAlignment(.trailing)
            content()
        }
    }
}

enum MailboxFormat {
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d HH:mm:ss"
        return formatter
    }()

    private static func date(_ seconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    static func time(_ seconds: Int64) -> String {
        timeFormatter.string(from: date(seconds))
    }

    static func full(_ seconds: Int64) -> String {
        date(seconds).formatted(date: .abbreviated, time: .standard)
    }

    static func relative(_ seconds: Int64, now: Date = Date()) -> String {
        let age = max(0, Int(now.timeIntervalSince(date(seconds))))
        if age < 5 { return "now" }
        if age < 60 { return "\(age)s ago" }
        if age < 3600 { return "\(age / 60)m ago" }
        return "\(age / 3600)h ago"
    }

    /// The peer's title for a direct message, the channel for a board post.
    static func recipient(_ message: MailboxMessage, peer: Peer?) -> String {
        if let channel = message.channel { return channel }
        if let peer { return peer.title }
        guard let to = message.toTabId else { return "–" }
        return "\(to.prefix(8)) (gone)"
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ⏎ ")
    }
}

@MainActor
final class MailboxWindowController: NSWindowController, NSWindowDelegate {
    private let store: MailboxViewerStore

    init(bridge: MailboxBridge) {
        store = MailboxViewerStore(bridge: bridge)
        let content = NSHostingController(rootView: MailboxView(store: store).lookWindowStyle())
        content.sizingOptions = []
        let window = NSWindow(contentViewController: content)
        window.title = "Agent Mailbox"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1080, height: 720))
        window.setFrameAutosaveName("agentz.mailbox")
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    func show() {
        store.start()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_: Notification) {
        store.stop()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }
}
