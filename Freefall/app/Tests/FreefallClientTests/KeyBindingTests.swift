import CoreGraphics
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// 0.2.41 live incident: "Close the Finder window". A click landed on Zed's
/// window behind Finder and brought Zed forward; the planner's approved
/// cmd+w then closed a tab in Zed. Keys and text now go only to the app that
/// was in front for their frame, for their approval, and (for destructive
/// keys) the app the request names.
extension SampleStallTests {
    /// Which app gets the keys, not how fresh the frame is: on a busy Mac the
    /// 150 ms of `fixture()` passes between a frame and its command.
    func keyFixture() throws -> Fixture {
        let f = try fixture()
        f.s.freshFor = 60
        return f
    }

    static let finder = FrontApp(pid: 100, bundle: "com.apple.finder", name: "Finder")
    static let zed = FrontApp(pid: 200, bundle: "dev.zed.Zed", name: "Zed")

    @Test func aKeyIsRefusedWhenAnotherAppCameForwardAfterItsFrame() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let front = Box(Self.finder)
        f.s.frontApp = { front.value }
        f.frame(1, changed: [0, 0, 400, 250])
        front.value = Self.zed  // a click brought Zed forward
        f.deliver("c1", "press cmd+w", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == "stale_target" && f.note("c1").hasPrefix("front_changed"), "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
        // Accessibility naming another process with keyboard focus refuses too.
        f.frame(2, changed: [])
        f.s.focusedPID = { Self.finder.pid }
        f.deliver("c2", "type hello", frame: 2)
        let c2 = await waitFor(f, "c2")
        #expect(c2?.error == "stale_target" && f.note("c2").hasPrefix("front_changed:focus"), "\(f.note("c2"))")
        #expect(f.poster.log.isEmpty)
        // The same app in front and focused: the key runs.
        f.s.focusedPID = { Self.zed.pid }
        f.frame(3, changed: [])
        f.deliver("c3", "press cmd+c", frame: 3)
        let c3 = await waitFor(f, "c3")
        #expect(c3?.ok == true, "\(f.note("c3"))")
        #expect(!f.poster.log.isEmpty)
    }

    @Test func anApprovalForOneAppNeverReleasesAKeyIntoAnother() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let front = Box(Self.zed)
        f.s.frontApp = { front.value }
        f.frame(1, changed: [0, 0, 400, 250])  // planned with Zed in front
        front.value = Self.finder
        f.s.events.approval = { _, reply in reply(true) }  // shown and allowed for Finder
        f.s.confirm(ConfirmRequest(confirmID: "k1", cmdID: "c1", summary: "press cmd+w", countdown: 5))
        front.value = Self.zed
        f.deliver("c1", "press cmd+w", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == "stale_target" && f.note("c1").hasPrefix("front_changed:approval"), "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
    }

    @Test func aDestructiveKeyWaitsForTheAppTheRequestNames() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let front = Box(Self.zed)
        f.s.frontApp = { front.value }
        f.s.requestApp = RequestApp(name: "Finder", bundles: ["com.apple.finder"])
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "press cmd+w", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == ClientSession.wrongApp && f.note("c1").hasPrefix("wrong_app"), "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
        // A key that closes nothing still goes to the app in front.
        f.deliver("c2", "press cmd+c", frame: 1)
        #expect(await waitFor(f, "c2")?.ok == true)
        // With Finder in front (brought forward with open), cmd+w runs.
        front.value = Self.finder
        f.frame(2, changed: [])
        let before = f.poster.log.count
        f.deliver("c3", "press cmd+w", frame: 2)
        #expect(await waitFor(f, "c3")?.ok == true)
        #expect(f.poster.log.count > before)
    }

    /// The front app changes after three chunks of a `type`: it stops there,
    /// and since text already went in the error stands (never a replayable stale).
    @Test func typingStopsWhereAnotherAppCameForward() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let typed = { f.poster.log.filter { $0.0.kind == .unicode }.count }
        f.s.frontApp = { typed() >= 3 ? Self.zed : Self.finder }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "type \"" + String(repeating: "abcdefghij", count: 10) + "\"", frame: 1)  // five chunks
        let c1 = await waitFor(f, "c1")
        #expect(c1?.ok == false && c1?.error != "stale_target", "\(String(describing: c1))")
        #expect(typed() == 3)
        #expect(f.note("c1").hasPrefix("front_changed"), "\(f.note("c1"))")
        // The host's action trace says where the keys were bound and what was in front.
        #expect(f.note("c1").hasSuffix("bound 100 front 200 ax 100 · posted 3"), "\(f.note("c1"))")
        #expect(c1?.observed?["detail"] == .string(ClientSession.frontChanged))
    }

    /// The next pieces of a long `type` go nowhere once the person switched
    /// apps, even while AppKit still names the old app in front.
    @Test func typingStopsWhenOnlyAccessibilitySeesTheSwitch() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let typed = { f.poster.log.filter { $0.0.kind == .unicode }.count }
        f.s.frontApp = { Self.finder }
        f.s.focusedPID = { typed() >= 2 ? Self.zed.pid : Self.finder.pid }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "type \"" + String(repeating: "abcdefghij", count: 10) + "\"", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == false)
        #expect(typed() == 2 && f.note("c1").hasPrefix("front_changed:focus"), "\(f.note("c1"))")
    }

    /// On some Macs Accessibility never names the app with focus: an open
    /// that worked is not reported as failed there. A named other app is.
    /// Off the main thread: its waits would hold up suites that time things there.
    @Test func anOpenCountsWhenAccessibilityNamesNoApp() async {
        await Task.detached {
            let ex = Executor(mode: .drive, poster: RecordingPoster())
            ex.focusSilence = 0.05
            ex.resolveOpen = { _ in .app(path: "/Applications/Fixture.app") }
            ex.performOpen = { _, _ in nil }
            ex.runningPID = { _ in 200 }
            ex.liveFrontPID = { nil }
            ex.frontmostPID = { 200 }
            #expect(ex.open("Fixture").ok)
            ex.frontmostPID = { 100 }
            #expect(ex.open("Fixture").error == "open_not_active")
            ex.frontmostPID = { 200 }
            ex.liveFrontPID = { 100 }
            #expect(ex.open("Fixture").error == "open_not_active")
        }.value
    }

    /// Plain keys and text follow an open to the app it brought forward;
    /// a close key planned on the same frame is stale until a new frame.
    @Test func plainKeysFollowAnOpenToTheAppItBroughtForward() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let front = Box(Self.finder)
        let opened = Box<pid_t?>(Self.zed.pid)
        let comes = Box<FrontApp>(Self.zed)
        f.s.frontApp = { front.value }
        f.s.executor.resolveOpen = { _ in .app(path: "/Applications/Fixture.app") }
        f.s.executor.runningPID = { _ in opened.value }
        f.s.executor.performOpen = { _, _ in front.value = comes.value; return nil }
        f.s.executor.liveFrontPID = { front.value.pid }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "open \"Zed\"", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true)
        f.frame(2, changed: [])
        f.deliver("c2", "type hello", frame: 1)
        #expect(await waitFor(f, "c2")?.ok == true, "\(f.note("c2"))")
        let before = f.poster.log.count
        f.frame(3, changed: [])
        f.deliver("c3", "press cmd+w", frame: 1)
        let c3 = await waitFor(f, "c3")
        #expect(c3?.error == "stale_target" && f.note("c3").hasPrefix("front_changed:moved"), "\(f.note("c3"))")
        #expect(c3?.observed?["detail"] == .string(ClientSession.frontChanged))
        #expect(f.poster.log.count == before)
        f.frame(4, changed: [])
        f.deliver("c4", "press cmd+w", frame: 4)
        #expect(await waitFor(f, "c4")?.ok == true, "\(f.note("c4"))")

        // An open that ends with another app in front fails (Scratch B stayed
        // in front of Scratch A) and does not hand that app the keys.
        opened.value = 300
        comes.value = Self.finder
        f.frame(5, changed: [])
        f.deliver("c5", "open \"Safari\"", frame: 5)
        #expect(await waitFor(f, "c5")?.error == "open_not_active")
        f.frame(6, changed: [])
        let posted = f.poster.log.count
        f.deliver("c6", "type hi", frame: 5)
        let c6 = await waitFor(f, "c6")
        // Refused either as front_changed or, after the open's 2 s wait for
        // focus, as an old frame: never posted.
        #expect(c6?.error == "stale_target" && f.poster.log.count == posted, "\(f.note("c6"))")

        // Which process an open brought forward is unknown: the keys stay with the frame's app.
        opened.value = nil
        comes.value = Self.zed
        f.frame(7, changed: [])  // Finder in front
        f.deliver("c7", "open \"Zed\"", frame: 7)
        #expect(await waitFor(f, "c7")?.error == "open_not_active")
        f.frame(8, changed: [])
        f.deliver("c8", "type hi", frame: 7)
        #expect(await waitFor(f, "c8")?.error == "stale_target", "\(f.note("c8"))")
    }

    /// A key whose frame has no record (none named, never seen, or evicted) is refused.
    @Test func aKeyWithoutAFrameRecordIsRefused() throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.frame(1, changed: [0, 0, 400, 250])
        let press = Command.press(keys: ["a"])
        #expect(f.s.keyProblem(WireCommand(cmdID: "c1", line: "press a"), press, mode: .drive)?.why == "front_changed:no_frame")
        #expect(f.s.keyProblem(WireCommand(cmdID: "c2", line: "press a", frameSeq: 999), press, mode: .drive)?.why
            == "front_changed:no_frame")
        let planned = WireCommand(cmdID: "c3", line: "press a", frameSeq: 1)
        #expect(f.s.keyProblem(planned, press, mode: .drive) == nil)
        for n in 2...70 { f.frame(UInt32(n), changed: []) }
        #expect(f.s.keyProblem(planned, press, mode: .drive)?.why == "front_changed:no_frame")
    }

    /// `hold cmd` then `press w` is cmd+w: it waits for the app the request names.
    @Test func aHeldCmdMakesALaterWAClose() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.zed }
        f.s.requestApp = RequestApp(name: "Finder", bundles: ["com.apple.finder"])
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "hold cmd", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
        let before = f.poster.log.count
        f.deliver("c2", "press w", frame: 1)
        let c2 = await waitFor(f, "c2")
        #expect(c2?.error == ClientSession.wrongApp && f.note("c2").hasPrefix("wrong_app"), "\(f.note("c2"))")
        #expect(f.poster.log.count == before)
        f.deliver("c3", "release cmd", frame: 1)
        #expect(await waitFor(f, "c3")?.ok == true)
    }

    /// A refused key after `hold cmd`, then the task ends (Live's end calls
    /// userStop): cmd is let go, nothing stays held.
    @Test func aRefusedLineThenTheEndReleasesAHeldModifier() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.zed }
        f.s.requestApp = RequestApp(name: "Finder", bundles: ["com.apple.finder"])
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "hold cmd", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
        f.deliver("c2", "press w", frame: 1)
        #expect(await waitFor(f, "c2")?.error == ClientSession.wrongApp)
        #expect(f.s.executor.held.keys == ["cmd"])
        f.s.userStop()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(f.s.executor.held.isEmpty)
        let cmd = f.poster.log.filter { $0.0.key == "cmd" }.map(\.0.kind)
        #expect(cmd == [.keyDown, .keyUp], "\(cmd)")
    }

    /// A request that names two apps: a destructive key may go to either.
    @Test func aDestructiveKeyMayGoToAnyAppTheRequestNames() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let front = Box(Self.finder)
        f.s.frontApp = { front.value }
        f.s.requestApp = RequestApp(name: "Finder, Zed", bundles: ["com.apple.finder", "dev.zed.Zed"])
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "press cmd+w", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
        front.value = Self.zed
        f.frame(2, changed: [])
        f.deliver("c2", "press cmd+w", frame: 2)
        #expect(await waitFor(f, "c2")?.ok == true, "\(f.note("c2"))")
        front.value = FrontApp(pid: 300, bundle: "com.apple.Notes", name: "Notes")
        f.frame(3, changed: [])
        f.deliver("c3", "press cmd+w", frame: 3)
        #expect(await waitFor(f, "c3")?.error == ClientSession.wrongApp)
        // Named but not running when the request came: matched by its display name.
        f.s.requestApp = RequestApp(name: "Slack", bundles: [], names: ["slack"])
        front.value = FrontApp(pid: 400, bundle: "com.tinyspeck.slackmacgap", name: "Slack")
        f.frame(4, changed: [])
        f.deliver("c4", "press cmd+w", frame: 4)
        #expect(await waitFor(f, "c4")?.ok == true, "\(f.note("c4"))")
    }

    /// An approved close key posts only while the window it was approved
    /// over is still focused with no sheet; the approval is dropped when the
    /// command finishes.
    @Test func anApprovedCloseKeyPostsOnlyInTheWindowItWasApprovedIn() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        let still = Box(true)
        f.s.focusedWindow = { _ in { still.value } }
        f.s.events.approval = { _, reply in reply(true) }
        f.frame(1, changed: [0, 0, 400, 250])
        f.s.confirm(ConfirmRequest(confirmID: "k1", cmdID: "c1", summary: "press cmd+w", countdown: 5))
        still.value = false  // another window came forward, or a sheet opened
        f.deliver("c1", "press cmd+w", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == "stale_target" && f.note("c1").hasPrefix("front_changed:window"), "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
        #expect(f.s.approvedFront.isEmpty)
        still.value = true
        f.frame(2, changed: [])
        f.s.confirm(ConfirmRequest(confirmID: "k2", cmdID: "c2", summary: "press cmd+w", countdown: 5))
        f.deliver("c2", "press cmd+w", frame: 2)
        #expect(await waitFor(f, "c2")?.ok == true, "\(f.note("c2"))")
        // No window could be read when it was approved: refused.
        f.s.focusedWindow = { _ in nil }
        f.frame(3, changed: [])
        f.s.confirm(ConfirmRequest(confirmID: "k3", cmdID: "c3", summary: "press cmd+w", countdown: 5))
        f.deliver("c3", "press cmd+w", frame: 3)
        #expect(await waitFor(f, "c3")?.error == "stale_target")
        #expect(f.s.approvedFront.isEmpty)
    }

    /// Accessibility that gives no focus answer is asked once per command, not before every key.
    @Test func accessibilityThatDoesNotAnswerIsAskedOncePerCommand() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let asked = Box(0)
        f.s.focusedPID = { asked.value += 1; return nil }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "type \"" + String(repeating: "abcdefghij", count: 10) + "\"", frame: 1)
        #expect(await waitFor(f, "c1")?.ok == true, "\(f.note("c1"))")
        #expect(asked.value == 1)
    }

    /// The system-wide focus read sets no global timeout: it runs on its own
    /// queue, the caller waits briefly, one read at a time, answers reused for 50 ms.
    @Test func theFocusReadWaitsBrieflyOneAtATime() {
        let release = DispatchSemaphore(value: 0)
        let now = Box(0.0)
        let slow = FocusedApp(read: { release.wait(); return 42 }, now: { now.value })
        #expect(slow.read(wait: 0.05) == nil)  // late
        #expect(slow.read(wait: 0.05) == nil)  // the first read has not come back: not asked again
        release.signal()
        var answer: pid_t?
        for _ in 0..<200 where answer == nil {
            usleep(5_000)
            answer = slow.read(wait: 0.05)
        }
        #expect(answer == 42)
        let calls = Box(0)
        let quick = FocusedApp(read: { calls.value += 1; return 7 }, now: { now.value })
        #expect(quick.read(wait: 0.5) == 7 && quick.read(wait: 0.5) == 7 && calls.value == 1)
        now.value = 0.06
        #expect(quick.read(wait: 0.5) == 7 && calls.value == 2)
    }

    /// Each frame names the app in front when it went out (Private mode: only the target).
    @Test func eachFrameNamesTheAppInFront() throws {
        let f = try keyFixture()
        defer { f.s.close() }
        let frame = CapturedFrame(jpeg: Data(), seq: 1, ts: 0, width: 400, height: 250, display: SampleStallTests.display,
                                  changedRect: [], cropped: false, windows: nil, captured: 0)
        #expect(f.s.frameMeta(frame, front: Self.finder).front_app == "Finder")
        #expect(f.s.frameMeta(frame, front: nil).front_app == nil)
    }
}

/// Review of 8369799: close, quit and delete keys need a focus answer and
/// the window focused for their frame, with or without an approval.
extension SampleStallTests {
    @Test func aCloseKeyNeedsAFocusAnswerAndPlainKeysDoNot() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        f.s.focusedPID = { nil }
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "press cmd+w", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == "stale_target" && f.note("c1").hasPrefix("front_changed:focus_unknown"), "\(f.note("c1"))")
        f.deliver("c2", "press delete", frame: 1)
        #expect(await waitFor(f, "c2")?.error == "stale_target")
        #expect(f.poster.log.isEmpty)
        f.deliver("c3", "press a", frame: 1)
        #expect(await waitFor(f, "c3")?.ok == true, "\(f.note("c3"))")
    }

    /// Quit and close post only as exactly cmd+q and cmd+w: every other
    /// variant is refused before any binding, held modifiers included.
    @Test func onlyExactQuitAndCloseChordsPost() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        f.frame(1, changed: [0, 0, 400, 250])
        for (id, line) in [("c1", "press cmd+shift+q"), ("c2", "press cmd+option+shift+q"), ("c3", "press cmd+option+w"),
                           ("c4", "press cmd+shift+w"), ("c5", "press rightcmd+control+q")] {
            f.deliver(id, line, frame: 1)
            let r = await waitFor(f, id)
            #expect(r?.error == ClientSession.closeVariant, "\(line) \(String(describing: r?.error)) \(f.note(id))")
        }
        #expect(f.poster.log.isEmpty)
        #expect(Command.press(keys: ["cmd", "q"]).closeVariant() == false && Command.press(keys: ["cmd", "w"]).closeVariant() == false)
        #expect(Command.press(keys: ["q"]).closeVariant(held: ["cmd", "shift"]))
        f.deliver("c6", "press cmd+w", frame: 1)
        #expect(await waitFor(f, "c6")?.ok == true, "\(f.note("c6"))")
    }

    /// Delete posts with cmd only as exactly cmd+delete: every other cmd
    /// delete chord is refused before any binding.
    @Test func onlyExactCmdDeletePosts() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        f.frame(1, changed: [0, 0, 400, 250])
        for (id, line) in [("c1", "press cmd+shift+delete"), ("c2", "press cmd+option+delete"),
                           ("c3", "press cmd+option+shift+delete"), ("c4", "press cmd+forwarddelete")] {
            f.deliver(id, line, frame: 1)
            let r = await waitFor(f, id)
            #expect(r?.error == ClientSession.deleteVariant, "\(line) \(String(describing: r?.error)) \(f.note(id))")
        }
        #expect(f.poster.log.isEmpty)
        #expect(!Command.press(keys: ["cmd", "delete"]).deleteVariant() && !Command.press(keys: ["delete"]).deleteVariant())
        #expect(Command.press(keys: ["delete"]).deleteVariant(held: ["cmd", "option"]))
        f.deliver("c5", "press cmd+delete", frame: 1)
        #expect(await waitFor(f, "c5")?.ok == true, "\(f.note("c5"))")
    }

    /// No approval needed: the window focused when the frame went out is the
    /// one a close or delete key may act on.
    @Test func aCloseKeyActsOnlyInTheWindowFocusedForItsFrame() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        let still = Box(true)
        f.s.focusedWindow = { _ in { still.value } }
        f.frame(1, changed: [0, 0, 400, 250])
        still.value = false  // another window of the same app, or a sheet
        f.deliver("c1", "press cmd+w", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == "stale_target" && f.note("c1").hasPrefix("front_changed:window"), "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
        let posted = f.poster.log.count
        still.value = true
        f.deliver("c3", "press cmd+w", frame: 1)
        #expect(await waitFor(f, "c3")?.ok == true, "\(f.note("c3"))")
        #expect(f.poster.log.count > posted)
        // A frame whose window could not be read refuses them.
        f.s.focusedWindow = { _ in nil }
        f.frame(2, changed: [])
        f.deliver("c4", "press forwarddelete", frame: 2)
        #expect(await waitFor(f, "c4")?.error == "stale_target")
    }

    /// The app recorded with a frame is read when it goes out: an app that
    /// came forward around its capture makes that record doubtful.
    @Test func keysOnAFrameCapturedAroundAnAppSwitchAreRefused() async throws {
        let f = try keyFixture()
        defer { f.s.close() }
        f.s.frontApp = { Self.finder }
        f.s.noteActivation(at: f.s.clock.now())
        f.frame(1, changed: [0, 0, 400, 250])
        f.deliver("c1", "press a", frame: 1)
        let c1 = await waitFor(f, "c1")
        #expect(c1?.error == "stale_target" && f.note("c1").hasPrefix("front_changed:activation"), "\(f.note("c1"))")
        #expect(f.poster.log.isEmpty)
        try await Task.sleep(for: .milliseconds(Int(ClientSession.activationSlack * 1000) + 50))
        f.frame(2, changed: [])
        f.deliver("c2", "press a", frame: 2)
        #expect(await waitFor(f, "c2")?.ok == true, "\(f.note("c2"))")
    }

    /// A sheet is a child with the role AXSheet; unreadable means covered.
    @Test func aWindowIsClearOnlyWhenNoChildIsASheet() {
        #expect(FrontApp.clearOfSheets(.success, roles: ["AXButton", "AXToolbar", "AXGroup"]) == true)
        #expect(FrontApp.clearOfSheets(.success, roles: []) == true)
        #expect(FrontApp.clearOfSheets(.noValue, roles: nil) == true)
        #expect(FrontApp.clearOfSheets(.success, roles: ["AXButton", nil, "AXSheet"]) == false)
        #expect(FrontApp.clearOfSheets(.success, roles: ["AXButton", nil]) == nil)
        #expect(FrontApp.clearOfSheets(.success, roles: nil) == nil)
        #expect(FrontApp.clearOfSheets(.cannotComplete, roles: nil) == nil)
        #expect(FrontApp.clearOfSheets(.apiDisabled, roles: nil) == nil)
    }
}
