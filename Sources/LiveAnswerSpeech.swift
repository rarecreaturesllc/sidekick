import AVFoundation
import Foundation

/// Queue one short utterance at a time. Fingerprint it at playback, not when
/// generated, so the echo guard still covers the end of a long answer.
@MainActor final class LiveAnswerSpeech: NSObject, AVSpeechSynthesizerDelegate {
  private struct Buffer {
    var owner: UUID?
    var consumed = ""
    var closed = false
    var pending: [String] = []

    mutating func append(_ text: String, id: UUID, final: Bool) {
      if owner != id { self = Buffer(owner: id) }
      guard !closed else { return }
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      // Never read a corrected prefix twice.
      guard value.hasPrefix(consumed) else { cancel(); return }
      let rest = String(value.dropFirst(consumed.count)).trimmingCharacters(in: .whitespacesAndNewlines)
      if !final && !rest.contains(where: { ".!?。！？\n".contains($0) }) { return }
      var end = rest.startIndex
      rest.enumerateSubstrings(in: rest.startIndex..., options: [.bySentences, .substringNotRequired]) {
        _, range, _, _ in
        // Wait for the start of the next sentence to disambiguate decimals,
        // abbreviations and URLs in an unfinished token stream.
        if final || range.upperBound < rest.endIndex { end = range.upperBound }
      }
      if final { end = rest.endIndex }
      var ready = rest[..<end]
      while !ready.isEmpty {
        let prefix = ready.prefix(180)
        let cut = prefix.endIndex == ready.endIndex ? ready.endIndex :
          (prefix.lastIndex(where: \.isWhitespace).flatMap { $0 > ready.startIndex ? $0 : nil } ?? prefix.endIndex)
        let line = ready[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
        if !line.isEmpty { pending.append(line) }
        ready = ready[cut...].drop(while: \.isWhitespace)
      }
      if final {
        consumed = ""
        closed = true
      } else if end != rest.startIndex {
        consumed = String(value.dropLast(rest.distance(from: end, to: rest.endIndex)))
      }
    }

    mutating func cancel() {
      consumed = ""
      closed = true
      pending.removeAll()
    }
  }

  private var buffer = Buffer()
  private var synthesizer: AVSpeechSynthesizer?
  private var playing: AVSpeechUtterance?
  private var remember: ((String) -> Void)?

  func update(_ text: String, id: UUID, final: Bool, remember: @escaping (String) -> Void) {
    if buffer.owner != id { stop() }
    buffer.append(text, id: id, final: final)
    guard !buffer.pending.isEmpty else { return }
    self.remember = remember
    advance()
  }

  private func advance() {
    guard playing == nil else { return }
    guard !buffer.pending.isEmpty else { remember = nil; return }
    if synthesizer == nil {
      synthesizer = AVSpeechSynthesizer()
      synthesizer?.delegate = self
    }
    let line = buffer.pending.removeFirst()
    let utterance = AVSpeechUtterance(string: line)
    playing = utterance
    remember?(line)
    synthesizer?.speak(utterance)
  }

  func stop(suppressing id: UUID? = nil) {
    if let id { buffer.owner = id }
    buffer.cancel()
    remember = nil
    playing = nil
    synthesizer?.stopSpeaking(at: .immediate)
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor [weak self] in
      guard let self, self.playing === utterance else { return }
      self.playing = nil
      self.advance()
    }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    Task { @MainActor [weak self] in
      guard let self, self.playing === utterance else { return }
      self.stop()
    }
  }

  /// Whether a transcript of five words or more is a reply being played
  /// back, allowing for a misheard word in four. A shorter one must match
  /// exactly (isSpokenReply): "Is Tuesday free" is the user. So is any
  /// control word. Tokens match LiveController.replyTokens.
  static func echoes(_ text: String, replies: [[Int]]) -> Bool {
    let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(\.hashValue)
    guard (5...200).contains(words.count), !LiveRouter.containsControlWord(text) else { return false }
    return replies.contains { reply in
      // Longest common subsequence: the same words in the same order.
      var row = [Int](repeating: 0, count: reply.count + 1)
      for word in words {
        var corner = 0
        for i in reply.indices {
          let above = row[i + 1]
          row[i + 1] = word == reply[i] ? corner + 1 : max(above, row[i])
          corner = above
        }
      }
      return words.count - row[reply.count] <= words.count / 4
    }
  }

  static func check() {
    let reply = ["Version 3.1 is available for your Mac today"].map {
      $0.lowercased().split { !$0.isLetter && !$0.isNumber }.map(\.hashValue)
    }
    for heard in ["Version 3.1 is a available", "version 3.1 is available for you Mac today"] {
      precondition(echoes(heard, replies: reply), heard)
    }
    for spoken in ["Wait", "version three", "is a Mac free", "what about tomorrow", "version stop", "version 3.1 is available what about the other one", "open the notes"] {
      precondition(!echoes(spoken, replies: reply), spoken)
    }
    precondition(!echoes("Version 3.1 is a available", replies: []))
    var buffer = Buffer()
    let id = UUID()
    buffer.append("Version 3.", id: id, final: false)
    precondition(buffer.pending.isEmpty)
    buffer.append("Version 3.1 is available. Next", id: id, final: false)
    precondition(buffer.pending == ["Version 3.1 is available."])
    buffer.append("Version 3.1 is available. Next step", id: id, final: true)
    precondition(buffer.pending == ["Version 3.1 is available.", "Next step"])
    buffer.cancel()
    buffer.append("Late callback", id: id, final: true)
    precondition(buffer.pending.isEmpty)
    buffer.append(String(repeating: "a", count: 400), id: UUID(), final: true)
    precondition(buffer.pending.map(\.count) == [180, 180, 40])
  }
}

extension LiveController {
  /// A preview may mute speech, never submit a request or authorize input.
  /// `accepted`: the final request, already checked against the replies.
  func interruptAnswer(for transcript: String, accepted: Bool = false) {
    guard speak, !transcript.isEmpty, accepted || (!isSpokenReply(transcript) &&
          !LiveAnswerSpeech.echoes(transcript, replies: activeSpokenReplies())) else { return }
    answerSpeech.stop(suppressing: operationID)
    stopPlannerSpeech()
  }
}
