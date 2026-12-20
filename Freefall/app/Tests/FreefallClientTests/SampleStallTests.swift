import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Sidekick 0.2.38: while the local model generated, screen samples arrived
/// late or seldom, and every Live action failed as stale_target for ten
/// turns. A command whose frame only lacks a fresh sample now waits for one
/// and runs if nothing changed under it; a changed target still fails.
/// Offline: Drive with a RecordingPoster, frames fed straight into the
/// session (no capture, no brain), times on the session clock.
@MainActor @Suite(.serialized) struct SampleStallTests {
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ v: T) { stored = v }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    static let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 400, heightPt: 250, scale: 1)

    struct Fixture {
        let s: ClientSession
        let source: UUID
        let sent: Box<[Envelope]>
        let poster: RecordingPoster
        let done: Box<[String: ExecOutcome]>
        let capturer: ScreenCapturer

        /// The local diagnostic of a finished command (never sent).
        func note(_ id: String) -> String { done.value[id]?.diagnostic ?? "" }

        var results: [CommandResult] {
            sent.value.filter { $0.type == EventType.commandResults }
                .compactMap { try? $0.payload(CommandResults.self).results }.flatMap { $0 }
        }
        func result(_ id: String) -> CommandResult? { results.first { $0.cmd_id == id } }

        /// One sample captured now. `changed`: [] unchanged, nil for the first.
        /// `mask`: the changed cells inside `changed` (nil: the rectangle alone).
        func frame(_ seq: UInt32, changed: [Int], at captured: Double? = nil, mask: ChangeMask? = nil) {
            let t = captured ?? s.clock.now()
            var f = CapturedFrame(jpeg: Data(), seq: seq, ts: t, width: 400, height: 250, display: SampleStallTests.display,
                                  changedRect: changed, cropped: false, windows: nil, captured: t)
            f.changeMask = mask
            #expect(s.acceptFrame(f, source: source))
            s.remember(f)
            s.readWindow(seq, front: s.frontApp())
            s.windowReads.sync {}
        }

        func deliver(_ id: String, _ line: String, frame: UInt32) {
            s.handle(Envelope(type: EventType.commands, ts: 0,
                              data: ["cmds": [["cmd_id": .string(id), "line": .string(line), "mode": "drive",
                                               "frame_seq": .number(Double(frame))]]]))
        }
    }

    func fixture() throws -> Fixture {
        var config = SessionConfig()
        config.mode = .drive
        config.driveConsent = true
        config.captureEnabled = true
        config.captureMode = .app  // no real display to match
        config.inputTap = false
        let poster = RecordingPoster()
        let s = ClientSession(config: config, poster: poster)
        s.executor.injected = InjectedInput()
        // Scaled down: fresh for 150 ms, wait up to 1 s for a new sample.
        s.freshFor = 0.15
        s.sampleWait = 1
        s.softSampleAge = 1
        let capturer = s.newCapturer()
        let source = try #require(s.captureSource)
        let sent = Box<[Envelope]>([])
        s.connection.sentTap = { sent.value.append($0) }
        let done = Box<[String: ExecOutcome]>([:])
        s.events.commandDone = { c, out in done.value[c.cmd_id] = out }
        // A fixed app in front, Accessibility silent: keys stay bound (KeyBindingTests).
        s.frontApp = { FrontApp(pid: 4242, bundle: "test.front") }
        // Accessibility names the app in front, and its window stays focused,
        // unless a test says otherwise.
        s.focusedPID = { [unowned s] in s.frontApp()?.pid }
        s.focusedWindow = { _ in { true } }
        return Fixture(s: s, source: source, sent: sent, poster: poster, done: done, capturer: capturer)
    }

    func waitFor(_ f: Fixture, _ id: String, timeout: Double = 3) async -> CommandResult? {
        let end = Date().addingTimeInterval(timeout)
        while f.result(id) == nil && Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        return f.result(id)
    }

    /// Sampling stalls (as during inference) on an unchanged screen; a key
    /// line and a click on an unchanged region both run once a new sample
    /// arrives; a click on a changed region and a key line after any change
    /// still fail as stale_target, and so does a line no sample arrives for.
    @Test func aStallOnAnUnchangedScreenNoLongerFailsCommands() async throws {
        let f = try fixture()
        defer { f.s.close() }
        f.frame(1, changed: [0, 0, 400, 250])

        // Stall: no sample for twice `freshFor`, then a key line planned on frame 1.
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.s.frameCheck(1, .press(keys: ["a"]), f.s.frames[1]) == .unsampled)
        // Open by name never needs a fresh frame.
        #expect(f.s.frameCheck(1, .open(target: "TextEdit"), f.s.frames[1]) == .valid)
        f.deliver("k1", "press a", frame: 1)
        try await Task.sleep(for: .milliseconds(120))
        #expect(f.result("k1") == nil)  // waiting for a sample, not failed
        f.frame(2, changed: [])  // unchanged; after the pause, so frame 1 is behind a sampling gap
        let k1 = await waitFor(f, "k1")
        #expect(k1?.ok == true, "\(String(describing: k1))")
        #expect(f.note("k1").hasPrefix("frame_age "), "\(f.note("k1"))")
        // Revalidated: its guards pass while samples stay fresh...
        #expect(f.s.frameCheck(1, .press(keys: ["a"]), f.s.frames[1], id: "k1") == .valid)
        // ...but no sample for longer than `freshFor` (yet within the 1 s
        // revalidation leniency) refuses the next guard check.
        try await Task.sleep(for: .milliseconds(300))
        let guardCheck = f.s.frameVerdict(1, .press(keys: ["a"]), f.s.frames[1], id: "k1")
        #expect(guardCheck.check != .valid && guardCheck.why?.hasPrefix("sample_old:") == true, "\(guardCheck)")

        // A click far from what changed during the stall runs.
        try await Task.sleep(for: .milliseconds(300))
        f.deliver("c1", "click 50 50", frame: 2)
        try await Task.sleep(for: .milliseconds(60))
        f.frame(3, changed: [300, 200, 60, 40])
        let c1 = await waitFor(f, "c1")
        #expect(c1?.ok == true, "\(String(describing: c1))")

        // A click where the screen changed fails.
        try await Task.sleep(for: .milliseconds(300))
        f.deliver("c2", "click 50 50", frame: 3)
        try await Task.sleep(for: .milliseconds(60))
        f.frame(4, changed: [40, 40, 30, 30])
        let c2 = await waitFor(f, "c2")
        #expect(c2?.ok == false && c2?.error == "stale_target", "\(String(describing: c2))")
        #expect(f.note("c2").hasPrefix("region_changed · frame_age "), "\(f.note("c2"))")

        // A key line after any change on screen fails (it acts wherever the focus is).
        try await Task.sleep(for: .milliseconds(300))
        f.deliver("k2", "press b", frame: 4)
        try await Task.sleep(for: .milliseconds(60))
        f.frame(5, changed: [300, 200, 60, 40])
        let k2 = await waitFor(f, "k2")
        #expect(k2?.ok == false && k2?.error == "stale_target", "\(String(describing: k2))")
        #expect(f.note("k2").hasPrefix("region_changed"), "\(f.note("k2"))")

        // No sample at all within `sampleWait`: stale_target, as before.
        try await Task.sleep(for: .milliseconds(300))
        f.deliver("k3", "press c", frame: 5)
        let k3 = await waitFor(f, "k3")
        #expect(k3?.ok == false && k3?.error == "stale_target", "\(String(describing: k3))")
        #expect(f.note("k3").hasPrefix("unsampled_timeout:sample_old:"), "\(f.note("k3"))")
        // The reasons stay local: nothing sent carries them.
        let wire = f.sent.value.compactMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) }
        #expect(!wire.contains { $0.contains("frame_age") || $0.contains("region_changed") })
    }

    /// Each hard condition names itself.
    @Test func staleReasonsNameTheFailingCondition() throws {
        let f = try fixture()
        defer { f.s.close() }
        f.s.freshFor = 2.5
        f.frame(1, changed: [0, 0, 400, 250])
        let key = Command.press(keys: ["a"])
        #expect(f.s.frameVerdict(9, key, f.s.frames[1]).why == "no_frame")
        f.s.heldFrames(.noBounds, since: f.s.clock.now())
        #expect(f.s.frameVerdict(1, key, f.s.frames[1]) == (.stale, "frames_held:noBounds"))
        f.s.heldFrames(nil, since: 0)
        #expect(f.s.frameVerdict(1, key, f.s.frames[1]).check == .valid)
        // Open needs no fresh sample, but not while frames are held or the screen is lost.
        let open = Command.open(target: "TextEdit")
        f.s.freshFor = 0.01
        Thread.sleep(forTimeInterval: 0.05)
        #expect(f.s.frameVerdict(1, key, f.s.frames[1]).check == .unsampled)
        #expect(f.s.frameVerdict(1, open, f.s.frames[1]).check == .valid)
        f.s.heldFrames(.noBounds, since: f.s.clock.now())
        #expect(f.s.frameVerdict(1, open, f.s.frames[1]) == (.stale, "frames_held:noBounds"))
        f.s.heldFrames(nil, since: 0)
        f.s.freshFor = 2.5
        _ = f.s.newCapturer()  // a capture restart invalidates earlier frames
        // Open waits while the screen is lost (no sample since), whatever its frame.
        #expect(f.s.frameVerdict(1, open, f.s.frames[1]) == (.unsampled, "capture_restarted"))
        #expect(f.s.frameVerdict(nil, open, nil) == (.unsampled, "capture_restarted"))
        #expect(f.s.frameVerdict(1, key, f.s.frames[1]) == (.stale, "capture_restarted"))
    }

    /// A fresh frame still runs at once, without waiting.
    @Test func aFreshFrameRunsWithoutWaiting() async throws {
        let f = try fixture()
        defer { f.s.close() }
        f.s.freshFor = 2.5
        f.frame(1, changed: [0, 0, 400, 250])
        #expect(f.s.frameCheck(1, .press(keys: ["a"]), f.s.frames[1]) == .valid)
        f.deliver("k1", "press a", frame: 1)
        let k1 = await waitFor(f, "k1", timeout: 0.5)
        #expect(k1?.ok == true)
    }

    /// The pure decision, on explicit times.
    @Test func revalidationComparesTheTargetWithThePlannedFrame() {
        var h = FrameHistory()
        h.record(seq: 1, ts: 0, changedRect: [0, 0, 400, 250])
        h.record(seq: 2, ts: 6, changedRect: [])
        h.record(seq: 3, ts: 7, changedRect: [300, 200, 60, 40])
        func check(_ seq: UInt32, _ point: (x: Int, y: Int)?, sample: Double? = 7, since: Double = 5) -> ClientSession.FrameCheck {
            ClientSession.revalidation(seq: seq, point: point, end: nil, history: h, sample: sample, since: since, now: 7.2, maxAge: 5)
        }
        #expect(check(1, (50, 50)) == .valid)  // only far away changed
        #expect(check(1, (310, 210)) == .stale)  // the target changed
        #expect(check(2, nil) == .stale)  // keys: any change counts
        #expect(check(1, nil, sample: 4) == .unsampled)  // the sample predates the command
        #expect(check(1, (50, 50), sample: nil) == .unsampled)
        #expect(check(9, (50, 50)) == .stale)  // planned frame unknown
        h.record(seq: 4, ts: 8, changedRect: nil)  // a full repaint
        #expect(ClientSession.revalidation(seq: 2, point: (50, 50), end: nil, history: h, sample: 8, since: 5, now: 8, maxAge: 5) == .stale)
        h = FrameHistory()
        h.record(seq: 1, ts: 0, changedRect: [0, 0, 400, 250])
        h.record(seq: 2, ts: 6, changedRect: [])
        #expect(ClientSession.revalidation(seq: 1, point: nil, end: nil, history: h, sample: 6, since: 5, now: 6, maxAge: 5) == .valid)
    }

    /// 0.2.40 with System Settings in front: a brief password-check hold
    /// between the planned frame and dispatch failed every command as
    /// lost_screen. A hold now pauses: once a newer sample shows the target
    /// unchanged, clicks and open run; a changed target still fails.
    @Test func aBriefHoldBetweenPlanAndDispatchNoLongerLosesTheScreen() async throws {
        let f = try fixture()
        defer { f.s.close() }
        f.s.freshFor = 2.5
        f.frame(1, changed: [0, 0, 400, 250])
        f.capturer.onPause?(.focusedUnknown)
        #expect(f.s.frameVerdict(1, .click(x: 50, y: 50, button: .left, count: 1), f.s.frames[1]) == (.unsampled, "frames_paused:focusedUnknown"))
        #expect(f.s.frameVerdict(1, .open(target: "Zed"), f.s.frames[1]).check == .unsampled)
        f.deliver("c1", "click 50 50", frame: 1)
        try await Task.sleep(for: .milliseconds(80))
        #expect(f.result("c1") == nil)  // waits for the hold to pass
        f.frame(2, changed: [])
        let c1 = await waitFor(f, "c1")
        #expect(c1?.ok == true, "\(String(describing: c1)) \(f.note("c1"))")

        f.capturer.onPause?(.focusedUnknown)
        // Keep this test offline even on machines with Zed installed. Resolving
        // real apps can outlast the sampling deadline or activate an editor.
        f.s.executor.resolveOpen = { _ in .app(path: "/Applications/Fixture.app") }
        f.s.executor.runningPID = { _ in 4242 }
        f.s.executor.performOpen = { _, _ in nil }
        f.s.executor.liveFrontPID = { 4242 }
        f.deliver("o1", #"open "Zed""#, frame: 1)
        try await Task.sleep(for: .milliseconds(80))
        f.frame(3, changed: [0, 0, 400, 250])  // open does not depend on the pixels
        let o1 = await waitFor(f, "o1")
        #expect(o1?.ok == true, "\(String(describing: o1)) \(f.note("o1"))")

        f.capturer.onPause?(.focusedUnknown)
        f.deliver("c2", "click 50 50", frame: 3)
        try await Task.sleep(for: .milliseconds(80))
        f.frame(4, changed: [40, 40, 30, 30])
        let c2 = await waitFor(f, "c2")
        #expect(c2?.error == "stale_target" && f.note("c2").hasPrefix("region_changed"), "\(f.note("c2"))")

        // A real gap (stream status, watchdog) still invalidates, and names its source.
        f.capturer.gapReason = "lost_screen:status:3"
        f.capturer.onGap?()
        f.frame(5, changed: [])
        #expect(f.s.frameVerdict(4, .click(x: 50, y: 50, button: .left, count: 1), f.s.frames[4]) == (.stale, "lost_screen:status:3"))
    }

    /// The host can keep the planner out of protected apps: refused at once, nothing posted.
    @Test func aProtectedTargetIsRefusedWithoutInput() async throws {
        let f = try fixture()
        defer { f.s.close() }
        f.s.freshFor = 2.5
        let asked = Box<[[CGPoint]]>([])
        f.s.events.protectedTarget = { command, points in
            if case .open = command { return nil }
            asked.value.append(points)
            return "System Settings"
        }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "click 50 50", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.ok == false && c1?.error == "protected_app")
        #expect(f.done.value["c1"]?.localNote == "System Settings is protected")
        #expect(asked.value.count == 1 && asked.value[0].count == 1 && f.poster.log.isEmpty)
        // A drag is judged at both ends; keys by the focused app (no points).
        f.deliver("c2", "drag 10 10 300 200", frame: 1)
        _ = await waitFor(f, "c2")
        f.deliver("c3", "press enter", frame: 1)
        _ = await waitFor(f, "c3")
        #expect(asked.value.count == 3 && asked.value[1].count == 2 && asked.value[2].isEmpty)
        #expect(asked.value[1][0] != asked.value[1][1])
        #expect(!ClientSession.drivesInput(.open(target: "Zed")) && ClientSession.drivesInput(.press(keys: ["a"])))
    }
    /// A frame captured before a hold but delivered after it is not dropped:
    /// its change stays in the history, so a click planned before it on the
    /// changed target cannot revalidate against the post-hold frame.
    @Test func aFrameCapturedBeforeAHoldKeepsItsChange() async throws {
        let f = try fixture()
        defer { f.s.close() }
        f.s.freshFor = 2.5
        f.frame(1, changed: [0, 0, 400, 250])
        let before = f.s.clock.now()
        try await Task.sleep(for: .milliseconds(20))
        f.capturer.onPause?(.focusedUnknown)  // frame 2 was captured, not yet delivered
        f.frame(2, changed: [40, 40, 30, 30], at: before)
        #expect(f.s.frameVerdict(2, .press(keys: ["a"]), f.s.frames[2]).why == "frames_paused:focusedUnknown")
        f.deliver("c1", "click 50 50", frame: 1)
        try await Task.sleep(for: .milliseconds(80))
        #expect(f.result("c1") == nil)
        f.frame(3, changed: [])  // after the hold: unchanged against frame 2
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == "stale_target" && f.note("c1").hasPrefix("region_changed"), "\(f.note("c1"))")
    }
}

/// Sidekick 0.2.41: on macOS 27 a frame's display time runs a few
/// milliseconds ahead of the capture callback, and every such frame was
/// refused as from the future (lost_screen on every planner turn).
@Suite struct DisplayLeadTests {
    @Test func aDisplayTimeJustAheadOfNowIsNow() {
        #expect(ScreenCapturer.clampLead(10.005, now: 10) == 10)
        #expect(ScreenCapturer.clampLead(10.06, now: 10) == 10)
    }
    @Test func aDisplayTimeFarAheadStaysInTheFuture() {
        #expect(ScreenCapturer.clampLead(10.2, now: 10) == 10.2)
    }
    @Test func aPastDisplayTimeIsUnchanged() {
        #expect(ScreenCapturer.clampLead(9.5, now: 10) == 9.5)
    }

    /// Host ticks for a display time `ahead` seconds from now.
    static func ticks(ahead: Double) -> UInt64 {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let nanos = Double(DispatchTime.now().uptimeNanoseconds) + ahead * 1e9
        return UInt64((nanos * Double(tb.denom) / Double(tb.numer)).rounded())
    }

    /// Through the stream callback's own checks: a lead within the clamp is
    /// processed, a longer one is dropped, and neither loses the screen;
    /// blank and suspended frames still do.
    @Test func framesAheadOfTheCallbackNeverLoseTheScreen() throws {
        let (c, _) = try QuietStreamTests().capturer(quiet: 0)
        var gaps: [String] = [], logs: [String] = []
        c.onGap = { gaps.append(c.gapReason) }
        c.onLog = { logs.append($0) }
        let image = try SecureFieldMaskTests.white()
        func feed(ahead: Double, status: SCFrameStatus? = .complete) {
            var info: [SCStreamFrameInfo: Any] = [.displayTime: NSNumber(value: Self.ticks(ahead: ahead))]
            if let status { info[.status] = status.rawValue }
            c.sample(info, image: image)
        }
        feed(ahead: 0.001)
        #expect(c.framesSeen == 1 && gaps.isEmpty)
        feed(ahead: 0.06)
        #expect(c.framesSeen == 2 && gaps.isEmpty)
        #expect(c.leadSeen.max > 0.05 && c.leadSeen.max < ScreenCapturer.displayLead && c.leadSeen.drops == 0)
        for _ in 0..<2 {
            feed(ahead: 0.3)
            feed(ahead: 0.3, status: nil)
        }
        #expect(c.framesSeen == 2 && gaps.isEmpty, "\(gaps)")
        #expect(c.leadSeen.drops == 4 && c.leadSeen.max > 0.25)
        #expect(logs.filter { $0.hasPrefix("capture: dropped a frame") }.count == 1, "\(logs)")
        // Blank and suspended frames still lose the screen, ahead or not.
        feed(ahead: 0.3, status: .blank)
        #expect(gaps == ["lost_screen:status:\(SCFrameStatus.blank.rawValue)"], "\(gaps)")
        let (d, _) = try QuietStreamTests().capturer(quiet: 0)
        var lost = 0
        d.onGap = { lost += 1 }
        d.sample([.displayTime: NSNumber(value: Self.ticks(ahead: 0.001)), .status: SCFrameStatus.suspended.rawValue],
                 image: nil)
        #expect(lost == 1 && d.gapReason == "lost_screen:status:\(SCFrameStatus.suspended.rawValue)")
    }

}
