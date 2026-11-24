import AgentzCore
import CoreGraphics
import Testing
@testable import agentz

struct PaneTreeTests {
    private let a = SessionKey(.shell, "a"), b = SessionKey(.shell, "b"), c = SessionKey(.shell, "c"), d = SessionKey(.shell, "d")

    /// `A | (B / C)`, focused on B.
    private var threePanes: PaneLayout {
        var layout = PaneLayout(keys: [a])
        layout.split(0, .right)
        layout.current = b
        layout.split(1, .down)
        layout.current = c
        layout.focused = 1
        return layout
    }

    @Test func splittingTheFocusedPaneNestsIt() {
        let layout = threePanes
        #expect(layout.keys == [a, b, c])
        #expect(layout.root == .split(.right, ratio: 0.5, .pane(a), .split(.down, ratio: 0.5, .pane(b), .pane(c))))
        #expect(layout.split == .right)
        #expect(layout.others == [a, c])
    }

    @Test func splittingBeforeAPanePutsTheNewOneFirst() {
        var layout = PaneLayout(keys: [a])
        layout.split(0, .down, before: true)
        #expect(layout.keys == [nil, a])
        #expect(layout.focused == 0)
    }

    @Test func framesFollowTheTree() {
        let frames = threePanes.unitFrames
        #expect(frames[0] == CGRect(x: 0, y: 0, width: 0.5, height: 1))
        // y goes up: B is on top.
        #expect(frames[1] == CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        #expect(frames[2] == CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
    }

    @Test func framesLeaveRoomForTheLines() {
        let frames = threePanes.root.frames(in: CGRect(x: 0, y: 0, width: 201, height: 102)) { $0 == .down ? 2 : 1 }
        #expect(frames[0].width + 1 + frames[1].width == 201)
        #expect(frames[1].height + 2 + frames[2].height == 102)
        let dividers = threePanes.root.dividers(in: CGRect(x: 0, y: 0, width: 201, height: 102)) { $0 == .down ? 2 : 1 }
        #expect(dividers.map(\.path) == [[], [1]])
        #expect(dividers[1].area == CGRect(x: 101, y: 0, width: 100, height: 102))
        #expect(dividers[1].line == CGRect(x: 101, y: 50, width: 100, height: 2))
    }

    @Test func removingAPaneGivesItsRoomToItsSibling() {
        var layout = threePanes
        layout.remove(1)
        #expect(layout.root == .split(.right, ratio: 0.5, .pane(a), .pane(c)))
        // The pane that took its place gets the focus.
        #expect(layout.focused == 1)
        layout.remove(0)
        #expect(layout.root == .pane(c))
        #expect(layout.focused == 0)
        // The last pane stays.
        layout.remove(0)
        #expect(layout.root == .pane(c))
    }

    @Test func removingASecondPartFocusesTheFirst() {
        var layout = threePanes
        layout.focused = 2
        layout.remove(2)
        #expect(layout.keys == [a, b])
        #expect(layout.focused == 1)
        var other = threePanes
        other.focused = 2
        other.remove(0)
        #expect(other.keys == [b, c])
        #expect(other.focused == 1)
    }

    @Test func keysCanBeReplacedInOrder() {
        var layout = threePanes
        layout.keys[2] = d
        #expect(layout.keys == [a, b, d])
        #expect(layout.root.count == 3)
    }

    @Test func evenSharesRowsAndColumns() {
        // A | B | C, nested as A | (B | C).
        let root = PaneNode.split(.right, ratio: 0.5, .pane(a), .split(.right, ratio: 0.8, .pane(b), .pane(c)))
        let widths = root.evened.frames(in: CGRect(x: 0, y: 0, width: 1, height: 1), whole: false).map(\.width)
        for width in widths {
            #expect(abs(width - 1.0 / 3) < 0.0001)
        }
        // A beside B over C: half and half.
        #expect(PaneNode.split(.right, ratio: 0.2, .pane(a), .split(.down, ratio: 0.9, .pane(b), .pane(c))).evened
            == .split(.right, ratio: 0.5, .pane(a), .split(.down, ratio: 0.5, .pane(b), .pane(c))))
    }

    @Test func settingARatioChangesOnlyThatSplit() {
        let root = threePanes.root.setting(ratio: 0.7, at: [1])
        #expect(root == .split(.right, ratio: 0.5, .pane(a), .split(.down, ratio: 0.7, .pane(b), .pane(c))))
    }

    @Test func neighborsBySide() {
        let layout = threePanes
        #expect(layout.neighbor(of: 0, .right) == 1)
        #expect(layout.neighbor(of: 0, .left) == nil)
        #expect(layout.neighbor(of: 1, .left) == 0)
        #expect(layout.neighbor(of: 2, .left) == 0)
        #expect(layout.neighbor(of: 1, .down) == 2)
        #expect(layout.neighbor(of: 2, .up) == 1)
        #expect(layout.neighbor(of: 1, .up) == nil)
    }

    @Test func neighborSharesTheMostOfTheEdge() {
        // (A / B) | C, with A taller than B: from C, left is A.
        let layout = PaneLayout(root: .split(.right, ratio: 0.5, .split(.down, ratio: 0.7, .pane(a), .pane(b)), .pane(c)))
        #expect(layout.neighbor(of: 2, .left) == 0)
    }

    @Test func savedTreeComesBack() {
        var layout = threePanes
        layout.root = layout.root.setting(ratio: 0.3, at: [])
        let saved = layout.root.saved
        #expect(saved == [.split(direction: .right, ratio: 0.3), .pane, .split(direction: .down, ratio: 0.5), .pane, .pane])
        #expect(PaneNode(saved: saved, keys: [a, nil, c]) == layout.root.with(keys: [a, nil, c]))
        // Too few or too many tabs for its panes.
        #expect(PaneNode(saved: saved, keys: [a, b]) == nil)
        #expect(PaneNode(saved: saved, keys: [a, b, c, d]) == nil)
        #expect(PaneNode(saved: [.split(direction: .down, ratio: 0.5), .pane], keys: [a]) == nil)
    }
}
