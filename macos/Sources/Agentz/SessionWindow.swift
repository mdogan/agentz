import AppKit

/// Hosts the same terminal or Git view that the tab uses in the main window.
@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    let tab: Tab
    private let workspace: Workspace
    private let dockButton = NSButton(title: "Dock in Main Window", target: nil, action: nil)
    private let originalAutoresizing: NSView.AutoresizingMask

    init(tab: Tab, workspace: Workspace) {
        self.tab = tab
        self.workspace = workspace
        let view = tab.content.paneView
        originalAutoresizing = view.autoresizingMask
        let size = NSSize(width: max(560, view.frame.width), height: max(320, view.frame.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 400, height: 240)
        super.init(window: window)
        window.delegate = self
        let accessory = NSTitlebarAccessoryViewController()
        dockButton.bezelStyle = .accessoryBarAction
        dockButton.target = self
        dockButton.action = #selector(dock)
        dockButton.sizeToFit()
        accessory.view = dockButton
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)

        if let container = window.contentView {
            view.removeFromSuperview()
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }
        tab.git?.barInsets.leading = 0
        tab.git?.barInsets.trailing = 0
        tab.content.setVisible(true)
        Look.shared.style(window)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func activate() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        tab.content.focus()
    }

    func dismiss() {
        window?.delegate = nil
        if workspace.focusedDetachedTab === tab {
            workspace.focusedDetachedTab = nil
            workspace.selection = workspace.currentTab.map { $0.linked ?? $0.key }
        }
        tab.content.paneView.removeFromSuperview()
        tab.content.paneView.autoresizingMask = originalAutoresizing
        close()
    }

    @objc private func dock() {
        workspace.dock(tab.key)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dock()
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        workspace.focusedDetachedTab = tab
        tab.shownAt = Date()
        workspace.selection = tab.linked ?? tab.key
    }

    func windowDidResignKey(_ notification: Notification) {
        if workspace.focusedDetachedTab === tab { workspace.focusedDetachedTab = nil }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        tab.git?.setWindowVisible(window?.occlusionState.contains(.visible) == true)
    }
}
