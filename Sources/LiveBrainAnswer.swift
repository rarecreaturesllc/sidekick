import Foundation
@preconcurrency import FreefallClient

extension LiveController {
  /// A local question for the planner brain that already holds the model
  /// (/v1/answer), so a question and a task never reload it in turn. Throws
  /// `LiveReason.Failure.unavailable` when that brain cannot answer; the
  /// worker answers then. The 90 s deadline counts the wait for the brain.
  func askBrain(_ question: LiveReason.Question) async throws -> (String, LiveReason.Sample) {
    let start = ContinuousClock.now
    guard let owner = await answerBrain(for: question.directory),
      var parts = URLComponents(url: owner.url, resolvingAgainstBaseURL: false) else {
      try Task.checkCancellation()
      throw LiveReason.Failure.unavailable
    }
    parts.path = BrainAnswer.path
    guard let url = parts.url else { throw LiveReason.Failure.unavailable }
    let request = BrainAnswer.Request(model: question.directory.path, system: question.system,
      prompt: question.prompt, maxTokens: question.maxTokens, image: question.image)
    let result: BrainAnswer.Result
    do {
      result = try await BrainAnswer.ask(request, url: url, token: owner.token,
                                         deadline: .seconds(90) - start.duration(to: .now))
    } catch let failure as BrainAnswer.Failure {
      throw Self.reasonFailure(failure)
    }
    brainAnswered()
    return (result.text, LiveReason.Sample(inputTokens: result.inputTokens, outputTokens: result.outputTokens,
      peakMiB: result.peakMiB, queueMS: result.queueMS, firstMS: result.firstMS,
      totalMS: result.totalMS ?? Int(start.duration(to: .now) / .milliseconds(1))))
  }

  /// What a brain refusal means for the question. `unavailable` (no
  /// connection, an unproven listener, or another model) falls back to the worker.
  nonisolated static func reasonFailure(_ failure: BrainAnswer.Failure) -> LiveReason.Failure {
    switch failure {
    case .unreachable, .unverified, .refused("model"): .unavailable
    case .refused("invalid"): .invalid
    case .refused("busy"): .busy
    case .refused("length"): .truncated
    case .timeout: .timeout
    case .refused, .malformed: .inference
    }
  }
}

/// Hands one Bool to one waiter, whichever of `finish` and `wait` comes first.
final class Handoff: @unchecked Sendable {
  private let lock = NSLock()
  private var waiter: CheckedContinuation<Void, Never>?
  private var done = false
  private var result = false

  var value: Bool { lock.withLock { result } }

  func wait(_ continuation: CheckedContinuation<Void, Never>) {
    lock.lock()
    if done { lock.unlock(); continuation.resume(); return }
    waiter = continuation
    lock.unlock()
  }

  func finish(_ value: Bool) {
    lock.lock()
    guard !done else { lock.unlock(); return }
    done = true
    result = value
    let waiting = waiter
    waiter = nil
    lock.unlock()
    waiting?.resume()
  }
}
