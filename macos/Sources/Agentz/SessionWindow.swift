import AgentzCore
import AppKit
import SwiftUI

/// A pop-out uses the same pane views and split controls as the main window.
@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    private let id: UUID
    private let workspace: Workspace
    private let pane: PaneViewController
    private let sessionWindow: SessionWindow
    private let closeSession: (SessionKey) -> Void

    init(id: UUID, workspace: Workspace, look: Look, mainWindowSize: NSSize, actions: SidebarActions) {
        self.id = id
        self.workspace = workspace
        closeSession = actions.close
        pane = PaneViewController(workspace: workspace, look: look, windowID: id, editNote: actions.editNote)
        let window = SessionWindow(contentRect: .zero,
                                   styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                                   backing: .buffered, defer: false)
        sessionWindow = window
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 400, height: 240)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        super.init(window: window)
        window.delegate = self
        window.contentViewController = pane
        let buttons = NSHostingView(rootView: SplitButtons(workspace: workspace, look: look, windowID: id))
        buttons.safeAreaRegions = []
        pane.windowButtons = buttons

        look.style(window)
        let size = NSSize(width: (mainWindowSize.width * 0.75).rounded(),
                          height: (mainWindowSize.height * 0.75).rounded())
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func sync() { pane.sync() }

    func activate() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        focusCurrentPane()
    }

    func dismiss() {
        sessionWindow.isDismissed = true
        window?.delegate = nil
        window?.animationBehavior = .none
        if workspace.focusedSessionWindow == id {
            workspace.focusedSessionWindow = nil
            workspace.selection = workspace.currentTab.map { $0.linked ?? $0.key }
        }
        pane.sync()
        window?.contentViewController = nil
        close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let tab = workspace.tab(in: id) { closeSession(tab.key) }
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        workspace.focusedSessionWindow = id
        if let tab = workspace.tab(in: id) {
            tab.shownAt = Date()
            workspace.selection = tab.linked ?? tab.key
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if workspace.focusedSessionWindow == id { workspace.focusedSessionWindow = nil }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        workspace.tab(in: id)?.git?.setWindowVisible(window?.occlusionState.contains(.visible) == true)
    }

    private func focusCurrentPane() {
        guard let tab = workspace.tab(in: id) else { return }
        tab.shownAt = Date()
        workspace.selection = tab.linked ?? tab.key
        tab.content.focus()
    }
}

private final class SessionWindow: NSWindow {
    var isDismissed = false

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if isDismissed, place != .out { return }
        super.order(place, relativeTo: otherWin)
    }
}

struct WindowDragHandle: View {
    let workspace: Workspace
    let windowID: UUID

    var body: some View {
        Image(systemName: "rectangle.on.rectangle")
            .frame(width: 26, height: 22)
            .contentShape(Rectangle())
            .help("Drag to the edge of a pane in another pop-out window to merge")
            .accessibilityLabel("Merge Pop-Out Window")
            .onDrag {
                guard let tab = workspace.tab(in: windowID) else { return NSItemProvider() }
                return SessionDrag.provider(tab.key, windowID: windowID)
            }
    }
}
