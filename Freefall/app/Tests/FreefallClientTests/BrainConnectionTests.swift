import Foundation
import Testing
@testable import FreefallClient

@Suite struct BrainConnectionTests {
    /// A URLSession keeps its delegate until it is invalidated: every closed
    /// session used to leave its connection behind.
    @Test func aClosedConnectionIsReleased() async throws {
        weak var held: BrainConnection?
        do {
            let c = BrainConnection(url: try #require(URL(string: "ws://127.0.0.1:9/v1/session")))
            c.connect()
            c.close()
            held = c
        }
        for _ in 0..<300 where held != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(held == nil)
    }
}
