import Foundation
import FreefallCore

/// One Live question answered by the model the app's own brain already
/// holds: one WebSocket per question at `/v1/answer` (src/freefall/server/answer.py).
///
///     app   -> answer.hello   {owner_nonce, owner_proof}
///     brain -> answer.ready   {owner_proof}          checked before the prompt goes out
///     app   -> answer.request {model, system, prompt, maxTokens, image}
///     app   -> one binary message, the JPEG or PNG   (only when image is true)
///     brain -> answer.delta {text} ... then answer.done {...} or answer.error {code}
///
/// Closing the socket stops the model at its next token. Nothing here logs a
/// prompt, a picture or an answer.
public enum BrainAnswer {
    public static let path = "/v1/answer"

    public struct Request: Sendable {
        /// The model directory the app chose; the brain answers only with that one.
        public let model: String
        public let system: String
        public let prompt: String
        public let maxTokens: Int
        /// JPEG or PNG bytes, sent as one binary message after the request.
        public let image: Data?

        public init(model: String, system: String, prompt: String, maxTokens: Int, image: Data?) {
            self.model = model
            self.system = system
            self.prompt = prompt
            self.maxTokens = maxTokens
            self.image = image
        }
    }

    /// answer.done. Token counts and peak memory can be unknown (null).
    public struct Result: Sendable, Equatable {
        public let text: String
        public let inputTokens: Int?
        public let outputTokens: Int?
        public let queueMS: Int?
        public let firstMS: Int?
        public let totalMS: Int?
        public let peakMiB: Int?
    }

    public enum Failure: Error, Equatable {
        /// No connection, or it closed before an answer: nothing answered.
        case unreachable
        /// The listener did not prove it is the brain this app started: no prompt was sent.
        case unverified
        /// answer.error: invalid, model, busy, length, empty or inference.
        case refused(String)
        /// Not the protocol above.
        case malformed
        case timeout
    }

    public enum Message: Sendable, Equatable {
        case text(String)
        case data(Data)
    }

    /// A WebSocket as one question uses it. Replaced in tests.
    public protocol Socket: AnyObject, Sendable {
        func send(_ message: Message) async throws
        func receive() async throws -> Message
        /// Idempotent; wakes a pending receive.
        func close()
    }

    /// Asks one question. Cancelling the calling task, or `deadline`
    /// passing, closes the socket (the brain then stops the model).
    /// `partial` gets the answer so far after each answer.delta.
    public static func ask(_ request: Request, url: URL, token: String, deadline: Duration = .seconds(90),
                           socket: Socket? = nil,
                           partial: (@Sendable (String) -> Void)? = nil) async throws -> Result {
        let socket = socket ?? URLWebSocket(url: url)
        defer { socket.close() }
        do {
            return try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Result.self) { group in
                    group.addTask { try await exchange(request, token: token, socket: socket, partial: partial) }
                    group.addTask {
                        try await Task.sleep(for: deadline)
                        throw Failure.timeout
                    }
                    // The first to finish wins; closing the socket ends the exchange.
                    do {
                        guard let first = try await group.next() else { throw Failure.unreachable }
                        group.cancelAll()
                        return first
                    } catch {
                        socket.close()
                        group.cancelAll()
                        throw error
                    }
                }
            } onCancel: { socket.close() }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    static func exchange(_ request: Request, token: String, socket: Socket,
                         partial: (@Sendable (String) -> Void)?) async throws -> Result {
        // A fresh nonce per question: the brain refuses one it has seen.
        let nonce = BrainLaunch.newOwnerToken()
        try await send(socket, "answer.hello", Hello(
            owner_nonce: nonce, owner_proof: BrainLaunch.ownerProof(token: token, role: .app, nonce: nonce)))
        let ready = try await next(socket, unverified: true)
        let expected = BrainLaunch.ownerProof(token: token, role: .brain, nonce: nonce)
        guard ready.type == "answer.ready", let proof = ready.data.owner_proof,
              BrainLaunch.proofsMatch(proof, expected) else { throw Failure.unverified }
        try await send(socket, "answer.request", Ask(
            model: request.model, system: request.system, prompt: request.prompt,
            maxTokens: request.maxTokens, image: request.image != nil))
        if let image = request.image { try await transmit(socket, .data(image)) }
        var text = ""
        while true {
            let event = try await next(socket, unverified: false)
            switch event.type {
            case "answer.delta":
                guard let piece = event.data.text else { throw Failure.malformed }
                text += piece
                partial?(text)
            case "answer.done":
                let d = event.data
                guard let whole = d.text else { throw Failure.malformed }
                return Result(text: whole, inputTokens: d.inputTokens, outputTokens: d.outputTokens,
                              queueMS: d.queueMS, firstMS: d.firstMS, totalMS: d.totalMS, peakMiB: d.peakMiB)
            case "answer.error":
                throw Failure.refused(event.data.code ?? "inference")
            default:
                throw Failure.malformed
            }
        }
    }

    struct Hello: Encodable {
        let owner_nonce: String
        let owner_proof: String
    }

    struct Ask: Encodable {
        let model: String
        let system: String
        let prompt: String
        let maxTokens: Int
        let image: Bool
    }

    struct Outgoing<T: Encodable>: Encodable {
        let type: String
        let data: T
    }

    struct Incoming: Decodable {
        struct Data: Decodable {
            let owner_proof: String?
            let text: String?
            let code: String?
            let inputTokens: Int?
            let outputTokens: Int?
            let queueMS: Int?
            let firstMS: Int?
            let totalMS: Int?
            let peakMiB: Int?
        }
        let type: String
        let data: Data
    }

    static func send<T: Encodable>(_ socket: Socket, _ type: String, _ data: T) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(Outgoing(type: type, data: data))
        try await transmit(socket, .text(String(decoding: body, as: UTF8.self)))
    }

    static func transmit(_ socket: Socket, _ message: Message) async throws {
        do { try await socket.send(message) } catch { throw Failure.unreachable }
    }

    /// The next event. Before answer.ready anything but an event counts as
    /// an unverified listener; after it, a lost connection is `unreachable`.
    static func next(_ socket: Socket, unverified: Bool) async throws -> Incoming {
        let message: Message
        do { message = try await socket.receive() } catch { throw Failure.unreachable }
        guard case .text(let raw) = message,
              let event = try? JSONDecoder().decode(Incoming.self, from: Data(raw.utf8))
        else { throw unverified ? Failure.unverified : Failure.malformed }
        return event
    }
}

/// URLSessionWebSocketTask behind `BrainAnswer.Socket`.
final class URLWebSocket: BrainAnswer.Socket, @unchecked Sendable {
    private let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        task = session.webSocketTask(with: url)
        task.resume()
    }

    func send(_ message: BrainAnswer.Message) async throws {
        switch message {
        case .text(let s): try await task.send(.string(s))
        case .data(let d): try await task.send(.data(d))
        }
    }

    func receive() async throws -> BrainAnswer.Message {
        switch try await task.receive() {
        case .string(let s): return .text(s)
        case .data(let d): return .data(d)
        @unknown default: throw BrainAnswer.Failure.malformed
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
