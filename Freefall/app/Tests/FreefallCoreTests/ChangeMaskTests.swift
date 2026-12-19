import Testing
@testable import FreefallCore

/// 0.2.41 live: an animation at one side of the screen and a menu-bar change
/// at the other made one bounding box that covered the target between them.
@Suite struct ChangeMaskTests {
    /// A 1280 x 800 frame on a 256 x 160 grid (5 px cells) with changes at `cells`.
    func mask(_ cells: [(Int, Int)]) -> ChangeMask {
        var m = ChangeMask(cols: 256, rows: 160, width: 1280, height: 800)
        for (c, r) in cells { m.set(col: c, row: r) }
        return m
    }

    @Test func twoDistantChangesDoNotCoverATargetBetweenThem() {
        var h = FrameHistory()
        h.record(seq: 1, ts: 0, changedRect: [0, 0, 1280, 800])
        // Cells at (10,4) and (230,150): the box spans almost the whole frame.
        h.record(seq: 2, ts: 0.1, changedRect: [50, 20, 1105, 735], mask: mask([(10, 4), (230, 150)]))
        #expect(!h.isStale(seq: 1, now: 0.2, point: (640, 400)))
        // Without cells the same rectangle still counts, as before.
        var plain = FrameHistory()
        plain.record(seq: 1, ts: 0, changedRect: [0, 0, 1280, 800])
        plain.record(seq: 2, ts: 0.1, changedRect: [50, 20, 1105, 735])
        #expect(plain.isStale(seq: 1, now: 0.2, point: (640, 400)))
    }

    @Test func aChangeWithinTheMarginIsStale() {
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0, changedRect: [0, 0, 1280, 800])
        h.record(seq: 2, ts: 0.1, changedRect: [50, 20, 1105, 735], mask: mask([(10, 4), (128, 80), (230, 150)]))
        #expect(h.isStale(seq: 1, now: 0.2, point: (642, 402)))  // on the changed cell
        // An old frame uses the wide margin (48 px): ten cells away still counts.
        h.record(seq: 3, ts: 3, changedRect: [700, 400, 5, 5], mask: mask([(140, 80)]))
        #expect(h.isStale(seq: 2, now: 3.1, point: (660, 402)))
        #expect(!h.isStale(seq: 2, now: 3.1, point: (600, 402)))
    }

    /// A fresh command inside a changed rectangle: a changed cell up to 32 px
    /// from the point still counts (a label a cell or two away), not only within 8 px.
    @Test func cellsCountOutToThirtyTwoPixelsForAFreshCommand() {
        func history(_ cells: [(Int, Int)]) -> FrameHistory {
            var h = FrameHistory()
            h.record(seq: 1, ts: 0, changedRect: [0, 0, 1280, 800])
            h.record(seq: 2, ts: 0.1, changedRect: [0, 0, 1280, 800], mask: mask(cells))
            return h
        }
        let point = (x: 640, y: 400)
        #expect(history([(132, 80)]).isStale(seq: 1, now: 0.2, point: point))  // 20 px right
        #expect(history([(134, 80)]).isStale(seq: 1, now: 0.2, point: point))  // 30 px right
        #expect(history([(128, 74)]).isStale(seq: 1, now: 0.2, point: point))  // 25-30 px up
        // Only beyond 32 px: it runs, and only because of the cells.
        let far = history([(135, 80), (120, 80), (128, 87)]).check(seq: 1, now: 0.2, point: point)
        #expect(!far.stale && far.cellsPassed)
        // Outside the rectangle the cells are never read.
        var outside = FrameHistory()
        outside.record(seq: 1, ts: 0, changedRect: [0, 0, 1280, 800])
        outside.record(seq: 2, ts: 0.1, changedRect: [0, 0, 100, 100], mask: mask([(19, 19)]))
        let away = outside.check(seq: 1, now: 0.2, point: point)
        #expect(!away.stale && !away.cellsPassed)
    }

    @Test func aFullRepaintCarriesNoCellsAndStaysStale() {
        var h = FrameHistory()
        h.record(seq: 1, ts: 0, changedRect: [0, 0, 1280, 800])
        h.record(seq: 2, ts: 0.1, changedRect: nil, mask: mask([]))
        #expect(h.entries.last?.mask == nil)
        #expect(h.isStale(seq: 1, now: 0.2, point: (5, 5)))
    }

    @Test func cellsCoverTheirPixels() {
        let m = mask([(0, 0), (255, 159)])
        #expect(m.any(x0: 0, y0: 0, x1: 4.9, y1: 4.9))
        #expect(!m.any(x0: 5, y0: 5, x1: 1274, y1: 794))
        #expect(m.any(x0: 1279, y0: 799, x1: 2000, y1: 2000))
        #expect(!m.any(x0: 10, y0: 10, x1: 5, y1: 5))
    }
}
