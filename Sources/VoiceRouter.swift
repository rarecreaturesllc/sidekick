import AVFoundation
import Combine
import Synchronization

protocol SpeechCandidate: Actor {
  func prepare() async throws
  func decode(_ samples: [Float]) async throws -> String
  var peakMB: Double { get }
}

extension ModelSpeech: SpeechCandidate {}

/// A capability flag only establishes that a model accepts audio. Qualify the
/// actual local runtime against fixed references before using it for dictation.
enum VoiceCheck {
  static let sentences = [
    "Please schedule the meeting for Tuesday morning.",
    "Can you send the notes?",
    "Thank you for your help."
  ]
  static func matches(_ output: String, reference: String) -> Bool {
    func words(_ s: String) -> [Substring] {
      s.lowercased().split { !$0.isLetter && !$0.isNumber }
    }
    return output.trimmingCharacters(in: .whitespacesAndNewlines).last == reference.last
      && words(output) == words(reference)
  }

  static func fits(peakMB: Double, modelBytes: Int64, budget: UInt64) -> Bool {
    // Allow concurrent Live planning and speech plus 1 GiB for workspace.
    peakMB.isFinite && peakMB > 0 &&
      peakMB * 1_000_000 + Double(modelBytes) + 1_073_741_824 <= Double(budget)
  }

  // Only fixed test sentences pass through the local macOS synthesizer.
  // No microphone, network request or recording of the user is involved.
  static func samples(_ text: String) async throws -> [Float] {
    let url = FileManager.default.temporaryDirectory.appending(path: "Sidekick-Test-\(UUID()).aiff")
    defer { try? FileManager.default.removeItem(at: url) }
    let synth = Process()
    synth.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    synth.arguments = ["-v", "Samantha", "-o", url.path, text]
    try synth.run()
    let deadline = ContinuousClock.now + .seconds(10)
    defer { if synth.isRunning { synth.terminate() } }
    while synth.isRunning {
      try await Task.sleep(for: .milliseconds(40))
      if ContinuousClock.now >= deadline { throw VoiceError.audio }
    }
    guard synth.terminationStatus == 0 else { throw VoiceError.audio }
    return try await AudioChecks.read(url)
  }

  static func previewWorks(_ samples: [Float]) async throws -> Bool {
    let partial = Mutex(false)
    let preview = try await LivePreview(mode: .warmup)
    let result = try await preview.transcribe(samples) { text, final in
      if !final && !text.isEmpty { partial.withLock { $0 = true } }
    }
    return !result.isEmpty && partial.withLock { $0 }
  }

  static func assess(_ worker: any SpeechCandidate, files: ModelDownload, budget: UInt64) async throws -> String? {
    let first = try await samples(sentences[0])
    guard fits(peakMB: Double(files.totalBytes) / 1_000_000, modelBytes: files.totalBytes, budget: budget) else {
      return "There isn’t enough GPU memory for simultaneous Live and voice use."
    }
    guard try await previewWorks(first) else { return "Live text preview was unavailable." }
    try Task.checkCancellation()
    try await worker.prepare()
    _ = try await worker.decode(first) // Warm kernels before timing interactive use.
    for (index, reference) in sentences.enumerated() {
      try Task.checkCancellation()
      let clip = index == 0 ? first : try await samples(reference)
      let start = ContinuousClock.now
      let answer = try await worker.decode(clip)
      let elapsed = ContinuousClock.now - start
      guard matches(answer, reference: reference) else {
        return "The model missed words or punctuation in the voice check."
      }
      // Session.ReturnResult waits 180 ms before falling back to insert-only.
      guard elapsed <= .milliseconds(180) else { return "The model was too slow for Return to submit." }
      guard fits(peakMB: await worker.peakMB, modelBytes: files.totalBytes, budget: budget) else {
        return "There isn’t enough GPU memory for simultaneous Live and voice use."
      }
    }
    return nil
  }
}

@MainActor final class VoiceRouter: ObservableObject {
  @Published private(set) var checking = false
  @Published private(set) var reason = ""
  @Published private(set) var usesModel = false
  @Published private(set) var evaluated = false
  private var pending: Task<Void, Never>?
  private var ticket = UUID()
  private var current: String?
  private let defaults: UserDefaults
  private static let preference = "sidekickVoiceRouteV1"
  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  private func key(_ models: LocalModelManager) -> String {
    [models.selection.files.revision, models.mac.identifier, String(models.mac.memory),
     ProcessInfo.processInfo.operatingSystemVersionString,
     Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"].joined(separator: "/")
  }

  func restore(models: LocalModelManager, session: Session) {
    guard models.isReady, defaults.string(forKey: Self.preference) == key(models),
          models.selection.files.hasAudio else { return }
    evaluate(models: models, session: session)
  }

  func invalidate(session: Session) {
    ticket = UUID()
    pending?.cancel()
    pending = nil
    current = nil
    checking = false
    evaluated = false
    reason = ""
    usesModel = false
    session.setVoiceWorker(nil)
  }

  func dictationOnly(session: Session) {
    invalidate(session: session)
    defaults.set("dictation", forKey: Self.preference)
    reason = "Parakeet transcribes speech on this Mac without a Live model."
    evaluated = true
  }

  func evaluate(models: LocalModelManager, session: Session) {
    guard models.isReady else { invalidate(session: session); return }
    let id = key(models)
    guard current != id || (!checking && !evaluated) else { return }
    invalidate(session: session)
    current = id
    let files = models.selection.files
    guard files.hasAudio else {
      fallback("\(models.selection.title) needs a separate speech engine.")
      return
    }
    let worker = ModelSpeech(directory: models.directory)
    if defaults.string(forKey: Self.preference) == id {
      accept(worker, session: session, id: id)
      return
    }
    let token = ticket
    let log = Diagnostics.shared
    let trace = log.begin("Voice check")
    log.event("Model", models.selection.title, id: trace)
    checking = true
    reason = "Checking accuracy, speed and memory with sample speech."
    pending = Task {
      let problem: String?
      do {
        problem = try await VoiceCheck.assess(worker, files: files, budget: models.mac.budget)
      } catch {
        problem = "Sidekick couldn’t verify this model’s dictation on your Mac."
      }
      while session.busy && !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(150))
      }
      guard token == ticket, !Task.isCancelled, models.isReady, key(models) == id else {
        log.finish(trace, "Cancelled")
        if token == ticket { invalidate(session: session) }
        await worker.unload()
        return
      }
      pending = nil
      if let problem {
        log.event("Voice check", problem, id: trace, suspected: true)
        log.finish(trace, "Using Parakeet")
        fallback(problem)
        await worker.unload()
      } else {
        log.finish(trace, "Passed")
        accept(worker, session: session, id: id)
      }
    }
  }

  private func fallback(_ why: String) {
    defaults.set("fallback", forKey: Self.preference)
    reason = why
    usesModel = false
    checking = false
    evaluated = true
  }

  private func accept(_ worker: ModelSpeech, session: Session, id: String) {
    defaults.set(id, forKey: Self.preference)
    session.setVoiceWorker(worker)
    reason = "Your Live model passed the voice check. No extra download needed."
    usesModel = true
    checking = false
    evaluated = true
  }
}
