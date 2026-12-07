import AgentzCore
import AppKit
import SwiftUI

// MARK: - Places

/// What the user picked in `StartPicker`.
enum StartChoice {
    /// Start in `dir`. `repo` is the recent folder it is listed under,
    /// which becomes the most recent one.
    case folder(dir: String, repo: String)
    case newWorktree(RecentRepo)
    case openFolder
    case createFolder
}

/// A row of `StartPicker`.
struct StartPlace: Identifiable {
    let id: String
    let choice: StartChoice
    let title: String
    /// Dimmed after the title: the branch of a repo's main checkout.
    var branch: String?
    /// Dimmed at the right, e.g. `~/src`.
    var detail = ""
    let icon: String
    /// Under its repo, like a linked worktree.
    var indented = false
    /// Shown whatever the filter, like Open Folder….
    var always = false
    /// Stays above the scroll list, like Home and Projects Root.
    var pinned = false
    /// Shown only when the filter matches it, like the repos found under
    /// the projects root.
    var searchOnly = false
    /// What the filter looks in, lowercased.
    let words: String
    /// The recent repo or folder it is listed for, which ⌘⌫ removes.
    var recent: RecentRepo?

    /// True if each of `query`'s lowercased words is in it.
    func matches(_ query: [Substring]) -> Bool {
        query.allSatisfy { words.contains($0) }
    }

    static let home: StartPlace = {
        let dir = NSHomeDirectory()
        return StartPlace(id: dir, choice: .folder(dir: dir, repo: dir), title: "Home", detail: "~",
                          icon: "house", always: true, pinned: true, words: "home ~ \(dir)".lowercased())
    }()

    static func projectsRoot(_ dir: String) -> StartPlace {
        let path = tilde(dir)
        let title = baseName(dir)
        return StartPlace(
            id: dir,
            choice: .folder(dir: dir, repo: dir),
            title: title,
            detail: path,
            icon: "folder",
            always: true,
            pinned: true,
            words: "\(title) \(path) \(dir) projects root".lowercased()
        )
    }

    static let openFolder = StartPlace(id: "open", choice: .openFolder, title: "Open Folder…",
                                       icon: "ellipsis.circle", always: true, words: "open folder")
}

/// Home comes first (followed by the configured projects root folder, if any),
/// then the current folder, recent repos and their worktrees. The current
/// folder is selected even when it is a subfolder.
func startPlaces(here: String, recents: [String], projectsRoot: String? = nil) -> (places: [StartPlace], picked: String?) {
    // `here` last, so that a recent folder of the same repo stands for it.
    var repos = recentRepos(recents + [here])
    let hereRepo = repoIndex(containing: here, in: repos)
    if let i = hereRepo {
        repos.insert(repos.remove(at: i), at: 0)
    }
    let home = StartPlace.home
    var places = [home]
    let rootPlace: StartPlace? = normalizeDirectoryPath(projectsRoot).flatMap { dir in
        guard isDirectory(dir), !samePath(dir, home.id) else { return nil }
        return .projectsRoot(dir)
    }
    if let rootPlace {
        places.append(rootPlace)
    }
    let pinnedCount = places.count
    var picked: String? = samePath(here, home.id) ? home.id
        : (rootPlace.flatMap { samePath(here, $0.id) ? $0.id : nil })
    let isPinned: (String) -> Bool = { dir in
        samePath(dir, home.id) || (rootPlace.map { samePath(dir, $0.id) } ?? false)
    }
    for repo in repos {
        guard !repo.worktrees.isEmpty else {
            if isPinned(repo.dir) { continue }
            var place = folderPlace(repo.dir, repo: repo.dir)
            place.recent = repo
            places.append(place)
            if samePath(repo.dir, here) { picked = repo.dir }
            continue
        }
        for wt in repo.worktrees where !wt.bare && !wt.missing {
            if isPinned(wt.path) { continue }
            let path = tilde(wt.path)
            places.append(StartPlace(
                id: wt.path,
                choice: .folder(dir: wt.path, repo: repo.dir),
                title: wt.isMain ? repo.name : wt.label,
                branch: wt.isMain ? wt.label : nil,
                detail: wt.isMain ? repo.parent : path,
                icon: wt.isMain ? "folder" : "arrow.triangle.branch",
                indented: !wt.isMain,
                words: "\(repo.name) \(wt.label) \(path)".lowercased(),
                recent: repo
            ))
            if samePath(wt.path, here) { picked = wt.path }
        }
        places.append(StartPlace(
            id: "new-worktree:" + repo.root,
            choice: .newWorktree(repo),
            title: "New Worktree…",
            icon: "plus",
            indented: true,
            words: "\(repo.name) new worktree".lowercased(),
            recent: repo
        ))
    }
    if picked == nil, isDirectory(here) {
        places.insert(folderPlace(here, repo: hereRepo == nil ? here : repos[0].dir), at: pinnedCount)
        picked = here
    }
    places.append(.openFolder)
    places.append(StartPlace(
        id: "create", choice: .createFolder, title: "Create Folder…", icon: "folder.badge.plus", always: true, words: "create folder"
    ))
    return (places, picked)
}

/// `recents` without the folders `repo` stands for: the folder itself and,
/// for a git repo, any folder in one of its worktrees. Those would bring
/// the repo back.
func removingRecents(of repo: RecentRepo, from recents: [String]) -> [String] {
    recents.filter { dir in
        !samePath(dir, repo.dir) && worktree(containing: dir, in: repo.worktrees) == nil
    }
}

func normalizeDirectoryPath(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
        return nil
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardizedFileURL.path
}

/// The git repos under `root`, at most `maxDepth` folders down, sorted by
/// path. Does not look inside a repo, hidden folders, symlinks or
/// `node_modules`. `root` itself is left out.
func libraryRepos(under root: String, maxDepth: Int = 4) -> [String] {
    let fm = FileManager.default
    let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
    var repos: [String] = []
    var level = [URL(fileURLWithPath: root)]
    for _ in 0 ..< maxDepth where !level.isEmpty {
        var next: [URL] = []
        for dir in level {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { continue }
            for found in items {
                guard let values = try? found.resourceValues(forKeys: Set(keys)),
                      values.isDirectory == true, values.isSymbolicLink != true,
                      found.lastPathComponent != "node_modules" else { continue }
                // Under `root` as given: the listing may resolve /var to /private/var.
                let item = dir.appendingPathComponent(found.lastPathComponent)
                if fm.fileExists(atPath: item.appendingPathComponent(".git").path) {
                    repos.append(item.path)
                } else {
                    next.append(item)
                }
            }
        }
        level = next
    }
    return repos.sorted()
}

/// Rows for `repos` that `places` does not have yet. They show only when
/// the filter matches them.
func libraryPlaces(_ repos: [String], besides places: [StartPlace]) -> [StartPlace] {
    let listed = Set(places.compactMap { place -> String? in
        guard case let .folder(dir, _) = place.choice else { return nil }
        return realPath(dir) ?? dir
    })
    return repos
        .filter { !listed.contains(realPath($0) ?? $0) }
        .map { dir in
            var place = folderPlace(dir, repo: dir)
            place.searchOnly = true
            return place
        }
}

private func folderPlace(_ dir: String, repo: String) -> StartPlace {
    let parent = tilde((dir as NSString).deletingLastPathComponent)
    return StartPlace(
        id: dir,
        choice: .folder(dir: dir, repo: repo),
        title: baseName(dir),
        detail: parent,
        icon: "folder",
        words: "\(baseName(dir)) \(parent)".lowercased()
    )
}

/// The repo or folder `dir` is in, the deepest one if they nest.
private func repoIndex(containing dir: String, in repos: [RecentRepo]) -> Int? {
    let tops = repos.enumerated().compactMap { i, repo -> (Int, String)? in
        let top = repo.worktrees.isEmpty
            ? (pathStarts(dir, with: repo.root) || pathStarts(realPath(dir) ?? dir, with: repo.root) ? repo.root : nil)
            : worktree(containing: dir, in: repo.worktrees)?.path
        return top.map { (i, $0) }
    }
    return tops.max { $0.1.count < $1.1.count }?.0
}

private func samePath(_ a: String, _ b: String) -> Bool {
    a == b || (realPath(a) ?? a) == (realPath(b) ?? b)
}

// MARK: - Picker

/// Asks where to start a new session: ⌘N, ⇧⌘N and ⌘T. Typing narrows the
/// list, ↑ and ↓ pick a row, ↩ starts there and ⎋ closes it.
struct StartPicker: View {
    let agent: Agent
    let places: [StartPlace]
    /// The row picked at first.
    let picked: String?
    /// Where to look for more repos to search, off the main thread.
    var projectsRoot: String?
    /// Removes a recent repo or folder for good.
    var forget: (RecentRepo) -> Void = { _ in }
    let close: () -> Void
    let choose: (StartChoice) -> Void
    @State private var query = ""
    @State private var selection: String?
    /// ↩ may reach both the field and the Start button.
    @State private var done = false
    /// The repos found under `projectsRoot`, once the scan is done.
    @State private var library: [StartPlace] = []
    /// Roots of the recent repos removed while the picker shows.
    @State private var forgotten: Set<String> = []
    @State private var hovered: String?

    private static let rowHeight: CGFloat = 24

    private var words: [Substring] {
        query.lowercased().split(whereSeparator: \.isWhitespace)
    }

    /// The places, with the library rows before Open Folder….
    /// The places, less the recents removed.
    private var current: [StartPlace] {
        forgotten.isEmpty ? places : places.filter { $0.recent.map { !forgotten.contains($0.root) } ?? true }
    }

    private var all: [StartPlace] {
        let current = current
        guard !library.isEmpty else { return current }
        let at = current.firstIndex { $0.id == StartPlace.openFolder.id } ?? current.endIndex
        return Array(current[..<at]) + library + Array(current[at...])
    }

    private var shown: [StartPlace] {
        let words = words
        return words.isEmpty ? current.filter { !$0.searchOnly } : all.filter { $0.always || $0.matches(words) }
    }

    /// The row picked at first, while it is still there.
    private var firstPick: String? {
        let current = current
        return picked.flatMap { id in current.contains { $0.id == id } ? id : nil } ?? current.first?.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(agent == .shell ? "New Shell" : "New \(agent.displayName) Session").font(.headline)
            // The field keeps the keyboard while the sheet shows.
            PickerField(text: $query, prompt: "Folder, repo or branch", move: move, submit: submit, cancel: cancel, remove: removeSelected)
                .lookField(isFocused: true, systemImage: "magnifyingglass")
            list
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Start", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { selection = firstPick }
        .task { await loadLibrary() }
        .onChange(of: query) { pickFirstMatch() }
    }

    private func pickFirstMatch() {
        let words = words
        selection = words.isEmpty
            ? firstPick
            : (shown.first { $0.matches(words) } ?? .openFolder).id
    }

    /// ⌘⌫: removes the selected row's recent repo or folder, with its
    /// worktrees, and picks the row that takes its place. False when the
    /// row is not a recent one.
    private func removeSelected() -> Bool {
        guard let place = shown.first(where: { $0.id == selection }), place.recent != nil else { return false }
        remove(place)
        return true
    }

    private func remove(_ place: StartPlace) {
        guard let repo = place.recent else { return }
        let before = shown
        let at = before.firstIndex { $0.id == place.id } ?? 0
        forgotten.insert(repo.root)
        forget(repo)
        let after = shown
        let left = Set(after.map(\.id))
        // The next row that is still there, else the one before.
        let next = before[at...].first { left.contains($0.id) } ?? before[..<at].last { left.contains($0.id) }
        selection = next?.id ?? firstPick
    }

    private func loadLibrary() async {
        guard let root = projectsRoot else { return }
        let repos = await Task.detached(priority: .userInitiated) { libraryRepos(under: root) }.value
        library = libraryPlaces(repos, besides: places)
        // A match may have come in for what is typed already.
        if !words.isEmpty, selection == StartPlace.openFolder.id { pickFirstMatch() }
    }

    private var list: some View {
        // As high as all rows, up to a point, and the same while filtering.
        // With a projects root to search, high enough to show some matches.
        let rows = places.filter { !$0.searchOnly }.count
        let height = min(CGFloat(projectsRoot == nil ? rows : max(rows, 12)) * Self.rowHeight + 17, 360)
        let pinned = shown.prefix { $0.pinned }
        let scrollable = shown.drop { $0.pinned }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(pinned) { place in
                row(place)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(scrollable) { place in
                            if place.id == StartPlace.openFolder.id {
                                Divider().padding(.vertical, 4)
                            }
                            row(place).id(place.id)
                        }
                    }
                }
                .onChange(of: selection) { _, id in
                    if let id, !pinned.contains(where: { $0.id == id }) { proxy.scrollTo(id) }
                }
            }
        }
        .padding(4)
        .frame(height: height)
        .background(Look.shared.fieldBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Look.shared.divider))
    }

    private func row(_ place: StartPlace) -> some View {
        let look = Look.shared
        let selected = place.id == selection
        return HStack(spacing: 6) {
            Image(systemName: place.icon)
                .foregroundStyle(look.secondary)
                .frame(width: 16)
            Text(place.title)
                .lineLimit(1)
                .layoutPriority(1)
            if let branch = place.branch {
                Text(branch).foregroundStyle(look.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            Text(place.detail)
                .foregroundStyle(look.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let repo = place.recent, !place.indented, hovered == place.id {
                Button { remove(place) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(look.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Remove \(repo.name) from recent projects (⌘⌫)")
            }
        }
        .foregroundStyle(look.text)
        .padding(.leading, place.indented ? 26 : 6)
        .padding(.trailing, 6)
        .frame(height: Self.rowHeight)
        .background(selected ? look.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = place.id } else if hovered == place.id { hovered = nil }
        }
        .onTapGesture {
            selection = place.id
            submit()
        }
        .help(place.detail)
    }

    private func move(_ delta: Int) {
        let ids = shown.map(\.id)
        guard !ids.isEmpty else { return }
        let at = selection.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? -1 : ids.count)
        selection = ids[min(max(at + delta, 0), ids.count - 1)]
    }

    private func submit() {
        guard !done, let place = shown.first(where: { $0.id == selection }) else { return }
        done = true
        choose(place.choice)
    }

    private func cancel() {
        guard !done else { return }
        done = true
        close()
    }
}

/// The picker's filter. ↑ and ↓ move in the list, ↩ submits and ⎋ closes,
/// while the keyboard stays in the field.
struct PickerField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void
    /// ⌘⌫. False leaves it to the field.
    var remove: () -> Bool = { false }

    func makeNSView(context: Context) -> NSTextField {
        let field = FirstField(string: text)
        field.placeholderString = prompt
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.setAccessibilityLabel(prompt)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.field = self
        if field.stringValue != text { field.stringValue = text }
        field.textColor = NSColor(Look.shared.colors.foreground)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: PickerField

        init(_ field: PickerField) {
            self.field = field
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextField else { return }
            field.text = view.stringValue
        }

        func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                field.move(-1)
            case #selector(NSResponder.moveDown(_:)):
                field.move(1)
            case #selector(NSResponder.insertNewline(_:)):
                field.submit()
            case #selector(NSResponder.cancelOperation(_:)):
                field.cancel()
            case #selector(NSResponder.deleteToBeginningOfLine(_:)):
                return field.remove()
            default:
                return false
            }
            return true
        }
    }
}

/// Takes the keyboard once it is in a window.
private final class FirstField: NSTextField {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }
}
