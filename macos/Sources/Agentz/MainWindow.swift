import AgentzCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The window: sessions on the left, and the shown terminal or git tab
/// next to them.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    let workspace: Workspace
    let look: Look
    let sidebarFocus: SidebarFocus
    private let actions: SidebarActions
    private var sessionWindows: [UUID: SessionWindowController] = [:]
    private let pane: PaneViewController
    private let split = NSSplitViewController()
    private let sidebar: NSHostingController<SidebarView>
    private let sidebarItem: NSSplitViewItem
    /// The list over the terminal, in auto-hide mode.
    let overlay = SidebarOverlay()
    /// The window's buttons, at the right end of the top right pane's
    /// header. Their width changes with the number of sessions that want
    /// the user, which they show.
    private var windowButtonsWaiting = 0
    /// The list is out of the split, and shows over the terminal when
    /// wanted.
    private(set) var autoHide = false

    init(workspace: Workspace, look: Look, actions: SidebarActions, autoHide: Bool) {
        self.workspace = workspace
        self.look = look
        self.actions = actions
        let focus = SidebarFocus()
        sidebarFocus = focus
        pane = PaneViewController(workspace: workspace, look: look, editNote: actions.editNote)
        sidebar = NSHostingController(rootView: SidebarView(workspace: workspace, look: look, focus: focus, actions: actions))
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 700, height: 400)
        window.tabbingMode = .disallowed
        // The terminal's background shows through, like Ghostty's
        // transparent title bar.
        window.titlebarAppearsTransparent = true
        // The pane header says what is shown. The title is still set, for
        // the Window menu and Mission Control.
        window.titleVisibility = .hidden
        // No title bar shows: the pane headers take its place, up to the
        // window's top edge. The close, minimize and zoom buttons stay, over
        // the list.
        window.titlebarSeparatorStyle = .none
        super.init(window: window)

        sidebarItem.minimumThickness = Self.listWidths.lowerBound
        sidebarItem.maximumThickness = Self.listWidths.upperBound
        sidebarItem.canCollapse = true
        if autoHide {
            self.autoHide = true
            moveListToOverlay()
        } else {
            split.addSplitViewItem(sidebarItem)
        }
        split.addSplitViewItem(NSSplitViewItem(viewController: pane))
        if !autoHide { split.splitView.autosaveName = Self.splitName }
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1200, height: 760))
        window.center()
        window.setFrameAutosaveName("agentz.main")
        window.delegate = self

        // The split buttons, at the right end of the top right pane's header.
        let buttons = NSHostingView(rootView: SplitButtons(workspace: workspace, look: look))
        buttons.safeAreaRegions = []
        pane.windowButtons = buttons

        workspace.onLayout = { [weak self] in self?.layout() }
        workspace.onTick = { [weak self] in self?.updateTitle() }
        workspace.focusTerminal = { [weak self] in self?.focusTerminal() }
        workspace.activateDetachedWindow = { [weak self] tab in self?.activateWindow(for: tab) }
        workspace.isUserPresent = { [weak window] in
            NSApp.isActive && (window?.isKeyWindow == true || NSApp.keyWindow?.windowController is SessionWindowController)
                && userIdleTime() < Workspace.awayAfter
        }
        overlay.onHide = { [weak self] hadFocus in
            if hadFocus { self?.leaveList() }
        }
        // Dragging a session out of the list, to drop it on a pane.
        pane.onSessionDrag = { [weak self] in self?.overlay.hide() }
        layout()
        restyle()
    }

    /// Follows the terminal colors, which change with the system appearance.
    private func restyle() {
        withObservationTracking { [weak self] in
            if let self, let window {
                look.style(window)
                for controller in sessionWindows.values {
                    if let sessionWindow = controller.window { look.style(sessionWindow) }
                }
                overlay.panel.lineColor = NSColor(look.divider)
            }
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.restyle() }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    private func activateWindow(for id: UUID) {
        overlay.hide()
        sessionWindows[id]?.activate()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let key = workspace.selection, workspace.isDetached(key) {
            workspace.selection = workspace.currentTab.map { $0.linked ?? $0.key }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        let visible = window?.occlusionState.contains(.visible) == true
        for tab in workspace.tabs where workspace.sessionWindow(for: tab.key) == nil {
            tab.git?.setWindowVisible(visible)
        }
    }

    private func layout() {
        let dismissed = sessionWindows.filter { workspace.sessionWindows[$0.key] == nil }
        if !dismissed.isEmpty, workspace.sessionWindows.isEmpty, !workspace.tabs.isEmpty, window?.isVisible == false {
            window?.makeKeyAndOrderFront(nil)
        }
        for (id, controller) in dismissed {
            sessionWindows.removeValue(forKey: id)
            controller.dismiss()
        }
        pane.sync()
        for id in workspace.sessionWindows.keys {
            if sessionWindows[id] == nil, workspace.tab(in: id) != nil, let window {
                sessionWindows[id] = SessionWindowController(
                    id: id, workspace: workspace, look: look, mainWindowSize: window.frame.size, actions: actions
                )
            }
            sessionWindows[id]?.sync()
        }
        updateTitle()
    }

    private func updateTitle(_ window: NSWindow?, for tab: Tab?) {
        guard let window else { return }
        let title: String, subtitle: String
        if let r = tab {
            // A shell running an agent shows that agent's session.
            let row = workspace.rows.first { r.shows($0.key) }
            title = row?.title ?? r.title
            subtitle = "\((row?.key ?? r.key).agent.name) · \(tilde(row?.cwd ?? r.cwd))"
        } else {
            title = "Agentz"
            subtitle = tilde(workspace.projectDir)
        }
        if window.title != title { window.title = title }
        if window.subtitle != subtitle { window.subtitle = subtitle }
    }

    private func updateTitle() {
        updateTitle(window, for: workspace.currentTab)
        for (id, controller) in sessionWindows { updateTitle(controller.window, for: workspace.tab(in: id)) }
        // Sessions that finished, ask something or quit while the user was
        // away, also those the list's filters hide.
        let waiting = workspace.attentionKeys.count
        let badge = waiting > 0 ? String(waiting) : nil
        if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }
        if waiting != windowButtonsWaiting {
            windowButtonsWaiting = waiting
            // SwiftUI redraws the buttons on the next pass; measure after it.
            DispatchQueue.main.async { [weak pane] in pane?.layoutPanes() }
        }
    }

    func focusTerminal() {
        if window?.isKeyWindow == false { window?.makeKeyAndOrderFront(nil) }
        pane.sync()
        if let tab = workspace.currentTab {
            // A list shown from the keyboard is done with.
            if overlay.held { overlay.hide() }
            tab.content.focus()
        } else {
            // An empty pane: the list picks what it shows.
            focusSidebar(.list)
        }
    }

    /// The shown session's find bar, with the keyboard.
    func showFind() {
        guard let tab = workspace.currentTab else { return }
        // A list shown from the keyboard is done with.
        if overlay.held { overlay.hide() }
        tab.terminal?.showFind()
    }

    /// Shows `content` in a sheet over the window, in the theme's colors. It
    /// gets a function that closes the sheet.
    func showSheet<Content: View>(in parentWindow: NSWindow? = nil, _ content: (_ close: @escaping () -> Void) -> Content) {
        guard let parent = (parentWindow ?? window)?.contentViewController else { return }
        weak var sheet: NSViewController?
        let host = NSHostingController(rootView: content { sheet?.dismiss(nil) }.lookWindowStyle())
        host.sizingOptions = .preferredContentSize
        sheet = host
        parent.presentAsSheet(host)
    }

    func focusSidebar(_ target: SidebarFocus.Target) {
        window?.makeKeyAndOrderFront(nil)
        if autoHide {
            overlay.show(held: true)
        } else if sidebarItem.isCollapsed {
            split.toggleSidebar(nil)
        }
        sidebarFocus.request(target)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        if !autoHide {
            split.toggleSidebar(sender)
        } else if overlay.isShown {
            overlay.hide()
        } else {
            overlay.show(held: true)
        }
    }

    /// The split buttons, for the smoke test.
    var windowButtons: NSView? { pane.windowButtons }

    // MARK: - Auto-hide

    private static let listWidths: ClosedRange<CGFloat> = 220 ... 520
    /// Where the split keeps the list's width.
    private static let splitName = "agentz.split"
    private static let listWidthKey = "sessionListWidth"

    /// The list's width over the terminal: the width it had in the split.
    private var listWidth: CGFloat {
        get {
            let width = UserDefaults.standard.double(forKey: Self.listWidthKey)
            return width > 0 ? min(max(width, Self.listWidths.lowerBound), Self.listWidths.upperBound) : 260
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: Self.listWidthKey) }
    }

    /// With `on`, the list leaves the split, the terminal takes the whole
    /// window, and the list slides in over it when wanted. Off, the list
    /// is back in the split, shown.
    func setAutoHide(_ on: Bool) {
        guard on != autoHide else { return }
        autoHide = on
        if on {
            let hadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: sidebar.view) == true
            if !sidebarItem.isCollapsed, sidebar.view.frame.width > 0 { listWidth = sidebar.view.frame.width }
            // The split saves its layout as it changes. Without the list,
            // that would lose the list's width.
            split.splitView.autosaveName = nil
            split.removeSplitViewItem(sidebarItem)
            moveListToOverlay()
            if hadFocus { leaveList() }
        } else {
            let hadFocus = overlay.hasFocus
            overlay.detach()
            sidebar.removeFromParent()
            split.insertSplitViewItem(sidebarItem, at: 0)
            sidebarItem.isCollapsed = false
            split.splitView.layoutSubtreeIfNeeded()
            split.splitView.setPosition(listWidth, ofDividerAt: 0)
            split.splitView.autosaveName = Self.splitName
            if hadFocus { sidebarFocus.request(.list) }
        }
    }

    private func moveListToOverlay() {
        sidebar.removeFromParent()
        pane.addChild(sidebar)
        overlay.attach(sidebar.view, width: listWidth, to: pane.view)
    }

    /// The list hid with the keyboard focus in it: the focus goes to the
    /// terminal, or nowhere on an empty pane, whose Resume button then
    /// takes Return.
    private func leaveList() {
        if let tab = workspace.currentTab {
            tab.content.focus()
        } else {
            window?.makeFirstResponder(nil)
        }
    }
}

/// How long ago the keyboard, mouse or trackpad was last used, in any app.
private func userIdleTime() -> TimeInterval {
    // kCGAnyInputEventType.
    guard let any = CGEventType(rawValue: ~0) else { return 0 }
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
}

/// The window's buttons, in the top right pane's header. The split buttons
/// each do what their View menu item does: split the focused pane that
/// way.
struct SplitButtons: View {
    let workspace: Workspace
    let look: Look
    var windowID: UUID? = nil

    var body: some View {
        HStack(spacing: PaneViewController.buttonGap) {
            if let windowID, !workspace.showsGit(in: windowID) {
                WindowDragHandle(workspace: workspace, windowID: windowID)
                    .foregroundStyle(look.secondary)
            }
            if windowID == nil, !workspace.attentionKeys.isEmpty {
                AttentionButton(workspace: workspace, look: look)
                    .padding(.trailing, 6)
            }
            SplitButton(workspace: workspace, look: look, windowID: windowID, direction: .right)
            SplitButton(workspace: workspace, look: look, windowID: windowID, direction: .down)
        }
        .padding(.trailing, PaneViewController.buttonsInset)
        .frame(maxHeight: .infinity)
    }
}

/// How many sessions want the user. A click shows them all. With the
/// window's buttons, so it shows while the list is hidden too.
private struct AttentionButton: View {
    let workspace: Workspace
    let look: Look
    @State private var hovered = false

    var body: some View {
        let count = workspace.attentionKeys.count
        AttentionListButton(workspace: workspace) {
            HStack(spacing: 4) {
                Image(systemName: "bell.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text(count == 1 ? "1 needs you" : "\(count) need you")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(look.background)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(look.accent.opacity(hovered ? 0.85 : 1), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct SplitButton: View {
    let workspace: Workspace
    let look: Look
    let windowID: UUID?
    let direction: SplitDirection
    @State private var hovered = false

    private var title: String { direction == .right ? "Split Right" : "Split Down" }
    private var keys: String { direction == .right ? "⌘D" : "⇧⌘D" }
    private var icon: String { direction == .right ? "rectangle.split.2x1" : "rectangle.split.1x2" }

    var body: some View {
        // The pane's size is not watched; one too small for two says so.
        let enabled = !workspace.showsGit(in: windowID)
        Button { workspace.split(direction, in: windowID) } label: {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(look.secondary)
                .frame(width: PaneViewController.buttonWidth, height: PaneViewController.buttonHeight)
                .background(hovered ? look.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hovered = $0 }
        .help(enabled ? "\(title) (\(keys))" : "A git tab shows on its own")
        .accessibilityLabel(title)
    }
}

struct PaneHeader: View {
    let workspace: Workspace
    let windowID: UUID?
    let chrome: PaneChrome
    let pane: Int
    @State private var otherTree: Worktree?
    @State private var watcher: FolderWatcher?
    @State private var headChanged = 0

    private struct BranchRequest: Equatable {
        let folder: String?
        let change: Int
    }

    var body: some View {
        let layout = workspace.layout(in: windowID)
        let key = layout.keys.indices.contains(pane) ? layout.keys[pane] : nil
        let tab = key.flatMap { key in workspace.tabs.first { $0.key == key } }
        let row = tab.flatMap { workspace.row(for: $0.linked ?? $0.key) }
        let folder = row?.cwd ?? tab?.cwd
        let known = folder.flatMap { worktree(containing: $0, in: workspace.worktrees) }
        let tree = known ?? otherTree
        let branch = tree.map { $0.branch ?? "Detached at " + $0.head.prefix(8) } ?? row?.branch
        // Only a split has a pane to pick, so only then is one marked.
        let focused = layout.isSplit && pane == layout.focused
        // Not a button: the header is where the window is dragged from, as
        // a title bar is. `PaneHeaderView` takes its clicks.
        HStack(spacing: 6) {
            if let key { (tab?.linked ?? key).agent.icon }
            Text(row?.place ?? "Empty pane").fontWeight(.semibold)
            if let branch { Label(branch, systemImage: "arrow.triangle.branch") }
            if let row { Text(row.title).foregroundStyle(Look.shared.secondary) }
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .lineLimit(1)
        // Room for the window's close, minimize and zoom buttons on the
        // left, and for the buttons on the right.
        .padding(.leading, chrome.leading.indices.contains(pane) ? chrome.leading[pane] : 8)
        .padding(.trailing, chrome.trailing.indices.contains(pane) ? chrome.trailing[pane] : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Look.shared.sidebar)
        .overlay(alignment: .bottom) { Rectangle().fill(focused ? Look.shared.accent : Look.shared.divider).frame(height: focused ? 2 : 1) }
        .foregroundStyle(Look.shared.text)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(focused ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { workspace.focusPane(pane, in: windowID) }
        .task(id: BranchRequest(folder: known == nil ? folder : nil, change: headChanged)) {
            watcher = nil
            guard known == nil, let folder else { otherTree = nil; return }
            let tree = await Task.detached(priority: .utility) {
                worktree(containing: folder, in: listWorktrees(folder))
            }.value
            guard !Task.isCancelled else { return }
            otherTree = tree
            if let tree {
                let git = GitClient.gitDirectory(at: URL(fileURLWithPath: tree.path)).resolvingSymlinksInPath().path
                watcher = FolderWatcher([git], ignoring: [git + "/logs", git + "/objects"], fileEvents: true) { paths in
                    if paths == nil || paths?.contains(git + "/HEAD") == true { headChanged += 1 }
                }
            }
        }
    }
}

/// What the window's buttons leave of each pane's top: room on the left
/// for the close, minimize and zoom buttons while the pane is under them,
/// and on the right for the pane's own buttons and the window's.
@MainActor
@Observable
final class PaneChrome {
    static let shared = PaneChrome()
    /// The headers' padding, for each pane.
    var leading: [CGFloat] = [8]
    var trailing: [CGFloat] = [8]
    func set(_ value: CGFloat, _ key: ReferenceWritableKeyPath<PaneChrome, [CGFloat]>, _ i: Int) {
        if self[keyPath: key].count <= i {
            self[keyPath: key] += Array(repeating: 8, count: i + 1 - self[keyPath: key].count)
        }
        if self[keyPath: key][i] != value { self[keyPath: key][i] = value }
    }
}

/// A pane's header, which takes the title bar's place: a click picks the
/// pane, a drag moves the window, and a double-click zooms it or does what
/// the user set in System Settings.
final class PaneHeaderView: PaneHostingView<PaneHeader> {
    var onClick: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        onClick?()
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
        } else {
            window.performDrag(with: event)
        }
    }
}

/// Holds the docked terminal views, so hidden ones keep their size and keep
/// running. Only the ones in the panes are visible: one, or several after
/// splitting, with a line between each two parts of a split.
///
/// A split only changes the frames of the docked views. Headers and buttons
/// are made as more panes need them, and hidden while there are fewer.
@MainActor
final class PaneViewController: NSViewController {
    private let workspace: Workspace
    private let look: Look
    private let container = PaneContainer()
    /// The terminal views, under everything else.
    private let terminals = NSView()
    private let editNote: (SessionKey) -> Void
    private let windowID: UUID?
    private let chrome: PaneChrome
    private var layout: PaneLayout { workspace.layout(in: windowID) }
    private var noteButtons: [NSButton] = []
    private var remindButtons: [NSButton] = []
    private var editorButtons: [NSButton] = []
    private var gitButtons: [NSButton] = []
    /// Pop Out Session in the main window, Dock in Main Window in a pop-out.
    private var popOutButtons: [NSButton] = []
    /// One per pane, shown while the pane has no terminal.
    private var placeholders: [PaneHostingView<EmptyPaneView>] = []
    private var headers: [PaneHeaderView] = []
    /// The model pickers, in the middle of the headers.
    private var pickers: [ModelPickerView] = []
    /// Fade the panes the user does not work in, as Ghostty does.
    private var fades: [FadeView] = []
    /// One per split, parent first.
    private var dividers: [PaneDivider] = []
    /// The window's buttons: the split buttons and the Changes button, in
    /// the header of the pane at the top right, or in a git tab's bar.
    var windowButtons: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            _ = view
            if let windowButtons { container.addSubview(windowButtons, positioned: .below, relativeTo: dividers.first ?? container.highlight) }
            layoutPanes()
        }
    }

    /// The line between the pane's Note, Editor and Git buttons and the
    /// window's. Views of each pane go below or above it, so they stack in
    /// the right order however late they are made.
    private let buttonsLine = NSView()
    /// The split whose line is dragged, and where to. The split takes it
    /// when the drag ends.
    private var dragged: (path: [Int], ratio: CGFloat)?
    /// A session from the list is dragged over the pane area.
    var onSessionDrag: (() -> Void)?
    private var fadeColor = NSColor.clear
    private var dividerColor = NSColor.separatorColor
    private var dividerThickColor = NSColor.separatorColor

    init(workspace: Workspace, look: Look, windowID: UUID? = nil, editNote: @escaping (SessionKey) -> Void) {
        self.workspace = workspace
        self.look = look
        self.editNote = editNote
        self.windowID = windowID
        chrome = windowID == nil ? .shared : PaneChrome()
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        root.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            // Up to the window's top edge: there is no title bar.
            container.topAnchor.constraint(equalTo: root.topAnchor),
        ])
        terminals.frame = container.bounds
        terminals.autoresizingMask = [.width, .height]
        container.addSubview(terminals)
        buttonsLine.wantsLayer = true
        buttonsLine.isHidden = true
        container.addSubview(buttonsLine)
        container.addSubview(container.highlight)
        container.target = { [weak self] drag, point in self?.dropTarget(drag, at: point)?.frame }
        container.drop = { [weak self] drag, point in self?.drop(drag, at: point) }
        container.entered = { [weak self] in self?.onSessionDrag?() }
        view = root
        makePaneViews(1)
        restyle()
        watchReminders()
    }

    /// Makes the views of each pane, up to `count` panes. From bottom to
    /// top: terminals, placeholders, fades, headers, pickers, the line,
    /// buttons, the window's buttons, dividers, the drop highlight.
    private func makePaneViews(_ count: Int) {
        while headers.count < count {
            let i = headers.count
            let placeholder = PaneHostingView(rootView: EmptyPaneView(workspace: workspace, look: look, pane: i, windowID: windowID))
            container.addSubview(placeholder, positioned: .above, relativeTo: terminals)
            placeholders.append(placeholder)
            let fade = FadeView()
            fade.color = fadeColor
            container.addSubview(fade, positioned: .below, relativeTo: headers.first ?? buttonsLine)
            fades.append(fade)
            let header = PaneHeaderView(rootView: PaneHeader(workspace: workspace, windowID: windowID, chrome: chrome, pane: i))
            header.onClick = { [weak workspace, windowID] in workspace?.focusPane(i, in: windowID) }
            container.addSubview(header, positioned: .below, relativeTo: pickers.first ?? buttonsLine)
            headers.append(header)
            // Not during a layout pass, which may have asked for the size.
            let picker = ModelPickerView(rootView: ModelPicker(workspace: workspace, pane: i, windowID: windowID) { [weak self] _ in
                DispatchQueue.main.async { self?.layoutPanes() }
            })
            container.addSubview(picker, positioned: .below, relativeTo: buttonsLine)
            pickers.append(picker)
            for (name, symbol, label, action) in [
                ("remind", "alarm", "Remind Me", #selector(openRemind(_:))),
                ("note", "square.and.pencil", "Add Note", #selector(openNote(_:))),
                ("editor", "chevron.left.forwardslash.chevron.right", EditorSettings.shared.editor.openTitle, #selector(openEditor(_:))),
                ("git", "arrow.triangle.branch", "Open Git", #selector(openGit(_:))),
                ("popout", "arrow.up.right.square", "Pop Out Session", #selector(togglePopOut(_:))),
            ] {
                let button = NSButton()
                button.tag = i
                button.identifier = NSUserInterfaceItemIdentifier("session-\(name)-\(i)")
                button.title = ""
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                button.imagePosition = .imageOnly
                button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
                button.isBordered = false
                button.setButtonType(.momentaryChange)
                button.wantsLayer = true
                button.layer?.cornerRadius = 5
                button.toolTip = label
                button.setAccessibilityLabel(label)
                button.contentTintColor = NSColor(look.secondary)
                button.target = self
                button.action = action
                button.isHidden = true
                container.addSubview(button, positioned: .above, relativeTo: buttonsLine)
                switch name {
                case "remind": remindButtons.append(button)
                case "note": noteButtons.append(button)
                case "editor": editorButtons.append(button)
                case "popout": popOutButtons.append(button)
                default: gitButtons.append(button)
                }
            }
        }
    }

    /// Makes a divider for each split, up to `count` of them.
    private func makeDividers(_ count: Int) {
        while dividers.count < count {
            let divider = PaneDivider()
            divider.color = dividerColor
            divider.thickColor = dividerThickColor
            divider.onDrag = { [weak self, weak divider] point in
                guard let self, let divider else { return }
                moveDivider(divider, to: point)
            }
            divider.onDragEnd = { [weak self] in
                guard let self, let dragged else { return }
                self.dragged = nil
                workspace.setRatio(dragged.ratio, at: dragged.path, in: windowID)
            }
            divider.onReset = { [weak self, weak divider] in
                guard let self, let divider else { return }
                workspace.setRatio(0.5, at: divider.path, in: windowID)
            }
            container.addSubview(divider, positioned: .below, relativeTo: container.highlight)
            dividers.append(divider)
        }
    }

    /// How much of a pane, from each edge, splits it when a session is
    /// dropped there. The middle puts the session in the pane.
    static let dropEdge: CGFloat = 0.3

    private enum DropPlace {
        /// Shows the session as a click in the list does.
        case open
        /// Into the pane of a split.
        case pane(Int)
        /// Into a new pane, next to the pane.
        case edge(Int, SplitDirection, before: Bool)
    }

    /// Where a session dragged from the list to `point` would go. Near a
    /// pane's edge, into a new pane on that side of it; in its middle, into
    /// the pane. On an empty single pane, there. Nil where it would not
    /// change anything.
    private func dropTarget(_ drag: SessionDrag, at point: NSPoint) -> (frame: NSRect, place: DropPlace)? {
        let key = drag.key
        if let source = drag.windowID {
            guard let windowID, source != windowID, workspace.sessionWindow(for: key) == source else { return nil }
        }
        let layout = self.layout
        let b = container.bounds
        guard b.width > 0, b.height > 0 else { return nil }
        if windowID == nil, !layout.isSplit, layout.current == nil { return (b, .open) }
        let rects = paneRects(layout)
        guard let i = rects.firstIndex(where: { $0.contains(point) }) else { return nil }
        let r = rects[i]
        guard r.width > 0, r.height > 0 else { return nil }
        let fromLeft = (point.x - r.minX) / r.width, fromTop = (r.maxY - point.y) / r.height
        let edges: [(distance: CGFloat, direction: SplitDirection, before: Bool)] = [
            (fromLeft, .right, true), (1 - fromLeft, .right, false), (fromTop, .down, true), (1 - fromTop, .down, false),
        ]
        let edge = edges.min { $0.distance < $1.distance }!
        if edge.distance < Self.dropEdge {
            let incoming = workspace.splitInsertion(for: key, merging: drag.windowID)
            if workspace.hasRoom(toSplit: i, edge.direction, in: windowID, inserting: incoming.node) {
                guard workspace.canOpenInSplit(key, beside: i, in: windowID) else { return nil }
                let halves = PaneNode.pane(nil).splitting(0, edge.direction, before: edge.before, key: nil)
                    .frames(in: r, line: PaneDivider.thickness)
                return (halves[edge.before ? 0 : 1], .edge(i, edge.direction, before: edge.before))
            }
        }
        if drag.windowID != nil { return nil }
        if windowID != nil {
            guard layout.isSplit, let tab = workspace.tabs.first(where: { $0.shows(key) && $0.isRunning }),
                  layout.keys.contains(tab.key) else { return nil }
        }
        if !layout.isSplit {
            let same = workspace.tab(in: windowID)?.shows(key) == true
            return same ? nil : (r, .open)
        }
        guard workspace.canOpenInSplit(key, beside: i, in: windowID) else { return nil }
        return (r, .pane(i))
    }

    private func drop(_ drag: SessionDrag, at point: NSPoint) {
        guard let target = dropTarget(drag, at: point) else { return }
        let key = drag.key
        switch target.place {
        case .open:
            if windowID == nil, workspace.isDetached(key) {
                workspace.dock(key)
            } else {
                workspace.selection = key
                workspace.open(key)
            }
        case let .pane(i):
            workspace.openInPane(key, i, in: windowID)
        case let .edge(i, direction, before):
            workspace.openInSplit(key, direction, before: before, beside: i, in: windowID, merging: drag.windowID)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutPanes()
    }

    /// Makes the views match the workspace's tabs and shows the ones in the
    /// panes.
    func sync() {
        _ = view
        let tabs = workspace.tabs.filter { workspace.sessionWindow(for: $0.key) == windowID }
        let layout = self.layout
        let live = Set(tabs.map { ObjectIdentifier($0.content.paneView) })
        for sub in terminals.subviews where !live.contains(ObjectIdentifier(sub)) {
            if (view.window?.firstResponder as? NSView)?.isDescendant(of: sub) == true { view.window?.makeFirstResponder(nil) }
            sub.removeFromSuperview()
        }
        let rects = paneRects(layout)
        for tab in tabs {
            let v = tab.content.paneView
            let pane = layout.keys.firstIndex(of: tab.key)
            if v.superview !== terminals {
                // At its pane's size from the start, so the program does
                // not start at one size and get resized right away.
                let header = tab.key.agent != .git
                v.removeFromSuperview()
                v.frame = contentRect(pane.map { rects[$0] } ?? terminals.bounds, header: header)
                terminals.addSubview(v)
            }
            // A hidden first responder hands the keyboard to the next view
            // on screen, which may be another pane's terminal. Its find
            // bar's field too.
            if pane == nil, tab.content.isFocused { view.window?.makeFirstResponder(nil) }
            tab.git?.setWindowVisible(view.window?.occlusionState.contains(.visible) == true)
            tab.content.setVisible(pane != nil)
        }
        layoutPanes()
    }

    /// As tall as a git tab's bar, so the lines under them meet.
    static let headerHeight: CGFloat = 36
    /// The pane's buttons and the window's share a size, a gap and an
    /// inset from the right.
    static let buttonWidth: CGFloat = 30
    static let buttonHeight: CGFloat = 28
    static let buttonGap: CGFloat = 2
    static let buttonsInset: CGFloat = 8
    /// The room on each side of the line between the pane's buttons and
    /// the window's.
    static let buttonsLineGap: CGFloat = 6
    /// The least room the header's text keeps on the model picker's left.
    static let pickerTextRoom: CGFloat = 120

    /// A pane's rect without its header on top. A git tab has none: it has
    /// its own bar.
    private func contentRect(_ rect: NSRect, header: Bool) -> NSRect {
        guard header else { return rect }
        return NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, rect.height - Self.headerHeight))
    }

    /// Puts the shown terminals, the placeholders, the dividers and the
    /// fades where the panes are.
    func layoutPanes() {
        guard isViewLoaded else { return }
        var layout = self.layout
        if let dragged { layout.root = layout.root.setting(ratio: dragged.ratio, at: dragged.path) }
        let b = container.bounds
        if b.width > 0, b.height > 0 { workspace.recordPaneSize(b.size, in: windowID) }
        let rects = paneRects(layout)
        makePaneViews(rects.count)
        let hasHeader = rects.indices.map { i in layout.keys[i]?.agent != .git }
        let contentRects = rects.indices.map { contentRect(rects[$0], header: hasHeader[$0]) }
        for (i, header) in headers.enumerated() {
            header.isHidden = i >= rects.count || !hasHeader[i]
            if !header.isHidden {
                header.frame = NSRect(x: rects[i].minX, y: contentRects[i].maxY, width: rects[i].width, height: Self.headerHeight)
            }
        }
        // The pane at the window's top right has the window's buttons.
        let corner = rects.indices.first { abs(rects[$0].maxX - b.maxX) < 0.5 && abs(rects[$0].maxY - b.maxY) < 0.5 } ?? 0
        var windowButtonsMinX: CGFloat?
        if let windowButtons {
            windowButtons.isHidden = corner >= rects.count
            if corner < rects.count {
                let width = windowButtons.fittingSize.width
                let r = rects[corner]
                windowButtons.frame = NSRect(x: r.maxX - width, y: r.maxY - Self.headerHeight, width: width, height: Self.headerHeight)
                windowButtonsMinX = windowButtons.frame.minX
            }
        }
        buttonsLine.isHidden = true
        var empty = Set(layout.keys.indices)
        for i in noteButtons.indices {
            let tab = layout.keys.indices.contains(i) ? workspace.tabs.first { $0.key == layout.keys[i] } : nil
            let key = tab.flatMap { workspace.agentKey($0.key) }
            let note = key.flatMap { workspace.notes.note(for: $0) }
            let button = noteButtons[i]
            button.image = NSImage(systemSymbolName: note == nil ? "square.and.pencil" : "note.text", accessibilityDescription: nil)
            let label = note == nil ? "Add Note" : "Edit Note"
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.contentTintColor = note == nil ? NSColor(look.secondary) : NSColor(look.accent)
            let remind = remindButtons[i]
            // A shell has every button but Note, and its reminder is its own.
            let remindKey = key ?? tab?.key
            let reminder = remindKey.flatMap { workspace.reminders[$0] ?? workspace.snoozed[$0] }
            remind.image = NSImage(systemSymbolName: reminder == nil ? "alarm" : "alarm.fill", accessibilityDescription: nil)
            let remindLabel = reminder.map { "Reminds you \(atTime($0))" } ?? "Remind Me"
            remind.toolTip = remindLabel
            remind.setAccessibilityLabel(remindLabel)
            remind.contentTintColor = reminder == nil ? NSColor(look.secondary) : NSColor(look.accent)
            // In a pop-out, the same button docks this pane.
            let popOut = popOutButtons[i]
            let docks = windowID != nil
            popOut.image = NSImage(systemSymbolName: docks ? "arrow.down.left.square" : "arrow.up.right.square",
                                   accessibilityDescription: nil)
            let popOutLabel = docks ? "Dock in Main Window" : "Pop Out Session"
            popOut.toolTip = popOutLabel
            popOut.setAccessibilityLabel(popOutLabel)
            // On the right of the pane's header, Pop Out last, then a line
            // and the window's buttons in the top right pane.
            let width = Self.buttonWidth, height = Self.buttonHeight, step = width + Self.buttonGap
            guard i < rects.count else {
                for control in [popOut, gitButtons[i], editorButtons[i], button, remind, pickers[i]] { control.isHidden = true }
                continue
            }
            var controls: [NSButton] = []
            if let tab {
                if docks || tab.isRunning { controls.append(popOut) }
                if hasHeader[i] {
                    controls += [gitButtons[i], editorButtons[i]]
                    if key != nil { controls.append(button) }
                    controls.append(remind)
                }
            }
            let headerMidY = rects[i].maxY - Self.headerHeight / 2
            let y = headerMidY - height / 2
            var right = rects[i].maxX - Self.buttonsInset
            if i == corner, let minX = windowButtonsMinX {
                right = minX
                if !controls.isEmpty {
                    let lineHeight: CGFloat = 16
                    buttonsLine.frame = NSRect(
                        x: right - Self.buttonsLineGap - 1, y: headerMidY - lineHeight / 2,
                        width: 1, height: lineHeight
                    )
                    buttonsLine.isHidden = false
                    right = buttonsLine.frame.minX - Self.buttonsLineGap
                }
            }
            // A pane too narrow for its buttons shows none.
            let count = CGFloat(controls.count)
            let fits = right - count * width - (count - 1) * Self.buttonGap >= rects[i].minX + 8
            for control in [popOut, gitButtons[i], editorButtons[i], button, remind] {
                control.isHidden = !fits || !controls.contains(control)
            }
            for (offset, control) in controls.enumerated() {
                control.frame = NSRect(x: right - width - CGFloat(offset) * step, y: y, width: width, height: height)
            }
            let buttonsMinX = controls.isEmpty || !fits ? right : right - count * width - (count - 1) * Self.buttonGap
            let windowControlsWidth = windowControlsRoom(rects[i])
            let leading = 8 + windowControlsWidth
            if let insets = tab?.git?.barInsets {
                let gitLeading = max(windowControlsWidth - 6, 0)
                let gitTrailing = rects[i].maxX - buttonsMinX
                if insets.leading != gitLeading { insets.leading = gitLeading }
                if insets.trailing != gitTrailing { insets.trailing = gitTrailing }
            }
            // In the middle of the header, if there is room for it and some
            // of the text on its left.
            let picker = pickers[i]
            let size = hasHeader[i] ? picker.fittingSize : .zero
            let x = max(rects[i].midX - size.width / 2, rects[i].minX + leading + Self.pickerTextRoom)
            picker.isHidden = size.width < 1 || x + size.width > buttonsMinX - 8
            if !picker.isHidden {
                let frame = NSRect(x: x, y: contentRects[i].maxY + (Self.headerHeight - size.height) / 2,
                                   width: size.width, height: size.height).integral
                if picker.frame != frame { picker.frame = frame }
            }
            let textMaxX = picker.isHidden ? buttonsMinX : x
            chrome.set(max(rects[i].maxX - textMaxX + 8, 8), \.trailing, i)
            chrome.set(leading, \.leading, i)
        }
        for (i, key) in layout.keys.enumerated() {
            guard let v = workspace.tabs.first(where: { $0.key == key })?.content.paneView else { continue }
            empty.remove(i)
            if v.frame != contentRects[i] { v.frame = contentRects[i] }
        }
        for (i, placeholder) in placeholders.enumerated() {
            placeholder.isHidden = !empty.contains(i)
            if !placeholder.isHidden, placeholder.frame != contentRects[i] { placeholder.frame = contentRects[i] }
        }
        for (i, fade) in fades.enumerated() {
            fade.isHidden = !layout.isSplit || i >= rects.count || i == layout.focused
            if !fade.isHidden { fade.frame = rects[i] }
        }
        let places = layout.root.dividers(in: b, line: PaneDivider.thickness)
        makeDividers(places.count)
        for (i, divider) in dividers.enumerated() {
            divider.isHidden = i >= places.count
            guard i < places.count else { continue }
            let place = places[i]
            divider.path = place.path
            divider.area = place.area
            divider.vertical = place.direction == .right
            // The line is in the middle of the divider, which is wider so it
            // is easy to grab.
            let grab: CGFloat = 3
            divider.frame = switch place.direction {
            case .right: place.line.insetBy(dx: -grab, dy: 0)
            case .down: place.line.insetBy(dx: 0, dy: -grab)
            }
        }
    }

    /// How far the window's close, minimize and zoom buttons reach into
    /// the top of `rect`, a pane's frame: 0 unless the pane is at the
    /// window's top left, with no list beside it.
    private func windowControlsRoom(_ rect: NSRect) -> CGFloat {
        guard let window = view.window, !window.styleMask.contains(.fullScreen),
              let zoom = window.standardWindowButton(.zoomButton), !zoom.isHidden
        else { return 0 }
        let controls = zoom.convert(zoom.bounds, to: nil)
        let pane = container.convert(rect, to: nil)
        guard pane.maxY >= controls.minY, pane.minX < controls.maxX else { return 0 }
        return controls.maxX + 12 - pane.minX
    }

    @objc private func openNote(_ sender: NSButton) {
        guard layout.keys.indices.contains(sender.tag),
              let key = layout.keys[sender.tag] else { return }
        workspace.focusPane(sender.tag, in: windowID)
        editNote(key)
    }

    /// The times to be reminded of the pane's session. One that wants the
    /// user now is put off instead, as from its row's menu.
    @objc private func openRemind(_ sender: NSButton) {
        guard layout.keys.indices.contains(sender.tag), let paneKey = layout.keys[sender.tag] else { return }
        let key = workspace.agentKey(paneKey) ?? paneKey
        workspace.focusPane(sender.tag, in: windowID)
        let menu = NSMenu()
        menu.autoenablesItems = false
        if workspace.snoozed[key] != nil {
            menu.addItem(MenuAction("Remind Me Now") { [weak workspace] in workspace?.endSnooze(key) })
        } else {
            let snooze = workspace.wantsUser(key)
            let heading = NSMenuItem(title: snooze ? "Remind Me Later" : workspace.reminders[key] == nil ? "Remind Me" : "Change Reminder",
                                     action: nil, keyEquivalent: "")
            heading.isEnabled = false
            menu.addItem(heading)
            for (title, date) in laterTimes() {
                menu.addItem(MenuAction(title) { [weak workspace] in
                    if snooze { workspace?.snooze(key, until: date) } else { workspace?.remind(key, at: date) }
                })
            }
        }
        if let date = workspace.reminders[key] {
            menu.addItem(.separator())
            menu.addItem(MenuAction("Cancel Reminder (\(clockTime(date)))") { [weak workspace] in workspace?.cancelReminder(key) })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4), in: sender)
    }

    /// The reminder buttons show when one is set.
    private func watchReminders() {
        withObservationTracking { [weak self] in
            guard let self else { return }
            _ = workspace.reminders
            _ = workspace.snoozed
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.layoutPanes()
                self?.watchReminders()
            }
        }
    }

    @objc private func openEditor(_ sender: NSButton) {
        workspace.focusPane(sender.tag, in: windowID)
        let folder = URL(fileURLWithPath: paneFolder(sender.tag))
        Task { [weak workspace] in
            do { try await EditorLauncher().openRepository(at: folder) }
            catch { workspace?.setStatus(error.localizedDescription) }
        }
    }

    @objc private func togglePopOut(_ sender: NSButton) {
        guard layout.keys.indices.contains(sender.tag), let key = layout.keys[sender.tag] else { return }
        if windowID == nil { workspace.popOut(key) } else { workspace.dock(key) }
    }

    @objc private func openGit(_ sender: NSButton) {
        workspace.focusPane(sender.tag, in: windowID)
        workspace.openGit(paneFolder(sender.tag))
    }

    private func paneFolder(_ pane: Int) -> String {
        guard layout.keys.indices.contains(pane), let key = layout.keys[pane] else { return workspace.shownFolder }
        return workspace.folder(for: key)
    }

    /// Each pane's frame, in pane order, with the dividers' lines between
    /// them.
    private func paneRects(_ layout: PaneLayout) -> [NSRect] {
        layout.root.frames(in: container.bounds, line: PaneDivider.thickness)
    }

    /// `point` is where `divider` was dragged to, in the container.
    private func moveDivider(_ divider: PaneDivider, to point: NSPoint) {
        let area = divider.area
        guard area.width > 0, area.height > 0 else { return }
        let ratio = divider.vertical ? (point.x - area.minX) / area.width : (area.maxY - point.y) / area.height
        dragged = (divider.path, min(max(ratio, 0.1), 0.9))
        layoutPanes()
    }

    /// The dividers and the fades follow the theme and the terminal config.
    private func restyle() {
        withObservationTracking { [weak self] in
            guard let self else { return }
            let colors = look.colors
            _ = look.configVersion
            let splitLook = GhosttyApp.splitLook
            dividerColor = NSColor(splitLook.divider ?? colors.background.mixed(with: colors.foreground, 0.15))
            dividerThickColor = NSColor(splitLook.divider ?? colors.background.mixed(with: colors.foreground, 0.35))
            fadeColor = NSColor(splitLook.unfocusedFill ?? colors.background).withAlphaComponent(1 - splitLook.unfocusedOpacity)
            for divider in dividers {
                divider.color = dividerColor
                divider.thickColor = dividerThickColor
            }
            for fade in fades { fade.color = fadeColor }
            container.highlight.color = NSColor(look.accent)
            buttonsLine.layer?.backgroundColor = NSColor(look.divider).cgColor
            let editorTitle = EditorSettings.shared.editor.openTitle
            for button in editorButtons {
                button.toolTip = editorTitle
                button.setAccessibilityLabel(editorTitle)
            }
            for button in remindButtons + noteButtons + editorButtons + gitButtons + popOutButtons {
                button.layer?.backgroundColor = nil
                button.contentTintColor = NSColor(look.secondary)
            }
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.restyle() }
        }
        layoutPanes()
    }
}

/// A session row or a pop-out window dragged to the pane area.
struct SessionDrag {
    let key: SessionKey
    let windowID: UUID?

    static let type = NSPasteboard.PasteboardType("io.dogan.agentz.session")
    /// The same, for SwiftUI drops. Info.plist declares it.
    static let utType = UTType(exportedAs: type.rawValue)

    /// What a row of the list hands to the drag.
    static func provider(_ key: SessionKey, windowID: UUID? = nil) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = Data(encoded(key, windowID: windowID).utf8)
        provider.registerDataRepresentation(forTypeIdentifier: type.rawValue, visibility: .all) { done in
            done(data, nil)
            return nil
        }
        return provider
    }

    static func encoded(_ key: SessionKey, windowID: UUID?) -> String {
        if let windowID { return "window:" + windowID.uuidString + "\n" + key.description }
        return key.description
    }

    static func read(_ drag: NSDraggingInfo) -> SessionDrag? {
        guard drag.draggingSource != nil, let data = drag.draggingPasteboard.data(forType: type),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let prefix = "window:"
        if text.hasPrefix(prefix) {
            let parts = text.dropFirst(prefix.count).split(separator: "\n", maxSplits: 1)
            guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
                  let key = SessionKey(parsing: String(parts[1])) else { return nil }
            return SessionDrag(key: key, windowID: id)
        }
        return SessionKey(parsing: text).map { SessionDrag(key: $0, windowID: nil) }
    }
}

/// The pane area. Sessions dragged from the list can be dropped on it; a
/// highlight shows where one would go.
final class PaneContainer: NSView {
    /// The frame to highlight for a session dragged to a point, or nil if it
    /// can't be dropped there.
    var target: ((SessionDrag, NSPoint) -> NSRect?)?
    var drop: ((SessionDrag, NSPoint) -> Void)?
    /// A session came over the pane area.
    var entered: (() -> Void)?
    let highlight = DropHighlight()
    /// The session being dragged over the pane area.
    private var dragged: SessionDrag?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([SessionDrag.type])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragged = SessionDrag.read(sender)
        if dragged != nil { entered?() }
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let point = convert(sender.draggingLocation, from: nil)
        guard let drag = dragged, let frame = target?(drag, point) else {
            highlight.isHidden = true
            return []
        }
        highlight.frame = frame.insetBy(dx: 6, dy: 6)
        highlight.isHidden = false
        let allowed = sender.draggingSourceOperationMask
        return allowed.contains(.move) ? .move : allowed.contains(.copy) ? .copy : .generic
    }

    override func draggingExited(_: NSDraggingInfo?) {
        endDrag()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        guard let drag = dragged, target?(drag, point) != nil else { return false }
        drop?(drag, point)
        return true
    }

    override func draggingEnded(_: NSDraggingInfo) {
        endDrag()
    }

    private func endDrag() {
        dragged = nil
        highlight.isHidden = true
    }
}

/// Where a dragged session would go. Clicks go through.
final class DropHighlight: NSView {
    var color = NSColor.controlAccentColor {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = color.withAlphaComponent(0.15).cgColor
        layer?.borderColor = color.withAlphaComponent(0.7).cgColor
        layer?.borderWidth = 2
        layer?.cornerRadius = 8
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }
}

/// SwiftUI in a pane: a git tab, or what an empty pane shows. SwiftUI's
/// hosting view takes clicks while hidden, and wherever its content
/// reaches, also past its frame when the content is wider than the pane.
/// Lying over the terminals, a hidden git tab took the clicks on the
/// terminal on screen. Sometimes the terminal still got the press of such
/// a click, but never its release, and went on selecting text as the mouse
/// moved. This one takes only clicks in its frame while shown, and draws
/// nothing past its frame.
class PaneHostingView<Content: View>: NSHostingView<Content> {
    required init(rootView: Content) {
        super.init(rootView: rootView)
        clipsToBounds = true
        // The panes reach the window's top edge, where the title bar would
        // be; SwiftUI would leave room for it.
        safeAreaRegions = []
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    // `point` is in the superview's coordinates, like `frame`.
    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden || !frame.contains(point) ? nil : super.hitTest(point)
    }
}

/// A see-through color over a pane. Clicks go through to the terminal.
private final class FadeView: NSView {
    var color = NSColor.clear {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    // The layer may not exist yet when the color is set.
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }
}

/// The line between the two parts of a split. Dragging it resizes them; a
/// double-click makes them even.
final class PaneDivider: NSView {
    /// Which split, as `PaneNode.setting(ratio:at:)` takes it.
    var path: [Int] = []
    /// The split's whole frame, in the divider's superview.
    var area = NSRect.zero

    /// How thick the line is. The one between panes above each other is
    /// thicker, so it stands out from the terminal's own lines.
    static func thickness(_ split: SplitDirection) -> CGFloat {
        split == .down ? 2 : 1
    }

    /// True with the panes side by side, so the line runs up and down.
    var vertical = true {
        didSet {
            guard vertical != oldValue else { return }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    var color = NSColor.separatorColor {
        didSet { needsDisplay = true }
    }

    /// The color of the thicker line, between panes above each other.
    var thickColor = NSColor.separatorColor {
        didSet { needsDisplay = true }
    }

    /// Gets where the mouse is, in the divider's superview.
    var onDrag: ((NSPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onReset: (() -> Void)?

    private var cursor: NSCursor { vertical ? .resizeLeftRight : .resizeUpDown }

    override func draw(_: NSRect) {
        (vertical ? color : thickColor).setFill()
        let t = Self.thickness(vertical ? .right : .down)
        let line = vertical
            ? NSRect(x: ((bounds.width - t) / 2).rounded(.down), y: 0, width: t, height: bounds.height)
            : NSRect(x: 0, y: ((bounds.height - t) / 2).rounded(.down), width: bounds.width, height: t)
        line.fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: cursor)
    }

    // The terminals under the divider's edges set their own cursor too.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
    }

    override func cursorUpdate(with _: NSEvent) {
        cursor.set()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onReset?() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview else { return }
        onDrag?(superview.convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with _: NSEvent) {
        onDragEnd?()
    }
}
