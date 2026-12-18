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
    static let finder = FrontApp(pid: 100, bundle: "com.apple.finder", name: "Finder")
    static let zed = FrontApp(pid: 200, bundle: "dev.zed.Zed", name: "Zed")

    @Test func aKeyIsRefusedWhenAnotherAppCameForwardAfterItsFrame() async throws {
        let f = try fixture()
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
        let f = try fixture()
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
        let f = try fixture()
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

    @Test func destructiveKeys() {
        #expect(Command.press(keys: ["cmd", "w"]).isDestructiveKey && Command.press(keys: ["cmd", "q"]).isDestructiveKey)
        #expect(Command.press(keys: ["return"]).isDestructiveKey && Command.press(keys: ["cmd", "delete"]).isDestructiveKey)
        #expect(Command.type(text: "hi\n").isDestructiveKey && !Command.type(text: "hi").isDestructiveKey)
        #expect(!Command.press(keys: ["cmd", "c"]).isDestructiveKey && !Command.press(keys: ["w"]).isDestructiveKey)
        #expect(Command.press(keys: ["a"]).isKeyInput && !Command.click(x: 1, y: 1, button: .left, count: 1).isKeyInput)
    }
}
