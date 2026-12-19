import Foundation
import Testing
@testable import FreefallClient
import FreefallCore

/// The session is never connected. A fake focus check and RecordingPoster
/// exercise the actual confirmation, command queue and Drive executor.
@MainActor @Suite(.serialized) struct ReturnApprovalTests {
    typealias Reply = ((() -> Bool)?) -> Void

    func fixture() -> (ClientSession, RecordingPoster) {
        var config = SessionConfig()
        config.mode = .drive
        config.driveConsent = true
        config.captureEnabled = false
        let poster = RecordingPoster()
        let session = ClientSession(config: config, poster: poster)
        session.executor.injected = InjectedInput()
        return (session, poster)
    }

    func request(_ session: ClientSession, _ id: Int, refresh: Bool = false) throws -> Reply {
        var request = ConfirmRequest(confirmID: "review-\(id)", cmdID: "c_00000000000\(id)",
                                     summary: "Untrusted text", countdown: 60)
        request.recheck_return = refresh
        var callback: Reply?
        session.events.reviewReturn = { _, reply in callback = reply }
        session.confirm(request)
        session.events.reviewReturn = nil
        return try #require(callback)
    }

    func deliver(_ session: ClientSession, _ id: Int, _ line: String = "press return") async throws {
        session.queue = [.init(cmdID: "c_00000000000\(id)", line: line, mode: "drive")]
        session.pump()
        for _ in 0..<500 where session.inputUnfinished { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!session.inputUnfinished)
    }

    @Test func lateCallbackCannotReplaceNextManualApproval() async throws {
        let (session, poster) = fixture()
        var cancelled = 0
        session.events.cancelReturn = { cancelled += 1 }
        let stale = try request(session, 1, refresh: true)
        session.halt(nack: nil)
        #expect(cancelled == 1)
        let fresh = try request(session, 2)
        stale { Issue.record("Cancelled check ran"); return true }
        fresh { true }
        stale { false }
        try await deliver(session, 2)
        try await deliver(session, 1)
        try await deliver(session, 2)
        #expect(poster.log.map { $0.0.kind } == [.keyDown, .keyUp])
    }

    @Test func overlappingReturnFailsWithoutBlockingOtherCommands() async throws {
        for line in ["press return", "press shift+return", "hold return", "press left"] {
            let (session, poster) = fixture()
            let stale = try request(session, 1)
            try await deliver(session, 2, line)
            stale { true }
            try await deliver(session, 1)
            #expect(poster.log.count == (line == "press left" ? 2 : 0))
            let fresh = try request(session, 3)
            fresh { true }
            try await deliver(session, 3)
            #expect(poster.log.count == (line == "press left" ? 4 : 2))
        }
    }

    /// Typed text on an unknown focus: a manual review lets it post while
    /// the focus check holds; never an automatic (routine) one, a drifted
    /// focus, or a second use.
    @Test func reviewedTypingPostsOnlyWhileFocusHolds() async throws {
        for (refresh, holds) in [(false, true), (false, false), (true, true)] {
            let (session, poster) = fixture()
            let reply = try request(session, 1, refresh: refresh)
            reply { holds }
            try await deliver(session, 1, "type \"hello hello\"")
            let posted = poster.log.count
            #expect((posted > 0) == (!refresh && holds), "refresh \(refresh) holds \(holds) posted \(posted)")
            try await deliver(session, 1, "type \"hello hello\"")
            #expect(poster.log.count == posted)
        }
    }

    @Test func oneShotRequiresStableTargetAndCurrentApproval() async throws {
        for refresh in [false, true] {
            for change in ["none", "drift", "decline", "stop", "wrong ID", "wrong line", "chord"] {
                let (session, poster) = fixture()
                let reply = try request(session, 1, refresh: refresh)
                if change == "decline" { reply(nil) } else { reply { change != "drift" } }
                reply { true } // An extra callback cannot undo refusal or replace a check.
                if change == "stop" { session.halt(nack: nil) }
                let line = change == "wrong line" ? "press space" : change == "chord" ? "press shift+return" : "press return"
                try await deliver(session, change == "wrong ID" ? 2 : 1, line)
                let first = poster.log.count
                #expect((first > 0) == (change == "none" || (!refresh && change == "chord")))
                try await deliver(session, 1)
                #expect(poster.log.count == first)
            }
        }
    }
}
