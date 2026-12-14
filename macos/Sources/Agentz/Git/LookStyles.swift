import AppKit
import SwiftUI

// The git views' helpers for drawing in agentz's colors, from GitFork's
// Look.swift. Colors come from `Look.shared`, agentz's own.

/// Paints a window in the Ghostty theme: text, accent, background, and the
/// window's own background and light or dark appearance.
private struct LookWindowStyle: ViewModifier {
    @State private var window: NSWindow?

    func body(content: Content) -> some View {
        let look = Look.shared
        content
            .foregroundStyle(look.text)
            .tint(look.accent)
            .background(look.background)
            .background(
                HostingWindowReader { window in
                    if let window { look.style(window) }
                    DispatchQueue.main.async {
                        if self.window !== window { self.window = window }
                    }
                }
            )
            .onChange(of: look.colors) { _, _ in
                if let window { look.style(window) }
            }
    }
}

/// A text field drawn on the theme instead of the system's white box with a
/// blue focus ring: a faint fill, and an accent border while it has focus.
private struct LookField: ViewModifier {
    let isFocused: Bool
    let systemImage: String?

    func body(content: Content) -> some View {
        let look = Look.shared
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 7) {
            if let systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(isFocused ? look.accent : look.secondary)
            }
            content
                .textFieldStyle(.plain)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(look.fieldBackground, in: shape)
        .overlay(
            shape.strokeBorder(
                isFocused ? look.accent.opacity(0.75) : look.divider,
                lineWidth: isFocused ? 1.5 : 1
            )
        )
        .animation(.easeOut(duration: 0.12), value: isFocused)
    }
}

extension View {
    /// Apply last, after `.focused` and key handlers, to a `TextField`.
    func lookField(isFocused: Bool, systemImage: String? = nil) -> some View {
        modifier(LookField(isFocused: isFocused, systemImage: systemImage))
    }

    func lookWindowStyle() -> some View {
        modifier(LookWindowStyle())
    }

    /// Makes a SwiftUI sheet user-resizable on macOS and persists its size.
    func resizableSheet(minSize: CGSize, defaultSize: CGSize, storageKey: String,
                        defaults: UserDefaults = .standard) -> some View {
        modifier(ResizableSheet(minSize: minSize, defaultSize: defaultSize, storageKey: storageKey, defaults: defaults))
    }

    /// A list drawn on a theme surface instead of the system one.
    func lookListBackground(_ color: Color) -> some View {
        scrollContentBackground(.hidden)
            .background(color)
    }
}

/// A `List` row's background in the theme: gray when selected, like the
/// session list's rows. It also turns off the system selection highlight,
/// whose blue and white text ignore the theme and hide the row's own colors.
struct LookListRowBackground: View {
    let isSelected: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isSelected ? Look.shared.selection : .clear)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(SystemSelectionHighlightRemover())
    }
}

/// Finds the table that AppKit hosts a `List` in and stops it drawing its
/// selection. Selection, keyboard navigation, and clicks keep working; if the
/// table is not found, the list keeps the system highlight.
struct SystemSelectionHighlightRemover: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        RemoverView(frame: .zero)
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? RemoverView)?.hideSelection()
    }

    private final class RemoverView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            hideSelection()
            // A row may join its table only after it is in the window.
            DispatchQueue.main.async { [weak self] in self?.hideSelection() }
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            hideSelection()
        }

        /// Each row view keeps the style the table had when it was made, so
        /// rows made before the table's style changed get it too.
        func hideSelection() {
            var view = superview
            while let current = view {
                if let row = current as? NSTableRowView, row.selectionHighlightStyle != .none {
                    row.selectionHighlightStyle = .none
                }
                if let table = current as? NSTableView {
                    if table.selectionHighlightStyle != .none {
                        table.selectionHighlightStyle = .none
                        table.enumerateAvailableRowViews { row, _ in
                            row.selectionHighlightStyle = .none
                        }
                    }
                    return
                }
                view = current.superview
            }
        }
    }
}

/// Persists a resizable sheet's content size in UserDefaults, clamped to `minSize`.
enum ResizableSheetSize {
    static func load(storageKey: String, minSize: CGSize, defaultSize: CGSize,
                     defaults: UserDefaults = .standard) -> CGSize {
        let width = defaults.object(forKey: "\(storageKey)Width") as? Double ?? Double(defaultSize.width)
        let height = defaults.object(forKey: "\(storageKey)Height") as? Double ?? Double(defaultSize.height)
        return CGSize(
            width: max(minSize.width, CGFloat(width)),
            height: max(minSize.height, CGFloat(height))
        )
    }

    static func save(_ size: CGSize, storageKey: String, minSize: CGSize,
                     defaults: UserDefaults = .standard) {
        guard size.width >= minSize.width, size.height >= minSize.height else { return }
        defaults.set(Double(size.width), forKey: "\(storageKey)Width")
        defaults.set(Double(size.height), forKey: "\(storageKey)Height")
    }
}

/// Captures the saved size once on open so live resizing does not feed back
/// into `idealWidth`/`idealHeight`, and enables `.resizable` on the sheet's
/// AppKit window alongside `.presentationSizing(.fitted)` on macOS 15+.
private struct ResizableSheet: ViewModifier {
    @MainActor
    private final class SizeBox {
        var size: CGSize
        var ready = false
        weak var window: NSWindow?
        init(_ size: CGSize) { self.size = size }
    }

    let minSize: CGSize
    let storageKey: String
    let defaults: UserDefaults
    @State private var initialSize: CGSize
    @State private var tracker: SizeBox

    init(minSize: CGSize, defaultSize: CGSize, storageKey: String, defaults: UserDefaults = .standard) {
        self.minSize = minSize
        self.storageKey = storageKey
        self.defaults = defaults
        let saved = ResizableSheetSize.load(
            storageKey: storageKey,
            minSize: minSize,
            defaultSize: defaultSize,
            defaults: defaults
        )
        _initialSize = State(initialValue: saved)
        _tracker = State(initialValue: SizeBox(saved))
    }

    func body(content: Content) -> some View {
        let sized = content
            .frame(
                minWidth: minSize.width,
                idealWidth: initialSize.width,
                maxWidth: .infinity,
                minHeight: minSize.height,
                idealHeight: initialSize.height,
                maxHeight: .infinity
            )
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                guard tracker.ready, size.width >= minSize.width, size.height >= minSize.height else { return }
                let changed = abs(size.width - tracker.size.width) >= 1
                    || abs(size.height - tracker.size.height) >= 1
                tracker.size = size
                if changed {
                    ResizableSheetSize.save(size, storageKey: storageKey, minSize: minSize, defaults: defaults)
                }
            }
            .background(
                HostingWindowReader { window in
                    guard let window else { return }
                    if tracker.window !== window {
                        tracker.window = window
                        configure(window)
                    } else if !window.styleMask.contains(.resizable) {
                        window.styleMask.insert(.resizable)
                    }
                }
            )
            .onDisappear {
                if tracker.ready {
                    ResizableSheetSize.save(tracker.size, storageKey: storageKey, minSize: minSize, defaults: defaults)
                }
            }

        if #available(macOS 15.0, *) {
            sized.presentationSizing(.fitted)
        } else {
            sized
        }
    }

    private func configure(_ window: NSWindow) {
        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
        window.contentMinSize = minSize
        window.setContentSize(initialSize)
        tracker.size = initialSize
        // Re-apply once on the next run loop turn in case SwiftUI adjusts the
        // sheet frame right after attaching the hosting view, then begin saving.
        let target = initialSize
        let box = tracker
        RunLoop.main.perform { [weak window] in
            MainActor.assumeIsolated {
                guard let window else { return }
                if !window.styleMask.contains(.resizable) {
                    window.styleMask.insert(.resizable)
                }
                window.setContentSize(target)
                box.size = target
                box.ready = true
            }
        }
    }
}

/// Reports the AppKit window hosting a SwiftUI view, so it can take the
/// theme's look.
struct HostingWindowReader: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowObservingView(frame: .zero)
        view.onWindowChange = onChange
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let observer = view as? WindowObservingView {
            observer.onWindowChange = onChange
        }
        if let window = view.window {
            onChange(window)
        }
    }

    private final class WindowObservingView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onWindowChange?(window)
            }
        }
    }
}

/// The one main action of a view, such as Commit: a small accent button,
/// like the "need you" pill in the title bar.
struct GitPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GitPrimaryButton(configuration: configuration)
    }

    private struct GitPrimaryButton: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false
        let configuration: Configuration

        var body: some View {
            let look = Look.shared
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(look.background)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(
                    look.accent.opacity(configuration.isPressed ? 0.75 : hovered ? 0.88 : 1),
                    in: RoundedRectangle(cornerRadius: 5)
                )
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

/// What an empty list or pane says, in the session list's quiet style.
struct GitPlaceholder: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .multilineTextAlignment(.center)
            .foregroundStyle(Look.shared.secondary)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
