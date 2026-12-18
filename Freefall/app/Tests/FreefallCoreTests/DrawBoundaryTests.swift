import Testing
@testable import FreefallCore

@Suite struct DrawBoundaryTests {
    private func rejected(_ s: String) -> Bool {
        if case .rejected? = CommandParser.parse(s, width: 96, height: 64)?.result { return true }
        return false
    }

    @Test func malformedOptionsNeverTrapOrChangeAnId() {
        for line in ["box #2", "ink circle 2 3 1", "erase @a", "pen 2 3 1 1", #"answer "hint""#] {
            for option in ["=", "==", "=id=B", "=color=red", "id=", "color="] {
                #expect(rejected(line + " " + option))
            }
        }
        #expect(CommandParser.parse("box #2 id=B color=red")?.command ==
                .draw(DrawSpec(shape: .box, element: 2, id: "B", color: "red")))
    }

    @Test func textMustRemainVisibleAfterStrippingLinks() {
        for prefix in ["answer", "card #1"] {
            for text in ["[](a)", "[  ](b)", "[](a) [](b)"] {
                #expect(rejected(prefix + " \"" + text + "\""))
            }
        }
        #expect(CommandParser.parse(#"answer "[a](b)""#)?.command == .draw(DrawSpec(shape: .answer, text: "a")))
    }

    @Test func rectangleEdgesAndEraseByName() {
        #expect(CommandParser.parse("erase @old")?.command == .draw(DrawSpec(shape: .erase, id: "old")))
        for name in ["box", "highlight", "ellipse", "erase"] {
            for tail in ["0 0 1", "0 0 -1 1", "0 0 1 0", "95 63 2 1", "95 63 1 2", "1 1 2147483647 1"] {
                #expect(rejected(name + " " + tail))
            }
            #expect(CommandParser.parse(name + " 95 63 1 1", width: 96, height: 64)?.command != nil)
        }
    }

    @Test func invalidPublicPathSpecsAreNotPartiallyPlaced() {
        let m = Mapping(shotW: 96, shotH: 64, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 96, heightPt: 64, scale: 1))
        for shape in [DrawShape.pen, .marker, .stroke] {
            let limit = shape.isInk ? 2 + 2 * DrawLimits.maxInkMoves : 2 * DrawLimits.maxStrokePoints
            for n in [0, 1, 2, 3, 5, limit - 1, limit + 2] {
                #expect(DrawGeometry.place(DrawSpec(shape: shape, nums: Array(repeating: 1, count: n)), mapping: m) == nil)
            }
            #expect(DrawGeometry.place(DrawSpec(shape: shape, nums: Array(repeating: 0, count: limit)), mapping: m)?.points.count == limit / 2)
            guard shape.isInk else { continue }
            for bad in [[Int.max, 0, 1, 0], [0, Int.min, 0, -1], [0, 1, Int.max, 0, 1, 0]] {
                #expect(DrawGeometry.place(DrawSpec(shape: shape, nums: bad), mapping: m) == nil)
            }
        }
    }
}
