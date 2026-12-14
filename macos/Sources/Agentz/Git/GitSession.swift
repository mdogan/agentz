import AgentzCore
import AppKit
import SwiftUI

/// A tab that shows a repository's git client: GitFork's whole window, in a
/// pane like a terminal. There is one per worktree. It reads the repository
/// again when files change, but only while it is in a pane and the window
/// can be seen.
@MainActor
final class GitSession: PaneContent {
    let root: URL
    let store = RepositoryStore()
    let barInsets = GitBarInsets()
    /// Takes no clicks meant for the terminals while hidden.
    private let host: PaneHostingView<GitSessionView>
    private(set) var isRunning = true
    private var visible = false
    private var windowVisible = true

    init(root: URL) {
        self.root = root
        host = PaneHostingView(rootView: GitSessionView(store: store, look: Look.shared, barInsets: barInsets))
        // Read once now; watch only while shown.
        store.setMonitoringActive(false)
        store.openRepository(root)
    }


    /// The branch it is on, for the session list.
    var title: String {
        switch BranchDisplay(store.branch) {
        case let .branch(name): name.isEmpty ? "Git" : name
        case let .detached(hash): "Detached at \(hash)"
        }
    }

    /// Where the repository stands, for the session list. It is as of the
    /// last read, as `title` is: a tab reads only while it shows.
    var status: GitRowStatus {
        let conflicts = store.changes.filter(\.isConflicted).count
        return GitRowStatus(
            ahead: store.ahead,
            behind: store.behind,
            changes: store.changes.count - conflicts,
            conflicts: conflicts
        )
    }

    var paneView: NSView { host }

    var isFocused: Bool {
        (host.window?.firstResponder as? NSView)?.isDescendant(of: host) == true
    }

    func focus() {
        host.window?.makeFirstResponder(host)
    }

    func setVisible(_ visible: Bool) {
        host.isHidden = !visible
        self.visible = visible
        updateMonitoring()
    }

    func setWindowVisible(_ visible: Bool) {
        windowVisible = visible
        updateMonitoring()
    }

    func close() {
        isRunning = false
        updateMonitoring()
    }

    private func updateMonitoring() {
        store.setMonitoringActive(isRunning && visible && windowVisible)
    }
}

/// Space for controls that overlap this Git tab in the main window.
@Observable
final class GitBarInsets {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
}

extension EnvironmentValues {
    @Entry var compactGitDetail: Binding<Bool>?
}

/// A repository's git in a pane: a bar with where HEAD is, the tabs and
/// the repository's actions; under it the changes or the history on the
/// left, and the picked file or commit on the right. The history has the
/// branches next to it, since picking one of them narrows its commits.
struct GitSessionView: View {
    @ObservedObject var store: RepositoryStore
    let look: Look
    let barInsets: GitBarInsets
    @State private var showingStashSheet = false
    @State private var stashScope = StashScope.all
    @AppStorage("gitReferencesShown") private var referencesShown = true
    @AppStorage("gitReferencesWidth") private var referencesWidth = 220.0
    @AppStorage("gitListWidth") private var listWidth = 360.0
    @State private var paneWidth = CGFloat.infinity
    private var compact: Bool { paneWidth < listWidth + 321 }

    /// The branches need room next to the list and the least of the detail.
    private var referencesFit: Bool {
        paneWidth >= referencesWidth + listWidth + 320
    }

    private var showsReferences: Bool {
        store.selectedSection == .history && referencesShown && referencesFit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GitSessionBar(compact: compact, insets: barInsets)
            Rectangle().fill(look.divider).frame(height: 1)
            GitOperationBar()
            // Not a split view: it shares out new room between its columns,
            // so the list would change width when the branches come and go.
            HStack(spacing: 0) {
                if showsReferences {
                    GitSidebarView()
                        .frame(width: referencesWidth)
                        .background(look.sidebar)
                    ColumnResizer(width: $referencesWidth, range: 160...400)
                        .zIndex(1)
                }
                Group {
                    switch store.selectedSection {
                    case .history:
                        HistoryView(canShowReferences: referencesFit)
                    case .changes:
                        GitChangesView(showingStashSheet: $showingStashSheet, stashScope: $stashScope)
                    }
                }
                .environment(\.compactGitDetail, compact ? $store.compactDetailShown : nil)
                .frame(width: compact ? nil : listWidth)
                .frame(maxWidth: compact ? .infinity : nil)
                .background(look.sidebar)
                .accessibilityHidden(compact && store.compactDetailShown)
                .allowsHitTesting(!compact || !store.compactDetailShown)
                if !compact {
                    ColumnResizer(width: $listWidth, range: 300...600).zIndex(1)
                    DetailView().frame(minWidth: 320, maxWidth: .infinity)
                }
            }
            .overlay {
                if compact && store.compactDetailShown {
                    VStack(alignment: .leading, spacing: 0) {
                        Button { store.compactDetailShown = false } label: {
                            Label(store.selectedSection == .changes ? "Back to Changes" : "Back to History", systemImage: "chevron.left")
                        }
                        .padding(6)
                        Divider()
                        DetailView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .background(look.background)
                }
            }
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    if let label = store.operationLabel {
                        GitOperationToast(label: label, look: look)
                            .frame(maxWidth: 460)
                            .padding(.top, 14)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 24)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .clipped()
                .allowsHitTesting(false)
            }
            .animation(.snappy, value: store.operationLabel)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { paneWidth = $0 }
        .font(.system(size: 12))
        .foregroundStyle(look.text)
        .background(look.background)
        .tint(look.accent)
        .environmentObject(store)
        .modifier(GitDialogs(store: store, showingStashSheet: $showingStashSheet, stashScope: stashScope))
    }
}

/// The line at the end of a column. Drag it to change the column's width,
/// which stays whichever columns show.
private struct ColumnResizer: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    @State private var widthAtStart: Double?

    var body: some View {
        Rectangle()
            .fill(Look.shared.divider)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = widthAtStart ?? width
                                widthAtStart = start
                                width = min(max(start + drag.translation.width, range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in widthAtStart = nil }
                    )
            }
    }
}

/// The bar on top of a git tab: the worktree, where HEAD is, the tabs, the
/// repository's actions and the repository.
private struct GitSessionBar: View {
    let compact: Bool
    let insets: GitBarInsets
    @EnvironmentObject private var store: RepositoryStore

    var body: some View {
        HStack(spacing: 2) {
            WorktreeSwitcher().padding(.trailing, 4)
            Button {
                store.showBranchPicker()
            } label: {
                BranchToolbarBadge(branch: store.branch, ahead: store.ahead, behind: store.behind)
            }
            .buttonStyle(GitForkHoverButtonStyle(.toolbarAction))
            .help("Switch to another branch (⌘B)")
            .padding(.trailing, 10)
            GitTabButton(title: "Changes", count: store.changes.count, isSelected: store.selectedSection == .changes,
                         help: "The staged and unstaged changes (⌘P)") {
                if store.selectedSection != .changes {
                    store.selectChanges()
                }
            }
            GitTabButton(title: "History", count: nil, isSelected: store.selectedSection == .history,
                         help: "The commits, and the branches, remotes, tags, stashes and worktrees") {
                store.showHistory()
            }
            Spacer(minLength: 12)
            if compact {
                Menu {
                    Group {
                        Button("Fetch", action: store.fetch)
                        Button("Pull", action: store.pull)
                        Button("Push…", action: store.requestPushConfirmation)
                        Button("New Branch…") { store.showNewBranchSheet() }
                        Button("Refresh", action: store.refresh)
                    }.disabled(store.isLoading)
                    Divider()
                    Button("Git Command Log", action: showLog)
                    Button(EditorSettings.shared.editor.openTitle, action: store.openInEditor)
                    Button("Show in Finder", action: store.openInFinder)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden)
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Repository actions")
            } else {
                toolbarActions
                repository.padding(.leading, 8)
            }
        }
        // Room for the window's buttons, which lie over the bar's ends.
        .padding(.leading, 6 + insets.leading)
        .padding(.trailing, 10 + insets.trailing)
        .frame(height: PaneViewController.headerHeight)
    }

    private func showLog() {
        GitCommandLog.shared.requestFocus(on: store.repositoryURL)
        GitWindows.openCommandLog()
    }

    @ViewBuilder
    private var toolbarActions: some View {
        ToolbarIconButton("Fetch", systemImage: "arrow.down.circle", help: "Fetch all remotes") {
            store.fetch()
        }
        .disabled(store.isLoading)
        ToolbarIconButton("Pull", systemImage: "arrow.down.to.line", help: "Pull with fast-forward only") {
            store.pull()
        }
        .disabled(store.isLoading)
        ToolbarIconButton("Push", systemImage: "arrow.up.to.line", help: "Push the current branch") {
            store.requestPushConfirmation()
        }
        .disabled(store.isLoading)
        ToolbarSeparator()
        ToolbarIconButton(
            "New Branch", systemImage: "arrow.triangle.branch", badge: "plus.circle.fill",
            help: "Create a branch at HEAD"
        ) {
            store.showNewBranchSheet()
        }
        .disabled(store.isLoading)
        ToolbarIconButton("Refresh", systemImage: "arrow.clockwise", help: "Read the repository again (⌘R)") {
            store.refresh()
        }
        .disabled(store.isLoading)
        ToolbarSeparator()
        ToolbarIconButton("Git Command Log", systemImage: "terminal", help: "The git commands run here, and how each went (⇧⌘L)") {
            showLog()
        }
        let editor = EditorSettings.shared.editor
        ToolbarIconButton(editor.openTitle, systemImage: "chevron.left.forwardslash.chevron.right", help: editor.openRepositoryHelp) {
            store.openInEditor()
        }
        ToolbarIconButton("Show in Finder", systemImage: "folder", help: "Show the repository in Finder") {
            store.openInFinder()
        }
    }

    /// The repository. The worktree shows in the switcher on the left.
    private var repository: some View {
        Text(store.repositoryName)
            .font(.system(size: 11))
            .foregroundStyle(Look.shared.secondary)
            .lineLimit(1)
            .help(store.repositoryURL.map { tilde($0.path) } ?? "")
    }
}

/// The worktree a git tab shows, with a menu of the repository's
/// worktrees. Picking one shows its git tab: there is one per worktree.
/// The menu also makes a new worktree, and shows its git tab.
private struct WorktreeSwitcher: View {
    @EnvironmentObject private var store: RepositoryStore
    /// The repository's worktrees, as the core lists them, while the New
    /// Worktree sheet shows.
    @State private var newWorktree: NewWorktreeRequest?

    private struct NewWorktreeRequest: Identifiable {
        let id = UUID()
        let root: String
        let worktrees: [Worktree]
    }

    private var name: String {
        store.worktrees.first(where: \.isCurrent)?.displayName
            ?? store.repositoryURL.map { baseName($0.path) } ?? "Worktree"
    }

    var body: some View {
        let look = Look.shared
        PopUpButton(look: look, help: "Switch to another worktree of \(store.repositoryName)", menu: menu) {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.stack")
                    .font(.system(size: 11))
                    .foregroundStyle(look.secondary)
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(look.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160)
            }
        }
        .fixedSize()
        .accessibilityLabel("Worktree")
        .accessibilityValue(name)
        .sheet(item: $newWorktree) { request in
            NewWorktreeView(
                worktrees: request.worktrees,
                current: worktree(containing: request.root, in: request.worktrees),
                created: { [store] made in
                    store.worktreeMade?(made)
                    store.refresh()
                    store.startSession?(.git, URL(fileURLWithPath: made.path, isDirectory: true))
                },
                switchTo: { [store] wt in
                    store.startSession?(.git, URL(fileURLWithPath: wt.path, isDirectory: true))
                },
                close: { newWorktree = nil }
            )
            .lookWindowStyle()
        }
    }

    /// Lists the worktrees the way the New Worktree sheet needs them, then
    /// shows it.
    private func askForNewWorktree() {
        guard let root = store.repositoryURL?.path else { return }
        Task {
            let worktrees = await Task.detached { listWorktrees(root) }.value
            guard !worktrees.isEmpty else { return }
            newWorktree = NewWorktreeRequest(root: root, worktrees: worktrees)
        }
    }

    /// The worktrees, the main one first as git lists them. A stale one has
    /// no folder, so it can't be picked.
    private func menu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: "Worktrees"))
        for worktree in store.worktrees where !worktree.isBare {
            let detail = worktree.isPrunable
                ? "folder is gone"
                : worktree.branchName ?? (worktree.isDetached ? "detached" : nil)
            let item = MenuAction(worktree.displayName, detail: detail) { [store] in
                guard !worktree.isCurrent else { return }
                store.startSession?(.git, URL(fileURLWithPath: worktree.path, isDirectory: true))
            }
            item.state = worktree.isCurrent ? .on : .off
            item.isEnabled = !worktree.isPrunable
            item.toolTip = tilde(worktree.path)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(MenuAction("New Worktree…", askForNewWorktree))
        return menu
    }
}

/// A tab in the git tab's bar: what its left column shows.
private struct GitTabButton: View {
    let title: String
    let count: Int?
    let isSelected: Bool
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let look = Look.shared
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .foregroundStyle(isSelected ? look.text : look.secondary)
                if let count, count > 0 {
                    Text("\(count)")
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? look.secondary : look.faint)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                isSelected ? look.selection : hovered ? look.hover : .clear,
                in: RoundedRectangle(cornerRadius: 5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Floating toast shown near the top of the git pane while a git command runs.
private struct GitOperationToast: View {
    let label: String
    let look: Look

    private var surface: Color {
        look.isDark
            ? Color(look.colors.background.mixed(with: look.colors.foreground, 0.12))
            : look.background
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(label)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(look.text)
                .lineLimit(2)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background {
            ZStack {
                shape.fill(surface)
                shape.fill(look.accent.opacity(look.isDark ? 0.14 : 0.10))
            }
        }
        .overlay {
            shape.strokeBorder(look.accent.opacity(look.isDark ? 0.6 : 0.5), lineWidth: 1.5)
        }
        .shadow(color: .black.opacity(look.isDark ? 0.45 : 0.18), radius: 14, y: 6)
    }
}

/// The sheets and alerts the git tab uses.
struct GitDialogs: ViewModifier {
    @ObservedObject var store: RepositoryStore
    @Binding var showingStashSheet: Bool
    let stashScope: StashScope

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $store.isShowingNewBranchSheet) {
                BranchSheet(
                    start: store.newBranchStart,
                    checksOut: store.newBranchChecksOut,
                    isPresented: $store.isShowingNewBranchSheet
                )
                .environmentObject(store)
                .lookWindowStyle()
            }
            .sheet(item: $store.rebasePlan) { plan in
                RebaseSheet(plan: plan) { store.rebasePlan = nil }
                    .environmentObject(store)
                    .lookWindowStyle()
            }
            .sheet(item: $store.rewordRequest) { request in
                RewordSheet(request: request) { store.rewordRequest = nil }
                    .environmentObject(store)
                    .lookWindowStyle()
            }
            .sheet(isPresented: $showingStashSheet) {
                StashSheet(isPresented: $showingStashSheet, scope: stashScope)
                    .environmentObject(store)
                    .lookWindowStyle()
            }
            .sheet(isPresented: $store.isShowingBranchPicker) {
                BranchPickerSheet()
                    .environmentObject(store)
                    .lookWindowStyle()
            }
            .sheet(isPresented: $store.isShowingPathHistoryPicker) {
                PathHistoryPickerSheet()
                    .environmentObject(store)
                    .lookWindowStyle()
            }
            .sheet(isPresented: $store.isShowingCommitHashPicker) {
                CommitHashPickerSheet()
                    .environmentObject(store)
                    .lookWindowStyle()
            }
            .alert(
                "Switch to \(store.pendingCheckout?.destination ?? "the Branch")?",
                isPresented: Binding(
                    get: { store.pendingCheckout != nil },
                    set: { if !$0 { store.cancelCheckout() } }
                )
            ) {
                Button("Cancel", role: .cancel) { store.cancelCheckout() }
                switch store.pendingCheckout?.reason {
                case .agentsWorking:
                    Button("Switch Anyway", role: .destructive) { store.checkoutDespiteAgents() }
                case .overwrites:
                    Button("Stash and Switch") { store.stashAndCheckout() }
                case nil:
                    EmptyView()
                }
            } message: {
                Text(checkoutMessage)
            }
            .alert(
                store.confirmation?.title ?? "",
                isPresented: Binding(
                    get: { store.confirmation != nil },
                    set: { if !$0 { store.confirmation = nil } }
                ),
                presenting: store.confirmation
            ) { confirmation in
                Button("Cancel", role: .cancel) {}
                Button(confirmation.actionTitle, role: confirmation.isDestructive ? .destructive : nil) {
                    confirmation.action()
                }
            } message: { confirmation in
                Text(confirmation.message)
            }
            .alert("Push \(store.pendingPushPlan?.branchName ?? store.branch)?", isPresented: $store.isConfirmingPush) {
                Button("Cancel", role: .cancel) { store.cancelPushConfirmation() }
                Button("Push") { store.push() }
            } message: {
                Text(pushMessage)
            }
            .alert(
                "Git",
                isPresented: Binding(
                    get: { store.errorMessage != nil },
                    set: { if !$0 { store.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { store.errorMessage = nil }
            } message: {
                Text(store.errorMessage ?? "")
            }
    }

    private var checkoutMessage: String {
        switch store.pendingCheckout?.reason {
        case let .agentsWorking(agents):
            let who = agents.count == 1
                ? "\(agents[0]) is working in this worktree."
                : "\(agents.formatted(.list(type: .and))) are working in this worktree."
            return "\(who)\n\nSwitching changes the files during that work. Agents aren't told, "
                + "so they may go on as if nothing changed, and their work may end up on the wrong branch."
        case let .overwrites(files):
            return overwriteMessage(files)
        case nil:
            return ""
        }
    }

    private func overwriteMessage(_ files: [String]) -> String {
        var names = files.prefix(3).map { ($0 as NSString).lastPathComponent }
        if files.count > names.count { names.append("\(files.count - names.count) more") }
        return "Switching would overwrite your changes to \(names.formatted(.list(type: .and))).\n\n"
            + "Stash and Switch puts all your changes away first, untracked files too. "
            + "To get them back, apply the stash under Stashes in the git tab's History."
    }

    private var pushMessage: String {
        guard let plan = store.pendingPushPlan else {
            return "No safe place to push to was found."
        }
        let summary: String
        if let ahead = plan.ahead, ahead > 0 {
            summary = "\(ahead) \(ahead == 1 ? "commit" : "commits") from \(plan.branchName)"
        } else {
            summary = plan.branchName
        }
        let upstream = plan.target.establishesUpstream ? " and set it as the upstream branch" : ""
        return "This will push \(summary) to \(plan.target.displayName)\(upstream)."
    }
}
