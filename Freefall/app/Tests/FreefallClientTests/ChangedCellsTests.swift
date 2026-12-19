import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// 0.2.41 live: an animation in one corner and a change in the other made
/// one rectangle over the whole frame, and every click between them failed
/// as region_changed. The changed cells decide inside the rectangle.
extension SampleStallTests {
    @Test func aClickBetweenTwoDistantChangesRunsWithTheirCells() async throws {
        let f = try fixture()
        defer { f.s.close() }
        // A 400 x 250 frame on an 80 x 50 grid (5 px cells): changes at two corners.
        var corners = ChangeMask(cols: 80, rows: 50, width: 400, height: 250)
        corners.set(col: 1, row: 1)
        corners.set(col: 78, row: 48)
        f.frame(1, changed: [0, 0, 400, 250])
        f.frame(2, changed: [5, 5, 390, 240], mask: corners)
        f.deliver("c1", "click 200 125", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.ok == true, "\(f.note("c1"))")
        #expect(f.note("c1").hasPrefix("region_cells_passed"), "\(f.note("c1"))")
        #expect(f.s.regionCellsPassed == 1)
        // The same change without its cells: the rectangle covers the click.
        f.frame(3, changed: [0, 0, 400, 250])
        f.frame(4, changed: [5, 5, 390, 240])
        f.deliver("c2", "click 200 125", frame: 3)
        let c2 = await waitFor(f, "c2")
        #expect(c2?.error == "stale_target" && f.note("c2").hasPrefix("region_changed"), "\(f.note("c2"))")
        #expect(f.s.regionCellsPassed == 1)
    }
}
