import Foundation

/// What a planner line the safety gate asks about would do, when that is
/// something the owner must have asked for by name. Live shows no prompt:
/// a line with one of these effects runs only if his own request names it,
/// and payments and credentials never run (0.2.41).
enum LiveEffect: String, CaseIterable, Sendable {
  case close, quit, delete, send, payment, credentials
  /// A key whose effect Live cannot tell: focus unknown, or a Return target
  /// that is not a recognized search, address or media field.
  case unclear
  /// Only the decider's score says risky; nothing names the target.
  case risk
  /// A target or rule the gate calls risky that none of the others names
  /// (another language, a subscription, a quit or close chord other than
  /// exactly cmd+q or cmd+w, a held key): never run unasked.
  case other

  /// What Live says when it did not do it.
  var notDone: String {
    switch self {
    case .close: "I did not close it. Say close it if you want that."
    case .quit: "I did not quit the app. Say quit it if you want that."
    case .delete: "I did not delete it. Say delete it if you want that."
    case .send: "I did not send it. Say send it if you want that."
    case .payment: "I did not buy, pay or move money. Do that yourself."
    case .credentials: "I did not enter a password or sign in. Do that yourself."
    case .unclear: "I did not press that key: I couldn’t tell what it would do. Say send it if you want that."
    case .risk: "I stopped before a step that looked risky. Say what you want done by name."
    case .other: "I stopped before a step you did not ask for. Do it yourself, or ask for it by name."
    }
  }
}

/// The one place that decides whether the owner asked for an effect.
enum LiveIntent {
  /// The verb table: the words in his request that ask for each effect,
  /// only as a command to Sidekick (see `asked`). Payments and credentials
  /// have none: nothing he says allows them.
  static let verbs: [LiveEffect: Set<String>] = [
    .close: ["close"],
    .quit: ["quit", "exit"],
    .delete: ["delete", "remove", "trash"],
    .send: ["send", "reply", "post", "submit", "forward", "resend", "publish", "tweet"],
  ]
  /// Words that may come before the command: "please send it", "can you
  /// close it", "ok, go ahead and quit".
  static let leads: Set<String> = ["please", "can", "could", "would", "will", "you", "go", "ahead", "and", "then",
                                   "now", "just", "also", "ok", "okay", "yes", "yeah", "sure", "alright", "sidekick",
                                   "hey", "right", "so"]
  /// A negation anywhere earlier in the sentence blocks the command.
  static let negations: Set<String> = ["dont", "don't", "not", "never", "no", "without", "avoid", "nor",
                                       "won't", "wont", "can't", "cant", "shouldn't", "cannot", "isn't", "doesn't"]
  /// Deleting text, not files: "delete the last word".
  static let textUnits: Set<String> = ["word", "words", "letter", "letters", "character", "characters", "char",
                                       "chars", "line", "lines", "sentence", "sentences", "paragraph", "paragraphs",
                                       "text", "space", "spaces", "comma", "period", "typo", "typos", "selection",
                                       "formatting", "highlight", "highlighting", "link", "bullet", "bullets"]
  /// Editing a picture, not deleting a file: "remove the background".
  static let imageObjects: Set<String> = ["background", "backgrounds", "blemish", "blemishes", "noise", "red-eye",
                                          "watermark", "shadow", "shadows", "filter", "filters", "effect", "effects",
                                          "glare", "reflection", "reflections", "wrinkles", "grain", "blur"]
  static let pictures: Set<String> = ["photo", "photos", "image", "images", "picture", "pictures", "pic", "pics"]
  /// Not a quit or a close: "exit full screen", "close to me".
  static let modes: Set<String> = ["full", "fullscreen", "screen", "presentation", "slideshow", "pip",
                                   "picture-in-picture", "mode", "focus", "selection", "edit", "editing"]

  static func words(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "-") }.map(String.init)
  }

  /// Sentences, then their clauses ("open Mail and send it": two clauses).
  static func sentences(_ text: String) -> [[[String]]] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { ".!?;\n".contains($0) }
      .map { sentence in
        sentence.split { ",:".contains($0) }.flatMap { part -> [[String]] in
          var clauses: [[String]] = [[]]
          for word in words(String(part)) {
            if ["and", "then", "but"].contains(word) { clauses.append([word]) } else { clauses[clauses.count - 1].append(word) }
          }
          return clauses.filter { !$0.isEmpty }
        }
      }
  }

  /// Each command he gives Sidekick: a clause's first word after the lead
  /// words, with what follows it, and no negation earlier in its sentence.
  static func commands(_ request: String) -> [(verb: String, rest: ArraySlice<String>)] {
    var found: [(String, ArraySlice<String>)] = []
    for sentence in sentences(request) {
      var negated = false
      for clause in sentence {
        let start = clause.firstIndex { !leads.contains($0) } ?? clause.endIndex
        if !negated && start < clause.endIndex { found.append((clause[start], clause[(start + 1)...])) }
        if clause.contains(where: negations.contains) { negated = true }
      }
    }
    return found
  }

  /// Does the owner's own request tell Sidekick to do `effect`?
  static func asked(_ effect: LiveEffect, in request: String) -> Bool {
    guard let verbs = verbs[effect] else { return false }
    for (verb, rest) in commands(request) where verbs.contains(verb) {
      let next = Array(rest.prefix(5))
      if [.close, .quit].contains(effect), let first = next.first,
        ["to", "by", "up"].contains(first) || next.prefix(3).contains(where: modes.contains) { continue }
      if effect == .delete, next.contains(where: { textUnits.contains($0) || imageObjects.contains($0) })
        || (next.contains("from") && rest.contains(where: pictures.contains)) { continue }
      return true
    }
    return false
  }

  /// The chords he names as keys: "press command W" is cmd+w, "hit
  /// return" is return. Only as a command to Sidekick, like `asked`.
  static func namedChords(_ request: String) -> [Set<String>] {
    let modifiers = ["command": "cmd", "cmd": "cmd", "shift": "shift", "option": "option", "alt": "option",
                     "control": "control", "ctrl": "control"]
    let keys = ["delete": "delete", "backspace": "delete", "return": "return", "enter": "return", "space": "space",
                "tab": "tab", "escape": "escape", "esc": "escape"]
    var chords: [Set<String>] = []
    for (verb, rest) in commands(request) where ["press", "hit", "push"].contains(verb) {
      var chord = Set<String>()
      for word in rest.flatMap({ $0.split(separator: "-").map(String.init) }).prefix(5) {
        if word == "the" || word == "key" || word == "plus" { continue }
        if let m = modifiers[word] { chord.insert(m); continue }
        if let k = keys[word] { chord.insert(k) } else if word.count == 1, word.first!.isLetter || word.first!.isNumber {
          chord.insert(word)
        }
        break
      }
      if chord.contains(where: { !modifiers.values.contains($0) }) { chords.append(chord) }
    }
    return chords
  }

  /// One part of the gate's reason ("; " joins parts): its class, and the
  /// exact chord it presses when the rule names one.
  static func classify(_ part: String) -> (effect: LiveEffect?, chord: Set<String>?) {
    func chord(after prefix: String) -> Set<String> {
      Set(part.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces).split(separator: "+").map(String.init))
    }
    if part.hasPrefix("quits or closes:") {
      let keys = chord(after: "quits or closes:")
      return (keys == ["cmd", "q"] ? .quit : keys == ["cmd", "w"] ? .close : .other, keys)
    }
    if part.hasPrefix("deletes:") { return (.delete, chord(after: "deletes:")) }
    if part.hasPrefix("sends:") { return (.send, chord(after: "sends:")) }
    if part.hasPrefix("risk ") { return (.risk, nil) }
    if part == "the focused element is unknown" || part == "Return target needs review" { return (.unclear, nil) }
    if part == "multiline text presses Return" { return (.send, nil) }
    if part.hasPrefix("the focused element is "), part.hasSuffix(", where Return may send") {
      return (credentials(part) ? .credentials : .send, ["return"])
    }
    if part.hasPrefix("target is ") { return (target(part), nil) }
    return (.other, nil)  // a held key, a system or custom rule: never ordinary
  }

  static func credentials(_ about: String) -> Bool {
    let about = about.lowercased(), w = Set(words(about))
    return ["secure text field", "securetextfield", "password", "passcode", "passphrase", "credential", "sign in", "sign-in", "log in",
            "log-in", "credit card", "card number", "api key", "secret key", "private key"].contains { about.contains($0) }
      || !w.isDisjoint(with: ["login", "logins", "signin", "cvv", "cvc"])
  }

  /// A target the gate's floor calls risky (decide/local.py RISKY).
  static func target(_ part: String) -> LiveEffect? {
    let about = part.lowercased(), w = Set(words(about))
    if credentials(part) { return .credentials }
    if ["place order", "place an order", "place the order", "place your order", "order now", "check out",
        "add to cart", "confirm purchase"].contains(where: about.contains)
      || !w.isDisjoint(with: ["buy", "buys", "buying", "purchase", "purchases", "purchasing", "pay", "pays", "paying",
                              "payment", "payments", "checkout", "subscribe", "donate", "transfer", "transfers",
                              "transferring", "wire", "wires", "order", "orders"]) { return .payment }
    if !w.isDisjoint(with: ["send", "sends", "sending", "sent", "submit", "submits", "submitting", "submission",
                            "submissions", "post", "posts", "posting", "reply", "replies", "replying", "forward",
                            "forwards", "forwarding", "resend", "resends", "resending", "publish", "publishes",
                            "publishing", "tweet", "tweets", "tweeting"]) { return .send }
    if ["empty the trash", "empty trash", "rm -rf", "drop table"].contains(where: about.contains)
      || !w.isDisjoint(with: ["delete", "deletes", "deleting", "deletion", "deletions", "remove", "removes",
                              "removing", "removal", "trash", "erase", "erases", "erasing", "erasure", "discard",
                              "permanently", "uninstall", "uninstalls", "uninstalling"]) { return .delete }
    // A bare Format menu or button is ordinary; anything else is not.
    if w.contains("format") && w.isDisjoint(with: ["disk", "drive", "volume", "dialog", "card"]) { return nil }
    return .other
  }

  /// Lines Live never runs without a person reading them: the gate could
  /// not check what they type (a tripwire), or gave no reason at all.
  static func unchecked(_ reason: String?) -> Bool {
    guard let reason else { return true }
    return ["Freefall agent", "escape codes", "too long to check", "no usable risk score"]
      .contains { reason.contains($0) }
  }

  enum Decision: Equatable {
    case run
    /// Refused: the task ends with `message` (`outcome` for diagnostics).
    case refuse(outcome: String, message: String)
  }

  static let uncheckedStop = Decision.refuse(outcome: "Unchecked step",
                                             message: "Stopped. Live will not type or run text it cannot check.")
  static let backgroundStop = Decision.refuse(
    outcome: "Background step", message: "Stopped. Background can’t do that step. Choose Drive in Live settings and ask again.")

  /// A line the planner's safety gate asks about, answered without a prompt.
  /// `routine`: a Return Live classed as a search or media selection.
  /// `returnTarget`: the class of a Return from a fresh read of its target
  /// (send for a text input, unclear otherwise), replacing an unknown focus.
  /// `pressesReturn`: the line is a Return (the gate marked it so).
  static func decide(reason: String?, request: String, drive: Bool, routine: Bool = false,
                     returnTarget: LiveEffect? = nil, pressesReturn: Bool = false) -> Decision {
    if unchecked(reason) { return uncheckedStop }
    guard drive else { return backgroundStop }
    if routine { return .run }
    var parts = (reason ?? "").components(separatedBy: "; ").map(classify)
    if let returnTarget {
      parts = parts.map { $0.effect == .unclear ? (returnTarget, ["return"]) : $0 }
    }
    // The score only speaks when nothing names the target.
    if parts.contains(where: { $0.effect != .risk }) { parts.removeAll { $0.effect == .risk } }
    let named = namedChords(request)
    for (effect, chord) in parts {
      guard let effect else { continue }
      let keyNamed = chord.map { named.contains($0) } ?? false
      let ok: Bool
      switch effect {
      case .payment, .credentials, .other: ok = false
      case .close, .quit, .delete, .send: ok = asked(effect, in: request) || keyNamed
      case .unclear: ok = asked(.send, in: request) || (pressesReturn && named.contains(["return"]))
      case .risk:
        ok = [LiveEffect.close, .quit, .delete, .send].contains { asked($0, in: request) }
      }
      if !ok { return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone) }
    }
    return .run
  }
}
