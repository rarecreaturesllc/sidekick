import Foundation
import Network
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// The app side of /v1/answer (src/freefall/server/answer.py), offline: a
/// scripted socket plays the brain, and one loopback WebSocket stub checks
/// the real transport. No model, no brain process.
@Suite struct BrainAnswerTests {
    static let token = String(repeating: "t", count: 64)
    static let url = URL(string: "ws://127.0.0.1:9/v1/answer")!

    /// Plays the brain: `reply` sees each message the app sends and returns
    /// what the brain sends back. A pending receive wakes on close.
    final class Brain: BrainAnswer.Socket, @unchecked Sendable {
        private let lock = NSLock()
        private var inbox: [BrainAnswer.Message] = []
        private var waiter: CheckedContinuation<BrainAnswer.Message, Error>?
        private(set) var sent: [BrainAnswer.Message] = []
        private(set) var closed = false
        let reply: (Brain, BrainAnswer.Message) -> [BrainAnswer.Message]

        init(reply: @escaping (Brain, BrainAnswer.Message) -> [BrainAnswer.Message]) { self.reply = reply }

        func send(_ message: BrainAnswer.Message) async throws {
            guard record(message) else { throw URLError(.networkConnectionLost) }
            for a in reply(self, message) { push(a) }
        }

        private func record(_ message: BrainAnswer.Message) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if !closed { sent.append(message) }
            return !closed
        }

        func push(_ message: BrainAnswer.Message) {
            lock.lock()
            if let w = waiter { waiter = nil; lock.unlock(); w.resume(returning: message); return }
            inbox.append(message)
            lock.unlock()
        }

        func receive() async throws -> BrainAnswer.Message {
            try await withCheckedThrowingContinuation { c in
                lock.lock()
                if !inbox.isEmpty { let m = inbox.removeFirst(); lock.unlock(); c.resume(returning: m); return }
                if closed { lock.unlock(); c.resume(throwing: URLError(.networkConnectionLost)); return }
                waiter = c
                lock.unlock()
            }
        }

        func close() {
            lock.lock()
            closed = true
            let w = waiter
            waiter = nil
            lock.unlock()
            w?.resume(throwing: URLError(.networkConnectionLost))
        }

        var events: [[String: Any]] {
            lock.lock()
            defer { lock.unlock() }
            return sent.compactMap {
                guard case .text(let s) = $0 else { return nil }
                return try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]
            }
        }
    }

    static func event(_ type: String, _ data: [String: Any]) -> BrainAnswer.Message {
        let body = try! JSONSerialization.data(withJSONObject: ["type": type, "data": data])
        return .text(String(decoding: body, as: UTF8.self))
    }

    /// The hello's nonce, from what the app sent first.
    static func nonce(_ message: BrainAnswer.Message) -> String? {
        guard case .text(let s) = message,
              let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
              let d = o["data"] as? [String: Any] else { return nil }
        return d["owner_nonce"] as? String
    }

    /// An honest brain: proves the token, then answers with `after`.
    static func honest(_ after: [BrainAnswer.Message], picture: Bool = false) -> Brain {
        Brain { brain, message in
            if brain.sent.count == 1, let n = nonce(message) {
                return [event("answer.ready", ["owner_proof": BrainLaunch.ownerProof(token: token, role: .brain, nonce: n)])]
            }
            // The answer starts once the request (and its picture) is in.
            return brain.sent.count == (picture ? 3 : 2) ? after : []
        }
    }

    static let done = event("answer.done", ["text": "Two windows.", "inputTokens": 300, "outputTokens": 2,
                                            "queueMS": 3, "firstMS": 40, "totalMS": 90, "peakMiB": 9000])

    static func request(image: Data? = nil) -> BrainAnswer.Request {
        .init(model: "/models/gemma", system: "Be brief.", prompt: "What is open?", maxTokens: 64, image: image)
    }

    @Test func helloCarriesAFreshNonceAndTheAppProof() async throws {
        var nonces: [String] = []
        for _ in 0..<2 {
            let brain = Self.honest([Self.done])
            _ = try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: brain)
            let hello = try #require(brain.events.first)
            #expect(hello["type"] as? String == "answer.hello")
            let data = try #require(hello["data"] as? [String: Any])
            let nonce = try #require(data["owner_nonce"] as? String)
            #expect(nonce.count == 64)
            #expect(data["owner_proof"] as? String == BrainLaunch.ownerProof(token: Self.token, role: .app, nonce: nonce))
            nonces.append(nonce)
            #expect(brain.closed)
        }
        #expect(nonces[0] != nonces[1])
    }

    @Test func noPromptGoesOutBeforeTheBrainProvesItself() async throws {
        let impostors: [(Brain, BrainAnswer.Message) -> [BrainAnswer.Message]] = [
            { _, _ in [Self.event("answer.ready", ["owner_proof": String(repeating: "0", count: 64)])] },
            { _, _ in [Self.event("answer.ready", [:])] },
            // The app's own proof echoed back is not the brain's.
            { _, m in [Self.event("answer.ready", ["owner_proof": BrainLaunch.ownerProof(
                token: Self.token, role: .app, nonce: Self.nonce(m) ?? "")])] },
            // Proof for another nonce.
            { _, _ in [Self.event("answer.ready", ["owner_proof": BrainLaunch.ownerProof(
                token: Self.token, role: .brain, nonce: "0")])] },
            { _, _ in [Self.event("answer.error", ["code": "invalid"])] },
            { _, _ in [Self.event("answer.done", ["text": "hi"])] },
            { _, _ in [.text("not json")] },
            { _, _ in [.data(Data([1, 2, 3]))] },
        ]
        for script in impostors {
            let brain = Brain(reply: script)
            await #expect(throws: BrainAnswer.Failure.unverified) {
                try await BrainAnswer.ask(Self.request(image: Data([0xFF, 0xD8])), url: Self.url, token: Self.token,
                                          socket: brain)
            }
            #expect(brain.sent.count == 1, "only the hello went out")
            #expect(brain.closed)
        }
        // A brain that hangs up before answer.ready: nothing answered, ask the worker.
        let gone = Brain { brain, _ in brain.close(); return [] }
        await #expect(throws: BrainAnswer.Failure.unreachable) {
            try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: gone)
        }
        #expect(gone.sent.count == 1)
    }

    @Test func theRequestAndItsPictureAreFramedAsTheBrainReadsThem() async throws {
        let picture = Data((0..<70_000).map { UInt8($0 % 251) })
        let brain = Self.honest([Self.done], picture: true)
        _ = try await BrainAnswer.ask(Self.request(image: picture), url: Self.url, token: Self.token, socket: brain)
        #expect(brain.sent.count == 3)
        let ask = try #require(brain.events.dropFirst().first)
        #expect(ask["type"] as? String == "answer.request")
        let data = try #require(ask["data"] as? [String: Any])
        #expect(data["model"] as? String == "/models/gemma")
        #expect(data["system"] as? String == "Be brief.")
        #expect(data["prompt"] as? String == "What is open?")
        #expect(data["maxTokens"] as? Int == 64)
        #expect(data["image"] as? Bool == true)
        #expect(Set(data.keys) == ["model", "system", "prompt", "maxTokens", "image"])
        // The picture is one binary message, the bytes as they are (no base64).
        #expect(brain.sent[2] == .data(picture))

        let plain = Self.honest([Self.done])
        _ = try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: plain)
        #expect(plain.sent.count == 2)
        #expect((plain.events[1]["data"] as? [String: Any])?["image"] as? Bool == false)
    }

    @Test func deltasAccumulateAndDoneGivesTheWholeAnswer() async throws {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var parts: [String] = []
        }
        let seen = Seen()
        let brain = Self.honest([Self.event("answer.delta", ["text": "Two "]),
                                 Self.event("answer.delta", ["text": "windows. "]),
                                 Self.done])
        let result = try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: brain) { text in
            seen.lock.lock()
            seen.parts.append(text)
            seen.lock.unlock()
        }
        #expect(seen.parts == ["Two ", "Two windows. "])
        #expect(result == BrainAnswer.Result(text: "Two windows.", inputTokens: 300, outputTokens: 2,
                                             queueMS: 3, firstMS: 40, totalMS: 90, peakMiB: 9000))
    }

    @Test func unknownCountsArriveAsNil() async throws {
        let brain = Self.honest([Self.event("answer.done", [
            "text": "Yes.", "inputTokens": NSNull(), "outputTokens": NSNull(), "queueMS": 0, "firstMS": NSNull(),
            "totalMS": 12, "peakMiB": NSNull()])])
        let result = try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: brain)
        #expect(result == BrainAnswer.Result(text: "Yes.", inputTokens: nil, outputTokens: nil, queueMS: 0,
                                             firstMS: nil, totalMS: 12, peakMiB: nil))
    }

    @Test func everyErrorCodeComesBackAsItself() async throws {
        for code in ["invalid", "model", "busy", "length", "empty", "inference"] {
            let brain = Self.honest([Self.event("answer.delta", ["text": "partial"]),
                                     Self.event("answer.error", ["code": code])])
            await #expect(throws: BrainAnswer.Failure.refused(code)) {
                try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: brain)
            }
            #expect(brain.closed)
        }
        for bad in [Self.event("answer.delta", [:]), Self.event("answer.done", ["totalMS": 1]),
                    Self.event("answer.other", ["text": "x"]), .data(Data([0]))] {
            await #expect(throws: BrainAnswer.Failure.malformed) {
                try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: Self.honest([bad]))
            }
        }
        // The brain went away mid-answer.
        let lost = Self.honest([Self.event("answer.delta", ["text": "Two"])])
        let task = Task { try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: lost) }
        while lost.sent.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        lost.close()
        await #expect(throws: BrainAnswer.Failure.unreachable) { try await task.value }
    }

    @Test func cancellingTheQuestionClosesTheSocket() async throws {
        let brain = Self.honest([Self.event("answer.delta", ["text": "One"])])
        let task = Task { try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, socket: brain) }
        while brain.sent.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(brain.closed)
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func theDeadlineClosesTheSocket() async throws {
        let brain = Self.honest([])
        await #expect(throws: BrainAnswer.Failure.timeout) {
            try await BrainAnswer.ask(Self.request(), url: Self.url, token: Self.token, deadline: .milliseconds(150),
                                      socket: brain)
        }
        #expect(brain.closed)
    }

    @Test func nothingListeningIsUnreachable() async throws {
        // A loopback port nobody holds: connection refused, offline.
        let stub = try LoopbackBrain(token: Self.token)
        let port = try await stub.start()
        stub.stop()
        try await Task.sleep(for: .milliseconds(50))
        let url = URL(string: "ws://127.0.0.1:\(port)/v1/answer")!
        await #expect(throws: BrainAnswer.Failure.unreachable) {
            try await BrainAnswer.ask(Self.request(), url: url, token: Self.token, deadline: .seconds(10))
        }
    }

    /// The real URLSession transport against a loopback WebSocket stub
    /// playing an honest brain, picture included.
    @Test func theRealTransportCarriesTextAndOneBinaryMessage() async throws {
        let picture = Data((0..<300_000).map { UInt8($0 % 241) })
        let stub = try LoopbackBrain(token: Self.token)
        let port = try await stub.start()
        defer { stub.stop() }
        let url = URL(string: "ws://127.0.0.1:\(port)/v1/answer")!
        let result = try await BrainAnswer.ask(Self.request(image: picture), url: url, token: Self.token,
                                               deadline: .seconds(10))
        #expect(result.text == "Two windows.")
        #expect(stub.received == picture)
    }

    static func start(_ listener: NWListener) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { c in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            // Handlers run on the listener's serial queue.
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready: once.done = true; c.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let e): once.done = true; c.resume(throwing: e)
                default: break
                }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: DispatchQueue(label: "loopback-brain"))
        }
    }
}

/// A WebSocket server on 127.0.0.1 that answers one question like the brain.
final class LoopbackBrain: @unchecked Sendable {
    let listener: NWListener
    let token: String
    private let lock = NSLock()
    private var picture: Data?
    var received: Data? { lock.lock(); defer { lock.unlock() }; return picture }

    init(token: String) throws {
        self.token = token
        let ws = NWProtocolWebSocket.Options()
        ws.maximumMessageSize = 8 << 20
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        let port = try await BrainAnswerTests.start(listener)
        listener.newConnectionHandler = { [self] c in
            c.start(queue: .global())
            read(c, step: 0)
        }
        return port
    }

    func stop() { listener.cancel() }

    private func send(_ c: NWConnection, _ type: String, _ data: [String: Any]) {
        let body = try! JSONSerialization.data(withJSONObject: ["type": type, "data": data])
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        c.send(content: body, contentContext: .init(identifier: "t", metadata: [meta]), completion: .idempotent)
    }

    private func read(_ c: NWConnection, step: Int) {
        c.receiveMessage { [self] content, context, _, error in
            guard error == nil, let content else { c.cancel(); return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch (step, meta?.opcode) {
            case (0, .text):
                let o = (try? JSONSerialization.jsonObject(with: content)) as? [String: Any]
                let nonce = (o?["data"] as? [String: Any])?["owner_nonce"] as? String ?? ""
                send(c, "answer.ready", ["owner_proof": BrainLaunch.ownerProof(token: token, role: .brain, nonce: nonce)])
            case (1, .text):
                break
            case (2, .binary):
                lock.lock()
                picture = content
                lock.unlock()
                send(c, "answer.delta", ["text": "Two "])
                send(c, "answer.done", ["text": "Two windows.", "inputTokens": NSNull(), "outputTokens": NSNull(),
                                        "queueMS": 1, "firstMS": 2, "totalMS": 3, "peakMiB": NSNull()])
            default:
                c.cancel()
                return
            }
            read(c, step: step + 1)
        }
    }
}
