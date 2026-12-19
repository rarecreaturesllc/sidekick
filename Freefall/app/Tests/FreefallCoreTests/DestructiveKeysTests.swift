import Foundation
import Testing
@testable import FreefallCore

/// protocol/destructive-keys.json: the keys that close, quit or delete and
/// the keys that run or send a line, with keys already held. The client
/// binds them to the app a request names; the brain's gate confirms them.
/// tests/test_key_app_binding.py checks the gate against the same table.
@Suite struct DestructiveKeysTests {
    static func table() throws -> [[String: Any]] {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("protocol/destructive-keys.json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let doc = try JSONSerialization.jsonObject(with: Data(contentsOf: candidate)) as? [String: Any]
                return doc?["cases"] as? [[String: Any]] ?? []
            }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    @Test func everyCaseInTheSharedTable() throws {
        let cases = try Self.table()
        #expect(cases.count > 40)
        for c in cases {
            let held = c["held"] as? [String] ?? []
            let command: Command
            switch c["verb"] as? String {
            case "press": command = .press(keys: try #require(c["keys"] as? [String]))
            case "hold": command = .hold(key: try #require(c["key"] as? String))
            case "type": command = .type(text: try #require(c["text"] as? String))
            case "el_type": command = .typeElement(n: 1, text: try #require(c["text"] as? String))
            default: Issue.record("unknown verb in \(c)"); continue
            }
            let closes = try #require(c["closes"] as? Bool), submits = try #require(c["submits"] as? Bool)
            #expect(command.closesOrDeletes(held: held) == closes, "\(c)")
            #expect(command.submits(held: held) == submits, "\(c)")
            #expect(command.isDestructiveKey(held: held) == (closes || submits), "\(c)")
        }
    }

    @Test func pointerCommandsAreNeverKeys() {
        #expect(Command.press(keys: ["a"]).isKeyInput && !Command.click(x: 1, y: 1, button: .left, count: 1).isKeyInput)
        #expect(!Command.click(x: 1, y: 1, button: .left, count: 1).isDestructiveKey(held: ["cmd"]))
        #expect(!Command.typeElement(n: 1, text: "a").isKeyInput)
    }
}
