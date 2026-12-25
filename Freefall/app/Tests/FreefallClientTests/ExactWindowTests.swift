import CoreGraphics
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Input goes only to the window its frame showed, not to whatever window is
/// at that point (or focused) by the time it runs. Window lists, focus and
/// process start times are all injected: nothing here reads the real screen.
extension SampleStallTests {
    typealias Row = (window: Executor.DriveWindow?, bounds: CGRect, layer: Int)

    static let whole = CGRect(x: 0, y: 0, width: 400, height: 250)

    nonisolated static func window(_ pid: pid_t, _ number: Int, _ bounds: CGRect = CGRect(x: 0, y: 0, width: 400, height: 250),
                                   layer: Int = 0, started: Int = 1) -> Row {
        (Executor.DriveWindow(pid: pid, number: number, bounds: bounds,
                              process: ProcessIdentity(pid: pid, startSec: started, startUsec: 0)), bounds, layer)
    }

    nonisolated static func windows(_ rows: [Row]) -> Executor.WindowList { .init(rows: rows) }

    /// A fixture whose screen shows `screen`, front to back.
    func screenFixture(_ screen: Box<[Row]>, approach: Bool = false) throws -> Fixture {
        let f = try keyFixture()
        f.s.frontApp = { Self.finder }
        f.s.executor.shownWindows = { Self.windows(screen.value) }
        if approach {
            let at = Box(CGPoint.zero)
            f.s.executor.pointerLocation = { (at.value.x, at.value.y) }
            f.s.events.approach = { point, authorized in
                #expect(authorized())
                at.value = point
            }
        }
        return f
    }

    static let pane = CGRect(x: 0, y: 0, width: 200, height: 250), side = CGRect(x: 200, y: 0, width: 200, height: 250)

    /// Finder's window 1 on the left (where the lines act) and Notes' window 9 on the right.
    static let planned: [Row] = [window(100, 1, pane), window(300, 9, side), window(200, 2, whole)]

    /// What the screen shows by the time the line runs, with no changed pixels reported.
    static let swaps: [(name: String, now: [Row])] = [
        ("covered", [window(200, 3, CGRect(x: 20, y: 20, width: 100, height: 100))] + planned),
        ("covered by a panel", [window(300, 4, CGRect(x: 20, y: 20, width: 100, height: 100), layer: 3)] + planned),
        ("moved", [window(100, 1, pane.offsetBy(dx: 0, dy: 15))] + planned.dropFirst()),
        ("closed", Array(planned.dropFirst())),
        ("replaced", [window(200, 5, pane)] + planned.dropFirst()),
        ("another window of the app", [window(100, 6, pane)] + planned.dropFirst()),
        ("reused pid", [window(100, 1, pane, started: 2)] + planned.dropFirst()),
    ]

    @Test(arguments: ["click 50 50", "double 50 50", "drag 50 50 60 90", "drag 300 50 60 50", "scroll 50 50 0 3"], [false, true])
    func inputIsRefusedWhenItsWindowChanged(_ line: String, approach: Bool) async throws {
        for swap in Self.swaps {
            let screen = Box(Self.planned)
            let f = try screenFixture(screen, approach: approach)
            defer { f.s.close() }
            f.frame(1, changed: [0, 0, 400, 250])
            screen.value = swap.now
            f.deliver("c1", line, frame: 1)
            let c1 = await waitFor(f, "c1")
            #expect(c1?.error == "stale_target", "\(swap.name): \(String(describing: c1))")
            #expect(f.note("c1").hasPrefix("window_changed"), "\(swap.name): \(f.note("c1"))")
            #expect(f.poster.log.isEmpty, "\(swap.name)")
            // The next frame shows the new window: planned again, it runs.
            f.frame(2, changed: [])
            f.deliver("c2", line, frame: 2)
            let c2 = await waitFor(f, "c2")
            #expect(c2?.ok == true, "\(swap.name): \(f.note("c2"))")
        }
    }

    /// An overlay across the whole screen (the screenshot tool's, a dimmer)
    /// does not hide a window swapped below it.
    @Test func aWindowSwappedUnderAnOverlayIsNoticed() async throws {
        let overlay = Self.window(400, 50, Self.whole, layer: 24)
        for approach in [false, true] {
            let screen = Box([overlay] + Self.planned)
            let f = try screenFixture(screen, approach: approach)
            defer { f.s.close() }
            f.frame(1, changed: [0, 0, 400, 250])
            screen.value = [overlay, Self.window(200, 5, Self.pane)] + Self.planned.dropFirst()
            f.deliver("c1", "click 50 50", frame: 1)
            #expect(await waitFor(f, "c1")?.error == "stale_target", "\(f.note("c1"))")
            #expect(f.poster.log.isEmpty)
        }
    }

    /// The person's own windows opening, closing and moving elsewhere, or
    /// under the target, never stop a step.
    @Test(arguments: ["click 50 50", "double 50 50", "drag 50 50 60 90", "scroll 50 50 0 3", "press a", "type hello", "press cmd+w"], [false, true])
    func aWindowChangingElsewhereStopsNothing(_ line: String, approach: Bool) async throws {
        let target = Self.window(100, 1, Self.pane)
        let elsewhere: [(name: String, now: [Row])] = [
            ("opened", [Self.window(300, 12, CGRect(x: 250, y: 20, width: 80, height: 80)), target] + Self.planned.dropFirst()),
            ("closed", [target, Self.window(200, 2)]),
            ("moved", [target, Self.window(300, 9, Self.side.offsetBy(dx: 10, dy: 10)), Self.window(200, 2)]),
            ("raised", [Self.window(300, 9, Self.side), target, Self.window(200, 2)]),
            ("changed behind it", [target, Self.window(300, 9, Self.side), Self.window(200, 77)]),
        ]
        for change in elsewhere {
            let screen = Box(Self.planned)
            let f = try screenFixture(screen, approach: approach)
            defer { f.s.close() }
            f.frame(1, changed: [0, 0, 400, 250])
            screen.value = change.now
            f.deliver("c1", line, frame: 1)
            #expect(await waitFor(f, "c1")?.ok == true, "\(change.name): \(f.note("c1"))")
        }
    }

    /// `hold mouse` presses where the pointer is, not at a point of its own.
    @Test func aMousePressIsRefusedWhenTheWindowUnderThePointerChanged() async throws {
        let screen = Box(Self.planned)
        let f = try screenFixture(screen)
        defer { f.s.close() }
        f.s.executor.pointerLocation = { (50, 50) }
        f.frame(1, changed: [0, 0, 400, 250])
        screen.value = [Self.window(200, 5, Self.pane)] + Self.planned.dropFirst()
        f.deliver("c1", "hold mouse", frame: 1)
        #expect(await waitFor(f, "c1")?.error == "stale_target", "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty && f.s.executor.held.isEmpty)
    }

    /// The 0.2.41 incident: a click planned on a Finder window lands where a
    /// Zed window is now, and the cmd+w after it closes a tab in Zed.
    @Test func theFinderClickAndCloseNeverReachZed() async throws {
        for approach in [false, true] {
            let screen = Box(Self.planned)
            let front = Box(Self.finder)
            let f = try screenFixture(screen, approach: approach)
            defer { f.s.close() }
            f.s.frontApp = { front.value }
            f.frame(1, changed: [0, 0, 400, 250])
            screen.value = [Self.window(200, 5, Self.pane)] + Self.planned.dropFirst()
            front.value = Self.zed
            f.deliver("c1", "click 50 50", frame: 1)
            #expect(await waitFor(f, "c1")?.error == "stale_target", "\(f.note("c1"))")
            f.deliver("c2", "press cmd+w", frame: 1)
            #expect(await waitFor(f, "c2")?.error == "stale_target", "\(f.note("c2"))")
            #expect(f.poster.log.isEmpty)
        }
    }

    /// Plain keys and text go only to the window focused for their frame,
    /// not to another window of the same app.
    @Test(arguments: ["press a", "press cmd+c", "type hello"])
    func plainKeysAreRefusedInAnotherWindowOfTheApp(_ line: String) async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        let focused = Box(1)
        f.s.focusedWindow = { _ in
            let then = focused.value
            return { focused.value == then }
        }
        f.frame(1, changed: [0, 0, 400, 250])
        focused.value = 2
        f.deliver("c1", line, frame: 1)
        #expect(await waitFor(f, "c1")?.error == "stale_target")
        #expect(f.note("c1").hasPrefix("front_changed:window"), "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
        f.frame(2, changed: [])  // looks again: the new window is the frame's
        f.deliver("c2", line, frame: 2)
        #expect(await waitFor(f, "c2")?.ok == true, "\(f.note("c2"))")
    }

    /// Keys never reach a new process that was given the old one's pid.
    @Test func keysAreRefusedWhenThePidWasReused() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let started = Box(1)
        f.s.frontApp = {
            FrontApp(pid: 100, bundle: "com.apple.finder", name: "Finder",
                     process: ProcessIdentity(pid: 100, startSec: started.value, startUsec: 0))
        }
        f.frame(1, changed: [0, 0, 400, 250])
        started.value = 2
        for (id, line) in [("c1", "press a"), ("c2", "press cmd+w")] {
            f.deliver(id, line, frame: 1)
            #expect(await waitFor(f, id)?.error == "stale_target", "\(line): \(f.note(id))")
        }
        #expect(f.poster.log.isEmpty)
    }

    /// An app whose Accessibility cannot name its window, at the frame or
    /// later, still gets plain keys, and the log says so. Its close keys never post.
    @Test func plainKeysStillReachAnAppThatCannotNameItsWindow() async throws {
        for atFrame in [true, false] {
            let f = try keyFixture()
            defer { f.s.close() }
            let log = Box<[String]>([])
            f.s.events.log = { line in log.value.append(line) }
            f.s.frontApp = { Self.finder }
            f.s.focusedWindow = { _ in atFrame ? nil : { nil } }
            f.frame(1, changed: [0, 0, 400, 250])
            f.deliver("c1", "type hello", frame: 1)
            #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
            #expect(log.value.contains { $0.hasPrefix("keys c1:") && $0.contains("window unnamed") }, "\(log.value)")
            let posted = f.poster.log.count
            f.deliver("c2", "press cmd+w", frame: 1)
            #expect(await waitFor(f, "c2")?.error == "stale_target")
            #expect(f.poster.log.count == posted)
        }
    }

    /// After an open planned on the same frame, plain keys follow it into the
    /// opened app's window, whichever that is.
    @Test func plainKeysAfterAnOpenDoNotNeedTheFramesWindow() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let front = Box(Self.finder)
        f.s.frontApp = { front.value }
        f.s.focusedWindow = { pid in { front.value.pid == pid } }
        f.s.executor.resolveOpen = { _ in .app(path: "/Applications/Fixture.app") }
        f.s.executor.performOpen = { _, _ in front.value = Self.zed; return nil }
        f.s.executor.runningPID = { _ in 200 }
        f.s.executor.liveFrontPID = { front.value.pid }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "open Fixture", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
        f.deliver("c2", "type hello", frame: 1)
        #expect(await waitFor(f, "c2")?.ok == true, "\(f.note("c2"))")
    }

    /// A window list that failed refuses pointer input
    /// and nothing else.
    @Test func aFrameWithNoWindowListRefusesOnlyPointerInput() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.executor.shownWindows = { nil }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "click 50 50", frame: 1)
        #expect(await waitFor(f, "c1")?.error == "stale_target")
        #expect(f.poster.log.isEmpty)
        f.deliver("c2", "press a", frame: 1)
        #expect(await waitFor(f, "c2")?.ok == true, "\(f.note("c2"))")
    }

    /// Rows as macOS gives them: invisible windows and our own that ignore
    /// the mouse are skipped, our own others take the point from everyone.
    @Test func theWindowListKeepsWhatAClickCouldMeet() {
        func row(_ pid: Int32, _ number: Int, _ x: CGFloat, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: number, kCGWindowLayer as String: layer,
             kCGWindowAlpha as String: alpha, kCGWindowBounds as String: ["X": x, "Y": 0, "Width": 100, "Height": 100] as [String: CGFloat]]
        }
        let list = Executor.WindowList.read(
            [row(7, 1, 0, layer: 25), row(20, 2, 0, alpha: 0), row(30, 3, 0, layer: 24), row(100, 4, 0), row(200, 5, 0), row(7, 6, 200), row(100, 8, 200)],
            own: 7, ownClickThrough: [1], ownTakingClicks: [CGRect(x: 0, y: 90, width: 100, height: 10)],
            process: { ProcessIdentity(pid: $0, startSec: 5, startUsec: 0) })
        let hit = list.at(CGPoint(x: 50, y: 50))
        #expect(hit?.number == 3 && hit?.behind.map(\.number) == [4])  // the overlay, then the first normal window
        #expect(hit?.process == ProcessIdentity(pid: 30, startSec: 5, startUsec: 0))
        #expect(list.at(CGPoint(x: 50, y: 95)) == nil)
        #expect(list.at(CGPoint(x: 250, y: 50)) == nil)
        #expect(list.at(CGPoint(x: 150, y: 50)) == nil)
    }

    /// An element line may click its element's centre, so that window is
    /// checked too; an Accessibility-only one never uses the pointer.
    @Test func elementLinesCheckTheWindowAtTheirElement() async throws {
        let screen = Box(Self.planned)
        let f = try screenFixture(screen)
        defer { f.s.close() }
        var info = AXElementInfo(role: "AXButton", title: "Send", x: 40, y: 40, w: 20, h: 20)
        info.n = 1
        // launchd's pid: with no target app these stop before any Accessibility read.
        let snap = ElementSnapshot(role: "AXButton", name: "Send", frame: [40, 40, 20, 20], enabled: true, pid: 1)
        let table = f.s.tables.add([ElementEntry(info: info, actionable: true, snapshot: snap, ref: AXNode.application(pid: 1))])
        f.frame(1, changed: [0, 0, 400, 250])
        func run(_ id: String, _ line: String, axOnly: Bool = false) async -> String {
            var cmd = WireCommand(cmdID: id, line: line, frameSeq: 1, mode: "drive", element: .init(table: table, n: 1))
            cmd.ax_only = axOnly
            f.s.queue = [cmd]
            f.s.pump()
            _ = await waitFor(f, id)
            return f.note(id)
        }
        for (i, line) in ["press #1", "focus #1", "type #1 \"hello\""].enumerated() {
            screen.value = Self.planned
            #expect(await !run("same\(i)", line).hasPrefix("window_changed"), "\(line)")
            screen.value = [Self.window(200, 5, Self.pane)] + Self.planned.dropFirst()
            #expect(await run("swapped\(i)", line).hasPrefix("window_changed"), "\(line)")
            #expect(await !run("ax\(i)", line, axOnly: true).hasPrefix("window_changed"), "\(line)")
        }
        #expect(f.poster.log.isEmpty)
    }

    /// `hold mouse`, `move`, `release mouse` is a drag: its drop end is
    /// checked too, and a refused one lets go where it began.
    @Test func aDragByHandNeverDropsOnAnotherWindow() async throws {
        for swapped in [true, false] {
            let screen = Box(Self.planned)
            let f = try screenFixture(screen)
            defer { f.s.close() }
            f.s.executor.pointerLocation = { (50, 50) }
            f.frame(1, changed: [0, 0, 400, 250])
            f.deliver("c0", "move 50 50", frame: 1)
            #expect(await waitFor(f, "c0")?.ok == true, "\(f.note("c0"))")
            f.deliver("c1", "hold mouse", frame: 1)
            #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
            if swapped { screen.value = [Self.window(200, 5, Self.side)] + Self.planned }
            f.deliver("c2", "move 300 50", frame: 1)
            let c2 = await waitFor(f, "c2")
            let ups = f.poster.log.map(\.0).filter { $0.kind == .mouseUp }
            if swapped {
                #expect(c2?.error == "stale_target" && f.note("c2").hasPrefix("window_changed"), "\(f.note("c2"))")
                #expect(!f.poster.log.contains { ($0.0.x ?? 0) > 200 })
                #expect(ups.count == 1 && ups.first?.x == 50.5 && f.s.executor.held.isEmpty, "\(ups)")
            } else {
                #expect(c2?.ok == true && ups.isEmpty, "\(f.note("c2"))")
            }
        }
    }

    /// A window dragged by its title bar follows the pointer: that is no
    /// change. It closing, or another window coming to the drop point, is.
    @Test func aWindowCanBeMovedByHand() async throws {
        let box = CGRect(x: 20, y: 20, width: 100, height: 100)
        let ends: [(name: String, last: [Row], ok: Bool)] = [
            ("follows", [Self.window(100, 1, box.offsetBy(dx: 30, dy: 20)), Self.window(200, 2)], true),
            ("with a drag image", [Self.window(9, 60, CGRect(x: 60, y: 30, width: 80, height: 80), layer: Int(CGWindowLevelForKey(.draggingWindow))),
                                   Self.window(100, 1, box), Self.window(200, 2)], true),
            ("closed", [Self.window(200, 2)], false),
            ("covered", [Self.window(300, 7, CGRect(x: 90, y: 50, width: 60, height: 60)), Self.window(100, 1, box.offsetBy(dx: 30, dy: 20)),
                         Self.window(200, 2)], false),
        ]
        for end in ends {
            let screen = Box([Self.window(100, 1, box), Self.window(200, 2)])
            let f = try screenFixture(screen)
            defer { f.s.close() }
            f.s.executor.pointerLocation = { (50, 30) }
            f.frame(1, changed: [0, 0, 400, 250])
            for (id, line) in [("c0", "move 50 30"), ("c1", "hold mouse"), ("c2", "move 80 50")] {
                f.deliver(id, line, frame: 1)
                #expect(await waitFor(f, id)?.ok == true, "\(end.name) \(line): \(f.note(id))")
            }
            screen.value = end.last
            f.deliver("c3", "move 110 70", frame: 1)
            #expect(await waitFor(f, "c3")?.ok == end.ok, "\(end.name): \(f.note("c3"))")
            #expect(f.s.executor.held.isEmpty == !end.ok, "\(end.name)")
            f.deliver("c4", "move 200 150", frame: 1)  // past where the window was
            #expect(await waitFor(f, "c4")?.ok == true, "\(end.name): \(f.note("c4"))")
        }
    }

    /// A plain `move` presses nothing, so it needs no window.
    @Test func aMoveWithNoButtonHeldNeedsNoWindow() async throws {
        let screen = Box(Self.planned)
        let f = try screenFixture(screen)
        defer { f.s.close() }
        f.frame(1, changed: [0, 0, 400, 250])
        screen.value = Self.swaps[4].now
        f.deliver("c1", "move 50 50", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
    }

    /// Under one of our own panels, looking again shows the same screenshot:
    /// the planner hears why instead of that the screen changed.
    @Test func aPointUnderOurOwnPanelSaysSo() async throws {
        let panel: Row = (nil, CGRect(x: 20, y: 20, width: 60, height: 60), 25)
        for line in ["click 50 50", "drag 300 50 50 50", "scroll 50 50 0 3"] {
            for approach in [false, true] {
                let screen = Box([panel] + Self.planned)
                let f = try screenFixture(screen, approach: approach)
                defer { f.s.close() }
                f.frame(1, changed: [0, 0, 400, 250])
                f.deliver("c1", line, frame: 1)
                #expect(await waitFor(f, "c1")?.error == ClientSession.ownWindow, "\(line): \(f.note("c1"))")
                screen.value = Self.planned  // the panel left: the frame is only old
                f.deliver("c2", line, frame: 1)
                #expect(await waitFor(f, "c2")?.error == "stale_target", "\(line): \(f.note("c2"))")
                #expect(f.poster.log.isEmpty)
            }
        }
    }

    /// Text planned for a sheet goes to that window's sheet, never to another
    /// window or to the document once the sheet is gone. Close keys never do.
    @Test func textForASheetNeedsThatSheet() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        let still = Box(true)
        f.s.focusedWindow = { _ in nil }
        f.s.sheetWindow = { _ in { still.value } }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "type name", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
        let posted = f.poster.log.count
        f.deliver("c2", "press cmd+w", frame: 1)
        #expect(await waitFor(f, "c2")?.error == "stale_target")
        still.value = false
        f.deliver("c3", "type name", frame: 1)
        #expect(await waitFor(f, "c3")?.error == "stale_target" && f.note("c3").hasPrefix("front_changed:window"), "\(f.note("c3"))")
        #expect(f.poster.log.count == posted)
    }

    /// A window list read long after its frame may show later windows: not used.
    @Test func aLateWindowListIsNotUsed() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.frame(1, changed: [0, 0, 400, 250])
        try await Task.sleep(for: .seconds(ClientSession.keyTargetAge + 0.05))
        f.s.executor.shownWindows = { Self.windows([Self.window(200, 5)]) }
        f.s.readWindows(1)
        f.s.listReads.sync {}
        f.deliver("c1", "click 50 50", frame: 1)
        #expect(await waitFor(f, "c1")?.error == "stale_target", "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
    }
}
