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
      guard let samples else {
        let reply = try await current.transcribe([])
        try Task.checkCancellation()
        guard worker === current else { throw CancellationError() }
        peakMB = max(peakMB, reply.peakMB ?? 0)
        return ""
      }
      var parts = [String]()
      var start = 0
      while start < samples.count {
        try Task.checkCancellation()
        let end = Self.boundary(samples, from: start)
        let clip = DictationAudio.utterance(Array(samples[start..<end]))
        start = end
        guard !clip.isEmpty else { continue }
        let reply = try await current.transcribe(clip)
        guard worker === current else { throw CancellationError() }
        peakMB = max(peakMB, reply.peakMB ?? 0)
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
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

  private let child = Process()
  private let input = Pipe()
  private let output = Pipe()
  private let stopped = Mutex(false)

  init(directory: URL) throws {
    guard let resources = Bundle.main.resourceURL else { throw Failure.runtime }
    child.executableURL = resources.appending(path: "brain/python/bin/python3")
    child.arguments = ["-IB", resources.appending(path: "mlx-dictation.py").path, directory.path]
    var env = ProcessInfo.processInfo.environment.filter {
      ["PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME"].contains($0.key)
    }
    env["HF_HUB_OFFLINE"] = "1"
    env["TRANSFORMERS_OFFLINE"] = "1"
    env["HF_HUB_DISABLE_TELEMETRY"] = "1"
    child.environment = env
    child.standardInput = input
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    let writer = input.fileHandleForWriting.fileDescriptor
    let reader = output.fileHandleForReading.fileDescriptor
    guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.runtime }
    for fd in [writer, reader] {
      let flags = fcntl(fd, F_GETFL)
      guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw Failure.runtime }
    }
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
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { [self] in
          continuation.resume(with: Result { try exchange(samples) })
        }
      }
    } onCancel: { self.stop() }
  }

  // Poll on a blocking queue so that a wedged child can never hold up the
  // cooperative executor, even when a large request fills the pipe.
  private func exchange(_ samples: [Float]) throws -> Reply {
    let deadline = ContinuousClock.now + .seconds(45)
    func wait(_ fd: Int32, _ events: Int32) throws {
      var info = pollfd(fd: fd, events: Int16(events), revents: 0)
      while ContinuousClock.now < deadline {
        if stopped.withLock({ $0 }) { throw CancellationError() }
        let result = poll(&info, 1, 100)
        if result > 0 {
          guard info.revents & info.events != 0 else { throw Failure.transcription }
          return
        }
        if result < 0 && errno != EINTR { throw Failure.transcription }
      }
      throw Failure.timeout
    }

    let writer = input.fileHandleForWriting.fileDescriptor
    let reader = output.fileHandleForReading.fileDescriptor
    let request = samples.withUnsafeBytes { bytes in
      Data(("{\"pcm\":\"" + Data(bytes).base64EncodedString() + "\"}\n").utf8)
    }
    try request.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try wait(writer, POLLOUT)
        let count = Darwin.write(writer, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if count > 0 { offset += count }
        else if errno != EAGAIN && errno != EINTR { throw Failure.transcription }
      }
    }
    var line = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while line.count < 64 * 1024 {
      try wait(reader, POLLIN)
      let count = Darwin.read(reader, &buffer, buffer.count)
      if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
      guard count > 0 else { throw Failure.transcription }
      line.append(contentsOf: buffer.prefix(count))
      if line.last == 10 {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else {
          throw Failure.transcription
        }
        return reply
      }
    }
    throw Failure.transcription
  }
}
