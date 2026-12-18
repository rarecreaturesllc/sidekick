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
        /// Session-clock time and kind of every posted event.
        let posted: Box<[(Double, OSEvent.Kind)]>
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

        func deliver(_ id: String, _ line: String) {
            s.handle(Envelope(type: EventType.commands, ts: 0,
                              data: ["cmds": [["cmd_id": .string(id), "line": .string(line), "mode": "drive"]]]))
        }
    }

    func fixture(idle: Double = 0.08, postDelay: Double = 0) -> Fixture {
        var config = SessionConfig()
        config.mode = .drive
        config.driveConsent = true
        config.captureEnabled = false
        config.inputTap = false
        config.yieldsToUser = true
        let poster = RecordingPoster()
        let s = ClientSession(config: config, poster: poster)
        s.executor.injected = InjectedInput()
        s.yieldIdle = idle
        let sent = Box<[Envelope]>([])
        s.connection.sentTap = { sent.value.append($0) }
        let posted = Box<[(Double, OSEvent.Kind)]>([])
        poster.onPost = { [clock = s.clock] e in
            posted.value.append((clock.now(), e.kind))
            if e.kind == .unicode || e.kind == .keyDown, postDelay > 0 { usleep(useconds_t(postDelay * 1e6)) }
        }
        let tap = UserInputTap(clock: s.clock)
        tap.agentBusy = { [weak s] in s?.acceptsTakeover ?? false }
        tap.onDecision = { [weak s] d, input in s?.observeDecision(d, input: input) }
        tap.onActivity = { [weak s] input in s?.userActivity(input) }
        return Fixture(s: s, poster: poster, tap: tap, sent: sent, posted: posted)
    }

    func settle(_ f: Fixture, timeout: Double = 3) async {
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
        let f = fixture(idle: 0.05)
        defer { f.s.close() }
        f.s.yieldLimit = 0.2
        var shown: [Bool] = []
        f.s.events.yielding = { shown.append($0) }
        label(f.s, "Working")
        f.user(.mouseMove, x: 1)
        f.deliver("c1", "press a")
        let end = Date().addingTimeInterval(0.4)
        while Date() < end {
            f.user(.mouseMove, x: 1)
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(f.poster.log.isEmpty)
        #expect(f.results.map(\.cmd_id) == ["c1"] && f.results.first?.error == ClientSession.userActive)
        #expect(shown == [true] && !f.s.stopped && f.nacks.isEmpty)
        // The brain sends the next line; it runs in the next pause.
        f.deliver("c2", "press b")
        await settle(f)
        #expect(f.results.last?.cmd_id == "c2" && f.results.last?.ok == true)
        #expect(shown == [true, false])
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
        #expect(f.nacks == [InputNack(scope: .userInput, cmdIDs: ["c1"], released: [])])
        #expect(f.results.isEmpty && !f.s.stopped && f.s.acceptsTakeover)
        // The brain re-plans; the next line is not ignored as a late command.
        f.deliver("c2", "press b")
        await settle(f)
        #expect(f.results.map(\.cmd_id) == ["c2"] && f.results.first?.ok == true)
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

    @Test func escapeInterruptsAndEscapeTwiceStops() async throws {
        let f = fixture()
        defer { f.s.close() }
        var emergencies = 0
        f.s.events.emergencyStop = { emergencies += 1 }
        label(f.s, "Working")
        f.s.inFlight = WireCommand(cmdID: "c1", line: "wait 1000", mode: "drive")
        f.user(.keyDown, key: Keys.escapeKeyCode)
        await settle(f)
        #expect(f.nacks == [InputNack(scope: .escape, cmdIDs: ["c1"], released: [])])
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

    /// Random interleavings of user input and commands: no key, character,
    /// press or pointer move is ever posted within the pause window after a
    /// user event (allowing 3 ms for the one already leaving when the input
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
            var users: [Double] = []
            var n = 0
            for _ in 0..<(6 + next(10)) {
                try await Task.sleep(for: .milliseconds(next(40)))
                switch next(4) {
                case 0:
                    n += 1
                    let line = ["press a", "type \"\(String(repeating: "xy ", count: 1 + next(40)))\"", "press cmd+shift+left",
                                "hold shift", "release shift"][next(5)]
                    f.deliver("c\(n)", line)
                case 1: users.append(f.user(.keyDown, key: UInt16(next(40))))
                case 2: users.append(f.user(.mouseDown, x: Double(next(400))))
                default: users.append(f.user(.mouseMove, x: Double(next(400))))
                }
            }
            await settle(f)
            for (p, kind) in f.posted.value where kind != .keyUp && kind != .mouseUp && kind != .sleep {
                for u in users {
                    #expect(!(p > u + 0.003 && p < u + idle), "\(kind) posted \(Int((p - u) * 1000)) ms after user input")
                }
            }
            posted += f.posts.count
            yields += f.nacks.count
            f.s.close()
        }
        #expect(posted > 0)
        print("yield property: \(posted) events posted, \(yields) commands given back")
    }
}
