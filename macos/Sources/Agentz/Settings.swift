// Agentz › Settings… (⌘,): preferences, in tabs, and keyboard shortcuts.

import AgentzCore
import AppKit
import Carbon.HIToolbox
import SwiftUI

// MARK: - General

/// What the General, Appearance and Agents tabs show. Read again each time
/// the window comes to the front, since the menus change the same settings.
@MainActor
@Observable
final class GeneralSettings {
    struct Actions {
        var autoHide: () -> Bool
        var setAutoHide: (Bool) -> Void
        var projectsRootDir: () -> String?
        var setProjectsRootDir: (String?) -> Void
        var chooseProjectsRootDir: () -> String?
        var recentProjectsLimit: () -> Int
        var setRecentProjectsLimit: (Int) -> Void
        /// Pops up the View › Theme menu under `view`.
        var showThemeMenu: (NSView) -> Void
        /// The terminal config file: open it, read it again, replace it
        /// with Ghostty's.
        var editConfig: () -> Void
        var reloadConfig: () -> Void
        var importConfig: () -> Void
        /// Copies Ghostty.app's themes again.
        var syncThemes: () -> Void
        var notificationSettings: () -> Void
        var statusLine: (_ agent: Agent, _ install: Bool) -> Void
    }

    @ObservationIgnored let actions: Actions
    @ObservationIgnored private let look: Look

    private(set) var autoHide = false
    private(set) var projectsRootDir: String?
    private(set) var recentProjectsLimit = 10
    private(set) var fontSize = GhosttyApp.defaultFontSize
    /// The picked theme's name.
    private(set) var theme = ""
    private(set) var fontFamily = GhosttyApp.defaultFontFamily
    private(set) var fontOptions = TerminalFontOptions()
    /// The themes the last sync copied from Ghostty.
    private(set) var syncedThemes = 0

    init(look: Look, actions: Actions) {
        self.look = look
        self.actions = actions
    }

    func reload() {
        autoHide = actions.autoHide()
        projectsRootDir = actions.projectsRootDir()
        recentProjectsLimit = actions.recentProjectsLimit()
        fontSize = GhosttyApp.fontSize
        look.refreshThemes()
        theme = GhosttyApp.pickedTheme ?? ""
        fontFamily = GhosttyApp.fontFamily
        fontOptions = GhosttyApp.fontOptions
        syncedThemes = GhosttyApp.syncedThemeCount
    }

    func setAutoHide(_ on: Bool) {
        actions.setAutoHide(on)
        reload()
    }

    func setProjectsRootDir(_ dir: String?) {
        actions.setProjectsRootDir(dir)
        reload()
    }

    func chooseProjectsRootDir() {
        guard let dir = actions.chooseProjectsRootDir() else { return }
        setProjectsRootDir(dir)
    }

    func setRecentProjectsLimit(_ limit: Int) {
        actions.setRecentProjectsLimit(limit)
        reload()
    }

    func changeFontSize(by step: Float) {
        GhosttyApp.changeFontSize(by: step)
        reload()
    }

    func resetFontSize() {
        GhosttyApp.resetFontSize()
        reload()
    }

    /// Runs one of the terminal config actions, then shows what changed.
    func run(_ action: () -> Void) {
        action()
        reload()
    }

    func showThemeMenu(from view: NSView?) {
        guard let view else { return }
        actions.showThemeMenu(view)
        reload()
    }

    /// Changes the regular style, or how text is drawn.
    func changeFontOptions(_ change: (inout TerminalFontOptions) -> Void) {
        var options = GhosttyApp.fontOptions
        change(&options)
        GhosttyApp.setFontOptions(options)
        reload()
    }

    func setFontFamily(_ family: String) {
        GhosttyApp.setFontFamily(family)
        reload()
    }
}

/// The General tab: projects, the editor and notifications.
struct GeneralSettingsView: View {
    let model: GeneralSettings
    @State private var recentProjectsLimitText = ""
    @FocusState private var editingRecentProjectsLimit: Bool

    var body: some View {
        let look = Look.shared
        SettingsPage {
            SettingsSection("Projects") {
                SettingsRow("Projects root folder", detail: "Always shown below Home in New Shell and new agent pickers. Git repos inside it can be found by typing in the picker.") {
                    HStack(spacing: 6) {
                        Text(model.projectsRootDir.map(tilde) ?? "Not set")
                            .font(.system(size: 12))
                            .foregroundStyle(model.projectsRootDir == nil ? look.secondary : look.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 160, alignment: .trailing)
                            .help(model.projectsRootDir.map(tilde) ?? "")
                        Button("Choose…") { model.chooseProjectsRootDir() }
                            .buttonStyle(SettingsButtonStyle())
                        if model.projectsRootDir != nil {
                            Button("Clear") { model.setProjectsRootDir(nil) }
                                .buttonStyle(SettingsButtonStyle())
                        }
                    }
                }
                SettingsDivider()
                SettingsRow("Recent projects", detail: "Maximum number of recent projects to keep. Oldest entries are removed first.") {
                    HStack(spacing: 6) {
                        TextField("Recent projects", text: $recentProjectsLimitText)
                            .focused($editingRecentProjectsLimit)
                            .onSubmit { saveRecentProjectsLimit() }
                            .frame(width: 50)
                            .multilineTextAlignment(.trailing)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Stepper("Recent projects", value: Binding(
                            get: { model.recentProjectsLimit },
                            set: { model.setRecentProjectsLimit($0) }
                        ), in: 1...Int.max)
                            .labelsHidden()
                            .controlSize(.small)
                    }
                }
            }
            SettingsSection("Editor") {
                SettingsRow("Default editor", detail: "Used when opening folders and repositories in an editor.") {
                    Menu {
                        ForEach(DefaultEditor.allCases) { editor in
                            Toggle(editor.menuTitle, isOn: Binding(
                                get: { EditorSettings.shared.editor == editor },
                                set: { _ in EditorSettings.shared.set(editor) }
                            ))
                        }
                    } label: {
                        Text(EditorSettings.shared.editor.menuTitle).font(.system(size: 12))
                    }
                    .menuStyle(.borderlessButton)
                    .tint(look.text)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(look.fieldBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }
            SettingsSection("Notifications") {
                SettingsRow("Notifications", detail: "When a session finishes or needs you while you are away.") {
                    Button("Open System Settings…") { model.actions.notificationSettings() }
                        .buttonStyle(SettingsButtonStyle())
                }
            }
        }
        .onAppear { recentProjectsLimitText = String(model.recentProjectsLimit) }
        .onChange(of: model.recentProjectsLimit) { _, limit in recentProjectsLimitText = String(limit) }
        .onChange(of: editingRecentProjectsLimit) { _, editing in
            if !editing { saveRecentProjectsLimit() }
        }
        .onDisappear {
            if editingRecentProjectsLimit { saveRecentProjectsLimit() }
        }
    }

    // Commit the whole number so typing 100 does not first trim the list to 1.
    private func saveRecentProjectsLimit() {
        if let limit = Int(recentProjectsLimitText.trimmingCharacters(in: .whitespaces)) {
            model.setRecentProjectsLimit(limit)
        }
        recentProjectsLimitText = String(model.recentProjectsLimit)
    }
}

/// The Appearance tab: the terminals' look, and what the session list shows.
struct AppearanceSettingsView: View {
    let model: GeneralSettings
    @State private var themeAnchor = ViewHolder()

    var body: some View {
        let look = Look.shared
        SettingsPage {
            SettingsSection("Terminal Font") {
                SettingsRow("Font") {
                    HStack(spacing: 6) {
                        FontMenu(selected: model.fontFamily, followTitle: nil,
                                 families: GhosttyApp.monospacedFamilies,
                                 select: { model.setFontFamily($0 ?? GhosttyApp.defaultFontFamily) })
                        StyleMenu(style: model.fontOptions.regularStyle, automatic: "Regular",
                                  styles: GhosttyApp.styles(of: model.fontFamily).filter { !$0.localizedCaseInsensitiveContains("italic") },
                                  select: { style in model.changeFontOptions { $0.regularStyle = style } })
                    }
                }
                SettingsDivider()
                SettingsRow("Font size", detail: "Also with ⌘+, ⌘- and ⌘0.") {
                    HStack(spacing: 6) {
                        Text(String(format: "%g pt", model.fontSize))
                            .font(.system(size: 12))
                            .monospacedDigit()
                        Stepper("Font size", onIncrement: { model.changeFontSize(by: 1) },
                                onDecrement: { model.changeFontSize(by: -1) })
                            .labelsHidden()
                            .controlSize(.small)
                        Button("Default") { model.resetFontSize() }
                            .buttonStyle(SettingsButtonStyle())
                            .disabled(model.fontSize == GhosttyApp.defaultFontSize)
                    }
                }
                SettingsDivider()
                SettingsRow("Line height", detail: "Of the font's own; the text stays in the middle.") {
                    HStack(spacing: 6) {
                        Text("\(100 + model.fontOptions.cellHeight)%")
                            .font(.system(size: 12))
                            .monospacedDigit()
                        Stepper("Line height", onIncrement: { model.changeFontOptions { $0.cellHeight = min($0.cellHeight + 5, 100) } },
                                onDecrement: { model.changeFontOptions { $0.cellHeight = max($0.cellHeight - 5, -50) } })
                            .labelsHidden()
                            .controlSize(.small)
                        Button("Default") { model.changeFontOptions { $0.cellHeight = 0 } }
                            .buttonStyle(SettingsButtonStyle())
                            .disabled(model.fontOptions.cellHeight == 0)
                    }
                }
                SettingsDivider()
                optionRow("Ligatures", detail: "Draws pairs like => and != as one sign, in fonts that have them.", \.ligatures)
                SettingsDivider()
                optionRow("Thicker strokes", detail: "Draws the text a little bolder.", \.thicken)
                SettingsDivider()
                optionRow("Make up missing styles", detail: "Slants or thickens the regular face when the font has no italic or bold one.", \.synthesize)
            }
            SettingsSection("Terminal") {
                SettingsRow("Theme", detail: "The terminals' colors, and the app's. Hover a theme to try it.") {
                    Button { model.showThemeMenu(from: themeAnchor.view) } label: {
                        HStack(spacing: 4) {
                            Text(model.theme)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                    }
                    .buttonStyle(SettingsButtonStyle())
                    .background(ViewAnchor(holder: themeAnchor))
                }
                SettingsDivider()
                SettingsRow("Ghostty themes", detail: model.syncedThemes > 0
                    ? "\(model.syncedThemes) themes copied from Ghostty.app and your Ghostty themes folder."
                    : "Copies the themes of Ghostty.app and your Ghostty themes folder.") {
                    Button("Sync") { model.run(model.actions.syncThemes) }
                        .buttonStyle(SettingsButtonStyle())
                }
                SettingsDivider()
                SettingsRow("Config file", detail: "Everything else, in Ghostty's format: \(tilde(GhosttyApp.configPath)). The settings above win over it.") {
                    HStack(spacing: 6) {
                        Button("Edit…") { model.actions.editConfig() }
                        Button("Reload") { model.run(model.actions.reloadConfig) }
                        Button("Import from Ghostty…") { model.run(model.actions.importConfig) }
                    }
                    .buttonStyle(SettingsButtonStyle())
                }
            }
            SettingsSection("Session List") {
                SettingsRow("Font", detail: look.listFontFamily == nil ? "The system font." : nil) {
                    FontMenu(selected: look.listFontFamily, followTitle: "System",
                             families: Self.fontFamilies, select: look.setListFontFamily)
                }
                SettingsDivider()
                SettingsRow("Font size", detail: "The size of a session's name; the rest follows.") {
                    HStack(spacing: 6) {
                        Text(String(format: "%g pt", look.listFontSize))
                            .font(.system(size: 12))
                            .monospacedDigit()
                        Stepper("Font size", onIncrement: { look.setListFontSize(look.listFontSize + 0.5) },
                                onDecrement: { look.setListFontSize(look.listFontSize - 0.5) })
                            .labelsHidden()
                            .controlSize(.small)
                        Button("Default") { look.setListFontSize(nil) }
                            .buttonStyle(SettingsButtonStyle())
                            .disabled(look.listFontSize == Look.defaultListFontSize)
                    }
                }
                SettingsDivider()
                SettingsRow("Auto-hide the session list",
                            detail: "It slides in when the mouse rests at the window's left edge.") {
                    Toggle("", isOn: Binding(get: { model.autoHide }, set: { model.setAutoHide($0) }))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
            }
            SettingsSection("Buttons") {
                let hidden = StartButtons.shared.hidden
                ForEach(StartButtons.all, id: \.self) { agent in
                    SettingsRow(agent.displayName, detail: buttonDetail(agent)) {
                        Toggle("", isOn: Binding(get: { !hidden.contains(agent) },
                                                 set: { StartButtons.shared.set(agent, shown: $0) }))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                    }
                }
            }
        }
    }

    /// What the button of `agent` does, above the session list and on a
    /// hovered row.
    private func buttonDetail(_ agent: Agent) -> String {
        switch agent {
        case .shell: "Starts a shell, above the session list and on a hovered session."
        case .git: "Opens a repo's git tab, above the session list and on a hovered session."
        default: "Starts a new \(agent.displayName) session, above the session list and on a hovered session. Off also hides its rate limits."
        }
    }

    /// A font option that is on or off.
    private func optionRow(_ title: String, detail: String, _ path: WritableKeyPath<TerminalFontOptions, Bool>) -> some View {
        SettingsRow(title, detail: detail) {
            Toggle("", isOn: Binding(get: { model.fontOptions[keyPath: path] },
                                     set: { on in model.changeFontOptions { $0[keyPath: path] = on } }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }

    /// Every font family on this Mac, for the session list.
    private static let fontFamilies: [String] = NSFontManager.shared.availableFontFamilies
        .filter { $0.first != "." }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
}

/// Holds the view the theme menu pops up under.
@MainActor
private final class ViewHolder {
    weak var view: NSView?
}

/// Puts an AppKit view behind a SwiftUI one, for AppKit menus to pop up at.
private struct ViewAnchor: NSViewRepresentable {
    let holder: ViewHolder

    func makeNSView(context _: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }

    func updateNSView(_ view: NSView, context _: Context) {
        holder.view = view
    }
}

/// Picks a face of a font family: the automatic one, or one by its style
/// name.
private struct StyleMenu: View {
    let style: TerminalFontOptions.Style
    let automatic: String
    let styles: [String]
    let select: (TerminalFontOptions.Style) -> Void

    var body: some View {
        let look = Look.shared
        Menu {
            item(.automatic, automatic)
            if !styles.isEmpty {
                Divider()
                ForEach(styles, id: \.self) { item(.named($0), $0) }
            }
        } label: {
            Text(title).font(.system(size: 12))
        }
        .menuStyle(.borderlessButton)
        .tint(look.text)
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(look.fieldBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private var title: String {
        switch style {
        case .automatic: automatic
        case let .named(name): name
        }
    }

    private func item(_ value: TerminalFontOptions.Style, _ title: String) -> some View {
        Toggle(title, isOn: Binding(get: { style == value }, set: { _ in select(value) }))
    }
}

/// Picks a font family, or nil to use `followTitle`'s font when there is
/// one.
private struct FontMenu: View {
    let selected: String?
    let followTitle: String?
    let families: [String]
    let select: (String?) -> Void

    var body: some View {
        let look = Look.shared
        Menu {
            if followTitle != nil {
                item(nil)
                Divider()
            }
            ForEach(families, id: \.self) { item($0) }
        } label: {
            Text(selected ?? followTitle ?? "").font(.system(size: 12))
        }
        .menuStyle(.borderlessButton)
        .tint(look.text)
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(look.fieldBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    /// A family, checked when picked; nil for `followTitle`.
    private func item(_ family: String?) -> some View {
        Toggle(family ?? followTitle ?? "", isOn: Binding(get: { selected == family }, set: { _ in select(family) }))
    }
}

/// The Agents tab: the status lines that give agentz what agents started
/// by hand know.
struct AgentsSettingsView: View {
    let model: GeneralSettings

    var body: some View {
        SettingsPage {
            SettingsSection("Status Line") {
                ForEach([
                    (Agent.claude, "Gives agentz Claude's rate limits and context window size from a claude you start by hand."),
                    (Agent.antigravity, "Gives agentz Antigravity's rate limits, model and context from an agy you start by hand."),
                ], id: \.0) { agent, detail in
                    SettingsRow(agent.displayName, detail: detail) {
                        HStack(spacing: 6) {
                            Button("Install") { model.actions.statusLine(agent, true) }
                            Button("Uninstall") { model.actions.statusLine(agent, false) }
                        }
                        .buttonStyle(SettingsButtonStyle())
                    }
                }
            }
        }
    }
}

/// A tab's sections, one under the other, scrolling when they don't fit.
private struct SettingsPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content }
                .padding(16)
        }
        .scrollContentBackground(.hidden)
        .background(Look.shared.background)
    }
}

// MARK: - Look

/// A titled group of rows, like the session list's section labels.
private struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Look.shared.secondary)
                .padding(.horizontal, 8)
            VStack(alignment: .leading, spacing: 0) { content }
        }
    }
}

/// A setting: its name and what it does on the left, its control on the
/// right.
private struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let control: Control

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Look.shared.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }
}

private struct SettingsDivider: View {
    var body: some View {
        Rectangle().fill(Look.shared.divider).frame(height: 1).padding(.horizontal, 8)
    }
}

/// A quiet button: the theme's faint fill, a gray one on hover.
private struct SettingsButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SettingsButton(configuration: configuration)
    }

    private struct SettingsButton: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false
        let configuration: Configuration

        var body: some View {
            let look = Look.shared
            configuration.label
                .font(.system(size: 12))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    configuration.isPressed ? look.selection : hovered ? look.selection.opacity(0.75) : look.fieldBackground,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

// MARK: - Shortcuts

/// Takes the next keys typed, while a shortcut waits for them.
@MainActor
@Observable
final class KeyRecorder {
    /// The entry waiting for keys.
    private(set) var id: String?
    @ObservationIgnored var record: (String, KeyCombo) -> Void = { _, _ in }
    @ObservationIgnored private var monitor: Any?

    func start(_ id: String) {
        stop()
        self.id = id
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let taken = MainActor.assumeIsolated { self?.take(event) ?? false }
            return taken ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        id = nil
    }

    /// ⎋ cancels and ⌫ removes the shortcut. Keys the terminal needs for
    /// typing, without ⌘ or ⌃, beep. The menus never see them.
    private func take(_ event: NSEvent) -> Bool {
        guard let id else { return false }
        let plain = event.modifierFlags.intersection(KeyCombo.usedModifiers).isEmpty
        if plain, event.keyCode == UInt16(kVK_Escape) {
            stop()
        } else if plain, event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
            record(id, .empty)
            stop()
        } else if let combo = KeyCombo(event: event), combo.isUsable {
            record(id, combo)
            stop()
        } else {
            NSSound.beep()
        }
        return true
    }
}

struct ShortcutsSettingsView: View {
    let bindings: KeyBindings
    let recorder: KeyRecorder
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    private struct Group: Identifiable {
        let menu: String
        var entries: [KeyBindings.Entry]
        var id: String { menu }
    }

    private var groups: [Group] {
        let words = search.lowercased().split(separator: " ")
        var groups: [Group] = []
        for entry in bindings.settingsEntries {
            let text = "\(entry.menu) \(entry.title) \(bindings.combo(entry.id).text)".lowercased()
            guard words.allSatisfy({ text.contains($0) }) else { continue }
            if groups.last?.menu == entry.menu {
                groups[groups.count - 1].entries.append(entry)
            } else {
                groups.append(Group(menu: entry.menu, entries: [entry]))
            }
        }
        return groups
    }

    var body: some View {
        let look = Look.shared
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Search", text: $search)
                    .font(.system(size: 12))
                    .focused($searchFocused)
                    .lookField(isFocused: searchFocused, systemImage: "magnifyingglass")
                Button("Reset All") { bindings.resetAll() }
                    .buttonStyle(SettingsButtonStyle())
                    .disabled(bindings.overrides.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Rectangle().fill(look.divider).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(groups) { group in
                        SettingsSection(group.menu) {
                            ForEach(group.entries) { entry in
                                ShortcutRow(entry: entry, bindings: bindings, recorder: recorder)
                            }
                        }
                    }
                    if groups.isEmpty {
                        Text("No command matches.")
                            .font(.system(size: 12))
                            .foregroundStyle(look.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
            }
            Rectangle().fill(look.divider).frame(height: 1)
            Text("Click a shortcut and type the new keys. Delete removes it, Esc cancels. "
                + "The keys of the terminal and the lists stay as they are; Help › Keyboard Shortcuts lists them.")
                .font(.system(size: 11))
                .foregroundStyle(look.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .background(look.background)
        .onDisappear { recorder.stop() }
    }
}

private struct ShortcutRow: View {
    let entry: KeyBindings.Entry
    let bindings: KeyBindings
    let recorder: KeyRecorder
    @State private var hovered = false

    var body: some View {
        let look = Look.shared
        let combo = bindings.combo(entry.id)
        let recording = recorder.id == entry.id
        let warning = bindings.problems[entry.id] ?? bindings.conflict(entry.id)
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(.system(size: 12.5))
                if entry.isGlobal {
                    Text("Works in every app. The default comes from the terminal config.")
                        .font(.system(size: 11))
                        .foregroundStyle(look.secondary)
                }
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(look.yellow)
                }
            }
            Spacer(minLength: 8)
            if bindings.isChanged(entry.id) {
                iconButton("arrow.uturn.backward",
                           help: entry.defaultCombo.isNone ? "Back to no shortcut" : "Back to \(entry.defaultCombo.text)") {
                    bindings.set(entry.id, nil)
                }
            }
            Button {
                recording ? recorder.stop() : recorder.start(entry.id)
            } label: {
                Text(recording ? "Type keys…" : combo.isNone ? "None" : combo.text)
                    .font(.system(size: 12))
                    .foregroundStyle(recording ? look.accent : combo.isNone ? look.faint : look.text)
                    .frame(minWidth: 92)
                    .frame(height: 22)
                    .background(look.fieldBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(recording ? look.accent.opacity(0.75) : look.divider, lineWidth: recording ? 1.5 : 1)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Click and type the new shortcut")
            iconButton("xmark", help: "Remove the shortcut") { bindings.set(entry.id, .empty) }
                .disabled(combo.isNone)
                .opacity(combo.isNone ? 0 : 1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(hovered ? look.hover : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onHover { hovered = $0 }
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Look.shared.secondary)
                .frame(width: 16, height: 16)
        }
        .buttonStyle(GitForkHoverButtonStyle(.icon))
        .help(help)
    }
}

// MARK: - Window

/// Which tab Settings shows.
@MainActor
@Observable
final class SettingsTabs {
    enum Tab: String, CaseIterable {
        case general = "General", appearance = "Appearance", agents = "Agents", shortcuts = "Shortcuts"

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "paintpalette"
            case .agents: "sparkles"
            case .shortcuts: "keyboard"
            }
        }
    }

    var tab = Tab.general
}

private struct SettingsView: View {
    let tabs: SettingsTabs
    let general: GeneralSettings
    let bindings: KeyBindings
    let recorder: KeyRecorder

    var body: some View {
        let look = Look.shared
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(SettingsTabs.Tab.allCases, id: \.self) { tab in
                    Button {
                        tabs.tab = tab
                    } label: {
                        Label(tab.rawValue, systemImage: tab.symbol)
                            .font(.system(size: 12, weight: tabs.tab == tab ? .medium : .regular))
                            .foregroundStyle(tabs.tab == tab ? look.text : look.secondary)
                    }
                    .buttonStyle(GitForkHoverButtonStyle(.row(isSelected: tabs.tab == tab)))
                    .focusEffectDisabled()
                    .fixedSize()
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)
            Rectangle().fill(look.divider).frame(height: 1)
            switch tabs.tab {
            case .general: GeneralSettingsView(model: general)
            case .appearance: AppearanceSettingsView(model: general)
            case .agents: AgentsSettingsView(model: general)
            case .shortcuts: ShortcutsSettingsView(bindings: bindings, recorder: recorder)
            }
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 600)
        .background(look.background)
        .lookWindowStyle()
        .onChange(of: tabs.tab) { _, _ in recorder.stop() }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let tabs = SettingsTabs()
    private let general: GeneralSettings
    private let recorder = KeyRecorder()
    private var escMonitor: Any?

    init(bindings: KeyBindings, general: GeneralSettings) {
        self.general = general
        recorder.record = { [weak bindings] id, combo in bindings?.set(id, combo) }
        let host = NSHostingController(rootView: SettingsView(tabs: tabs, general: general, bindings: bindings, recorder: recorder))
        // This resizable window owns its size.
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.contentMinSize = NSSize(width: 520, height: 420)
        window.setContentSize(NSSize(width: 560, height: 600))
        window.setFrameAutosaveName("agentz.settings")
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let closed = MainActor.assumeIsolated { self?.closeOnEscape(event) ?? false }
            return closed ? nil : event
        }
    }

    deinit {
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
    }

    /// ⎋ closes Settings, even from a text field, unless a shortcut is
    /// waiting for keys: then it cancels that.
    private func closeOnEscape(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, recorder.id == nil,
              event.keyCode == UInt16(kVK_Escape),
              event.modifierFlags.intersection(KeyCombo.usedModifiers).isEmpty else { return false }
        window.performClose(nil)
        return true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    func show(_ tab: SettingsTabs.Tab? = nil) {
        if let tab { tabs.tab = tab }
        general.reload()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_: Notification) { general.reload() }
    func windowDidResignKey(_: Notification) { recorder.stop() }
    func windowWillClose(_: Notification) { window?.makeFirstResponder(nil) }
}
