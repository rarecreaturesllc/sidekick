import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct PlanningTakeoverTests {
    @MainActor @Test func stopPendingPlanningBeforeTheFirstCommand() {
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.driveConsent = true
        cfg.captureEnabled = false
        let session = ClientSession(config: cfg)
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        #expect(session.inFlight == nil && session.queue.isEmpty)
        session.userInput(.interrupt)
        #expect(session.connection.sentEvents == 1)
        session.userInput(.interrupt)
        #expect(session.connection.sentEvents == 1)
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Paused"]))
        session.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Thinking"]))
        session.userInput(.interrupt)
        #expect(session.connection.sentEvents == 2)
    }

    @MainActor @Test func takeoverUsesTheExistingInputThresholdAndStopsLateCommands() {
        var config = SessionConfig()
        config.mode = .dryRun
        let s = ClientSession(config: config)
        let tap = UserInputTap(clock: s.clock)
        tap.agentBusy = { s.acceptsTakeover }
        tap.onDecision = { d, _ in s.userInput(d) }
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        #expect(s.acceptsTakeover)
        #expect(tap.handle(ObservedInput(kind: .keyDown, userData: Freefall.eventTag, time: 0)) == .ignore)
        for i in 0..<8 {
            tap.handle(ObservedInput(kind: .mouseMove, time: 0.01 * Double(i), x: 12 * Double(i), y: 0))
        }
        #expect(!s.acceptsTakeover && s.connection.sentEvents == 1)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Working"]))
        s.handle(Envelope(type: EventType.commands, ts: 1,
                          data: ["cmds": [["cmd_id": "late", "line": "click 10 10", "mode": "dry-run"]]]))
        #expect(!s.acceptsTakeover && !s.busy && s.queue.isEmpty && s.connection.sentEvents == 1)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: ["label": "Paused"]))
        #expect(!s.acceptsTakeover)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 3, data: ["label": "Working"]))
        #expect(s.acceptsTakeover)
    }

    @MainActor @Test func typingDuringGuideBackgroundOrConfirmationDoesNotCancelTheTask() {
        for mode in InputMode.allCases {
            var config = SessionConfig()
            config.mode = mode
            let s = ClientSession(config: config)
            #expect(!s.acceptsTakeover)
            s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
            #expect(s.acceptsTakeover == (mode == .dryRun || mode == .drive))
            s.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Waiting for you"]))
            #expect(!s.acceptsTakeover)
            s.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: ["label": "Listening"]))
            #expect(!s.acceptsTakeover)
        }
    }

    // Replay the decisions without starting a tap. All arrivals precede the queued stop.
    @MainActor @Test(arguments: ["interrupt", "escalate", "killFirst", "replace"])
    func liveStopPendingDecision(_ path: String) async throws {
        let (s, sent) = BrainProofTests().session(owner: false)
        defer { s.close() }
        let first = WireCommand(cmdID: "first", line: "fixture", mode: "dry-run")
        let second = WireCommand(cmdID: "second", line: "fixture", mode: "dry-run")
        s.queue = [first, second]
        var emergencies = 0, replies = 0
        s.events.emergencyStop = { emergencies += 1 }
        s.events.say = { _ in replies += 1 }

        s.observeDecision(.ignore)
        #expect(s.backend(for: first) === s.simulation)
        s.observeDecision(path == "killFirst" ? .killAll : .interrupt)
        #expect(s.backend(for: first) == nil)
        if path == "escalate" || path == "replace" { s.observeDecision(.killAll) }
        s.observeDecision(.interrupt)
        s.pump()
        s.say("reply")
        #expect(s.inFlight == nil && s.queue.count == 2)
        #expect(replies == (path == "interrupt" ? 1 : 0))
        if path != "interrupt" { s.sendText("queued") }
        #expect(sent.value.isEmpty)

        if path == "replace" {
            s.userStop()
            s.resumeInput()
            s.queue = [WireCommand(cmdID: "fresh", line: "fixture", mode: "dry-run")]
        }
        // The FIFO barrier waits for the actual main-queue decision, without sleeping.
        await withCheckedContinuation { (barrier: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { barrier.resume() }
        }
        let kill = path == "escalate" || path == "killFirst"
        #expect(s.stopped == kill && emergencies == (kill ? 1 : 0))
        #expect(s.queue.map(\.cmd_id) == (path == "replace" ? ["fresh"] : []))
        #expect(sent.value.map(\.type) == [EventType.inputNack])
        let nack = try #require(sent.value.first).payload(InputNack.self)
        #expect(nack == InputNack(scope: path == "interrupt" ? .userInput : .escape,
                                  cmdIDs: ["first", "second"], released: []))
    }
}
