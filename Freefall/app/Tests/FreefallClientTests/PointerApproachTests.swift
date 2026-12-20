import Foundation
import Testing
@testable import FreefallClient
import FreefallCore

/// No connection, display, AX lookup, tap or real pointer. Only a recording
/// poster can be reached. All coordinates and window identities are synthetic.
@MainActor @Suite(.serialized) struct PointerApproachTests {
    let map = Mapping(shotW: 400, shotH: 250, display: .init(id: 7, x: -800, y: 20, widthPt: 800, heightPt: 500, scale: 2))
    let point = CGPoint(x: -779, y: 61)  // screenshot pixel (10,20)

    func fixture(privateApp: Bool = false) -> (ClientSession, RecordingPoster) {
        var config = SessionConfig()
        config.mode = .drive
        config.driveConsent = true
        config.captureEnabled = false
        if privateApp { config.targetApp = "Test"; config.captureMode = .app }
        let poster = RecordingPoster()
        let session = ClientSession(config: config, poster: poster)
        session.latest = map
        session.frames[1] = map
        session.executor.injected = InjectedInput()
        session.executor.pointerLocation = { (self.point.x, self.point.y) }
        session.executor.driveWindows = { points in
            points.map { _ in Executor.DriveWindow(pid: 32, number: 4, bounds: CGRect(x: -800, y: 20, width: 800, height: 500)) }
        }
        return (session, poster)
    }

    func send(_ session: ClientSession, line: String = "click 10 20", mode: String = "drive") async throws {
        session.queue = [.init(cmdID: "c", line: line, frameSeq: 1, mode: mode)]
        session.pump()
        for _ in 0..<500 where session.inputUnfinished { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!session.inputUnfinished)
    }

    @Test func beforeExactlyOneOriginalAction() async throws {
        for line in ["click 10 20", "double 10 20", "drag 10 20 80 80"] {
            let (s, poster) = fixture()
            var arrivals = [CGPoint]()
            s.events.approach = { point, authorized in
                #expect(authorized())
                #expect(poster.log.isEmpty)
                arrivals.append(point)
                await Task.yield()
                #expect(authorized())
            }
            try await send(s, line: line)
            #expect(arrivals == [point])
            #expect(poster.log.filter { $0.0.kind == .mouseDown }.count == (line.hasPrefix("double") ? 2 : 1))
            #expect(poster.log.filter { $0.0.kind == .mouseUp }.count == (line.hasPrefix("double") ? 2 : 1))
        }
    }

    @Test func userInterruptionAndStaleTargetsNeverDispatch() async throws {
        for change in ["stop", "takeover", "refused", "mapping", "window", "cursor", "stale frame"] {
            let (s, poster) = fixture()
            var approached = false
            s.events.approach = { [unowned s] _, authorized in
                approached = true
                switch change {
                case "stop": s.halt(nack: nil); #expect(!authorized())
                case "takeover": s.halt(nack: .userInput); #expect(!authorized())
                case "refused": throw CancellationError()
                case "mapping": s.latest = nil
                case "window": s.executor.driveWindows = { _ in [] }
                case "cursor": s.executor.pointerLocation = { (0, 0) }
                default:
                    s.history.record(seq: 1, ts: -4, changedRect: nil)
                    s.history.record(seq: 2, ts: -1, changedRect: [0, 0, 100, 100])
                }
            }
            try await send(s)
            #expect(approached && poster.log.isEmpty)
        }
    }

    /// The protected check runs again where the pointer arrived: a protected
    /// window that came under it during the flight gets no click.
    @Test func aProtectedWindowThatAppearsDuringTheFlightGetsNothing() async throws {
        for line in ["click 10 20", "double 10 20", "drag 10 20 80 80"] {
            let (s, poster) = fixture()
            var flown = false, asked: [[CGPoint]] = []
            s.events.protectedTarget = { _, points in
                asked.append(points)
                return flown ? "System Settings" : nil
            }
            s.events.approach = { _, authorized in
                #expect(authorized())
                flown = true
            }
            var result: ExecOutcome?
            s.events.commandDone = { _, out in result = out }
            try await send(s, line: line)
            #expect(flown && poster.log.isEmpty, "\(line)")
            #expect(result?.error == "protected_app" && result?.localNote == "System Settings is protected", "\(line)")
            #expect(asked.count == 2 && asked[1].first == point, "\(line)")
        }
    }

    @Test func changesDuringApproachInvalidateOnlyAffectedActions() async throws {
        for line in ["click 10 20", "double 10 20", "drag 10 20 300 180"] {
            for rect in [[], [8, 18, 4, 4], [298, 178, 4, 4], [370, 220, 5, 5]] {
                let (s, poster) = fixture()
                s.history.record(seq: 1, ts: s.clock.now(), changedRect: nil)
                let block = rect.first == 8 || (line.hasPrefix("drag") && rect.first == 298)
                s.events.approach = { [unowned s] _, authorized in
                    #expect(authorized())
                    s.history.record(seq: 2, ts: s.clock.now(), changedRect: rect)
                    #expect(authorized() == !block)
                }
                try await send(s, line: line)
                #expect(poster.log.isEmpty == block)
            }
        }
    }

    @Test func onlyStartMovingWithMatchingEvidence() async throws {
        for change in ["different display", "evicted", "drop moved", "missing seq"] {
            let (s, poster) = fixture()
            s.history.record(seq: 1, ts: s.clock.now(), changedRect: nil)
            let seq: UInt32? = change == "missing seq" ? nil : 1
            switch change {
            case "different display":
                s.latest = Mapping(shotW: 400, shotH: 250, display: .init(id: 8, x: 0, y: 20, widthPt: 800, heightPt: 500, scale: 2))
            case "evicted": s.frames.removeAll()
            case "drop moved": s.history.record(seq: 2, ts: s.clock.now(), changedRect: [298, 178, 4, 4])
            default: break
            }
            s.events.approach = { _, _ in Issue.record("Moved toward outdated coordinates") }
            s.executor.driveWindows = { _ in Issue.record("Planned a stale gesture"); return [] }
            var result: ExecOutcome?
            s.events.commandDone = { _, out in result = out }
            s.queue = [.init(cmdID: "c", line: "drag 10 20 300 180", frameSeq: seq, mode: "drive")]
            s.pump()
            #expect(!s.inputUnfinished && poster.log.isEmpty)
            #expect(result?.error == "stale_target")
        }
    }

    @Test func recheckPendingInputAtTheExecutor() async throws {
        for change in ["moved", "evicted", "remapped", "distant", "heartbeat"] {
            let (s, poster) = fixture()
            s.history.record(seq: 1, ts: s.clock.now(), changedRect: nil)
            s.work.suspend()
            s.queue = [.init(cmdID: "c", line: "click 10 20", frameSeq: 1, mode: "drive")]
            s.pump()
            switch change {
            case "moved": s.history.record(seq: 2, ts: s.clock.now(), changedRect: [8, 18, 4, 4])
            case "remapped": s.latest = nil
            case "evicted":
                for n in 2...65 { s.history.record(seq: UInt32(n), ts: s.clock.now(), changedRect: []) }
            case "distant": s.history.record(seq: 2, ts: s.clock.now(), changedRect: [320, 215, 4, 4])
            default: s.history.record(seq: 2, ts: s.clock.now(), changedRect: [])
            }
            s.work.resume()
            for _ in 0..<500 where s.inputUnfinished { try await Task.sleep(for: .milliseconds(2)) }
            #expect(!s.inputUnfinished)
            #expect(poster.log.isEmpty == !["distant", "heartbeat"].contains(change))
        }
    }

    /// Each recorded sleep is an exact boundary, including the last one before drop.
    /// The fake poster never waits, posts system events or needs a physical pointer.
    @Test func dragStopsAtEveryRevokedBoundary() throws {
        for cutoff in 1...9 {
            let (s, poster) = fixture()
            let ex = s.executor
            ex.approachGuard = { poster.log.filter { $0.0.kind == .sleep }.count < cutoff }
            let out = ex.execute(.drag(x1: 10, y1: 20, x2: 80, y2: 80), mapping: map)
            #expect(!out.ok && out.error == "stale_target")
            checkRecovery(ex, poster, after: cutoff)
        }
    }

    private func checkRecovery(_ ex: Executor, _ poster: RecordingPoster, after cutoff: Int) {
        let events = poster.log.map { $0.0 }
        #expect(events.filter { $0.kind == .sleep }.count == cutoff)
        #expect(events.filter { $0.kind == .mouseDown }.count == 1)
        #expect(events.filter { $0.kind == .mouseDrag }.count == cutoff)
        #expect(events.filter { $0.kind == .mouseUp }.count == 1)
        #expect(Array(events.suffix(2)) == [OSEvent(.mouseDrag, x: point.x, y: point.y),
                                           OSEvent(.mouseUp, x: point.x, y: point.y)])
        #expect(ex.held.isEmpty && ex.pressedAt == nil)
    }

    @Test func dragStopsBeforeDownIfRevokedDuringMove() {
        let (s, poster) = fixture()
        s.executor.approachGuard = { poster.log.isEmpty }
        let out = s.executor.execute(.drag(x1: 10, y1: 20, x2: 80, y2: 80), mapping: map)
        #expect(!out.ok && out.error == "stale_target")
        #expect(poster.log.map { $0.0.kind } == [.mouseMove])
        #expect(s.executor.held.isEmpty)
    }

    @Test func dragCanMoveAwayFromItsPressPoint() async throws {
        for approach in [false, true] {
            let (s, poster) = fixture()
            if approach { s.events.approach = { _, authorized in #expect(authorized()) } }
            s.executor.pointerLocation = {
                if let e = poster.log.last(where: { $0.0.kind == .mouseDrag })?.0,
                   let x = e.x, let y = e.y { return (x, y) }
                return (self.point.x, self.point.y)
            }
            try await send(s, line: "drag 10 20 80 80")
            #expect(poster.log.filter { $0.0.kind == .mouseDrag }.count == 8)
            #expect(poster.log.last?.0 == OSEvent(.mouseUp, x: -639, y: 181))
            #expect(s.executor.held.isEmpty)
        }
    }

    @Test func dragPreservesModifiersButNeverTakesOverAnExistingPress() async throws {
        for key in ["shift", "option", "cmd", "control", "mouse"] {
            let (s, poster) = fixture()
            let hold = key == "mouse" ? Command.holdMouse(button: .left) : .hold(key: key)
            let held = s.executor.execute(hold, mapping: map)
            #expect(held.ok)
            let original = s.executor.held
            poster.clear()
            s.events.approach = { _, _ in Issue.record("Approached with input held") }
            var result: ExecOutcome?
            s.events.commandDone = { _, out in result = out }
            s.queue = [.init(cmdID: "d", line: "drag 10 20 80 80", frameSeq: 1, mode: "drive")]
            s.pump()
            for _ in 0..<500 where result == nil { try await Task.sleep(for: .milliseconds(2)) }
            _ = try #require(result)
            #expect(s.executor.held == original)
            if key == "mouse" {
                #expect(result?.error == "stale_target" && poster.log.isEmpty)
            } else {
                #expect(result?.ok == true && poster.log.last?.0.kind == .mouseUp)
                #expect(original.flags != 0 && poster.log.allSatisfy { $0.0.kind == .sleep || $0.0.flags == original.flags })
            }
            s.executor.releaseAll()
        }
    }

    @Test func dragStopsWhenOnlyTheDropWindowChanges() async throws {
        for approach in [false, true] {
            for cutoff in [1, 5, 9] {
                let (s, poster) = fixture()
                if approach { s.events.approach = { _, authorized in #expect(authorized()) } }
                s.executor.driveWindows = { points in
                    let changed = poster.log.filter { $0.0.kind == .sleep }.count >= cutoff
                    return points.map { p in
                        let drop = p.x > -700
                        return Executor.DriveWindow(pid: 32, number: drop ? (changed ? 6 : 5) : 4,
                            bounds: CGRect(x: drop ? -700 : -800, y: 20, width: 100, height: 500))
                    }
                }
                var error: String?
                s.events.commandDone = { _, result in error = result.error }
                try await send(s, line: "drag 10 20 80 80")
                #expect(error == "stale_target")
                checkRecovery(s.executor, poster, after: cutoff)
            }
        }
    }

    @Test func privateDragChecksDropPointBeforeMoving() async throws {
        let (s, poster) = fixture(privateApp: true)
        s.executor.boundTarget = { ProcessIdentity(pid: 32, startSec: 1, startUsec: 1) }
        s.executor.targetAlive = { _ in true }
        s.executor.windowStack = { [.init(x: -800, y: 20, w: 90, h: 90, isTarget: true)] }
        s.events.approach = { _, _ in Issue.record("Moved toward a refused drag") }
        try await send(s, line: "drag 10 20 80 80")
        #expect(poster.log.isEmpty)
    }

    @Test func onlyOptedInDrive() async throws {
        let (s, poster) = fixture()
        s.executor.driveWindows = { _ in [] }
        try await send(s)
        #expect(poster.log.count == 3)
        let (dry, recording) = fixture()
        dry.events.approach = { _, _ in Issue.record("Dry-run attempted to move") }
        try await send(dry, mode: "dry-run")
        #expect(recording.log.isEmpty)
        for mode in [InputMode.guide, .dryRun, .background] {
            let ex = Executor(mode: mode, poster: RecordingPoster())
            ex.driveWindows = { _ in Issue.record("Unexpected hit test"); return [] }
            #expect(ex.driveTarget(.double(x: 10, y: 20), mapping: map, entry: nil) == nil)
        }
    }
}
