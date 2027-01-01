import Foundation

/// What words heard while a task runs are for. Lexical and local: it decides
/// only where the words go, never what they may do.
enum LiveFollowUp: Equatable {
  /// They change or add to the running task ("make it red", "no, the second one").
  case add
  /// A request of its own for when the task is done ("after that, play music").
  case then(String)
  /// Anything else: handled as before.
  case separate

  private static func match(_ pattern: String, _ text: String) -> Range<String.Index>? {
    text.range(of: pattern, options: [.regularExpression, .caseInsensitive])
  }

  private static let after = #"^(?:and )?(?:then|next|afterwards?|after (?:that|this)|(?:when|once) (?:you(?:['’]re| are)|it['’]?s|that['’]?s|it is|that is) (?:done|finished|ready)),? +"#
  private static let filler = #"^(?:oh|ok|okay|um|uh|hey|so|and|well|please)[,.]? +"#
  private static let more = #"^(?:also|plus|but|oh and|and also)[,.]? +"#
  private static let correction = #"^(?:no|nope|actually|wait|sorry|i mean|i meant|rather)[,.]? +"#
  /// Words that point at what the task is already working on.
  private static let about = #"^(?:"# +
    #"(?:make|change|turn|set|move|put|keep|do|call|name|label|write|send|save|sort|center|start|end|sign) (?:it|that|this|them|these|those)\b|"# +
    #"(?:not|don['’]?t|do not) +(?!forget|worry)|"# +
    #"(?:the|that|this) (?:\p{L}+ )?(?:one|ones)\b|"# +
    #"use (?:the|a|an|my|it|that|this|only|just)\b|"# +
    #"(?:add|include|skip|leave out|mention) +\p{L}"# +
    #")"#
  /// A new request, whatever word it began with.
  private static let fresh = #"^(?:open|go|launch|search|google|play|pause|close|quit|start|show|switch|find|stop|cancel|forget|never ?mind|look|read|what|who|when|where|why|how|is|are|can you (?:open|go|search|play|close))\b"#

  static func read(_ text: String) -> LiveFollowUp {
    var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty, body.utf8.count <= 2_000 else { return .separate }
    if let lead = match(after, body) {
      let rest = String(body[lead.upperBound...])
      return rest.isEmpty ? .separate : .then(rest)
    }
    var adds = false, corrects = false
    for _ in 0..<4 {
      if let lead = match(more, body) { body.removeSubrange(lead); adds = true }
      else if let lead = match(correction, body) { body.removeSubrange(lead); corrects = true }
      else if let lead = match(filler, body) { body.removeSubrange(lead) }
      else { break }
    }
    guard !body.isEmpty else { return .separate }
    // "Also open Safari" needs no model: it runs by itself right after.
    switch LiveRouter.route(body) {
    case .control: return .separate
    case .actions, .lookup: return adds ? .then(body) : .separate
    default: break
    }
    if match(about, body) != nil { return .add }
    if match(fresh, body) != nil { return adds ? .then(body) : .separate }
    // "No, the blue one", "actually in Spanish": a correction with no verb of
    // its own. One that ends in "instead" replaces the task, as before.
    if corrects { return match(#"\binstead[.!]?$"#, body) == nil ? .add : .separate }
    return adds ? .add : .separate
  }
}

/// The requests of this Live session and how each ended, for the planner's
/// next one ("do the same for the other file", "go back to that page").
/// Memory only: never written to disk, gone when Live stops.
struct LiveMemory {
  static let kept = 12
  static let lifetime: TimeInterval = 30 * 60
  private var entries: [(request: String, outcome: String, at: TimeInterval)] = []

  mutating func add(_ request: String, outcome: String, now: TimeInterval) {
    func line(_ text: String, _ limit: Int) -> String {
      let plain = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
      return plain.count > limit ? String(plain.prefix(limit)) + "…" : plain
    }
    let request = line(request, 160)
    guard !request.isEmpty else { return }
    entries.append((request, line(outcome, 120), now))
    entries.removeFirst(max(0, entries.count - Self.kept))
  }

  mutating func clear() { entries.removeAll() }

  /// Newest last, the newest kept when it must be shortened. "" for none.
  func context(now: TimeInterval, limit: Int = 1_800) -> String {
    var lines: [String] = [], size = 0
    for entry in entries.reversed() where now - entry.at < Self.lifetime {
      let line = "- Asked: \(entry.request)" + (entry.outcome.isEmpty ? "" : " Result: \(entry.outcome)")
      size += line.unicodeScalars.count + 1
      guard size <= limit else { break }
      lines.append(line)
    }
    return lines.isEmpty ? "" : (["Earlier requests in this session, oldest first:"] + lines.reversed()).joined(separator: "\n")
  }
}
