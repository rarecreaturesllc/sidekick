import Foundation

/// What a planner line the safety gate asks about would do, when that is
/// something the owner must have asked for by name. Live shows no prompt:
/// a line with one of these effects runs only if his own request names it,
/// and payments and credentials never run (0.2.41). When in doubt, refuse
/// and say what to say.
enum LiveEffect: String, CaseIterable, Sendable {
  case close, quit, delete, send, payment, credentials
  /// A key whose effect Live cannot tell: focus unknown, or a Return target
  /// that is not a text input. Never runs.
  case unclear
  /// Only the decider's score says risky; nothing names the target. Never runs.
  case risk
  /// A target or rule the gate calls risky that none of the others names,
  /// or one whose scope is destructive (Erase, Reset, Delete all, a quit,
  /// close or delete chord other than exactly cmd+q, cmd+w, cmd+delete):
  /// never runs.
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
    case .unclear: "I did not press that key: I couldn’t tell what it would do. Do that step yourself."
    case .risk: "I stopped before a step that looked risky. Do that step yourself."
    case .other: "I stopped before a step you did not ask for. Do it yourself."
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
  /// A negation or correction anywhere in the sentence, or in the next one,
  /// takes the command back ("send it, no wait", "Send? No.").
  static let negations: Set<String> = ["dont", "don't", "not", "never", "no", "nope", "without", "avoid", "nor",
                                       "won't", "wont", "can't", "cant", "shouldn't", "cannot", "isn't", "doesn't",
                                       "wait", "actually", "nevermind", "cancel", "scratch", "hold", "stop", "undo",
                                       "instead", "rather"]
  /// Verbs whose words are content, up to the next "and" or "then":
  /// "search Google for, send flowers online", "email Bob, subject: ...".
  static let contentVerbs: Set<String> = ["search", "google", "look", "find", "type", "write", "say", "tell", "email",
                                          "subject", "dictate", "spell"]
  /// What may follow the verb as its object: a pronoun, a determiner, a
  /// number, or a capitalized name (checked separately).
  static let objects: Set<String> = ["it", "this", "that", "these", "those", "them", "the", "a", "an", "my", "your",
                                     "our", "his", "her", "their", "its"]
  /// Words that may end a command with no object: "send it now", "send".
  static let trailing: Set<String> = ["now", "please", "right", "away", "again", "back"]
  /// Deleting text, not files: "delete the last word".
  static let textUnits: Set<String> = ["word", "words", "letter", "letters", "character", "characters", "char",
                                       "chars", "line", "lines", "sentence", "sentences", "paragraph", "paragraphs",
                                       "text", "space", "spaces", "comma", "period", "typo", "typos", "selection",
                                       "formatting", "highlight", "highlighting", "link", "bullet", "bullets"]
  /// Editing a picture, not deleting a file: "remove the background".
  static let imageObjects: Set<String> = ["background", "backgrounds", "blemish", "blemishes", "noise", "red-eye",
                                          "watermark", "shadow", "shadows", "filter", "filters", "effect", "effects",
                                          "glare", "reflection", "reflections", "wrinkles", "grain", "blur", "stain",
                                          "stains"]
  static let pictures: Set<String> = ["photo", "photos", "image", "images", "picture", "pictures", "pic", "pics"]
  /// Not a quit or a close: "exit full screen".
  static let modes: Set<String> = ["full", "fullscreen", "screen", "presentation", "slideshow", "pip",
                                   "picture-in-picture", "mode", "focus", "selection", "edit", "editing"]
  /// What a quit may name after "the" or "this": the app itself.
  static let appWords: Set<String> = ["app", "application", "program"]

  struct Word {
    let text: String
    /// Written with a capital and not first in its sentence: a name.
    let name: Bool
  }

  static func words(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "-") }.map(String.init)
  }

  /// Each sentence's command words: up to its first colon (what follows a
  /// colon is content), with commas and clause words kept as "," markers.
  static func sentences(_ request: String) -> [[Word]] {
    request.replacingOccurrences(of: "’", with: "'").split { ".!?;\n…".contains($0) }.map { sentence in
      let command = sentence.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
      var out: [Word] = []
      for piece in command.split(separator: ",", omittingEmptySubsequences: false) {
        if !out.isEmpty { out.append(Word(text: ",", name: false)) }
        for raw in piece.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "-") }) {
          let first = !out.contains { $0.text != "," }
          out.append(Word(text: raw.lowercased(), name: raw.first!.isUppercase && !first))
        }
      }
      return out
    }
  }

  /// Each command he gives Sidekick: the first word of a clause after the
  /// lead words, with the words of its clause after it. A clause starts a
  /// sentence or follows a comma, "and", "then" or "but"; inside a content
  /// verb's words ("type ..., ...") only "and" or "then" ends it. No
  /// negation or correction in the sentence or the next one.
  static func commands(_ request: String) -> [(verb: String, rest: [Word])] {
    let all = sentences(request)
    var found: [(String, [Word])] = []
    for (index, sentence) in all.enumerated() {
      let next = index + 1 < all.count ? all[index + 1] : []
      if (sentence + next).contains(where: { negations.contains($0.text) }) { continue }
      var start = true, content = false
      for (i, word) in sentence.enumerated() {
        if ["and", "then", "but"].contains(word.text) { start = true; content = false; continue }
        if word.text == "," { if !content { start = true }; continue }
        guard start, !content else { continue }
        if leads.contains(word.text) { continue }
        start = false
        var rest: [Word] = []
        for w in sentence[(i + 1)...] {
          if w.text == "," || ["and", "then", "but"].contains(w.text) { break }
          rest.append(w)
        }
        found.append((word.text, rest))
        if contentVerbs.contains(word.text) { content = true }
      }
    }
    return found
  }

  /// Does the owner's own request tell Sidekick to do `effect`, with a real
  /// object or none ("send it", "quit Spotify", "send")?
  static func asked(_ effect: LiveEffect, in request: String) -> Bool {
    guard let verbs = verbs[effect] else { return false }
    for (verb, rest) in commands(request) where verbs.contains(verb) {
      let next = rest.map(\.text)
      let bare = next.allSatisfy(trailing.contains)
      guard let first = rest.first, !bare else { return true }
      switch effect {
      case .quit:
        // Only the app: "quit", "quit Spotify", "quit the app".
        if first.name || first.text == "it" { return true }
        if ["the", "this", "that"].contains(first.text), next.count > 1, appWords.contains(next[1]) { return true }
      case .close:
        if next.prefix(3).contains(where: modes.contains) { continue }
        if objects.contains(first.text) || first.name { return true }
      case .delete:
        if next.prefix(5).contains(where: { textUnits.contains($0) || imageObjects.contains($0) })
          || (next.contains("from") && next.contains(where: pictures.contains)) { continue }
        if objects.contains(first.text) || first.name || first.text.allSatisfy(\.isNumber) { return true }
      case .send:
        if objects.contains(first.text) || first.name || first.text == "to" { return true }
      default: break
      }
    }
    return false
  }

  /// The chords he names as keys: "press command W" is cmd+w. Only as a
  /// command to Sidekick, like `asked`.
  static func namedChords(_ request: String) -> [Set<String>] {
    let modifiers = ["command": "cmd", "cmd": "cmd", "shift": "shift", "option": "option", "alt": "option",
                     "control": "control", "ctrl": "control"]
    let keys = ["delete": "delete", "backspace": "delete", "return": "return", "enter": "return", "space": "space",
                "tab": "tab", "escape": "escape", "esc": "escape"]
    var chords: [Set<String>] = []
    for (verb, rest) in commands(request) where ["press", "hit", "push"].contains(verb) {
      var chord = Set<String>()
      for word in rest.flatMap({ $0.text.split(separator: "-").map(String.init) }).prefix(5) {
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

  /// One part of the gate's reason ("; " joins parts): every class it
  /// names, and the exact chord it presses when the rule names one.
  static func classify(_ part: String) -> (effects: Set<LiveEffect>, chord: Set<String>?) {
    func chord(after prefix: String) -> Set<String> {
      Set(part.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces).split(separator: "+").map(String.init))
    }
    if part.hasPrefix("quits or closes:") {
      let keys = chord(after: "quits or closes:")
      return ([keys == ["cmd", "q"] ? .quit : keys == ["cmd", "w"] ? .close : .other], keys)
    }
    if part.hasPrefix("deletes:") {
      let keys = chord(after: "deletes:")
      return ([keys == ["cmd", "delete"] ? .delete : .other], keys)
    }
    if part.hasPrefix("sends:") { return ([.send], chord(after: "sends:")) }
    if part.hasPrefix("risk ") { return ([.risk], nil) }
    if part == "the focused element is unknown" || part == "Return target needs review" { return ([.unclear], nil) }
    if part == "multiline text presses Return" { return ([.send], nil) }
    if part.hasPrefix("the focused element is "), part.hasSuffix(", where Return may send") {
      // A field for an amount or a card pays; a password field signs in.
      let found = classes(in: part).intersection([.payment, .credentials])
      return (found.isEmpty ? [.send] : found, ["return"])
    }
    if part.hasPrefix("target is ") { return (target(String(part.dropFirst("target is ".count))), nil) }
    return ([.other], nil)  // a held key, a system or custom rule: never ordinary
  }

  /// Every class named in `text` (an element's names or a dialog's text).
  static func classes(in text: String) -> Set<LiveEffect> {
    let about = text.lowercased(), w = Set(words(about))
    func says(_ phrases: [String]) -> Bool { phrases.contains { about.contains($0) } }
    var found = Set<LiveEffect>()
    if says(["secure text field", "securetextfield", "password", "passcode", "passphrase", "credential", "sign in",
             "sign-in", "log in", "log-in", "credit card", "card number", "api key", "secret key", "private key"])
      || !w.isDisjoint(with: ["login", "logins", "signin", "cvv", "cvc"]) { found.insert(.credentials) }
    if says(["place order", "place an order", "place the order", "place your order", "order now", "check out",
             "add to cart", "confirm purchase", "account number", "routing number"])
      || !w.isDisjoint(with: ["buy", "buys", "buying", "purchase", "purchases", "purchasing", "pay", "pays", "paying",
                              "payment", "payments", "checkout", "subscribe", "donate", "donation", "transfer",
                              "transfers", "transferring", "wire", "wires", "order", "orders", "amount", "card",
                              "price", "total", "tip", "iban", "usd"]) || about.contains("$") {
      found.insert(.payment)
    }
    if !w.isDisjoint(with: ["send", "sends", "sending", "sent", "submit", "submits", "submitting", "submission",
                            "submissions", "post", "posts", "posting", "reply", "replies", "replying", "forward",
                            "forwards", "forwarding", "resend", "resends", "resending", "publish", "publishes",
                            "publishing", "tweet", "tweets", "tweeting"]) { found.insert(.send) }
    if !w.isDisjoint(with: ["delete", "deletes", "deleting", "deletion", "deletions", "remove", "removes",
                            "removing", "removal", "trash", "discard", "uninstall", "uninstalls", "uninstalling"]) {
      found.insert(.delete)
    }
    // Destructive scope is never unlocked by a plain delete request.
    if says(["delete account", "delete my account", "delete your account", "delete all", "remove all",
             "delete everything", "remove everything", "empty trash", "empty the trash", "clear all", "rm -rf",
             "drop table", "factory"])
      || !w.isDisjoint(with: ["erase", "erases", "erasing", "erasure", "format", "formats", "formatting", "reset",
                              "resets", "wipe", "wipes", "wiping", "permanently", "unsubscribe", "cancel"]) {
      found.insert(.other)
    }
    return found
  }

  /// A target the gate's floor calls risky: `button "Delete" also "id"`,
  /// maybe `in dialog "..."`. The element's own names give its classes; a
  /// dialog adds only payment, credentials and destructive scope, or all
  /// its classes when the element names none. No class at all: other.
  static func target(_ described: String) -> Set<LiveEffect> {
    let split = described.components(separatedBy: " in dialog ")
    let element = split[0], dialog = split.dropFirst().joined(separator: " in dialog ")
    var found = classes(in: element)
    let around = classes(in: dialog)
    found.formUnion(found.isEmpty ? around : around.intersection([.payment, .credentials, .other]))
    return found.isEmpty ? [.other] : found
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
  /// `returnTarget`: a Return's class from a fresh read of its target (send
  /// for a text input, unclear otherwise), replacing an unknown focus.
  /// Every class in every part must be allowed; the order the refusals are
  /// checked in picks what Live says.
  static func decide(reason: String?, request: String, drive: Bool, routine: Bool = false,
                     returnTarget: LiveEffect? = nil, pressesReturn: Bool = false) -> Decision {
    if unchecked(reason) { return uncheckedStop }
    guard drive else { return backgroundStop }
    if routine { return .run }
    var parts = (reason ?? "").components(separatedBy: "; ").map(classify)
    if let returnTarget {
      parts = parts.map { $0.effects == [.unclear] ? ([returnTarget], ["return"]) : $0 }
    }
    // The score speaks unless another part names the target.
    if parts.contains(where: { $0.effects != [.risk] }) { parts.removeAll { $0.effects == [.risk] } }
    // A named key ("press command W") stands for a close or quit only.
    let keyed: Set<LiveEffect> = [.send, .delete, .payment, .credentials]
    let named = parts.contains { !$0.effects.isDisjoint(with: keyed) } ? [] : namedChords(request)
    let order: [LiveEffect] = [.payment, .credentials, .other, .risk, .unclear, .quit, .close, .delete, .send]
    for effect in order {
      for (effects, chord) in parts where effects.contains(effect) {
        let ok: Bool
        switch effect {
        case .close, .quit: ok = asked(effect, in: request) || (chord.map { named.contains($0) } ?? false)
        case .delete, .send: ok = asked(effect, in: request)
        case .payment, .credentials, .other, .risk, .unclear: ok = false
        }
        if !ok { return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone) }
      }
    }
    return .run
  }
}
