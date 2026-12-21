import Testing
@testable import FreefallCore

@Suite struct MappingAndPlanTests {
    let main = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2)

    @Test func frameSizeCapsLongEdge() {
        let (w, h) = Mapping.frameSize(widthPt: 1512, heightPt: 982, scale: 2)
        #expect(w == 1280)
        #expect(h == 831)
        let (w2, h2) = Mapping.frameSize(widthPt: 800, heightPt: 600, scale: 1)
        #expect(w2 == 800 && h2 == 600)
    }

    @Test func roundTripOnOffsetDisplays() throws {
        var count = 0
        var maxError = 0.0
        for scale in [1.0, 1.5, 2.0] {
            for (x, y, w, h) in [(0.0, 0.0, 1512.0, 982.0), (-1920, -325, 1920, 1080),
                                 (126.5, -901.5, 804, 901), (1640, 214, 355, 203)] {
                let display = DisplayGeometry(id: 3, x: x, y: y, widthPt: w, heightPt: h, scale: scale)
                let (width, height) = Mapping.frameSize(widthPt: w, heightPt: h, scale: scale)
                let m = Mapping(shotW: width, shotH: height, display: display)
                // The axes are separable, so check every row and column including the edges.
                for index in 0..<max(width, height) {
                    let i = index % width, j = index % height
                    let p = m.toGlobal(Double(i), Double(j))
                    let errorX = abs(p.x - x - w * (Double(i) + 0.5) / Double(width))
                    let errorY = abs(p.y - y - h * (Double(j) + 0.5) / Double(height))
                    maxError = max(maxError, errorX, errorY)
                    guard let pixel = m.toShot(p.x, p.y), pixel.x == i, pixel.y == j else {
                        Issue.record("Round trip failed at \(i),\(j) on \(display)")
                        return
                    }
                    count += 1
                }
                #expect(m.toShot(x + w, y) == nil)
                #expect(m.toShot(x, y + h) == nil)
            }
        }
        #expect(maxError <= 0.050000001)
        print("Mapped \(count) pixels. Maximum per-axis error \(maxError) points.")
    }

    @Test func toGlobalAndBack() {
        let m = Mapping(shotW: 1280, shotH: 831, display: main)
        let p = m.toGlobal(640, 415)
        #expect(abs(p.x - 756.6) < 0.2)
        #expect(abs(p.y - 491.0) < 0.6)
        let s = m.toShot(p.x, p.y)
        #expect(s?.x == 640)
        #expect(s?.y == 415)
        // clamps outside points
        let c = m.toGlobal(-50, 99999)
        #expect(c.x > 0 && c.y < 982)
    }

    @Test func secondaryDisplayWithNegativeOrigin() {
        let left = DisplayGeometry(id: 2, x: -1920, y: -200, widthPt: 1920, heightPt: 1080, scale: 1)
        let m = Mapping(shotW: 1280, shotH: 720, display: left)
        let p = m.toGlobal(0, 0)
        #expect(abs(p.x - (-1919.2)) < 0.1)
        #expect(abs(p.y - (-199.25)) < 0.06)
        #expect(m.toShot(10, 10) == nil)  // that point is on the main display
        #expect(left.contains(-5, 0))
        #expect(!left.contains(5, 0))
    }

    @Test func planClickAndDouble() throws {
        var held = HeldState()
        let m = Mapping(shotW: 1512, shotH: 982, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 1))
        let evs = try EventPlanner.plan(.click(x: 10, y: 20, button: .left, count: 1), mapping: m, held: &held)
        #expect(evs.map(\.kind) == [.mouseMove, .mouseDown, .mouseUp])
        #expect(evs[1].x == 10.5)
        let dbl = try EventPlanner.plan(.double(x: 10, y: 20), mapping: m, held: &held)
        #expect(dbl.filter { $0.kind == .mouseDown }.map(\.clickState) == [1, 2])
        #expect(throws: EventPlanner.PlanError.noMapping) { try EventPlanner.plan(.move(x: 1, y: 1), mapping: nil, held: &held) }
    }

    @Test func planPressWithHeldModifier() throws {
        var held = HeldState()
        _ = try EventPlanner.plan(.hold(key: "shift"), mapping: nil, held: &held)
        #expect(held.flags == 0x0002_0000)
        let evs = try EventPlanner.plan(.press(keys: ["cmd", "t"]), mapping: nil, held: &held)
        #expect(evs.map(\.describe) == [
            "key_down(cmd=0x37) flags=0x120000",
            "key_down(t=0x11) flags=0x120000",
            "key_up(t=0x11) flags=0x120000",
            "key_up(cmd=0x37) flags=0x20000",
        ])
    }

    @Test func holdMouseMakesMoveADrag() throws {
        var held = HeldState()
        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        _ = try EventPlanner.plan(.holdMouse(button: .left), mapping: m, held: &held)
        let mv = try EventPlanner.plan(.move(x: 50, y: 50), mapping: m, held: &held)
        #expect(mv.first?.kind == .mouseDrag)
        _ = try EventPlanner.plan(.hold(key: "cmd"), mapping: nil, held: &held)
        #expect(held.names == ["cmd", "mouse_left"])
        let rel = EventPlanner.releaseAll(&held)
        #expect(rel.map(\.kind) == [.mouseUp, .keyUp])
        #expect(held.isEmpty)
    }

    @Test func releaseAllAtThePressPointDragsBackThenLetsGoThere() {
        var held = HeldState()
        held.button = .left
        held.keys = ["shift"]
        let rel = EventPlanner.releaseAll(&held, at: (x: 10, y: 72))
        #expect(rel.map(\.kind) == [.mouseDrag, .mouseUp, .keyUp])
        #expect(rel[0].x == 10 && rel[0].y == 72 && rel[1].x == 10 && rel[1].y == 72)
        #expect(held.isEmpty)
    }

    @Test func typeChunksAt20UTF16Units() throws {
        var held = HeldState()
        let text = String(repeating: "a", count: 45)
        let evs = try EventPlanner.plan(.type(text: text), mapping: nil, held: &held)
        #expect(evs.map { $0.text?.count ?? 0 } == [20, 20, 5])
        // emoji are 2 UTF-16 units and must not be split
        let e = try EventPlanner.plan(.type(text: String(repeating: "\u{1F600}", count: 11)), mapping: nil, held: &held)
        #expect(e.map { $0.text?.utf16.count ?? 0 } == [20, 2])
    }

    /// A space posted by itself can press a focused button: every piece of
    /// typed text has a visible character in it.
    @Test func typedPiecesAreNeverOnlySpaces() throws {
        func pieces(_ text: String) throws -> [String] {
            var held = HeldState()
            return try EventPlanner.plan(.type(text: text), mapping: nil, held: &held).map { $0.text ?? "" }
        }
        func a(_ n: Int) -> String { String(repeating: "a", count: n) }
        func s(_ n: Int) -> String { String(repeating: " ", count: n) }
        #expect(try pieces("a b") == ["a b"])
        #expect(try pieces(a(20) + " ") == [a(19), "a "])
        #expect(try pieces(a(20) + " b") == [a(20), " b"])
        #expect(try pieces(a(20) + s(25) + "b") == [a(19), "a" + s(19), s(6) + "b"])
        #expect(try pieces(a(18) + s(10)) == [a(17), "a" + s(10)])
        #expect(try pieces(s(3)) == [s(3)] && pieces("") == [])
        for lead in 0...22 {
            for gap in 0...14 {
                for tail in [1, 19, 20, 21] {
                    for ch in ["x", "\u{1F600}"] {
                        let text = s(lead % 9) + String(repeating: ch, count: lead + 1) + s(gap) + a(tail) + s(gap)
                        let got = try pieces(text)
                        #expect(got.joined() == text)
                        #expect(got.allSatisfy { $0.utf16.count <= EventPlanner.typeChunk && !$0.allSatisfy(\.isWhitespace) }, "\(got)")
                    }
                }
            }
        }
    }

    @Test func scrollDirection() throws {
        var held = HeldState()
        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        let evs = try EventPlanner.plan(.scroll(x: 5, y: 5, dx: 0, dy: 120), mapping: m, held: &held)
        #expect(evs[1].dy == -3)
        let small = try EventPlanner.plan(.scroll(x: 5, y: 5, dx: 0, dy: -5), mapping: m, held: &held)
        #expect(small[1].dy == 1)
    }
}
