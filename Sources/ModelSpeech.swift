import Foundation
import Synchronization

/// Final transcription for a local model that has passed the voice check.
/// This process has no planner tools and receives speech only through its pipe.
actor ModelSpeech {
  private let directory: URL
  private var worker: SpeechWorker?
  private var active: SpeechWorker?
  private(set) var peakMB: Double = 0

  init(directory: URL) { self.directory = directory }

  func unload() async {
    worker?.stop()
    worker = nil
    active = nil
  }

  func prepare() async throws {
    try Task.checkCancellation()
    guard active == nil else { throw SpeechWorker.Failure.busy }
    guard worker == nil else { return }
    _ = try await run(nil)
  }

  func decode(_ samples: [Float]) async throws -> String {
    guard !samples.isEmpty else { return "" }
    return try await run(samples)
  }

  // A nil request loads weights without running inference. An unload can
  // interrupt either operation and start a new worker while the old one exits.
  private func run(_ samples: [Float]?) async throws -> String {
    try Task.checkCancellation()
    guard active == nil else { throw SpeechWorker.Failure.busy }
    let current = try worker ?? SpeechWorker(directory: directory)
    worker = current
    active = current
    defer { if active === current { active = nil } }
    do {
      func transcribe(_ clip: [Float]) async throws -> String {
        let reply = try await current.transcribe(clip)
        try Task.checkCancellation()
        guard worker === current else { throw CancellationError() }
        peakMB = max(peakMB, reply.peakMB ?? 0)
        return reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      guard let samples else { _ = try await transcribe([]); return "" }
      var parts = [String]()
      var start = 0
      while start < samples.count {
        try Task.checkCancellation()
        let end = Self.boundary(samples, from: start)
        let clip = DictationAudio.utterance(Array(samples[start..<end]))
        start = end
        guard !clip.isEmpty else { continue }
        let text = try await transcribe(clip)
        if !text.isEmpty { parts.append(text) }
      }
      try Task.checkCancellation()
      return parts.joined(separator: " ")
    } catch {
      guard worker === current else { throw CancellationError() }
      current.stop()
      worker = nil
      try Task.checkCancellation()
      throw error
    }
  }

  // Pick the quietest 100 ms near the end of each clip. Leave at least
  // a second for the next clip and never overlap or skip a word intentionally.
  private static func boundary(_ samples: [Float], from start: Int) -> Int {
    let rate = 16_000
    guard samples.count - start > 20 * rate else { return samples.count }
    let latest = min(start + 20 * rate, samples.count - rate)
    var best = latest
    var energy = Float.infinity
    for center in stride(from: latest, through: start + 15 * rate, by: -800) {
      let level = samples[(center - 800)..<(center + 800)].reduce(Float(0)) { $0 + $1 * $1 }
      if level < energy { best = center; energy = level }
      if energy == 0 { break }
    }
    return best
  }
}

private final class SpeechWorker: Sendable {
  enum Failure: LocalizedError {
    case busy, runtime, timeout, transcription
    var errorDescription: String? {
      switch self {
      case .busy: "A transcription is already running."
      case .runtime: "The local voice engine couldn’t start."
      case .timeout: "The local voice engine took too long to respond."
      case .transcription: "The local model couldn’t transcribe this recording."
      }
    }
  }
  struct Reply: Decodable, Sendable {
    let text: String
    let peakMB: Double?
  }

  private let pipe: OfflineModelPipe
  private var child: Process { pipe.child }
  private let stopped = Mutex(false)

  init(directory: URL) throws {
    pipe = try OfflineModelPipe(script: "mlx-dictation.py", directory: directory, failure: Failure.runtime)
    do { try child.run() } catch { throw Failure.runtime }
  }

  deinit { stop() }

  func stop() {
    stopped.withLock { done in
      guard !done else { return }
      done = true
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
    }
  }

  func transcribe(_ samples: [Float]) async throws -> Reply {
    try await OfflineModelPipe.blocking({ try self.exchange(samples) }, onCancel: { self.stop() })
  }

  private func exchange(_ samples: [Float]) throws -> Reply {
    let deadline = ContinuousClock.now + .seconds(45)
    // Base64 is JSON-safe ASCII. Keep the request in bytes throughout.
    let request = samples.withUnsafeBytes { bytes in
      let encoded = Data(bytes).base64EncodedData()
      var request = Data(capacity: encoded.count + 11)
      request.append(contentsOf: "{\"pcm\":\"".utf8)
      request.append(encoded)
      request.append(contentsOf: "\"}\n".utf8)
      return request
    }
    let line = try pipe.exchange(request, limit: 64 * 1024, failure: Failure.transcription) {
      if stopped.withLock({ $0 }) { throw CancellationError() }
      let left = ContinuousClock.now.duration(to: deadline)
      guard left > .zero else { throw Failure.timeout }
      return min(100, Int32(left / .milliseconds(1)) + 1)
    }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { throw Failure.transcription }
    return reply
  }
}
