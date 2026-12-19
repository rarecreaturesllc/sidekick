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
  /// A negation or correction anywhere in the sentence, or in any later
  /// one, takes the command back ("send it, no wait", "Send? No.", "send
  /// it. Then open Safari. On second thought, leave it").
  static let negations: Set<String> = ["dont", "don't", "not", "never", "no", "nope", "without", "avoid", "nor",
                                       "won't", "wont", "can't", "cant", "shouldn't", "cannot", "isn't", "doesn't",
                                       "wait", "actually", "nevermind", "cancel", "hold", "stop", "undo",
                                       "instead", "rather", "nah", "kidding"]
  static let retractions = ["just kidding", "forget it", "forget that", "on second thought", "leave it",
                            "scratch that", "undo that", "hold on", "hang on", "not yet", "hmm wait"]
  /// Words that make a command wait for a time or a condition: "send it
  /// later", "delete it after I read it", "if it looks good, send it".
  static let timed: Set<String> = ["later", "tomorrow", "tonight", "tmrw", "once", "when", "whenever", "if", "after",
                                   "afterwards", "until", "till", "unless", "before", "soon", "eventually"]
  static let units: Set<String> = ["second", "seconds", "sec", "secs", "minute", "minutes", "min", "mins", "hour",
                                   "hours", "hr", "hrs", "day", "days", "week", "weeks", "month", "months"]
  /// Words whose words are content to the end of the sentence: "search
  /// Google for, send flowers online", "message Bob saying hi, send the
  /// doc". Only a last "and send it" after them is a command again.
  static let contentVerbs: Set<String> = ["search", "google", "look", "find", "type", "write", "say", "tell", "email",
                                          "subject", "dictate", "spell", "saying", "text", "texting", "message",
                                          "messaging"]
  /// What a forward needs after it to be one: a message, not a page.
  static let messages: Set<String> = ["email", "emails", "mail", "message", "messages", "text", "note", "thread",
                                      "link", "file", "files", "photo", "photos", "document", "doc", "invite",
                                      "attachment", "post"]
  /// "click send", "tap the delete button": pressing a named button asks
  /// for its effect. Press, hit and push name keys too, so for delete they
  /// need "button".
  static let pressVerbs: Set<String> = ["click", "tap", "press", "hit", "push"]
  static let pressed: Set<String> = ["send", "delete", "post", "submit"]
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

  /// An app's words apart: at spaces, hyphens, underscores, dots and
  /// camelCase ("pay-now", "purchase_item", "sendMessage", "e-transfer").
  static func words(_ text: String) -> [String] {
    var spaced = "", previous: Character?
    for ch in text.replacingOccurrences(of: "’", with: "'") {
      if let p = previous, p.isLowercase, ch.isUppercase { spaced.append(" ") }
      spaced.append(ch)
      previous = ch
    }
    return spaced.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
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

  struct Command {
    let verb: String
    /// The words of its clause after the verb.
    let rest: [Word]
    /// The lead words before it in its clause ("go ahead").
    let leads: [String]
    /// Its sentence waits for a time or a condition.
    let timed: Bool
  }

  /// Taken back in this sentence or any later one. A name is not a
  /// negation: "In Scratch A press command W".
  static func retracted(_ later: ArraySlice<[Word]>) -> Bool {
    later.contains { sentence in
      let plain = " " + sentence.filter { $0.text != "," }.map(\.text).joined(separator: " ") + " "
      return sentence.contains { !$0.name && negations.contains($0.text) }
        || retractions.contains { plain.contains(" \($0) ") }
    }
  }

  /// A time or a condition among `words`: a timed word, "in 5 minutes",
  /// "in an hour", "next week", "at 5", "at 5pm", "at noon".
  static func waits(_ words: [String]) -> Bool {
    for (i, w) in words.enumerated() {
      if timed.contains(w) { return true }
      let after = Array(words.dropFirst(i + 1).prefix(3))
      if w == "in", after.contains(where: units.contains) { return true }
      if w == "next", let n = after.first, units.contains(n) || n.hasSuffix("day") || n == "time" { return true }
      if w == "at", let n = after.first, n.first?.isNumber == true || ["noon", "midnight"].contains(n) { return true }
      if w == "this", let n = after.first, ["evening", "afternoon", "morning", "weekend"].contains(n) { return true }
    }
    return false
  }

  /// Each command he gives Sidekick: the first word of a clause after the
  /// lead words, with the words of its clause after it. A clause starts a
  /// sentence or follows a comma, "and", "then" or "but". A content word
  /// ("type", "saying", "message", or "that" not right after the verb)
  /// makes the rest of the sentence content, except a last "and send it"
  /// with nothing after it but it, that, this, now or please. No negation
  /// or correction in the sentence or any later one.
  static func commands(_ request: String) -> [Command] {
    let all = sentences(request)
    var found: [Command] = []
    for (index, sentence) in all.enumerated() {
      if retracted(all[index...]) { continue }
      // Where content starts, and where a last command after it starts.
      // "that" right after a verb is its object ("send that"), not content.
      let contentAt = sentence.indices.first { i in
        contentVerbs.contains(sentence[i].text)
          || (sentence[i].text == "that" && i > 0 && !isVerb(sentence[i - 1].text)
              && ![",", "and", "then", "but"].contains(sentence[i - 1].text))
      } ?? sentence.count
      var tail: Int?
      if contentAt < sentence.count {
        // ... and|then [leads] verb [it|that|this] [to Bob] [now|please], at the end.
        var j = sentence.count - 1
        while j > contentAt, trailing.contains(sentence[j].text) { j -= 1 }
        if j > contentAt + 1, let to = (max(contentAt + 2, j - 3)...j).first(where: { sentence[$0].text == "to" }) {
          j = to - 1
        }
        if j > contentAt, ["it", "that", "this"].contains(sentence[j].text) { j -= 1 }
        if j > contentAt, isVerb(sentence[j].text) {
          var k = j - 1
          while k > contentAt, leads.contains(sentence[k].text), !["and", "then"].contains(sentence[k].text) { k -= 1 }
          if k > contentAt, ["and", "then"].contains(sentence[k].text) { tail = k }
        }
      }
      let outside = sentence.enumerated().filter { $0.offset < contentAt || $0.offset >= (tail ?? sentence.count) }
        .map(\.element.text)
      let waiting = waits(outside)
      var start = true, leading: [String] = []
      // "In Scratch A press command W": the app it names leads in.
      var place = sentence.first?.text == "in" && sentence.count > 1 && sentence[1].name
      for (i, word) in sentence.enumerated() {
        if place {
          if i == 0 || word.name { continue }
          place = false
        }
        if i >= contentAt && i < (tail ?? sentence.count) {
          if i == contentAt, start, !leads.contains(word.text) {
            found.append(Command(verb: word.text, rest: [], leads: leading, timed: waiting))
          }
          start = false
          continue
        }
        if ["and", "then", "but"].contains(word.text) { start = true; leading = []; continue }
        if word.text == "," { start = true; leading = []; continue }
        guard start else { continue }
        if leads.contains(word.text) { leading.append(word.text); continue }
        start = false
        var rest: [Word] = []
        for w in sentence[(i + 1)...] {
          if w.text == "," || ["and", "then", "but"].contains(w.text) { break }
          rest.append(w)
        }
        found.append(Command(verb: word.text, rest: rest, leads: leading, timed: waiting))
        // "click send", "press the delete button": the button's effect.
        if pressVerbs.contains(word.text) {
          let named = rest.map(\.text).filter { $0 != "the" && $0 != "on" }
          if let effect = named.first, pressed.contains(effect),
            effect != "delete" || ["click", "tap"].contains(word.text) || named.dropFirst().first == "button" {
            let after = Array(rest.drop { $0.text != effect }.dropFirst().drop { $0.text == "button" })
            found.append(Command(verb: effect, rest: after, leads: leading, timed: waiting))
          }
        }
      }
    }
    return found
  }

  static func isVerb(_ word: String) -> Bool { verbs.values.contains { $0.contains(word) } }

  /// The app his words name first, from `apps` (any case): "spotify",
  /// "google chrome", or "chrome" for Google Chrome.
  static func app(named rest: [String], in apps: [String]) -> String? {
    let said = rest.joined(separator: " ")
    return apps.first { name in
      let w = words(name).joined(separator: " ")
      return !w.isEmpty && (said == w || said.hasPrefix(w + " ") || rest.first == words(name).last)
    }
  }

  /// Does the owner's own request tell Sidekick to do `effect`, with a real
  /// object or none ("send it", "quit Spotify", "send")? Never one that
  /// waits for a time or a condition. `front`: the app a quit would quit;
  /// `apps`: the running apps' names, matched in any case.
  static func asked(_ effect: LiveEffect, in request: String, front: String? = nil, apps: [String] = []) -> Bool {
    guard let verbs = verbs[effect] else { return false }
    let known = apps + [front].compactMap { $0 }
    for command in commands(request) where !command.timed {
      let rest = command.rest, next = rest.map(\.text)
      // "close Spotify", said of the app in front, quits it.
      if effect == .quit, command.verb == "close", let front, app(named: next, in: [front]) != nil { return true }
      guard verbs.contains(command.verb) else { continue }
      if command.verb == "forward" {
        // A message forwarded, not a page: "forward this to Sam", never "go forward".
        guard !command.leads.contains("go"), let first = next.first,
          ["it", "this", "that", "these", "those", "them"].contains(first)
            || next.prefix(3).contains(where: messages.contains) else { continue }
      }
      let bare = next.allSatisfy(trailing.contains)
      guard let first = rest.first, !bare else { return true }
      switch effect {
      case .quit:
        // Only the app: "quit", "quit Spotify", "quit the app". A named app
        // must be the one in front when that is known.
        let named = app(named: next, in: known)
        if let front, named != nil || first.name {
          if app(named: next, in: [front]) != nil { return true }
          continue
        }
        if first.name || first.text == "it" || named != nil { return true }
        if ["the", "this", "that"].contains(first.text), next.count > 1, appWords.contains(next[1]) { return true }
      case .close:
        if next.prefix(3).contains(where: modes.contains) { continue }
        if objects.contains(first.text) || first.name { return true }
      case .delete:
        if next.prefix(5).contains(where: { textUnits.contains($0) || imageObjects.contains($0) })
          || (next.contains("from") && next.contains(where: pictures.contains)) { continue }
        if objects.contains(first.text) || first.name || first.text.allSatisfy(\.isNumber) { return true }
      case .send:
        // "send it to drafts" saves it.
        if next.contains(where: { $0 == "draft" || $0 == "drafts" }) { continue }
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
    for command in commands(request) where ["press", "hit", "push"].contains(command.verb) && !command.timed {
      var chord = Set<String>()
      for word in command.rest.flatMap({ $0.text.split(separator: "-").map(String.init) }).prefix(5) {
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

  /// One cause of a gate confirm, as the gate sends it on
  /// `computer.safety.finished` (`parts`). Sidekick classes these fields,
  /// never the reason's words: app text cannot add or hide a cause.
  struct Part: Decodable, Equatable, Sendable {
    var kind: String
    var rule: String?
    var keys: [String]?
    var score: Double?
    var role: String?
    var names: [String]?
    var dialog: String?
    var in_dialog: Bool?
  }

  /// One part's classes, and the exact chord it presses when a key rule
  /// names one. A kind it does not know, or a part missing the fields its
  /// kind needs, is other: refused.
  static func classify(_ part: Part) -> (effects: Set<LiveEffect>, chord: Set<String>?) {
    switch part.kind {
    case "key":
      guard let keys = part.keys, !keys.isEmpty else { return ([.other], nil) }
      let chord = Set(keys)
      switch part.rule {
      case "closes": return ([chord == ["cmd", "q"] ? .quit : chord == ["cmd", "w"] ? .close : .other], chord)
      case "deletes": return ([chord == ["cmd", "delete"] ? .delete : .other], chord)
      case "sends": return ([.send], chord)
      default: return ([.other], chord)  // a system shortcut
      }
    case "risk": return ([.risk], nil)
    case "focus_unknown", "return_review": return ([.unclear], nil)
    case "multiline": return ([.send], nil)
    case "return_field":
      // A field for an amount or a card pays; a password field signs in; a
      // Return in a dialog's field presses its default button.
      guard let names = part.names, let dialog = part.dialog else { return ([.other], nil) }
      var found = classes(of: names).intersection([.payment, .credentials]).union(classes(in: dialog))
      if part.in_dialog == true, dialog.allSatisfy(\.isWhitespace) { found.insert(.other) }
      return (found.isEmpty ? [.send] : found, ["return"])
    case "target":
      guard let names = part.names, let dialog = part.dialog else { return ([.other], nil) }
      return (target(names: names, dialog: dialog, inDialog: part.in_dialog ?? false), nil)
    default: return ([.other], nil)  // a held key, a custom rule, anything new
    }
  }

  static func classes(of names: [String]) -> Set<LiveEffect> {
    names.reduce(into: Set<LiveEffect>()) { $0.formUnion(classes(in: $1)) }
  }

  /// Every class named in `text` (one of an element's names, or a dialog's
  /// text), read as words apart (see `words`).
  static func classes(in text: String) -> Set<LiveEffect> {
    let list = words(text), w = Set(list), plain = " " + list.joined(separator: " ") + " "
    func says(_ phrases: [String]) -> Bool { phrases.contains { plain.contains(" \($0) ") } }
    var found = Set<LiveEffect>()
    if says(["secure text field", "password", "passcode", "passphrase", "credential", "credentials", "sign in",
             "log in", "credit card", "card number", "api key", "secret key", "private key", "security code"])
      || !w.isDisjoint(with: ["login", "logins", "signin", "cvv", "cvc", "securetextfield", "passwords"]) {
      found.insert(.credentials)
    }
    if says(["place order", "place an order", "place the order", "place your order", "order now", "check out",
             "add to cart", "confirm purchase", "account number", "routing number", "cash out", "free trial"])
      || !w.isDisjoint(with: ["buy", "buys", "buying", "purchase", "purchases", "purchasing", "pay", "pays", "paying",
                              "payment", "payments", "checkout", "subscribe", "subscribes", "subscribing",
                              "subscription", "subscriptions", "donate", "donates", "donating", "donation",
                              "donations", "transfer", "transfers", "transferring", "wire", "wires", "order", "orders",
                              "ordering", "amount", "card", "cards", "price", "total", "totals", "tip", "tips",
                              "tipping", "iban", "usd", "withdraw", "withdraws", "withdrawing", "withdrawal",
                              "withdrawals", "venmo", "zelle", "upgrade", "upgrades", "upgrading", "charge", "charges",
                              "charged", "billed", "billing", "renew", "renews", "renewal", "trial", "fee",
                              "fees", "refund", "balance", "wallet"])
      || text.contains(where: { "$€£¥".contains($0) }) {
      found.insert(.payment)
    }
    if !w.isDisjoint(with: ["send", "sends", "sending", "sent", "submit", "submits", "submitting", "submission",
                            "submissions", "post", "posts", "posting", "reply", "replies", "replying", "forward",
                            "forwards", "forwarding", "resend", "resends", "resending", "publish", "publishes",
                            "publishing", "tweet", "tweets", "tweeting"]) { found.insert(.send) }
    if !w.isDisjoint(with: ["delete", "deletes", "deleting", "deletion", "deletions", "remove", "removes",
                            "removing", "removal", "trash", "discard"]) {
      found.insert(.delete)
    }
    // Destructive scope is never unlocked by a plain delete request: an
    // account, everything, an app, a disk, a sign-out.
    let removes = !w.isDisjoint(with: ["delete", "deletes", "deleting", "deletion", "remove", "removes", "removing",
                                       "erase", "close", "closing", "deactivate", "terminate", "trash"])
    if says(["delete all", "remove all", "delete everything", "remove everything", "empty trash", "empty the trash",
             "clear all", "rm rf", "drop table", "sign out", "log out", "delete app", "remove app", "move to trash app"])
      || (removes && !w.isDisjoint(with: ["account", "accounts", "app", "apps", "application", "applications"]))
      || !w.isDisjoint(with: ["erase", "erases", "erasing", "erasure", "format", "formats", "formatting", "reset",
                              "resets", "wipe", "wipes", "wiping", "permanently", "unsubscribe", "cancel", "factory",
                              "uninstall", "uninstalls", "uninstalling", "logout", "signout"]) {
      found.insert(.other)
    }
    return found
  }

  /// A target the gate's floor calls risky. Every class of every name it
  /// goes by; its dialog's payment, credentials and destructive scope, or
  /// all the dialog's classes when the names have none. In a dialog whose
  /// text could not be read, or with no class at all: other.
  static func target(names: [String], dialog: String, inDialog: Bool) -> Set<LiveEffect> {
    var found = classes(of: names)
    let around = classes(in: dialog)
    found.formUnion(found.isEmpty ? around : around.intersection([.payment, .credentials, .other]))
    if inDialog, dialog.allSatisfy(\.isWhitespace) { found.insert(.other) }
    return found.isEmpty ? [.other] : found
  }

  /// Lines Live never runs without a person reading them: the gate could
  /// not check what they type (a tripwire), or sent no parts to class.
  static func unchecked(_ parts: [Part]?) -> Bool {
    guard let parts, !parts.isEmpty else { return true }
    return parts.contains { $0.kind == "tripwire" }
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
  /// `parts`: the gate's structured causes (missing or empty: refused).
  /// `routine`: a Return Live classed as a search or media selection.
  /// `returnTarget`: a Return's class from a fresh read of its target (send
  /// for a text input, unclear otherwise), replacing an unknown focus;
  /// `returnNames`: that target's names, refused when they name a payment
  /// or a password whatever he asked. `front` and `apps`: see `asked`.
  /// Every class in every part must be allowed; the order the refusals are
  /// checked in picks what Live says.
  static func decide(parts: [Part]?, request: String, drive: Bool, routine: Bool = false,
                     returnTarget: LiveEffect? = nil, returnNames: [String] = [], pressesReturn: Bool = false,
                     front: String? = nil, apps: [String] = []) -> Decision {
    if unchecked(parts) { return uncheckedStop }
    guard drive else { return backgroundStop }
    let field = classes(of: returnNames).intersection([.payment, .credentials])
    for effect in [LiveEffect.payment, .credentials] where field.contains(effect) {
      return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone)
    }
    if routine { return .run }
    var classed: [(effects: Set<LiveEffect>, chord: Set<String>?)] = []
    for part in parts ?? [] {
      let found = classify(part)
      if part.kind == "focus_unknown", part.rule == "typed" {
        // Text whose only press is a space: typing, once a fresh read finds
        // a text input in focus (returnTarget send); unclear otherwise.
        classed.append(returnTarget == .send ? ([], nil) : ([.unclear], nil))
      } else if let returnTarget, found.effects == [.unclear] {
        classed.append(([returnTarget], ["return"]))
      } else {
        classed.append(found)
      }
    }
    // The score speaks unless another part names the target.
    if classed.contains(where: { $0.effects != [.risk] }) { classed.removeAll { $0.effects == [.risk] } }
    // A named key ("press command W") stands for a close or quit only.
    let keyed: Set<LiveEffect> = [.send, .delete, .payment, .credentials]
    let named = classed.contains { !$0.effects.isDisjoint(with: keyed) } ? [] : namedChords(request)
    let order: [LiveEffect] = [.payment, .credentials, .other, .risk, .unclear, .quit, .close, .delete, .send]
    for effect in order {
      for (effects, chord) in classed where effects.contains(effect) {
        let ok: Bool
        switch effect {
        case .close, .quit:
          ok = asked(effect, in: request, front: front, apps: apps) || (chord.map { named.contains($0) } ?? false)
        case .delete, .send: ok = asked(effect, in: request, front: front, apps: apps)
        case .payment, .credentials, .other, .risk, .unclear: ok = false
        }
        if !ok { return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone) }
      }
    }
    return .run
  }
}
