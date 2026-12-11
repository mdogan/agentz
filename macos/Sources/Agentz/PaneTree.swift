import AgentzCore
import CoreGraphics

/// How the pane area is cut up, as in Ghostty: one pane, or a split into
/// two parts, side by side or one above the other, each of them a pane or
/// a split itself.
///
/// The panes are numbered left or top first, part by part: in `A | (B / C)`
/// A is 0, B is 1 and C is 2.
indirect enum PaneNode: Equatable {
    /// The tab it shows, by its own key. Nil for a pane with no terminal.
    case pane(SessionKey?)
    /// `ratio` is the first part's share of the width or height.
    case split(SplitDirection, ratio: CGFloat, PaneNode, PaneNode)

    /// The tab in each pane, in pane order.
    var keys: [SessionKey?] {
        switch self {
        case let .pane(key): [key]
        case let .split(_, _, a, b): a.keys + b.keys
        }
    }

    var count: Int {
        switch self {
        case .pane: 1
        case let .split(_, _, a, b): a.count + b.count
        }
    }

    /// The same panes with other tabs: `keys`, in pane order.
    func with(keys: [SessionKey?]) -> PaneNode {
        var rest = keys[...]
        return replacing(&rest)
    }

    private func replacing(_ keys: inout ArraySlice<SessionKey?>) -> PaneNode {
        switch self {
        case let .pane(old): return .pane(keys.popFirst() ?? old)
        case let .split(d, r, a, b):
            let first = a.replacing(&keys)
            return .split(d, ratio: r, first, b.replacing(&keys))
        }
    }

    /// Pane `i` split in two, evenly: the pane as it was, and a new one
    /// with `key`, after it or `before` it.
    func splitting(_ i: Int, _ direction: SplitDirection, before: Bool, key: SessionKey?) -> PaneNode {
        inserting(.pane(key), beside: i, direction: direction, before: before)
    }

    func inserting(_ new: PaneNode, beside i: Int, direction: SplitDirection, before: Bool) -> PaneNode {
        switch self {
        case .pane:
            return before ? .split(direction, ratio: 0.5, new, self) : .split(direction, ratio: 0.5, self, new)
        case let .split(d, r, a, b):
            return i < a.count
                ? .split(d, ratio: r, a.inserting(new, beside: i, direction: direction, before: before), b)
                : .split(d, ratio: r, a, b.inserting(new, beside: i - a.count, direction: direction, before: before))
        }
    }

    /// Without pane `i`: the other part of the split it was in takes the
    /// split's place. Nil if it is the only pane.
    func removing(_ i: Int) -> PaneNode? {
        guard case let .split(d, r, a, b) = self else { return nil }
        if i < a.count {
            return a.removing(i).map { .split(d, ratio: r, $0, b) } ?? b
        }
        return b.removing(i - a.count).map { .split(d, ratio: r, a, $0) } ?? a
    }

    /// With the split at `path` given a new ratio. A path picks a part at
    /// each split on the way: 0 for the first, 1 for the second.
    func setting(ratio: CGFloat, at path: [Int]) -> PaneNode {
        guard case let .split(d, r, a, b) = self else { return self }
        guard let step = path.first else { return .split(d, ratio: ratio, a, b) }
        let rest = Array(path.dropFirst())
        return step == 0
            ? .split(d, ratio: r, a.setting(ratio: ratio, at: rest), b)
            : .split(d, ratio: r, a, b.setting(ratio: ratio, at: rest))
    }

    /// Every split's ratio set so the panes in a row or column share the
    /// space evenly: in `A | (B | C)` each gets a third of the width.
    var evened: PaneNode {
        guard case let .split(d, _, a, b) = self else { return self }
        let wa = a.weight(d), wb = b.weight(d)
        return .split(d, ratio: wa / (wa + wb), a.evened, b.evened)
    }

    /// How many panes it has next to each other in `direction`.
    private func weight(_ direction: SplitDirection) -> CGFloat {
        guard case let .split(d, _, a, b) = self, d == direction else { return 1 }
        return a.weight(d) + b.weight(d)
    }

    /// Each pane's frame in `rect`, in pane order, in AppKit's coordinates
    /// (y goes up). `line` is how thick the line between two parts is.
    /// With `whole`, the parts are whole points, so the views are sharp.
    func frames(in rect: CGRect, line: (SplitDirection) -> CGFloat = { _ in 0 }, whole: Bool = true) -> [CGRect] {
        switch self {
        case .pane: return [rect]
        case let .split(d, r, a, b):
            let (ra, rb) = Self.parts(of: rect, d, ratio: r, line: line(d), whole: whole)
            return a.frames(in: ra, line: line, whole: whole) + b.frames(in: rb, line: line, whole: whole)
        }
    }

    /// Every split's line, parent first.
    func dividers(in rect: CGRect, line: (SplitDirection) -> CGFloat, path: [Int] = []) -> [PaneDividerPlace] {
        guard case let .split(d, r, a, b) = self else { return [] }
        let (ra, rb) = Self.parts(of: rect, d, ratio: r, line: line(d), whole: true)
        let lineRect = switch d {
        case .right: CGRect(x: ra.maxX, y: rect.minY, width: rb.minX - ra.maxX, height: rect.height)
        case .down: CGRect(x: rect.minX, y: rb.maxY, width: rect.width, height: ra.minY - rb.maxY)
        }
        return [PaneDividerPlace(path: path, direction: d, area: rect, line: lineRect)]
            + a.dividers(in: ra, line: line, path: path + [0])
            + b.dividers(in: rb, line: line, path: path + [1])
    }

    /// The two parts of `rect`: left and right, or top and bottom, with
    /// the line between them.
    private static func parts(of rect: CGRect, _ d: SplitDirection, ratio: CGFloat, line: CGFloat, whole: Bool) -> (CGRect, CGRect) {
        func size(_ length: CGFloat) -> CGFloat {
            let first = (length - line) * ratio
            return whole ? first.rounded() : first
        }
        switch d {
        case .right:
            let first = size(rect.width)
            return (
                CGRect(x: rect.minX, y: rect.minY, width: first, height: rect.height),
                CGRect(x: rect.minX + first + line, y: rect.minY, width: max(rect.width - first - line, 0), height: rect.height)
            )
        case .down:
            let first = size(rect.height)
            return (
                CGRect(x: rect.minX, y: rect.maxY - first, width: rect.width, height: first),
                CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(rect.height - first - line, 0))
            )
        }
    }

    /// The panes and splits, parent before its parts, for saving. Each
    /// pane's tab goes in a list of its own, in pane order.
    var saved: [SavedPaneNode] {
        switch self {
        case .pane: [.pane]
        case let .split(d, r, a, b): [.split(direction: d, ratio: Double(r))] + a.saved + b.saved
        }
    }

    /// The tree `saved` made, with `keys` in its panes. Nil if they don't
    /// fit together.
    init?(saved: [SavedPaneNode], keys: [SessionKey?]) {
        var nodes = saved[...], keys = keys[...]
        guard let node = Self.read(&nodes, &keys), nodes.isEmpty, keys.isEmpty else { return nil }
        self = node
    }

    private static func read(_ nodes: inout ArraySlice<SavedPaneNode>, _ keys: inout ArraySlice<SessionKey?>) -> PaneNode? {
        switch nodes.popFirst() {
        case nil: return nil
        case .pane:
            guard let key = keys.popFirst() else { return nil }
            return .pane(key)
        case let .split(direction, ratio):
            guard let a = read(&nodes, &keys), let b = read(&nodes, &keys) else { return nil }
            return .split(direction, ratio: min(max(CGFloat(ratio), 0.05), 0.95), a, b)
        }
    }
}

/// Where the line of one split is.
struct PaneDividerPlace: Equatable {
    /// Which split, as `PaneNode.setting(ratio:at:)` takes it.
    var path: [Int]
    var direction: SplitDirection
    /// The split's whole frame, both parts and the line.
    var area: CGRect
    var line: CGRect
}

/// A way to move from one pane to another next to it.
enum PaneSide: CaseIterable {
    case left, right, up, down
}

/// What the pane area shows: one tab, or several after splitting.
///
/// A split works like a tab with several panes. Picking a session outside
/// it shows that session on its own, and the split waits off screen, as it
/// was, until one of its sessions is picked again.
struct PaneLayout: Equatable {
    var root: PaneNode = .pane(nil)
    /// The pane the user works in. ⌘N there starts an agent in place of an
    /// idle shell, and an empty one shows what the list picks.
    var focused = 0

    init(root: PaneNode = .pane(nil), focused: Int = 0) {
        self.root = root
        self.focused = focused
    }

    /// One pane, or two split `split`.
    init(keys: [SessionKey?], split: SplitDirection? = nil, focused: Int = 0, ratio: CGFloat = 0.5) {
        if let split, keys.count == 2 {
            root = .split(split, ratio: ratio, .pane(keys[0]), .pane(keys[1]))
        } else {
            root = .pane(keys.first ?? nil)
        }
        self.focused = min(focused, root.count - 1)
    }

    /// The tab in each pane, by its own key, left or top first.
    var keys: [SessionKey?] {
        get { root.keys }
        set { root = root.with(keys: newValue) }
    }

    var count: Int { root.count }
    var isSplit: Bool { count > 1 }

    /// How the whole pane area is split. Nil with one pane.
    var split: SplitDirection? {
        if case let .split(d, _, _, _) = root { return d }
        return nil
    }

    var current: SessionKey? {
        get { keys[focused] }
        set { keys[focused] = newValue }
    }

    /// The tabs in the panes the user does not work in.
    var others: [SessionKey] {
        keys.enumerated().compactMap { $0.offset == focused ? nil : $0.element }
    }

    /// Splits pane `i` in two. The new pane, empty, gets the focus.
    mutating func split(_ i: Int, _ direction: SplitDirection, before: Bool = false) {
        root = root.splitting(i, direction, before: before, key: nil)
        focused = before ? i : i + 1
    }

    /// Drops pane `i`; the other part of its split takes the room. Its
    /// neighbor in that part gets the focus if it had it.
    mutating func remove(_ i: Int) {
        guard let wasFirst = Self.isFirstPart(i, of: root), let rest = root.removing(i) else { return }
        root = rest
        if focused > i {
            focused -= 1
        } else if focused == i {
            // The part that took its place starts at `i` when it came after
            // it; else it ends right before `i`.
            focused = wasFirst ? i : i - 1
        }
        focused = min(max(focused, 0), count - 1)
    }

    /// True if pane `i` is the first part of the split right above it,
    /// false if the second. Nil with no split above it.
    private static func isFirstPart(_ i: Int, of node: PaneNode) -> Bool? {
        guard case let .split(_, _, a, b) = node else { return nil }
        if i < a.count {
            if case .pane = a { return true }
            return isFirstPart(i, of: a)
        }
        if case .pane = b { return false }
        return isFirstPart(i - a.count, of: b)
    }

    /// The panes' frames, as shares of the pane area.
    var unitFrames: [CGRect] {
        root.frames(in: CGRect(x: 0, y: 0, width: 1, height: 1), whole: false)
    }

    /// The pane next to pane `i` on `side`: the one that shares the most of
    /// that edge with it. Nil at the pane area's edge.
    func neighbor(of i: Int, _ side: PaneSide) -> Int? {
        let frames = unitFrames
        guard frames.indices.contains(i) else { return nil }
        let from = frames[i]
        let close: CGFloat = 0.0001
        var best: (index: Int, overlap: CGFloat)?
        for (j, f) in frames.enumerated() where j != i {
            let touches = switch side {
            case .left: abs(f.maxX - from.minX) < close
            case .right: abs(f.minX - from.maxX) < close
            case .up: abs(f.minY - from.maxY) < close
            case .down: abs(f.maxY - from.minY) < close
            }
            guard touches else { continue }
            let overlap = side == .left || side == .right
                ? min(f.maxY, from.maxY) - max(f.minY, from.minY)
                : min(f.maxX, from.maxX) - max(f.minX, from.minX)
            if overlap > close, overlap > best?.overlap ?? 0 { best = (j, overlap) }
        }
        return best?.index
    }
}
