import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Sidekick Live (`yieldsToUser`): the user keeps typing and clicking while a
/// task runs. Offline: Drive with a RecordingPoster, no tap, no connection.
@MainActor @Suite(.serialized) struct YieldToUserTests {
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ v: T) { stored = v }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    struct Fixture {
        let s: ClientSession
        let poster: RecordingPoster
        let tap: UserInputTap
        let sent: Box<[Envelope]>
        /// Session-clock time and kind of every posted event. The drag back
        /// to the press point that lets go of a button counts as a release.
        let posted: Box<[(Double, OSEvent.Kind)]>
        /// Times of the user's input that counted as activity (the tap's onActivity).
        let activity: Box<[Double]>
        var posts: [Double] { posted.value.map(\.0) }

        var nacks: [InputNack] { sent.value.filter { $0.type == EventType.inputNack }.compactMap { try? $0.payload(InputNack.self) } }
        var results: [CommandResult] {
            sent.value.filter { $0.type == EventType.commandResults }
                .compactMap { try? $0.payload(CommandResults.self).results }.flatMap { $0 }
        }

        /// One user event now, through the same arbiter and callbacks start() installs.
        @discardableResult
        func user(_ kind: ObservedInput.Kind, key: UInt16? = nil, x: Double? = nil) -> Double {
            let t = s.clock.now()
            tap.handle(ObservedInput(kind: kind, keyCode: key, time: t, x: x, y: x.map { _ in 0 }))
            return t
        }

        /// Pointer lines are planned on frame 1 (the fixture's mapping).
        func deliver(_ id: String, _ line: String) {
            s.handle(Envelope(type: EventType.commands, ts: 0,
                              data: ["cmds": [["cmd_id": .string(id), "line": .string(line), "mode": "drive", "frame_seq": 1]]]))
        }
    }

    static let mapping = Mapping(shotW: 400, shotH: 250, display: .init(id: 1, x: 0, y: 0, widthPt: 400, heightPt: 250, scale: 1))

    func fixture(idle: Double = 0.08, postDelay: Double = 0, capture: Bool = false) -> Fixture {
        var config = SessionConfig()
        config.mode = .drive
        config.driveConsent = true
        config.captureEnabled = capture
        config.inputTap = false
        config.yieldsToUser = true
        let poster = RecordingPoster()
        let s = ClientSession(config: config, poster: poster)
        s.executor.injected = InjectedInput()
        s.yieldIdle = idle
        if !capture {
            s.frames[1] = Self.mapping
            s.latest = Self.mapping
        }
        let sent = Box<[Envelope]>([])
        s.connection.sentTap = { sent.value.append($0) }
        let posted = Box<[(Double, OSEvent.Kind)]>([])
        let pressedAt = Box<(Double?, Double?)>((nil, nil))
        poster.onPost = { [clock = s.clock] e in
            // Letting go of a button (a stop, or the user's input) first drags
            // it back to where it went down: a release, not an action.
            var kind = e.kind
            if e.kind == .mouseDown { pressedAt.value = (e.x, e.y) }
            if e.kind == .mouseDrag, pressedAt.value.0 != nil, e.x == pressedAt.value.0, e.y == pressedAt.value.1 { kind = .mouseUp }
            if e.kind == .mouseUp { pressedAt.value = (nil, nil) }
            posted.value.append((clock.now(), kind))
            if [.unicode, .keyDown, .mouseDrag].contains(e.kind), postDelay > 0 { usleep(useconds_t(postDelay * 1e6)) }
        }
        let tap = UserInputTap(clock: s.clock)
        tap.agentBusy = { [weak s] in s?.acceptsTakeover ?? false }
        tap.onDecision = { [weak s] d, input in s?.observeDecision(d, input: input) }
        let activity = Box<[Double]>([])
        tap.onActivity = { [weak s] input in
            activity.value.append(input.time)
            s?.userActivity(input)
        }
        return Fixture(s: s, poster: poster, tap: tap, sent: sent, posted: posted, activity: activity)
    }

    func settle(_ f: Fixture, timeout: Double = 10) async {
        let end = Date().addingTimeInterval(timeout)
        // Keys a `hold` line left down are not unfinished work here.
        while (f.s.inFlight != nil || !f.s.queue.isEmpty || f.s.dispatching != nil) && Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Let deferred tap decisions and results reach the main queue.
        try? await Task.sleep(for: .milliseconds(20))
    }

    func label(_ s: ClientSession, _ l: String) {
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": .string(l)]))
    }

    @Test func sessionCreateAsksTheBrainToYield() throws {
        for yields in [false, true] {
            var config = SessionConfig()
            config.yieldsToUser = yields
            config.inputTap = false
            let s = ClientSession(config: config)
            let sent = Box<[Envelope]>([])
            s.connection.sentTap = { sent.value.append($0) }
            s.opened()
            let create = try #require(sent.value.first)
            guard case .object(let o) = create.data else { Issue.record("no object"); continue }
            #expect(o["yield_to_user"] == (yields ? .bool(true) : nil))
            s.close()
        }
    }

    @Test func inputWhileThinkingIsIgnored() async {
        let f = fixture()
        defer { f.s.close() }
        label(f.s, "Thinking")
        #expect(f.s.acceptsTakeover)
        f.user(.keyDown, key: 0)
        f.user(.mouseDown, x: 10)
        f.user(.scroll, x: 10)
        for i in 0..<8 { f.user(.mouseMove, x: 40 * Double(i)) }
        f.user(.flagsChanged)
        await settle(f)
        #expect(f.sent.value.isEmpty, "no NACK, no stop: \(f.sent.value.map(\.type))")
        #expect(!f.s.stopped && f.s.acceptsTakeover)
        // The plan goes on: its first command runs once the user pauses.
        label(f.s, "Working")
        f.deliver("c1", "press a")
        await settle(f)
        #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.ok == true)
        #expect(f.poster.log.map(\.0.kind) == [.keyDown, .keyUp])
    }

    @Test func aCommandWaitsForThePauseThenRuns() async throws {
        let f = fixture(idle: 0.15)
        defer { f.s.close() }
        label(f.s, "Working")
        let typed = f.user(.keyDown, key: 0)
        f.deliver("c1", "press a")
        #expect(f.poster.log.isEmpty && f.s.inFlight?.cmd_id == "c1")
        // Still typing: the pause starts again.
        try await Task.sleep(for: .milliseconds(80))
        let again = f.user(.keyDown, key: 1)
        #expect(f.poster.log.isEmpty)
        await settle(f)
        let first = try #require(f.posts.first)
        #expect(first >= again + 0.15 && first > typed)
        #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.ok == true && f.nacks.isEmpty)
    }

    @Test func aLongWaitGivesTheCommandBackAndSaysSo() async {
        // Well above the gaps between the moves below, also on a busy Mac.
        let f = fixture(idle: 0.4)
        defer { f.s.close() }
        f.s.yieldLimit = 0.2
        var shown: [Bool] = []
        f.s.events.yielding = { shown.append($0) }
        label(f.s, "Working")
        f.user(.keyDown, key: 0)
        f.deliver("c1", "press a")
        let end = Date().addingTimeInterval(10)
        while Date() < end, f.results.isEmpty {
            f.user(.scroll)
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(f.poster.log.isEmpty)
        #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.error == ClientSession.userActive)
        #expect(shown == [true] && !f.s.stopped && f.nacks.isEmpty)
        // The brain sends the next line; it runs in the next pause.
        f.s.yieldLimit = 5
        f.deliver("c2", "press b")
        await settle(f)
        #expect(f.results.last?.cmd_id == "c2" && f.results.last?.ok == true)
        #expect(shown == [true, false])
    }

    /// The wait shows after `yieldNotice`, long before the limit, and goes
    /// away when the line runs or the run ends; a short wait never shows.
    @Test func aWaitShowsEarlyAndEndsWithTheStepOrTheRun() async throws {
        let f = fixture(idle: 0.4)
        defer { f.s.close() }
        f.s.yieldNotice = 1.2
        var shown: [(Bool, Double)] = []
        f.s.events.yielding = { [s = f.s] in shown.append(($0, s.clock.now())) }
        func busy(until done: () -> Bool) async throws {
            let end = Date().addingTimeInterval(10)
            while !done(), Date() < end {
                f.user(.scroll)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        label(f.s, "Working")
        f.user(.scroll)
        f.deliver("c1", "click 100 100")
        await settle(f)
        #expect(f.results.last?.ok == true && shown.isEmpty)
        let start = f.user(.scroll)
        f.deliver("c2", "click 100 100")
        try await busy { !shown.isEmpty }
        #expect(shown.map(\.0) == [true] && f.results.count == 1)
        #expect(try #require(shown.first).1 - start >= 1.2)
        await settle(f)
        #expect(f.results.last?.cmd_id == "c2" && f.results.last?.ok == true && shown.map(\.0) == [true, false])
        // Given back at the limit: still waiting, until the run ends.
        f.s.yieldNotice = 0.1
        f.s.yieldLimit = 0.5
        f.user(.scroll)
        f.deliver("c3", "click 100 100")
        try await busy { f.results.count == 3 }
        #expect(f.results.last?.error == ClientSession.userActive && shown.map(\.0) == [true, false, true])
        f.s.handle(Envelope(type: EventType.taskUpdated, ts: 0, data: ["task_id": .string("t"), "state": .string("stopped"), "title": .string("t")]))
        #expect(shown.map(\.0) == [true, false, true, false])
    }

    @Test func keysPlannedBeforeTheUsersLastKeyAreGivenBack() {
        let press = Command.press(keys: ["a"]), click = Command.click(x: 1, y: 1, button: .left, count: 1)
        func check(_ c: Command, press p: Double, active: Double = 5, fresh: Bool = true) -> ClientSession.YieldCheck {
            ClientSession.yieldCheck(c, now: 10, idleFor: 0.5, lastActivity: active, lastPress: p, planned: 4, freshFrame: fresh)
        }
        #expect(check(press, press: 4.5) == .refuse)
        #expect(check(.type(text: "x"), press: 4.5) == .refuse)
        #expect(check(.hold(key: "shift"), press: 4.5) == .refuse)
        #expect(check(.holdMouse(button: .left), press: 3, active: 4.5) == .refuse)
        #expect(check(press, press: 3.5) == .run)
        #expect(check(press, press: -.infinity, active: -.infinity) == .run)
        // Pointer lines keep the frame's own stale-target checks.
        #expect(check(click, press: 4.5) == .run)
        // No frame from after the user's input yet: wait for one.
        #expect(check(click, press: 4.5, fresh: false) == .wait(0.05))
        // Still busy: wait out the rest of the pause.
        if case .wait(let s) = check(click, press: 9.8, active: 9.8) { #expect(abs(s - 0.3) < 1e-9) } else { Issue.record("no wait") }
        // Releases, speech and drawings never wait.
        for c: Command in [.release(key: "all"), .releaseMouse, .say(text: "hi"), .wait(ms: 10)] {
            #expect(ClientSession.yieldCheck(c, now: 10, idleFor: 0.5, lastActivity: 10, lastPress: 10, planned: 4,
                                             freshFrame: false) == .run)
        }
    }

    /// Input that arrives after a line was handed over but before it posted
    /// anything delays the line; it is not given back to be planned again.
    @Test func inputBeforeTheFirstEventDelaysTheLine() async throws {
        let f = fixture(idle: 0.05)
        defer { f.s.close() }
        label(f.s, "Working")
        for (id, line) in [("c1", "click 100 100"), ("c2", "type \"hello\"")] {
            let gate = DispatchSemaphore(value: 0)
            f.s.work.async { gate.wait() }
            f.deliver(id, line)
            #expect(f.s.dispatching == id)
            let touched = f.user(.keyDown, key: 0)
            gate.signal()
            let before = f.posts.count
            await settle(f)
            #expect(f.results.last?.cmd_id == id && f.results.last?.ok == true, "\(line): \(String(describing: f.results.last?.error))")
            #expect(f.posts.count > before && f.posts[before] >= touched + 0.05)
        }
        #expect(f.nacks.isEmpty)
        // One limit for all of its waits.
        f.s.yieldLimit = 0
        let gate = DispatchSemaphore(value: 0)
        f.s.work.async { gate.wait() }
        f.deliver("c3", "click 100 100")
        f.user(.mouseDown, x: 5)
        gate.signal()
        await settle(f)
        #expect(f.results.last?.cmd_id == "c3" && f.results.last?.error == ClientSession.userActive)
    }

    /// One limit from the first wait on: a line that waited, was handed over
    /// and was stopped again does not get a second full limit.
    @Test func aSecondWaitDoesNotStartTheLimitAgain() async throws {
        let f = fixture(idle: 0.3)
        defer { f.s.close() }
        f.s.yieldLimit = 2
        label(f.s, "Working")
        let gate = DispatchSemaphore(value: 0)
        f.s.work.async { gate.wait() }
        let start = f.user(.keyDown, key: 0)
        f.deliver("c1", "click 100 100")
        while f.s.clock.now() < start + 1.4 {
            f.user(.keyDown, key: 0)
            try await Task.sleep(for: .milliseconds(10))
        }
        while f.s.dispatching == nil, f.s.clock.now() < start + 12 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(f.s.dispatching == "c1")
        f.user(.keyDown, key: 0)
        gate.signal()
        while f.results.isEmpty, f.s.clock.now() < start + 12 {
            f.user(.keyDown, key: 0)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(f.results.first?.error == ClientSession.userActive && f.poster.log.isEmpty)
        #expect(f.s.clock.now() - start < 3, "\(f.s.clock.now() - start) s with a 2 s limit")
    }

    /// The brain stops waiting for an answer after 30 s: a line that is late
    /// posts nothing, and one that runs late posts nothing more. Letting go
    /// of held keys is never late.
    @Test func nothingIsPostedAfterTheDeadline() async throws {
        let f = fixture(postDelay: 0.02)
        defer { f.s.close() }
        label(f.s, "Working")
        f.s.postLimit = 0.05
        for (id, line) in [("c1", "click 100 100"), ("c2", "type \"hello\"")] {
            let gate = DispatchSemaphore(value: 0)
            f.s.work.async { gate.wait() }
            f.deliver(id, line)
            try await Task.sleep(for: .milliseconds(60))
            gate.signal()
            await settle(f)
            #expect(f.results.last?.cmd_id == id && f.results.last?.error == "stale_target")
        }
        #expect(f.poster.log.isEmpty)
        f.s.postLimit = 0.3
        let start = f.s.clock.now()
        f.deliver("c3", "type \"\(String(repeating: "lorem ipsum ", count: 50))\"")  // 30 pieces, 0.6 s
        await settle(f)
        #expect(f.results.last?.cmd_id == "c3" && f.results.last?.ok == false)
        #expect(f.posts.count < 30 && f.posts.allSatisfy { $0 < start + 0.35 })
        f.s.postLimit = 25
        f.deliver("c4", "hold shift")
        await settle(f)
        f.s.postLimit = 0
        f.deliver("c5", "release shift")
        await settle(f)
        #expect(f.results.last?.cmd_id == "c5" && f.results.last?.ok == true && f.s.executor.held.isEmpty)
    }

    /// Input after a command posted part of its input stops it before its
    /// next event; it comes back as possibly partly run, never as unrun.
    @Test func inputMidCommandAbandonsItAndTheTaskGoesOn() async throws {
        let f = fixture(idle: 0.05, postDelay: 0.01)
        defer { f.s.close() }
        label(f.s, "Working")
        f.deliver("c1", "type \"\(String(repeating: "lorem ipsum ", count: 50))\"")
        let end = Date().addingTimeInterval(2)
        while f.poster.log.isEmpty && Date() < end { try await Task.sleep(for: .milliseconds(2)) }
        let touched = f.user(.mouseDown, x: 5)
        await settle(f)
        let total = f.poster.log.count
        #expect(total > 0 && total < 10, "typing did not stop early (\(total) of 30 events)")
        #expect(f.posts.allSatisfy { $0 <= touched + 0.003 })
        #expect(f.nacks.isEmpty && !f.s.stopped && f.s.acceptsTakeover)
        #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.error == ClientSession.userActivePartial)
        // The brain re-plans; the next line is not ignored as a late command.
        f.deliver("c2", "press b")
        await settle(f)
        #expect(f.results.map(\.cmd_id) == ["c1", "c2"] && f.results.last?.ok == true)
    }

    @Test func aDragTheUserInterruptsLetsGoOfTheButton() async throws {
        let f = fixture(idle: 0.05, postDelay: 0.01)
        defer { f.s.close() }
        label(f.s, "Working")
        f.deliver("c1", "drag 10 10 200 200")
        let end = Date().addingTimeInterval(2)
        while !f.posted.value.contains(where: { $0.1 == .mouseDrag }) && Date() < end { try await Task.sleep(for: .milliseconds(2)) }
        let touched = f.user(.keyDown, key: 0)
        await settle(f)
        let kinds = f.poster.log.map(\.0.kind)
        #expect(kinds.filter { $0 == .mouseDrag }.count < 8 && kinds.last == .mouseUp, "\(kinds)")
        #expect(f.posted.value.allSatisfy { $0.0 <= touched + 0.003 || $0.1 == .mouseUp || $0.1 == .sleep })
        #expect(f.s.executor.held.isEmpty && f.nacks.isEmpty)
        #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.error == ClientSession.userActivePartial)
    }

    /// The user's input lands just after a command posted its last event but
    /// before its result: it finished, so it is reported done, never as
    /// "did not run" (which would make the brain repeat it).
    @Test func aResultArrivingAsTheUserMovesStands() async throws {
        for line in ["press a", "type \"hello\"", "click 100 100"] {
            let f = fixture(idle: 0.05)
            label(f.s, "Working")
            let last: OSEvent.Kind = line.hasPrefix("click") ? .mouseUp : .keyUp
            let lastCount = line.hasPrefix("type") ? 0 : 1
            var seen = 0
            f.poster.onPost = { e in
                guard e.kind == last || (lastCount == 0 && e.kind == .unicode) else { return }
                seen += 1
                // The user's click reaches the main queue before the result does.
                DispatchQueue.main.async { f.user(.mouseDown, x: 3) }
                usleep(30_000)
            }
            f.deliver("c1", line)
            await settle(f)
            #expect(seen >= 1, "\(line)")
            #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.ok == true, "\(line): \(f.results)")
            #expect(f.nacks.isEmpty && f.s.executor.held.isEmpty, "\(line)")
            f.s.close()
        }
    }

    @Test func heldKeysAreReleasedWhenTheUserMoves() async throws {
        let f = fixture(idle: 0.05)
        defer { f.s.close() }
        label(f.s, "Working")
        f.deliver("c1", "hold shift")
        await settle(f)
        #expect(!f.s.executor.held.isEmpty)
        for i in 0..<3 { f.user(.mouseMove, x: Double(i)) }
        await settle(f)
        #expect(f.s.executor.held.isEmpty)
        #expect(f.poster.log.map(\.0.kind) == [.keyDown, .keyUp])
        let nack = try #require(f.nacks.first)
        #expect(nack.scope == .userInput && nack.cmd_ids.isEmpty && !nack.released.isEmpty && !f.s.stopped)
    }

    /// Esc once stops the task (as a takeover did, not the live session);
    /// Esc twice stops everything.
    @Test func escapeInterruptsAndEscapeTwiceStops() async throws {
        let f = fixture()
        defer { f.s.close() }
        var emergencies = 0
        f.s.events.emergencyStop = { emergencies += 1 }
        label(f.s, "Working")
        f.s.inFlight = WireCommand(cmdID: "c1", line: "wait 1000", mode: "drive")
        f.user(.keyDown, key: Keys.escapeKeyCode)
        await settle(f)
        #expect(f.nacks == [InputNack(scope: .userInput, cmdIDs: ["c1"], released: [], stop: true)])
        #expect(!f.s.stopped && !f.s.acceptsTakeover && emergencies == 0)
        f.deliver("late", "press a")
        #expect(f.s.queue.isEmpty && f.poster.log.isEmpty)  // a line sent before the stop landed never runs
        label(f.s, "Paused")
        label(f.s, "Thinking")
        f.tap.resetKillSwitch()
        f.user(.keyDown, key: Keys.escapeKeyCode)
        f.user(.keyDown, key: Keys.escapeKeyCode)
        await settle(f)
        #expect(f.s.stopped && emergencies == 1)
        #expect(f.nacks.last?.scope == .escape)
    }

    /// Random interleavings of user input and commands (keys, text, clicks,
    /// drags, scrolls, moves): no key, character, press, drag, scroll or
    /// pointer move is ever posted within the pause window after the user's
    /// activity (allowing 3 ms for the one already leaving when the input
    /// arrives). Releases may follow at once: they let go of held input.
    @Test func nothingIsPostedWhileTheUserIsActive() async throws {
        var seed: UInt64 = 0x5eed_1e1d
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        let idle = 0.04
        var posted = 0, yields = 0
        for _ in 0..<24 {
            let f = fixture(idle: idle, postDelay: 0.002)
            label(f.s, "Working")
            var n = 0
            for _ in 0..<(6 + next(10)) {
                try await Task.sleep(for: .milliseconds(next(40)))
                switch next(4) {
                case 0:
                    n += 1
                    let x = 1 + next(390), y = 1 + next(240)
                    let line = ["press a", "type \"\(String(repeating: "xy ", count: 1 + next(40)))\"", "press cmd+shift+left",
                                "hold shift", "release shift", "click \(x) \(y)", "double \(x) \(y)",
                                "drag \(x) \(y) \(1 + next(390)) \(1 + next(240))", "scroll \(x) \(y) 0 \(1 + next(5))",
                                "move \(x) \(y)"][next(10)]
                    f.deliver("c\(n)", line)
                case 1: f.user(.keyDown, key: UInt16(next(40)))
                case 2: f.user([.mouseDown, .scroll, .mouseDrag][next(3)], x: Double(next(400)))
                default:
                    for _ in 0..<(1 + next(4)) { f.user(.mouseMove, x: Double(next(400))) }
                }
            }
            await settle(f)
            for (p, kind) in f.posted.value where kind != .keyUp && kind != .mouseUp && kind != .sleep {
                for u in f.activity.value {
                    #expect(!(p > u + 0.003 && p < u + idle), "\(kind) posted \(Int((p - u) * 1000)) ms after user input")
                }
            }
            posted += f.posts.count
            yields += f.results.filter { $0.error?.hasPrefix(ClientSession.userActive) == true }.count
            f.s.close()
        }
        #expect(posted > 0)
        print("yield property: \(posted) events posted, \(yields) commands given back")
    }

    /// Pointer drift within the pointer tolerance (an assistive pointer at
    /// rest) and key or button releases are not activity: a command does not
    /// wait for them.
    @Test func driftAndReleasesDoNotHoldACommand() async throws {
        let f = fixture(idle: 0.1)
        defer { f.s.close() }
        f.tap.tolerance = .assistive
        label(f.s, "Working")
        f.user(.keyUp, key: 0)
        f.user(.mouseUp, x: 5)
        f.deliver("c1", "press a")
        let end = Date().addingTimeInterval(0.4)
        var i = 0
        while Date() < end {
            f.user(.mouseMove, x: 200 + Double(i % 5) * 4)  // jitter in place, under 48 points
            i += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(f.activity.value.isEmpty)
        #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.ok == true)
        // A deliberate move still counts.
        for k in 0..<4 { f.user(.mouseMove, x: 40 * Double(k)) }
        #expect(!f.activity.value.isEmpty)
    }

    /// With capture on, a pause alone is not enough: a command waits for a
    /// frame captured after the user's input. (Feeding real frames needs an
    /// open brain connection and a capturer, so this checks the session's
    /// own decision: no frame has arrived since the input.)
    @Test func withCaptureACommandWaitsForAFrameNewerThanTheInput() async throws {
        let f = fixture(idle: 0.03, capture: true)
        defer { f.s.close() }
        let press = WireCommand(cmdID: "c1", line: "press a", frameSeq: 1, mode: "drive")
        #expect(f.s.yieldCheck(press, .press(keys: ["a"])) == .run)  // no input yet
        f.user(.keyDown, key: 0)
        if case .wait = f.s.yieldCheck(press, .press(keys: ["a"])) {} else { Issue.record("ran during the input") }
        try await Task.sleep(for: .milliseconds(60))
        // Idle now, but no frame newer than the input: keep waiting.
        #expect(f.s.yieldCheck(press, .press(keys: ["a"])) == .wait(0.05))
        #expect(f.s.yieldCheck(press, .click(x: 5, y: 5, button: .left, count: 1)) == .wait(0.05))
    }
}
