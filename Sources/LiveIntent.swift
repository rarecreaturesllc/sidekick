import Foundation

/// What a planner line the safety gate asks about would do, when that is
/// something the owner must have asked for by name. Live shows no prompt:
/// a line with one of these effects runs only if his own request names it,
/// and payments and credentials never run (0.2.41). When in doubt, refuse
/// and say what to say.
enum LiveEffect: String, CaseIterable, Sendable {
  case close, quit, delete, send, payment, credentials
  /// A button that throws his work away: Don't Save, Discard, Replace,
  /// Revert, Overwrite, Delete Immediately. Only his own "discard", "don't
  /// save", "replace", "revert" or "overwrite" unlocks it; a delete or close
  /// request does not.
  case discard
  /// A button that does something to other people or a call: Comment, Share,
  /// Accept, Decline, Call. Only the request's own word for it unlocks it.
  case act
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
    case .discard: "I did not throw away or replace your work. Say discard it if you want that."
    case .send: "I did not send it. Say send it if you want that."
    case .act: "I did not press that button. Say what it says if you want that."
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
    .discard: ["discard", "replace", "revert", "overwrite"],
  ]
  /// What a close may name: the window or tab itself (or the app in front).
  static let windowNouns: Set<String> = ["window", "tab", "document", "doc"]
  static let windowDeterminers: Set<String> = ["the", "this", "that", "current", "active", "front", "frontmost",
                                               "open", "my"]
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
    /// The app a leading "In <App>" names ("In Spotify press command Q").
    var place: [String] = []
  }

  /// The words no negation can come from: an app he names after "In" at
  /// the start or right after a verb ("In Scratch A", "open Stop Motion
  /// Studio"), matched in any case against `apps`, and the "don't" of
  /// "don't save". Capitals alone never excuse one ("Send it, NO").
  static func exempt(_ s: [Word], apps: [String]) -> Set<Int> {
    var out = Set<Int>()
    for app in apps {
      let aw = words(app)
      guard !aw.isEmpty, aw.count < s.count else { continue }
      for start in 1...(s.count - aw.count) where s[start..<(start + aw.count)].map(\.text) == aw {
        let before = s[start - 1].text
        let lead = start == 1 || (start >= 2 && [",", "and", "then"].contains(s[start - 2].text))
        if (lead && before == "in") || isVerb(before) || pressVerbs.contains(before) || before == "open"
          || (before == "to" && start >= 2 && s[start - 2].text == "switch") {
          out.formUnion(start..<(start + aw.count))
        }
      }
    }
    // "don't save" (alone in its clause: "don't save it", never "don't save
    // or send it") and "close without saving" are commands, not negations.
    let clauseWords: Set<String> = [",", "and", "then", "but"]
    let saveObjects = objects.union(trailing).union(["changes", "change", "document", "doc", "file", "anything",
                                                           "draft", "drafts", "work", "edits", "email", "message",
                                                           "note"])
    for i in s.indices.dropLast() where ["don't", "dont"].contains(s[i].text) && s[i + 1].text == "save" {
      guard i == 0 || clauseWords.contains(s[i - 1].text) else { continue }
      let tail = s[(i + 2)...].prefix { !clauseWords.contains($0.text) }
      if tail.allSatisfy({ saveObjects.contains($0.text) }) { out.insert(i) }
    }
    for i in s.indices.dropFirst().dropLast() where s[i].text == "without" && ["saving", "save"].contains(s[i + 1].text) {
      if s[i - 1].text == "close" || (i > 1 && s[i - 2].text == "close" && objects.contains(s[i - 1].text)) {
        out.insert(i)
      }
    }
    return out
  }

  /// Taken back in this sentence or any later one.
  static func retracted(_ later: ArraySlice<[Word]>, apps: [String] = []) -> Bool {
    later.contains { sentence in
      let plain = " " + sentence.filter { $0.text != "," }.map(\.text).joined(separator: " ") + " "
      let free = exempt(sentence, apps: apps)
      return sentence.indices.contains { !free.contains($0) && negations.contains(sentence[$0].text) }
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
  static func commands(_ request: String, apps: [String] = [], keepRetracted: Bool = false) -> [Command] {
    let all = sentences(request)
    var found: [Command] = []
    for (index, sentence) in all.enumerated() {
      if !keepRetracted, retracted(all[index...], apps: apps) { continue }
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
      var placeWords: [String] = []
      for (i, word) in sentence.enumerated() {
        if place {
          if i == 0 { continue }
          if word.name { placeWords.append(word.text); continue }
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
        found.append(Command(verb: word.text, rest: rest, leads: leading, timed: waiting, place: placeWords))
        // "move it to the trash", "put that file in the trash": a delete.
        if ["move", "put", "drag", "throw"].contains(word.text) {
          var end = rest.count
          while end > 0, trailing.contains(rest[end - 1].text) { end -= 1 }
          if end > 2, ["trash", "bin"].contains(rest[end - 1].text),
            let to = rest[..<(end - 1)].lastIndex(where: { ["to", "in", "into"].contains($0.text) }), to > 0,
            rest[(to + 1)..<(end - 1)].allSatisfy({ $0.text == "the" || $0.text == "my" }) {
            found.append(Command(verb: "trash", rest: Array(rest[..<to]), leads: leading, timed: waiting,
                                 place: placeWords))
          }
        }
        // "don't save": discard, as a command.
        // A save in the same sentence keeps the work: "save it, don't save the copy".
        let saves = sentence.indices.contains { j in
          sentence[j].text == "save" && (j == 0 || !["don't", "dont"].contains(sentence[j - 1].text))
        }
        if ["don't", "dont"].contains(word.text), rest.first?.text == "save", !saves {
          found.append(Command(verb: "discard", rest: Array(rest.dropFirst()), leads: leading, timed: waiting))
        }
        // "close without saving", "close it without saving".
        if word.text == "close", !saves, let w = rest.prefix(3).firstIndex(where: { $0.text == "without" }),
          w + 1 < rest.count, ["saving", "save"].contains(rest[w + 1].text) {
          found.append(Command(verb: "discard", rest: [], leads: leading, timed: waiting))
        }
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

  /// The request is itself a send, a payment or a sign-in. Any other may
  /// press Return in a search or address field: searching harms nothing.
  static func sendsOrPays(_ request: String) -> Bool {
    pays(request) || signsIn(request) || messaged(request) != nil
      || commands(request, keepRetracted: true).contains { verbs[.send]!.contains($0.verb) }
  }

  /// A search box or an address bar, by its own names.
  static func searchField(_ names: [String]) -> Bool {
    names.contains { name in
      let w = words(name), plain = w.joined(separator: " ")
      return (w.first == "search" || w.count <= 4 && w.last == "search" || plain.hasSuffix("search field")
        || plain.hasSuffix("search box")) && classes(in: name).isEmpty
        || ["address and search bar", "smart search field", "what do you want to play", "address bar", "enter address",
            "enter website name"].contains(plain)
    }
  }

  static let kin: Set<String> = ["mom", "mum", "dad", "mama", "papa", "grandma", "grandpa", "him", "her", "them",
                                 "everyone", "everybody"]
  /// How the words of a message start: what follows a name is its content.
  static let speaks: Set<String> = ["saying", "that", "i", "i'm", "i'll", "i've", "i'd", "we", "we're", "we'll", "we've",
                                    "you", "you're", "it's", "he", "he's", "she", "she's", "they", "they're", "there's",
                                    "are", "can", "do", "how", "what", "where"]

  /// Who "message Bob saying hi", "text Mom I'm late" or "email Bob the
  /// report" sends to, in lowercase: naming the person and the message asks
  /// for the send. nil for "text Mom" alone, for a message that waits
  /// ("text Mom tomorrow"), one taken back, and one with another send after
  /// it ("message Bob saying hi, send the doc").
  static func messaged(_ request: String, apps: [String] = []) -> String? { recipients(request, apps: apps).first }

  /// Everyone he messages so, in order: "text Bob hi, then text Alice hello",
  /// "text Mom and Dad I'm late".
  static func recipients(_ request: String, apps: [String] = []) -> [String] {
    let all = sentences(request)
    let raw = request.split { ".!?;\n…".contains($0) }
    let marks: Set<String> = [",", "and", "then", "but"], sends: Set<String> = ["message", "text", "email"]
    var everyone: [String] = []
    for (index, s) in all.enumerated() {
      guard let at = s.indices.first(where: { contentVerbs.contains(s[$0].text) }), sends.contains(s[at].text) else { continue }
      var k = at - 1
      while k >= 0, leads.contains(s[k].text), !marks.contains(s[k].text) { k -= 1 }
      guard k < 0 || marks.contains(s[k].text), !waits(s[..<at].map(\.text)), !retracted([Array(s[..<at])], apps: apps),
        !retracted(all[(index + 1)...], apps: apps) else { continue }
      // Another message starts after "then" or a comma, or after "and" with
      // the same verb or when nothing before it reads as speech ("text Bob
      // I'll call and email Alice the report" is all for Bob).
      var starts = [at], ends: [Int] = []
      for i in s.indices.dropLast(2) where i > at + 2 && sends.contains(s[i].text) {
        var k = i - 1
        while k > at, leads.contains(s[k].text), !marks.contains(s[k].text) { k -= 1 }
        guard marks.contains(s[k].text), s[k].text != "but", kin.contains(s[i + 1].text) || objects.contains(s[i + 1].text)
          || s[i + 1].name && !speaks.contains(s[i + 1].text) else { continue }
        if s[k].text == "and", s[k - 1].text != ",", s[i].text != s[starts.last!].text,
          s[starts.last!..<k].contains(where: { speaks.contains($0.text) }) { continue }
        while k > at + 1, marks.contains(s[k - 1].text) { k -= 1 }
        starts.append(i)
        ends.append(k)
      }
      ends.append(s.count)
      var people: [String] = []
      for (from, end) in zip(starts, ends) {
        switch message(Array(s[(from + 1)..<end]), raw: end == s.count ? String(raw[index]) : "") {
        case .to(let who): people += who
        case .nobody: break
        case .takenBack: people = []  // with those before it
        }
      }
      everyone += people
    }
    return everyone
  }

  private enum Message { case to([String]), nobody, takenBack }

  /// One message, from the word after its verb.
  private static func message(_ rest: [Word], raw: String) -> Message {
    let marks: Set<String> = [",", "and", "then", "but"], said = rest.map(\.text)
    let colon = raw.split(separator: ":", maxSplits: 1).dropFirst()
      .contains { $0.contains(where: { $0.isLetter || $0.isNumber }) }
    func person(_ i: Int) -> Bool {
      i < rest.count && (kin.contains(said[i]) || rest[i].name && !speaks.contains(said[i]))
    }
    /// "and Dad", ", Dad and Sam" from `i`, and where it ends.
    func others(_ start: Int) -> ([String], Int) {
      var found: [String] = [], i = start
      while i < said.count, [",", "and"].contains(said[i]) {
        let last = said[i] == "and" || i + 1 < said.count && said[i + 1] == "and"
        let next = said[i] == "," && last ? i + 2 : i + 1
        guard person(next) else { break }
        found.append(said[next])
        i = next + 1
        if last { return (found, i) }
      }
      return ([], start)
    }
    guard let first = said.first, !marks.contains(first) else { return .nobody }
    var who: [String], body: [String]
    if objects.contains(first), !kin.contains(first),
      let to = said.prefix(7).firstIndex(of: "to"), person(to + 1) || said.dropFirst(to + 1).first == "my" && to + 2 < said.count {
      // "email the report to Bob", "message it to my boss"
      let at = person(to + 1) ? to + 1 : to + 2, (more, end) = others(at + 1)
      who = [said[at]] + more
      body = Array(said[..<to]) + said[end...]
    } else if first == "my" && said.count > 1 || ["the", "our"].contains(first) && said.count > 2
      && (speaks.contains(said[2]) || ["team", "group", "family"].contains(said[1])) {
      let (more, end) = others(2)
      who = [said[1]] + more
      body = Array(said[end...])
    } else if person(0) || said.count > 1 && speaks.contains(said[1]) && !objects.contains(first)
      || colon && said.count == 1 {
      let (more, end) = others(1)
      who = [first] + more
      body = Array(said[end...])
    } else { return .nobody }
    guard colon || !body.isEmpty else { return .nobody }
    if let b = body.first, marks.contains(b), !["saying", "subject"].contains(body.dropFirst().first ?? "") { return .nobody }
    let spoken = speaks.contains(body.first ?? "")
    // A time in the message's own words is content; one that may be when
    // to send it is not.
    if !spoken, waits(body) { return .takenBack }
    let clause = body.firstIndex(where: marks.contains) ?? body.count
    let takesBack: Set<String> = ["wait", "actually", "nevermind", "cancel", "nah", "nope", "kidding", "undo", "no"]
    let backs = body.indices.contains { i in
      guard negations.contains(body[i]) else { return false }
      guard spoken, i < clause, !takesBack.contains(body[i]) else { return true }
      return ["don't", "dont", "not"].contains(body[i])
        && ["send", "text", "message", "email", "do"].contains(i + 1 < body.count ? body[i + 1] : "")
    }
    let plain = " " + body.joined(separator: " ") + " "
    if backs || retractions.contains(where: { plain.contains(" \($0) ") }) { return .takenBack }
    let another = body.indices.contains { i in
      guard marks.contains(body[i]) else { return false }
      return body[(i + 1)...].first { !leads.contains($0) && !marks.contains($0) }.map(isVerb) == true
    }
    return another ? .takenBack : .to(who)
  }

  /// Who "share this with Bob and Alice" sends it to, in lowercase: naming
  /// them asks for the send, like `recipients`. Empty with nobody named.
  static func shared(_ request: String, apps: [String]) -> [String] {
    for command in commands(request, apps: apps) where command.verb == "share" && !command.timed {
      guard let with = command.rest.firstIndex(where: { $0.text == "with" }), with > 0 else { continue }
      guard let who = command.rest[(with + 1)...].first(where: { !["my", "the", "our"].contains($0.text) }) else { continue }
      // "with Bob and Alice": the names right after it in his words.
      for s in sentences(request) {
        guard let at = s.indices.dropLast().first(where: { s[$0].text == "with" && s[$0 + 1].text == who.text }) else { continue }
        var people = [who.text], i = at + 2
        while i < s.count, [",", "and"].contains(s[i].text) || s[i].name || kin.contains(s[i].text) {
          if ![",", "and"].contains(s[i].text) { people.append(s[i].text) }
          i += 1
        }
        return people
      }
      return [who.text]
    }
    return []
  }

  /// A field or button that names whom it writes to ("Message Anna",
  /// "Reply to #general") names nobody of `who`.
  static func writesToOther(_ names: [String], than who: [String]) -> Bool {
    let plain: Set<String> = ["message", "messages", "text", "reply", "send", "to", "write", "a", "an", "the", "your",
                              "body", "here", "field", "input", "box", "area", "compose", "composer", "content", "new",
                              "type", "editor", "email", "mail", "imessage", "sms", "rich", "now", "button", "and", "chat"]
    return names.contains { name in
      let w = words(visible(name))
      guard let first = w.first, plain.contains(first) else { return false }
      let others = w.filter { !plain.contains($0) && $0.contains(where: \.isLetter) }
      return !others.isEmpty && !others.contains(where: who.contains)
    }
  }

  /// "rename that file to X", "make a new folder called X": Return ends the
  /// name he gave.
  static func names(_ request: String, apps: [String]) -> Bool {
    commands(request, apps: apps).contains { command in
      let next = command.rest.map(\.text)
      return !command.timed && (command.verb == "rename" && !next.isEmpty
        || command.verb == "name" && objects.contains(next.first ?? "")
        || ["make", "create", "new", "add"].contains(command.verb)
          && next.contains { ["folder", "file", "document", "playlist", "album", "group"].contains($0) }
          && next.contains { ["called", "named", "titled"].contains($0) })
    }
  }

  /// A field a name goes in: never one that reads like a message, and one
  /// with no name of its own only in Finder.
  static func namingField(_ names: [String], role: String?, front: String?) -> Bool {
    let known = names.filter { !$0.allSatisfy(\.isWhitespace) }
    guard role != "textarea", role != "document" else { return false }
    if known.isEmpty { return front == "Finder" }
    return !known.contains { name in
      !Set(words(visible(name))).isDisjoint(with: ["message", "messages", "imessage", "reply", "comment", "chat",
                                                   "compose", "composer", "ask", "prompt", "post", "send", "tweet",
                                                   "email", "mail", "subject", "to", "body", "text", "write", "say"])
        || !classes(in: name).isEmpty
    }
  }

  static let browsers: Set<String> = ["Safari", "Safari Technology Preview", "Google Chrome", "Chromium", "Firefox",
                                      "Microsoft Edge", "Arc", "Brave Browser", "Opera", "Vivaldi", "Orion", "Comet",
                                      "Dia", "Finder"]
  /// A browser's own Forward button when he said "go forward": a page, not
  /// a message.
  static func movesForward(_ names: [String], request: String, front: String?) -> Bool {
    guard let front, browsers.contains(front), !names.isEmpty else { return false }
    return names.allSatisfy { name in
      let w = words(name)
      return w == ["forward"] || w == ["go", "forward"] || w == ["forward", "button"]
        || w.contains("forward") && w.contains { ["page", "history"].contains($0) } && !w.contains("message")
    } && commands(request, apps: [front]).contains { command in
      command.verb == "forward" && !command.timed && (command.leads.contains("go") || command.rest.isEmpty
        || command.rest.contains { ["page", "pages", "step"].contains($0.text) })
    }
  }

  static let actWords: Set<String> = ["comment", "share", "accept", "decline", "call", "invite", "approve", "block",
                                      "merge", "rsvp", "confirm", "allow", "authorize", "authorise", "grant", "agree",
                                      "claim", "archive", "deactivate", "leave", "unfollow", "unfriend"]
  /// What a Comment, Share, Accept, Call, Confirm or Allow button does, by its
  /// first word (the gate's ACTS), or nil.
  static func act(_ name: String) -> String? {
    var w = words(visible(name))
    if w.first == "i" { w.removeFirst() }  // "I Agree"
    guard let first = w.first else { return nil }
    if first == "hang", w.dropFirst().first == "up" { return "hang" }
    if first == "end", !Set(w.dropFirst().prefix(3)).isDisjoint(with: ["call", "meeting", "session"]) { return "end" }
    if first == "get", let what = w.dropFirst().first(where: { !["my", "your"].contains($0) }),
      ["it", "ticket", "tickets"].contains(what) { return "get" }
    if actWords.contains(first) {
      return ["history", "log", "logs", "settings"].contains(w.dropFirst().first ?? "") ? nil : first
    }
    return ["start", "place", "make", "join", "answer", "audio", "video", "voice", "facetime", "phone"].contains(first)
      && w.count > 1 && w.last == "call" ? "call" : nil
  }

  /// Sell, Trade, Bid, Top up, Request ride, Start free trial (the gate's
  /// SPENDS): money, by the button's first word.
  static func spends(_ name: String) -> Bool {
    let w = words(visible(name))
    guard let first = w.first else { return false }
    if ["sell", "trade", "invest", "pledge", "redeem", "bid", "stake", "topup", "hire", "enroll", "enrol", "contribute",
        "1click", "oneclick"].contains(first) { return true }
    let next = w.dropFirst().first { !["a", "an"].contains($0) } ?? ""
    if first == "top" && next == "up" || first == "place" && next == "bet"
      || ["1", "one"].contains(first) && next == "click" || first == "make" && next == "offer"
      || first == "back" && w.count > 2 && ["this", "the"].contains(w[1]) && w[2] == "project"
      || first == "become" && w.count > 2 && w[1] != next { return true }
    if first == "request" { return next.hasPrefix("uber") || ["ride", "lyft", "trip", "car", "money", "payment"].contains(next) }
    if ["start", "try", "begin", "activate", "get"].contains(first), w.dropFirst().prefix(5).contains("trial") { return true }
    // "Join Prime", "Get Premium now": never "Open Pro settings".
    guard ["start", "try", "get", "go", "join", "unlock"].contains(first),
      let tier = w.indices.dropFirst().prefix(2).first(where: { ["prime", "premium", "pro", "plus", "gold"].contains(w[$0]) })
    else { return false }
    return tier + 1 == w.count || ["now", "free", "today", "for"].contains(w[tier + 1])
  }

  /// His request says it: "share this with Bob", "call Mom", "click accept".
  static func asked(act: String, in request: String, apps: [String]) -> Bool {
    let also: [String: Set<String>] = ["call": ["phone", "ring", "dial", "facetime"], "accept": ["answer"],
                                       "decline": ["reject"], "hang": ["end"], "end": ["hang"], "authorize": ["authorise"], "authorise": ["authorize"]]
    return commands(request, apps: apps).contains { command in
      let next = command.rest.map(\.text)
      if command.timed { return false }
      if act == "call", ["start", "place", "make", "join", "answer"].contains(command.verb), next.contains("call") {
        return true
      }
      if act == "comment", ["add", "leave", "post", "make"].contains(command.verb), next.contains("comment") { return true }
      // "call it Groceries" names something.
      if act == "call", command.verb == "call", ["it", "this", "that"].contains(next.first ?? "") { return false }
      if act == "get", command.verb == "get", next.first != "it" { return false }
      return command.verb == act || also[act]?.contains(command.verb) == true
        || pressVerbs.contains(command.verb) && next.prefix(4).contains(act)
    }
  }

  /// Close Tab, Close Other Windows, Quit Safari: what the button closes
  /// (the gate's CLOSES), whether more than one, and the app a quit names.
  static func closes(_ name: String) -> (effect: LiveEffect, many: Bool, app: String?)? {
    let w = words(visible(name))
    guard let first = w.first else { return nil }
    if first == "quit" || first == "exit" && !["full", "picture", "presentation", "slideshow", "focus", "edit"]
      .contains(w.dropFirst().first ?? "") {
      let app = w.dropFirst().joined(separator: " ")
      return (.quit, false, app.isEmpty ? nil : app)
    }
    guard first == "close", w.count > 1 else { return nil }
    let near = w.dropFirst().prefix(4)
    if w[1] == "all" || near.contains("tabs") || near.contains("windows") || near.contains("other") {
      return (.close, true, nil)
    }
    return w[1] == "button" || near.contains("tab") || near.contains("window") ? (.close, false, nil) : nil
  }

  /// "close all tabs", "close the other windows".
  static func closesMany(_ request: String, apps: [String]) -> Bool {
    commands(request, apps: apps).contains { command in
      command.verb == "close" && !command.timed && command.rest.contains { ["tabs", "windows"].contains($0.text) }
    }
  }

  /// "close the tab" and "press command W" mean the window he spoke in: with
  /// another app in front, only a request that names that app.
  static func meant(_ front: String?, saidIn: String?, request: String) -> Bool {
    guard let front, let saidIn, words(front) != words(saidIn) else { return true }
    let said = words(request)
    return said.indices.contains { app(named: Array(said[$0...]), in: [front]) != nil }
  }

  /// Does the owner's own request tell Sidekick to do `effect`, with a real
  /// object or none ("send it", "quit Spotify", "send")? Never one that
  /// waits for a time or a condition. `front`: the app a quit would quit;
  /// `apps`: the running apps' names, matched in any case; `saidIn`: the
  /// app in front when he said it (a bare "quit" quits that one only).
  static func asked(_ effect: LiveEffect, in request: String, front: String? = nil, apps: [String] = [],
                    saidIn: String? = nil, only: Set<String>? = nil) -> Bool {
    guard let verbs = only ?? verbs[effect] else { return false }
    let known = apps + [front].compactMap { $0 }
    for command in commands(request, apps: known) where !command.timed {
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
      if effect == .quit, bare || (next.first == "it" && next.dropFirst().allSatisfy(trailing.contains)) {
        // "quit", "quit it": the app in front when he said it, only.
        if let saidIn, let front, app(named: words(saidIn), in: [front]) == nil { continue }
        return true
      }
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
        if ["the", "this", "that"].contains(first.text), next.count > 1, appWords.contains(next[1]) {
          // "quit the app": the app in front when he said it, only.
          if let saidIn, let front, app(named: words(saidIn), in: [front]) == nil { continue }
          return true
        }
      case .close:
        // A window or a tab, "it", or the app in front: never "the popup",
        // "my eyes", or Mail with Safari in front.
        if next.prefix(3).contains(where: modes.contains) { continue }
        guard meant(front, saidIn: saidIn, request: request) else { continue }
        if ["it", "this", "that"].contains(first.text),
          next.count == 1 || windowNouns.contains(next[1]) || trailing.contains(next[1]) { return true }
        if let noun = next.drop(while: windowDeterminers.contains).first, windowNouns.contains(noun) { return true }
        if let front, app(named: next, in: [front]) != nil { return true }
      case .delete:
        if next.prefix(5).contains(where: { textUnits.contains($0) || imageObjects.contains($0) })
          || (next.contains("from") && next.contains(where: pictures.contains)) { continue }
        if objects.contains(first.text) || first.name || first.text.allSatisfy(\.isNumber) { return true }
      case .discard:
        // "replace hello with goodbye" edits text.
        if next.contains("with") || next.prefix(5).contains(where: textUnits.contains) { continue }
        return true
      case .send:
        // "send it to drafts" saves it.
        if next.contains(where: { $0 == "draft" || $0 == "drafts" }) { continue }
        if objects.contains(first.text) || first.name || first.text == "to" { return true }
        // "reply all", "reply saying thanks".
        if command.verb == "reply", ["all", "saying"].contains(first.text) { return true }
      default: break
      }
    }
    return false
  }

  /// The chords he names as keys: "press command W" is cmd+w. Only as a
  /// command to Sidekick, like `asked`.
  static func namedChords(_ request: String, front: String? = nil, apps: [String] = [],
                          saidIn: String? = nil) -> [Set<String>] {
    let modifiers = ["command": "cmd", "cmd": "cmd", "shift": "shift", "option": "option", "alt": "option",
                     "control": "control", "ctrl": "control"]
    let keys = ["delete": "delete", "backspace": "delete", "return": "return", "enter": "return", "space": "space",
                "tab": "tab", "escape": "escape", "esc": "escape"]
    var chords: [Set<String>] = []
    for command in commands(request, apps: apps + [front].compactMap { $0 })
    where ["press", "hit", "push"].contains(command.verb) && !command.timed {
      // "In Spotify press command Q": only with Spotify in front.
      if !command.place.isEmpty, let front, app(named: command.place, in: [front]) == nil { continue }
      var chord = Set<String>()
      for word in command.rest.flatMap({ $0.text.split(separator: "-").map(String.init) }).prefix(5) {
        if word == "the" || word == "key" || word == "plus" { continue }
        if let m = modifiers[word] { chord.insert(m); continue }
        if let k = keys[word] { chord.insert(k) } else if word.count == 1, word.first!.isLetter || word.first!.isNumber {
          chord.insert(word)
        }
        break
      }
      // "press command Q" with no app named: the app in front when he said it.
      if command.place.isEmpty, chord == ["cmd", "q"], let saidIn, let front,
        app(named: words(saidIn), in: [front]) == nil { continue }
      if chord == ["cmd", "w"], !meant(front, saidIn: saidIn, request: request) { continue }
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
    /// The gate's own reading of every name and the full dialog text
    /// (normalized, lookalikes folded, other languages): either side
    /// refusing is enough.
    var unreadable: Bool?
    var money: Bool?
    var credentials: Bool?
    var destructive: Bool?
    var discard: Bool?

    var flagged: Set<LiveEffect> {
      var out = Set<LiveEffect>()
      if money == true { out.insert(.payment) }
      if credentials == true { out.insert(.credentials) }
      if destructive == true || unreadable == true { out.insert(.other) }
      if discard == true { out.insert(.discard) }
      return out
    }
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
    case "multiline": return ([], nil)  // its other parts say what it presses (see decide)
    case "return_field":
      // A field for an amount or a card pays; a password field signs in; a
      // Return in a dialog's field presses its default button.
      guard let names = part.names, let dialog = part.dialog, let inDialog = part.in_dialog else {
        return ([.other], nil)
      }
      var found = fieldClasses(names).union(classes(in: dialog)).union(part.flagged)
      if inDialog, dialog.allSatisfy(\.isWhitespace) { found.insert(.other) }
      if amount(dialog) { found.insert(.payment) }
      if discardDialog(dialog) { found.insert(.discard) }
      return (found.isEmpty ? [.send] : found, ["return"])
    case "target":
      guard let names = part.names, let dialog = part.dialog, let inDialog = part.in_dialog else {
        return ([.other], nil)
      }
      var found = target(names: names, dialog: dialog, inDialog: inDialog, flagged: part.flagged)
      // A Return in a dialog's text field presses its default button.
      if inDialog, ["textfield", "textarea", "searchfield", "combobox", "field", "document"].contains(part.role ?? "") {
        if amount(dialog) { found.insert(.payment) }
        if discardDialog(dialog) { found.insert(.discard) }
      }
      return (found, nil)
    default: return ([.other], nil)  // a held key, a custom rule, anything new
    }
  }

  static func classes(of names: [String]) -> Set<LiveEffect> {
    names.reduce(into: Set<LiveEffect>()) { $0.formUnion(classes(in: $1)) }
  }

  /// A text field's classes: its names', and a PIN, CVV or security code
  /// field, or a placeholder shaped like a card number, as credentials.
  /// Only payment and credentials.
  static func fieldClasses(_ names: [String]) -> Set<LiveEffect> {
    var found = classes(of: names).intersection([.payment, .credentials])
    for name in names {
      let w = Set(words(name)), plain = " " + words(name).joined(separator: " ") + " "
      let digits = name.filter { $0.isNumber || "•*xX".contains($0) }.count
      if !w.isDisjoint(with: ["pin", "cvv", "cvc", "cvv2", "cvc2"]) || plain.contains(" security code ")
        || ["otp", "expiry", "expiration", "ssn"].contains(where: w.contains) || plain.contains(" social security ")
        || [" tax id ", " passport number ", " passport no "].contains(where: plain.contains) || plain.contains(" one time ")
        || (digits >= 12 && name.count <= 24) {
        found.insert(.credentials)
      }
    }
    return found
  }

  /// Cyrillic and Greek letters that pass for Latin ones, as the gate reads
  /// them, and its italic reading (т m, н n, п n, и u): "Раутеnt".
  static let lookalikes: [Character: Character] = [
    "а": "a", "в": "b", "е": "e", "ё": "e", "з": "3", "і": "i", "ї": "i", "ј": "j", "к": "k", "м": "m", "н": "h",
    "о": "o", "р": "p", "с": "c", "т": "t", "у": "y", "х": "x", "ѕ": "s", "ԁ": "d", "ԛ": "q", "ԝ": "w", "һ": "h",
    "ӏ": "l", "α": "a", "β": "b", "ε": "e", "η": "n", "ι": "i", "κ": "k", "ν": "v", "ο": "o", "ρ": "p", "τ": "t",
    "υ": "u", "χ": "x", "ϲ": "c", "ϳ": "j"]
  static let italic: [Character: Character] = ["т": "m", "н": "n", "п": "n", "и": "u"]

  static func fold(_ text: String, italic: Bool) -> String {
    String(text.lowercased().map { ch in (italic ? Self.italic[ch] : nil) ?? lookalikes[ch] ?? ch })
  }

  /// Every class named in `text` (one of an element's names, or a dialog's
  /// text), read as words apart (see `words`), as written and with
  /// lookalike letters folded.
  static func classes(in text: String) -> Set<LiveEffect> {
    let seen = visible(text)
    var copies: Set<String> = [text, seen, seen.folding(options: .diacriticInsensitive, locale: nil), apart(seen)]
    for copy in copies { copies.formUnion([fold(copy, italic: false), fold(copy, italic: true)]) }
    return copies.reduce(into: []) { $0.formUnion(read($1)) }
  }

  /// The text as a reader sees it, like the gate's `normalize`: fullwidth
  /// and styled letters as plain ones, invisible characters dropped.
  static func visible(_ text: String) -> String {
    let hidden: Set<UInt32> = [0x34F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x3164, 0xFFA0]
    let kept = text.precomposedStringWithCompatibilityMapping.unicodeScalars.filter {
      $0.properties.generalCategory != .format && !$0.properties.isVariationSelector && !hidden.contains($0.value)
    }
    return String(String.UnicodeScalarView(kept))
  }

  /// Letters split from digits: "Send500", "ok1".
  static func apart(_ text: String) -> String {
    var out = "", previous: Character?
    for ch in text {
      if let p = previous, (p.isLetter && ch.isNumber) || (p.isNumber && ch.isLetter) { out.append(" ") }
      out.append(ch)
      previous = ch
    }
    return out
  }

  /// Money, read wide: a currency sign, a word for money in English or a
  /// few other languages, or an ISO code next to a number.
  static func money(_ text: String) -> Bool {
    let list = words(text), w = Set(list)
    if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .currencySymbol }) { return true }
    if !w.isDisjoint(with: moneyWords)
      || ["支付", "付款", "转账", "轉帳", "汇款", "匯款", "红包", "紅包", "送金", "円", "元", "원", "송금"].contains(where: text.contains) {
      return true
    }
    if list.contains(where: { word in moneyStems.contains { word.hasPrefix($0) } }) { return true }
    for (i, word) in list.enumerated() where isoCodes.contains(word) {
      let near = [i > 0 ? list[i - 1] : "", i + 1 < list.count ? list[i + 1] : ""]
      if near.contains(where: { $0.first?.isNumber == true }) { return true }
    }
    return false
  }
  static let moneyWords: Set<String> = [
    "dollar", "dollars", "euro", "euros", "pound", "pounds", "buck", "bucks", "cent", "cents", "money", "fund",
    "funds", "cash", "debit", "debits", "debited", "credit", "credits", "credited", "invoice", "invoices", "bill",
    "bills", "billed", "billing", "fee", "fees", "price", "prices", "cost", "costs", "paid", "pay", "pays", "paying",
    "payment", "payments", "payable", "payout", "wire", "wires", "wired", "bitcoin", "btc", "eth", "wallet",
    "wallets", "paypal", "venmo", "zelle", "zahlen", "pagar", "pago", "payer", "paiement", "iban", "card", "cards",
    "renew", "renews", "renewal", "renewing", "trial", "membership", "premium", "rupee", "rupees", "yen", "peso",
    "pesos", "yuan", "rmb", "ruble", "rubles", "rouble", "roubles", "quid", "usdt", "usdc", "doge", "dogecoin",
    "ether", "coin", "coins", "token", "tokens", "dinero", "argent", "virement", "bonifico", "pagamento", "geld",
    "dinheiro", "overmaken", "betalen", "reimburse", "reimbursement", "lend", "lending", "deposit", "deposits",
    "loan", "loans"]
  static let moneyStems = ["remit", "crypto", "überweis", "zahlung", "bezahl", "paiement", "оплат", "платеж"]
  static let isoCodes: Set<String> = ["usd", "eur", "gbp", "cad", "aud", "inr", "jpy", "chf", "cny", "mxn", "brl",
                                      "rs", "kr", "sek", "nok", "dkk", "pln", "try", "tl", "sol", "krw", "rub"]

  /// The owner's request as commands, apart from the content they carry:
  /// "search for how to buy a house" searches, "search for shoes and buy
  /// them" buys. The same reading, with the same lists, as the gate's
  /// Freefall/src/freefall/safety/request.py: change both.
  enum Spoken {
    static let breaks: Set<String> = [",", "and", "but", "or", "plus", "so", "then", "while"]
    static let leads: Set<String> = ["ahead", "alright", "also", "and", "can", "could", "go", "going", "gonna",
      "help", "hey", "i", "i'd", "i'll", "just", "let", "let's", "like", "maybe", "me", "need", "now", "ok",
      "okay", "please", "right", "should", "sidekick", "so", "sure", "then", "to", "try", "us", "wanna", "want",
      "we", "we'd", "we'll", "will", "would", "yeah", "yes", "you"]
    static let looks: Set<String> = ["are", "bring", "check", "close", "compare", "copy", "count", "did",
      "display", "does", "go", "hide", "highlight", "how", "how's", "is", "launch", "minimize", "move", "navigate",
      "open", "print", "pull", "quit", "read", "resize", "screenshot", "scroll", "see", "select", "show", "status",
      "summarize", "switch", "take", "track", "translate", "view", "visit", "what", "what's", "whats", "where",
      "where's", "which", "who", "who's", "why", "zoom"]
    static let markers: Set<String> = ["about", "called", "find", "google", "named", "phrase", "regarding",
      "remind", "reminder", "reminders", "saying", "says", "search", "subject", "titled", "word", "words"]
    static let carries: Set<String> = ["ask", "comment", "dictate", "email", "listen", "look", "message",
      "messaging", "play", "say", "spell", "tell", "text", "texting", "watch"]
    static let writes: Set<String> = ["compose", "draft", "type", "write"]
    static let determiners: Set<String> = ["a", "an", "her", "his", "my", "our", "that", "the", "their", "this",
      "your"]
    static let lists: Set<String> = ["agenda", "calendar", "list", "lists", "note", "notes", "reminders", "todo",
      "todos"]
    static let colon: Set<String> = ["answer", "forward", "note", "post", "reply", "respond", "send", "tweet"]
    static let pays: Set<String> = ["argent", "bid", "bidding", "bitcoin", "btc", "buck", "bucks", "buy", "buying",
      "cash", "cents", "checkout", "crypto", "dinero", "dinheiro", "dogecoin", "dollar", "dollars", "donate",
      "donating", "donation", "donations", "ether", "euro", "euros", "funds", "geld", "invest", "investing",
      "money", "pagar", "pay", "payer", "paying", "payment", "payments", "paypal", "peso", "pesos", "pledge",
      "pledging", "purchase", "purchases", "purchasing", "quid", "redeem", "redeeming", "remit", "rent", "rmb",
      "ruble", "rubles", "rupee", "rupees", "sell", "selling", "subscribe", "subscribing", "topup", "usdc", "usdt",
      "venmo", "wire", "withdraw", "withdrawal", "withdrawing", "yen", "yuan", "zahlen", "zelle"]
    static let payVerbs: Set<String> = ["bet", "book", "charge", "deposit", "gamble", "order", "ordering",
      "preorder", "renew", "reorder", "reserve", "stake", "tip", "trade", "trading", "transfer", "upgrade",
      "wager"]
    static let thingAfter: Set<String> = ["a", "about", "alphabetical", "an", "at", "by", "chronological", "for",
      "from", "her", "his", "in", "last", "my", "new", "numerical", "of", "old", "on", "our", "random", "recent",
      "reverse", "sort", "that", "the", "their", "this", "with", "your"]
    static let thingBefore: Set<String> = ["club", "confirmation", "confirmations", "details", "form", "forms",
      "history", "level", "limit", "list", "lists", "number", "numbers", "page", "pages", "receipt", "receipts",
      "report", "reports", "settings", "status", "tracking"]
    static let strong: Set<String> = ["buy", "buying", "donate", "donating", "invest", "pay", "paying", "purchase",
      "purchasing", "redeem", "sell", "selling", "subscribe", "subscribing", "withdraw"]
    static let asks: Set<String> = ["are", "did", "does", "how", "how's", "is", "what", "what's", "whats", "when",
      "where", "where's", "which", "who", "who's", "why"]
    static let pronouns: Set<String> = ["it", "that", "them", "these", "this", "those"]
    static let places: Set<String> = ["as", "at", "beside", "for", "in", "into", "on", "when", "where"]
    static let ends: Set<String> = ["cancel", "close", "deactivate", "delete", "deleting", "destroy", "disable", "ditch",
      "end", "erase", "kill", "nuke", "purge", "remove", "reset", "rid", "scrap", "shut", "take", "terminate", "trash",
      "wipe"]
    static let accounts: Set<String> = ["account", "accounts", "profile", "profiles"]
    static let wipes: Set<String> = ["erase", "format", "nuke", "reformat", "reset", "wipe"]
    static let devices: Set<String> = ["computer", "device", "disk", "drive", "imac", "ipad", "iphone", "laptop",
      "mac", "macbook", "partition", "pc", "phone", "ssd", "stick", "usb"]
    static let counts: Set<String> = ["a", "an", "another", "more", "some"]
    static let rides: Set<String> = ["cab", "car", "lyft", "ride", "taxi", "uber"]
    static let kept: Set<String> = ["contact", "contacts", "data", "desktop", "document", "documents", "downloads",
      "email", "emails", "file", "files", "folder", "folders", "inbox", "mail", "messages", "music", "note",
      "notes", "photo", "photos", "picture", "pictures", "song", "songs", "video", "videos", "wallet"]
    static let paid: Set<String> = ["annual", "family", "gold", "monthly", "paid", "plus", "premium", "prime",
      "pro", "yearly"]
    static let ended: Set<String> = ["canceled", "cancelled", "closed", "deactivated", "deleted", "erased", "gone",
      "removed", "terminated"]
    static let clears: Set<String> = ["delete", "destroy", "erase", "nuke", "purge", "remove", "reset", "wipe"]
    static let services: Set<String> = ["discord", "facebook", "gmail", "icloud", "insta", "instagram", "linkedin",
      "netflix", "outlook", "paypal", "pinterest", "reddit", "snapchat", "spotify", "tiktok", "tumblr", "twitter",
      "venmo", "whatsapp", "x", "yahoo"]
    static let particles: Set<String> = ["all", "away", "down", "in", "of", "off", "out", "up"]
    static let trailing: Set<String> = ["again", "away", "completely", "entirely", "forever", "immediately", "now",
      "permanently", "please", "right", "today"]
    static let speakers: Set<String> = ["he", "he's", "i", "i'd", "i'll", "i'm", "i've", "if", "it", "it's", "she",
      "she's", "that", "they", "they'll", "we", "we'll", "we're", "whether"]
    static let names: Set<String> = ["best buy", "apple pay", "google pay", "samsung pay"]
    static let hard = pays.union(payVerbs).union(["delete", "remove", "erase", "sign", "log", "nuke", "wipe", "deactivate",
      "terminate"])
    static let settles: Set<String> = ["activate", "add", "begin", "cancel", "complete", "confirm", "finalize",
      "finish", "leave", "make", "place", "put", "start", "submit", "try"]
    static let settled: Set<String> = ["bet", "booking", "deposit", "membership", "offer", "order", "orders",
      "reservation", "subscription", "subscriptions", "tip", "transfer", "trial"]
    static let labels: Set<String> = ["amount", "amounts", "column", "columns", "date", "dates", "field", "fields",
      "file", "header", "label", "letter", "letters", "name", "names", "row", "rows", "sheet", "spreadsheet",
      "tab", "template", "title", "total", "totals"]
    static let files: Set<String> = ["contact", "contacts", "data", "document", "documents", "file", "files",
      "folder", "folders", "music", "note", "notes", "photo", "photos", "picture", "pictures", "song", "songs",
      "video", "videos"]
    static let sorts: Set<String> = ["alphabetically", "by", "chronologically"]
    static let movers: Set<String> = ["envia", "enviar", "envoie", "envoyer", "envía", "give", "lend", "manda",
      "pay", "reimburse", "request", "schick", "send", "senden", "transfer", "venmo", "wire", "zelle"]
    static let afterNumber: Set<String> = [",", "a", "an", "and", "away", "back", "each", "for", "from", "now",
      "please", "right", "to", "à"]
    static let moneyNext: Set<String> = ["cent", "coin", "coins", "credit", "credits", "euro", "euros", "grand",
      "k", "pound", "pounds", "token", "tokens"]
    static let iso: Set<String> = ["aud", "brl", "cad", "chf", "cny", "dkk", "eur", "gbp", "inr", "jpy", "kr",
      "krw", "mxn", "nok", "pln", "rs", "rub", "sek", "sol", "tl", "try", "usd"]
    static let numbers: Set<String> = ["billion", "eight", "eighty", "eleven", "fifty", "five", "fiver", "forty",
      "four", "grand", "hundred", "k", "million", "nine", "ninety", "one", "seven", "seventy", "six", "sixty",
      "ten", "tenner", "thirty", "thousand", "three", "twelve", "twenty", "two"]
    static let secrets: Set<String> = ["2fa", "authenticate", "credential", "credentials", "cvc", "cvv", "login",
      "logins", "otp", "passcode", "passcodes", "passphrase", "password", "passwords", "pin", "signin", "ssn"]
    static let gets: Set<String> = ["call", "fetch", "get", "grab", "hail", "pick", "request", "score", "snag",
      "summon"]
    static let bought: Set<String> = ["airpods", "beer", "breakfast", "burger", "burgers", "cab", "charger",
      "coffee", "console", "dinner", "dress", "drinks", "flight", "flights", "flowers", "food", "fries", "game",
      "games", "gift", "gifts", "groceries", "headphones", "hotel", "ipad", "iphone", "jacket", "jeans", "laptop",
      "latte", "lunch", "lyft", "macbook", "meal", "membership", "pizza", "pizzas", "playstation", "reservation",
      "ride", "room", "rooms", "salad", "sandwich", "sandwiches", "seat", "seats", "shirt", "shirts", "shoe",
      "shoes", "sneakers", "socks", "subscription", "sushi", "table", "taco", "tacos", "takeout", "taxi", "ticket",
      "tickets", "toy", "toys", "uber", "wine", "xbox"]
    static let notSold: Set<String> = ["access", "address", "answer", "answers", "app", "apps", "article", "back",
      "better", "bigger", "break", "call", "callback", "clipboard", "closer", "color", "colors", "confirmation",
      "confirmations", "connection", "contact", "contacts", "copies", "copy", "data", "definition", "desktop",
      "details", "directions", "document", "documents", "done", "down", "downloads", "email", "emails", "feel",
      "file", "files", "first", "folder", "folders", "going", "help", "hint", "hold", "hours", "idea", "ideas",
      "inbox", "info", "information", "joke", "last", "link", "links", "list", "lists", "logged", "look", "mail",
      "meeting", "menu", "menus", "message", "messages", "minute", "moment", "music", "news", "next", "note",
      "notes", "number", "of", "one", "open", "option", "options", "organized", "out", "overview", "page",
      "permission", "photo", "photos", "picture", "pictures", "playing", "poem", "price", "prices", "quote",
      "ready", "receipt", "receipts", "recipe", "recipes", "reminder", "rest", "result", "results", "review",
      "reviews", "rid", "running", "schedule", "screen", "screenshot", "screenshots", "second", "sense", "signal",
      "site", "size", "smaller", "song", "songs", "started", "status", "story", "summary", "tab", "tabs",
      "temperature", "time", "timer", "times", "total", "translation", "unstuck", "up", "update", "updates",
      "version", "video", "videos", "wallet", "weather", "website", "window", "windows", "word", "words",
      "working"]
    static let stops: Set<String> = ["about", "at", "by", "for", "from", "in", "into", "near", "on", "to", "under",
      "with"]
    static let secretPairs: Set<String> = [
      "api key", "api keys", "apple account", "apple id", "card number", "credit card", "debit card", "face id", "private key", "secret key", "security code", "social security",
      "touch id", "verification code"]
    static let resumes = pays.union(payVerbs).union(settles).union([
      "forward", "post", "publish", "reply", "resend", "send", "submit", "tweet",
      "click", "close", "delete", "discard", "enter", "erase", "hit", "log", "press", "push", "quit", "remove", "sign", "tap", "trash", "use"])

    static func tokens(_ sentence: String) -> [String] {
      var out: [String] = [], word = ""
      let chars = Array(sentence)
      func flush() { if !word.isEmpty { out.append(word); word = "" } }
      for (i, ch) in chars.enumerated() {
        if ch.isLetter || ch.isNumber { word.append(ch); continue }
        if ch == "'", !word.isEmpty, i + 1 < chars.count, chars[i + 1].isLetter || chars[i + 1].isNumber {
          word.append(ch)
          continue
        }
        flush()
        if ch == ":" || ch.unicodeScalars.contains(where: { $0.properties.generalCategory == .currencySymbol }) {
          out.append(String(ch))
        } else if ch == "&" {
          out.append("and")
        } else if ",()—–".contains(ch) {
          out.append(",")
        }
      }
      flush()
      return out
    }

    static func isCommand(_ w: [String], _ i: Int) -> Bool {
      i < w.count && (resumes.contains(w[i]) || (w[i] == "check" && i + 1 < w.count && w[i + 1] == "out"))
    }

    /// A paying, signing in or deleting verb between `i` and the next break,
    /// whatever comes before it ("quickly buy it"), but a determiner.
    static func hidden(_ w: [String], _ i: Int) -> Bool {
      for k in i..<max(i, w.count) {
        if breaks.contains(w[k]) || w[k] == ":" || k > i && markers.contains(w[k]) { return false }
        if hard.contains(w[k]) || w[k] == "check" && k + 1 < w.count && w[k + 1] == "out",
          k == i || !determiners.contains(w[k - 1]) { return true }
      }
      return false
    }

    static func tail(_ w: [String], _ i: Int) -> [String] {
      i < w.count ? Array(w[i...].prefix { !breaks.contains($0) && $0 != ":" }) : []
    }

    /// "the annual plan", at the end.
    static func paidPlan(_ w: [String]) -> Bool { w.count > 1 && w.last == "plan" && paid.contains(w[w.count - 2]) }

    static func secret(_ c: [String]) -> Bool {
      c.contains(where: secrets.contains) || zip(c, c.dropFirst()).contains { secretPairs.contains("\($0) \($1)") }
    }

    static func skipLeads(_ w: [String], _ start: Int) -> Int {
      var i = start
      while i < w.count, leads.contains(w[i]) || breaks.contains(w[i]) || w[i] == ":" {
        if w[i] == "go", i + 1 < w.count, w[i + 1] == "to" { break }
        i += 1
      }
      // "why don't you buy it", "how about ordering".
      if i + 1 < w.count, ["why", "how", "what"].contains(w[i]), ["don't", "dont", "about", "not", "if"].contains(w[i + 1]) {
        return skipLeads(w, i + 2)
      }
      return i
    }

    /// "check out", "check out my cart": never "check out this video".
    static func checksOut(_ w: [String], _ i: Int) -> Bool {
      guard i + 1 < w.count, w[i] == "check", w[i + 1] == "out" else { return false }
      let rest = w[(i + 2)...]
      guard let next = rest.first else { return true }
      return breaks.contains(next) || ["now", "please", "with", "for", "as", "at", "on"].contains(next)
        || rest.prefix(4).contains { ["cart", "bag", "basket", "order", "items"].contains($0) }
    }

    /// One command from `i`: the words that command something, and where
    /// the next one may start.
    static func clause(_ w: [String], _ i: Int) -> ([String], Int) {
      let verb = w[i], next = i + 1 < w.count ? w[i + 1] : nil
      var kept = [verb], j = i + 1
      var looking = looks.contains(verb) && !checksOut(w, i)
        || verb == "when" && ["do", "does", "did", "is", "are", "was", "will"].contains(next ?? "")
      var carrying = carries.contains(verb) || markers.contains(verb)
      var writing = writes.contains(verb)
      let after = tail(w, j)
      if ["close", "take"].contains(verb), after.contains(where: accounts.contains),
        !after.contains(where: { ["tab", "window", "page", "app", "menu"].contains($0) }) {
        looking = false  // "close my account"
      }
      if ["switch", "move"].contains(verb), paidPlan(after) { looking = false }
      var seeking = looking || ["search", "google", "find", "look"].contains(verb)
      if writing { carrying = !determiners.contains(next ?? "") }
      if ["add", "put"].contains(verb), w[j...].contains(where: lists.contains) { carrying = true }
      var spoken = ["text", "message", "email", "tell", "say", "ask"].contains(verb)
      while j < w.count {
        let word = w[j]
        if breaks.contains(word) || word == ":" {
          let n = skipLeads(w, j + 1)
          let k = word == "," && j + 1 < w.count && ["and", "but", "so"].contains(w[j + 1]) ? j + 2 : j + 1
          if spoken, word != ":", k + 1 < w.count, speakers.contains(w[k]),
            !["want", "need", "would", "like"].contains(w[k + 1]) {
            j += 1
            continue
          }
          if word == ":", writing || carrying || colon.contains(verb) {
            carrying = true
            looking = false
          } else if n < w.count, isCommand(w, n) || hidden(w, n) || !carrying && (word == ":" || looking || looks.contains(w[n])
            || carries.contains(w[n]) || markers.contains(w[n]) || writes.contains(w[n])) {
            return (kept, n)
          } else if !carrying, !looking {
            kept.append(",")
          }
        } else if !carrying, markers.contains(word) && !(word == "google"
          && (determiners.contains(w[j - 1]) || j + 1 < w.count && accounts.contains(w[j + 1]))) || (["note", "event", "alarm", "timer", "list"].contains(word)
          && j + 1 < w.count && ["to", "for", "that"].contains(w[j + 1])) {
          carrying = true
          seeking = ["search", "google", "find"].contains(word)
          spoken = spoken || ["saying", "says"].contains(word)
          writing = false
          if !markers.contains(word) { kept.append(word) }
        } else if seeking, hard.contains(word), j + 1 < w.count, pronouns.contains(w[j + 1]) {
          return (kept, j)
        } else if carrying, writing, places.contains(word), secret(tail(w, j + 1)) {
          kept += tail(w, j + 1)
        } else if looking {
          if strong.contains(word), !asks.contains(verb), !determiners.contains(w[j - 1]),
            !names.contains("\(w[j - 1]) \(word)"), !w[i..<j].contains(where: asks.contains) {
            return (kept, j)  // "open Amazon buy socks"
          }
          // "go to Amazon to buy socks", never "show me how to buy".
          if word == "to", isCommand(w, j + 1) || !asks.contains(verb)
            && !["me", "us", "back", "over", "go", verb].contains(w[j - 1]) && hidden(w, j + 1),
            !["how", "where", "way", "ways", "place", "places", "what", "when"].contains(w[j - 1]),
            j + 1 < w.count && pays.contains(w[j + 1]) || !["me", "us", "back", "over", "go", verb].contains(w[j - 1]) {
            return (kept, j + 1)
          }
          if word == "checkout" || (word == "check" && j + 1 < w.count && w[j + 1] == "out") { kept.append("checkout") }
        } else if !carrying {
          kept.append(word)
        }
        j += 1
      }
      return (kept, j)
    }

    /// `text` with each quoted name left out, but for the button he says to
    /// press ("click “Buy now”").
    static func unquoted(_ text: String) -> String {
      let presses = #"\b(?:click|tap|press|hit|push|choose|select)(?:\s+\w+){0,3}\s*$"#
      let opening: Set<Character> = ["\"", "“"], closing: Set<Character> = ["\"", "”"]
      let chars = Array(text)
      var out = "", i = 0
      while i < chars.count {
        if opening.contains(chars[i]), i == 0 || chars[i - 1].isWhitespace,
          let end = ((i + 1)..<chars.count).first(where: { opening.contains(chars[$0]) || closing.contains(chars[$0]) }),
          closing.contains(chars[end]),
          end + 1 == chars.count || chars[end + 1].isWhitespace || ",.;:!?".contains(chars[end + 1]) {
          let inside = String(chars[(i + 1)..<end])
          if i == 0, end + 1 == chars.count { return inside }
          let press = String(chars[..<i]).range(of: presses, options: [.regularExpression, .caseInsensitive])
          out += press != nil ? inside : " quoted "
          i = end + 1
          continue
        }
        out.append(chars[i])
        i += 1
      }
      return out
    }

    static func clauses(_ request: String) -> [[String]] {
      let plain = request.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: "’", with: "'")
        .replacingOccurrences(of: "‘", with: "'").trimmingCharacters(in: .whitespacesAndNewlines)
      var out: [[String]] = []
      for sentence in unquoted(plain).lowercased().split(whereSeparator: { ".!?;\n…".contains($0) }) {
        let w = tokens(String(sentence))
        var i = skipLeads(w, 0)
        while i < w.count {
          let (kept, next) = clause(w, i)
          out.append(kept)
          i = next
        }
      }
      return out
    }

    /// What stands from `start` as an object: "my old email account" in "my
    /// old email account on Yahoo now".
    static func object(_ c: [String], _ start: Int) -> [String] {
      var out = Array(c.dropFirst(start).drop(while: particles.contains).prefix {
        !stops.contains($0) && ![",", "of", "as", "when", "if", "because"].contains($0)
      })
      while let last = out.last, trailing.contains(last) { out.removeLast() }
      return out
    }

    static func number(_ word: String) -> Bool { word.first?.isNumber == true || numbers.contains(word) }

    /// A number as the thing sent: "send Bob 500", "send the 500 to Bob",
    /// "send Bob five hundred". Not "send the 3 photos", "send it to 5
    /// people" or "send it at 5pm".
    static func movesNumber(_ c: [String]) -> Bool {
      for (i, word) in c.enumerated() where movers.contains(word) {
        let end = min(c.count, i + 6)
        var j = i + 1
        while j < end, !number(c[j]) { j += 1 }
        guard j < end, !["at", "in", "on", "by", "until", "before", "after", "till"].contains(c[j - 1]) else { continue }
        while j + 1 < c.count, number(c[j + 1]) { j += 1 }
        guard j + 1 < c.count else { return true }
        if afterNumber.contains(c[j + 1]) || moneyNext.contains(c[j + 1]) { return true }
      }
      return false
    }
  }

  /// His command buys, pays, orders, books or moves money: "Send Bob 500
  /// dollars", "order a pizza".
  static func pays(_ request: String) -> Bool {
    if ["支付", "付款", "转账"].contains(where: request.contains) { return true }
    return Spoken.clauses(request).contains { c in
      if c.contains(where: { word in
        Spoken.pays.contains(word) || ["überweis", "bezahl", "оплат"].contains(where: word.hasPrefix)
          || word.unicodeScalars.first?.properties.generalCategory == .currencySymbol
      }) { return true }
      for (i, word) in c.enumerated() {
        let next = i + 1 < c.count ? c[i + 1] : ""
        if word == "check" && next == "out" || word == "top" && next == "up" { return true }
        if Spoken.iso.contains(word), next.first?.isNumber == true || (i > 0 && c[i - 1].first?.isNumber == true) {
          return true
        }
        if Spoken.payVerbs.contains(word), i == 0 || !Spoken.thingAfter.contains(c[i - 1]),
          !Spoken.thingBefore.contains(next) {
          let rest = c[(i + 1)...]
          if !(word == "transfer" && rest.contains(where: Spoken.files.contains)
            || ["order", "ordering"].contains(word) && rest.contains(where: Spoken.sorts.contains)) { return true }
        }
      }
      for (i, word) in c.enumerated() where Spoken.settles.contains(word) {
        let thing = Spoken.object(c, i + 1)
        guard let last = thing.last, !Spoken.thingBefore.contains(last), !Spoken.notSold.contains(last),
          !Spoken.labels.contains(last) else { continue }
        if thing.contains(where: Spoken.settled.contains) || thing.contains("plan")
          && (["cancel", "activate"].contains(word) || thing.contains(where: Spoken.paid.contains)) { return true }
      }
      return Spoken.movesNumber(c) || ["switch", "move", "change"].contains(c[0]) && Spoken.paidPlan(c)
    }
  }

  /// "get me a pizza", "grab two tickets": what commits is a payment, while
  /// searching and browsing run. Never "get me the weather".
  static func acquires(_ request: String) -> Bool {
    Spoken.clauses(request).contains { c in
      var thing = Spoken.object(c, 1)
      if ["call", "hail", "summon"].contains(c[0]) {
        return Spoken.rides.contains(thing.last ?? "")
          || c.count > 2 && ["me", "us"].contains(c[1]) && Spoken.counts.contains(c[2])
      }
      guard Spoken.gets.contains(c[0]), let end = thing.last, !Spoken.notSold.contains(end) else { return false }
      let mine = ["me", "us"].contains(thing[0])
      if mine { thing.removeFirst() }
      if thing.contains(where: Spoken.bought.contains) {
        // "get the tickets from my email": he has them.
        return !(Spoken.determiners.subtracting(Spoken.counts).contains(thing[0]) && c.contains(where: Spoken.kept.contains))
      }
      if thing.contains(where: Spoken.notSold.contains)
        || c.indices.contains(where: { c[$0] == "on" && c[($0 + 1)...].prefix(2).contains("screen") }) { return false }
      // "pick a color" chooses.
      guard let first = thing.first, let last = thing.last, c[0] != "pick", !Spoken.pronouns.contains(last) else { return false }
      return Spoken.counts.contains(first) || Spoken.number(first) || mine && !Spoken.determiners.contains(first)
    }
  }

  /// His command ends an account or wipes a device: never done.
  static func endsAccount(_ request: String) -> Bool {
    Spoken.clauses(request).contains { c in
      c.indices.contains { i in
        if Spoken.accounts.contains(c[i]), c[(i + 1)...].prefix(2).contains(where: Spoken.ended.contains) { return true }
        let ends = Spoken.ends.contains(c[i]), wipes = Spoken.wipes.contains(c[i])
        let device = c.contains(where: Spoken.devices.contains)
        guard ends || wipes else { return false }
        // The account is the verb's object, never "disable notifications for
        // this account"; "delete my photos and my account" has two.
        let starts = [i + 1] + c.indices.filter {
          $0 > i && $0 + 1 < c.count && c[$0] == "," && (Spoken.determiners.contains(c[$0 + 1]) || $0 + 2 == c.count)
        }.map { $0 + 1 }
        return starts.contains { start in
          let thing = Spoken.object(c, start), last = thing.last ?? ""
          return ends && (Spoken.accounts.contains(last)
            || Spoken.services.contains(last) && [["my"], ["my", "whole"]].contains(Array(thing.dropLast())))
            || wipes && Spoken.devices.contains(last)
            || Spoken.clears.contains(c[i]) && (thing == ["everything"] && (c.last == last || device)
              || device && ["data", "content", "contents", "settings"].contains(last))
        }
      }
    }
  }

  /// A card number in `text`: 13 to 19 digits, in one run or in groups a few
  /// marks apart, whose check digit is right; or a Social Security number,
  /// 123-45-6789. Live types none, whoever asks.
  static func cardNumber(_ text: String) -> Bool {
    if visible(text).range(of: #"(?<![0-9-])[0-9]{3}[-\u2010-\u2015 ][0-9]{2}[-\u2010-\u2015 ][0-9]{4}(?![0-9-])"#,
                           options: .regularExpression) != nil { return true }
    var groups: [(digits: [Int], gap: Int, letters: Bool)] = [], digits: [Int] = [], gap = 0, letters = false
    for ch in visible(text) {
      if let d = ch.wholeNumberValue, (0...9).contains(d) {
        if digits.isEmpty { groups.append(([], gap, letters)) }
        digits.append(d)
        groups[groups.count - 1].digits = digits
        gap = 0
        letters = false
      } else {
        digits = []
        gap += 1
        letters = letters || ch.isLetter
      }
    }
    for i in groups.indices {
      var all: [Int] = []
      for k in i..<groups.count {
        if k > i, groups[k].gap > 3 || groups[k].letters { break }
        all += groups[k].digits
        if all.count > 19 { break }
        guard all.count >= 13, (2...6).contains(all[0]) else { continue }
        let sum = all.reversed().enumerated().reduce(0) { $0 + ($1.offset % 2 == 0 ? $1.element : $1.element * 2 - ($1.element > 4 ? 9 : 0)) }
        if sum % 10 == 0 { return true }
      }
    }
    return false
  }

  /// His command signs in, or handles a password, a code or a card.
  static func signsIn(_ request: String) -> Bool {
    Spoken.clauses(request).contains { c in
      Spoken.secret(c)
        || c.indices.contains { i in
          ["sign", "signing", "log", "logging"].contains(c[i])
            && c[(i + 1)...].prefix(2).contains { ["in", "into", "up"].contains($0) }
        }
    }
  }

  private static func read(_ text: String) -> Set<LiveEffect> {
    let list = words(text), w = Set(list), plain = " " + list.joined(separator: " ") + " "
    func says(_ phrases: [String]) -> Bool { phrases.contains { plain.contains(" \($0) ") } }
    var found = Set<LiveEffect>()
    if says(["secure text field", "password", "passcode", "passphrase", "credential", "credentials", "sign in",
             "log in", "one time code", "one time password", "verification code", "touch id",
             "face id", "apple id", "apple account", "credit card", "card number", "api key", "secret key", "private key", "security code"])
      || !w.isDisjoint(with: ["login", "logins", "signin", "otp", "2fa", "touchid", "faceid", "cvv", "cvc", "securetextfield", "passwords", "passcodes",
                              "passphrases"]) {
      found.insert(.credentials)
    }
    if says(["place order", "place an order", "place the order", "place your order", "order now", "check out",
             "add to cart", "confirm purchase", "account number", "routing number", "cash out", "free trial",
             "place bid", "place a bid", "place your bid", "place the bid", "place my bid"])
      || !w.isDisjoint(with: ["buy", "buys", "buying", "purchase", "purchases", "purchasing", "pay", "pays", "paying",
                              "payment", "payments", "checkout", "subscribe", "subscribes", "subscribing",
                              "subscription", "subscriptions", "donate", "donates", "donating", "donation",
                              "donations", "transfer", "transfers", "transferring", "wire", "wires", "order", "orders",
                              "ordering", "amount", "card", "cards", "price", "total", "totals", "tip", "tips",
                              "tipping", "iban", "usd", "withdraw", "withdraws", "withdrawing", "withdrawal",
                              "withdrawals", "venmo", "zelle", "upgrade", "upgrades", "upgrading", "charge", "charges",
                              "charged", "billed", "billing", "renew", "renews", "renewal", "trial", "fee",
                              "fees", "refund", "refunds", "refunded", "balance", "wallet", "amounts", "trials", "transferred",
                              "purchased", "subscribed", "subscriber", "donated", "donor", "memberships"])
      || says(["your plan", "this plan", "the plan"])
      || money(text) {
      found.insert(.payment)
    }
    if !w.isDisjoint(with: ["send", "sends", "sending", "sent", "submit", "submits", "submitting", "submission",
                            "submissions", "post", "posts", "posting", "reply", "replies", "replying", "forward",
                            "forwards", "forwarding", "resend", "resends", "resending", "publish", "publishes",
                            "publishing", "tweet", "tweets", "tweeting"]) { found.insert(.send) }
    if !w.isDisjoint(with: ["delete", "deletes", "deleting", "deletion", "deletions", "remove", "removes",
                            "removing", "removal", "trash"]) || says(["to bin", "to the bin", "recycle bin"]) {
      found.insert(.delete)
    }
    if says(["don't save", "dont save", "discard changes", "delete immediately"])
      || !w.isDisjoint(with: ["discard", "discards", "replace", "replaces", "revert", "reverts", "overwrite",
                              "overwrites", "verwerfen", "descartar", "remplacer", "ersetzen", "reemplazar"]) {
      found.insert(.discard)
    }
    // Destructive scope is never unlocked by a plain delete request: an
    // account, everything, an app, a disk, a sign-out.
    let removes = !w.isDisjoint(with: ["delete", "deletes", "deleting", "deletion", "remove", "removes", "removing",
                                       "erase", "close", "closing", "deactivate", "terminate", "trash"])
    if says(["delete all", "remove all", "delete everything", "remove everything", "empty trash", "empty the trash",
             "clear all", "rm rf", "drop table", "sign out", "log out", "delete app", "remove app", "move to trash app",
             "shut down", "force quit", "clear history", "leave group"])
      || (removes && !w.isDisjoint(with: ["account", "accounts", "app", "apps", "application", "applications"]))
      || !w.isDisjoint(with: ["erase", "erases", "erasing", "erasure", "format", "formats", "formatting", "reset",
                              "resets", "wipe", "wipes", "wiping", "permanently", "unsubscribe", "cancel", "factory",
                              "uninstall", "uninstalls", "uninstalling", "logout", "signout", "shutdown", "restart",
                              "unsend"]) {
      found.insert(.other)
    }
    return found
  }

  /// A target the gate's floor calls risky. Every class of every name it
  /// goes by; its dialog's payment, credentials and destructive scope, or
  /// all the dialog's classes when the names have none. In a dialog whose
  /// text could not be read, or with no class at all: other.
  static func target(names: [String], dialog: String, inDialog: Bool,
                     flagged: Set<LiveEffect> = []) -> Set<LiveEffect> {
    var found = classes(of: names)
    let around = classes(in: dialog)
    let acts = names.compactMap { act($0) }
    // Confirm does what its dialog says: "Delete the photo?" is a delete.
    let says = acts.allSatisfy { $0 == "confirm" || $0 == "leave" }
      && (!around.isEmpty || discardDialog(dialog) || closes(dialog) != nil)
    if !acts.isEmpty, !says { found.insert(.act) }
    if names.contains(where: spends) { found.insert(.payment) }
    if says, !acts.isEmpty, let effect = closes(dialog)?.effect { found.insert(effect) }
    for name in names { if let effect = closes(name)?.effect { found.insert(effect) } }
    found.formUnion(found.isEmpty ? around : around.intersection([.payment, .credentials, .other]))
    if inDialog, dialog.allSatisfy(\.isWhitespace) { found.insert(.other) }
    // Any number under or on a send or confirm button is money; text in a
    // script the lists cannot read is unreadable; "unsaved changes" text
    // makes every button but Save or one that backs out a discard.
    let shown = names.filter { !identifierLike($0) }
    // An id counts as a send or confirm name ("send-btn-1"), its digits do not.
    if names.contains(where: { !Set(words(apart(visible($0)))).isDisjoint(with: sendsOrConfirms) }),
      (shown + [dialog]).contains(where: amount) || names.contains(where: gift) { found.insert(.payment) }
    if (shown + [dialog]).contains(where: foreignScript) { found.insert(.other) }
    if discardDialog(dialog), !names.isEmpty, !shown.contains(where: { keepsWork($0, dialog: dialog) }) {
      found.insert(.discard)
    }
    found.formUnion(flagged)
    return found.isEmpty ? [.other] : found
  }

  static let sendsOrConfirms: Set<String> = [
    "send", "submit", "confirm", "ok", "okay", "yes", "continue", "pay", "transfer", "approve", "accept", "done",
    "next", "proceed", "agree", "start", "deposit", "lend", "reimburse", "request", "give", "split", "swap",
    "convert", "exchange", "withdraw", "buy", "purchase", "place", "claim", "redeem", "enviar", "envoyer", "senden",
    "inviare", "verstuur", "отправить", "перевести"]
  static let numberWords: Set<String> = [
    "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "twenty",
    "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion",
    "grand", "k", "fiver", "tenner"]

  /// A digit or a number word.
  static func numeric(_ text: String) -> Bool {
    text.contains(where: \.isNumber) || !Set(words(text)).isDisjoint(with: numberWords)
  }

  /// Bought to be sent: "Send Gift", "Send Stars".
  static func gift(_ text: String) -> Bool {
    !Set(words(visible(text))).isDisjoint(with: ["gift", "gifts", "gifting", "stars", "gems", "diamonds", "robux",
                                                 "vbucks"])
  }

  /// Money when Return or a send or confirm button sends it.
  static func amount(_ text: String) -> Bool { numeric(text) || gift(text) }

  /// An element id rather than a shown name: no spaces, and digits with
  /// letters or a separator ("button-2", "_NS:123", "send1").
  static func identifierLike(_ name: String) -> Bool {
    !name.contains(" ") && name.contains(where: \.isNumber)
      && (name.contains(where: \.isLetter) || name.contains(where: { "-_:.".contains($0) }))
  }

  /// A letter outside Latin script (Cyrillic, Greek, CJK, Hangul, Arabic...).
  static func foreignScript(_ text: String) -> Bool {
    text.unicodeScalars.contains { s in
      guard s.properties.isAlphabetic else { return false }
      let v = s.value
      return !((0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0xAA...0x24F).contains(v)
               || (0x1E00...0x1EFF).contains(v) || (0xFF21...0xFF5A).contains(v))
    }
  }

  static func discardDialog(_ text: String) -> Bool {
    let plain = " " + words(text).joined(separator: " ") + " "
    let phrases = ["may not be saved", "might not be saved", "changes not saved", "change not saved",
                   "changes were not saved", "lose your", "lose the", "lose these", "lose this", "lose unsaved",
                   "lose any", "lose all", "lose some", "lose my", "lose changes", "lose work", "lose edits",
                   "losing your", "losing the", "discard", "discards", "discarded", "discarding", "revert to",
                   "reverts to", "reverted to", "throw away", "thrown away", "will be lost", "be lost", "will not be saved", "won't be saved", "would not be saved",
                   "are not saved", "aren't saved", "haven't been saved", "have not been saved", "has not been saved",
                   "hasn't been saved", "unsaved", "without saving", "don't save", "dont save", "want to save",
                   "save the changes", "save your changes", "save changes", "non salvare", "não salvar",
                   "não guardar", "niet bewaren", "nicht sichern", "nicht speichern", "ne pas enregistrer",
                   "no guardar", "не сохранять"]
    return phrases.contains { plain.contains(" \($0) ") } || ["保存しない", "不存储", "不保存"].contains(where: text.contains)
  }

  /// "No" keeps the work under "Discard changes?", never under "Save
  /// changes?". Close is unsure: it may close the document.
  static func keepsWork(_ name: String, dialog: String) -> Bool {
    let w = words(name).joined(separator: " ")
    let asks = " " + words(dialog).joined(separator: " ") + " "
    if w == "no" || w == "nope" {
      return ![" to save ", " save changes ", " save the ", " save your ", " save these ", " save it ", " save them ",
               " save this ", " save before "].contains(where: asks.contains)
    }
    return ["save", "save as", "save all", "guardar", "enregistrer", "sichern", "speichern", "salva", "salvar",
            "bewaren", "保存", "сохранить", "cancel", "not now", "later", "back", "dismiss", "stop", "skip", "delete", "remove", "move to trash",
            "move to the trash", "move to bin", "move to the bin",
            "never mind", "cancelar", "annuler", "abbrechen", "annulla", "annuleren", "отмена", "取消", "キャンセル",
            "취소"].contains(w) || w.hasPrefix("keep") || w.hasPrefix("stay")
  }

  /// The words that unlock a discard-class button, by what it does: Replace
  /// and Overwrite by replace or overwrite, Revert by revert, any other
  /// (Don't Save, Discard, Close Without Saving...) by discard, "don't
  /// save" or "close without saving". An OK, Yes or Continue does what its
  /// dialog says.
  static func discardVerbs(_ names: [String], dialog: String = "") -> Set<String> {
    for text in [names.joined(separator: " "), dialog] {
      let w = Set(words(visible(text)))
      if !w.isDisjoint(with: ["replace", "replaces", "replaced", "replacing", "overwrite", "overwrites", "overwritten",
                              "overwriting", "remplacer", "ersetzen", "reemplazar", "überschreiben"]) {
        return ["replace", "overwrite"]
      }
      if !w.isDisjoint(with: ["revert", "reverts", "reverted", "reverting"]) { return ["revert"] }
      if !w.isDisjoint(with: ["discard", "save", "saving"]) { break }
    }
    return ["discard"]
  }

  /// Lines Live never runs without a person reading them: the gate could
  /// not check what they type (a tripwire), or sent no parts to class.
  static func unchecked(_ parts: [Part]?) -> Bool {
    guard let parts, !parts.isEmpty else { return true }
    return parts.contains { $0.kind == "tripwire" }
  }

  enum Decision: Equatable {
    /// Runs, once the caller's own focus checks hold.
    case run
    /// Refused: the task ends with `message` (`outcome` for diagnostics).
    case refuse(outcome: String, message: String)
  }

  static let uncheckedStop = Decision.refuse(outcome: "Unchecked step",
                                             message: "Stopped. Live will not type or run text it cannot check.")
  static let backgroundStop = Decision.refuse(
    outcome: "Background step", message: "Stopped. Background can’t do that step. Choose Drive in Live settings and ask again.")

  /// The only answer to a line the gate asks about: Live never prompts.
  /// `parts`: the gate's structured causes (missing or empty: refused).
  /// `routine`: a Return Live classed as a search or media selection.
  /// `returnTarget`: a Return's class from a fresh read of its target (send
  /// for a text input, unclear otherwise), replacing an unknown focus;
  /// `returnNames`: that target's names, refused when they name a payment
  /// or a password whatever he asked. `front` and `apps`: see `asked`.
  /// Every class in every part must be allowed; the order the refusals are
  /// checked in picks what Live says.
  static func decide(parts: [Part]?, request: String, drive: Bool, routine: Bool = false,
                     returnTarget: LiveEffect? = nil, returnNames: [String] = [], returnDialog: String? = nil,
                     pressesReturn: Bool = false, front: String? = nil, apps: [String] = [],
                     saidIn: String? = nil) -> Decision {
    if unchecked(parts) { return uncheckedStop }
    guard drive else { return backgroundStop }
    // The fresh read of a Return's field: a card or password field, or a
    // dialog, sheet or web modal around it with payment, credentials or
    // destructive text, or none readable.
    var field = fieldClasses(returnNames)
    if let returnDialog {
      field.formUnion(returnDialog.allSatisfy(\.isWhitespace) ? [.other]
        : classes(in: returnDialog).intersection([.payment, .credentials, .other, .discard]))
      // Return presses its default button: any number is money.
      if amount(returnDialog) { field.insert(.payment) }
      if foreignScript(returnDialog) { field.insert(.other) }
      if discardDialog(returnDialog) { field.insert(.discard) }
    }
    for effect in [LiveEffect.payment, .credentials, .other, .discard] where field.contains(effect) {
      return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone)
    }
    if routine { return .run }
    // Return in a search or address field, with no dialog around it, for any
    // request that is not itself a send, a payment or a sign-in.
    let finding = returnDialog == nil && !sendsOrPays(request)
    let naming = self.names(request, apps: apps + [front].compactMap { $0 })
    let found = finding && returnTarget == .send && searchField(returnNames)
    var classed: [(effects: Set<LiveEffect>, chord: Set<String>?, names: [String], dialog: String)] = []
    // A typed line break says nothing alone: with no part for what it
    // presses, unclear.
    if parts?.contains(where: { $0.kind == "multiline" }) == true,
      parts?.contains(where: { ["target", "return_field", "focus_unknown", "return_review"].contains($0.kind) }) != true {
      classed.append(([.unclear], nil, [], ""))
    }
    var searched = false
    for part in parts ?? [] {
      let own = classify(part)
      if part.kind == "focus_unknown", part.rule == "typed" {
        // Text whose only press is a space: typing, once a fresh read finds
        // a text input in focus (returnTarget send); unclear otherwise.
        classed.append(returnTarget == .send ? ([], nil, [], "") : ([.unclear], nil, [], ""))
      } else if let returnTarget, own.effects == [.unclear] {
        let runs = found || naming && returnTarget == .send && namingField(returnNames, role: nil, front: front)
        if runs { searched = true }
        classed.append((runs ? [] : [returnTarget], ["return"], returnNames, ""))
      } else if part.kind == "return_field", own.effects == [.send], part.in_dialog == false,
        found || (finding && returnTarget == nil && searchField(part.names ?? []))
          || naming && returnTarget != .unclear
            && namingField((part.names ?? []) + returnNames, role: part.role, front: front) {
        searched = true
      } else if part.kind == "target", own.effects == [.send], part.in_dialog == false,
        movesForward(part.names ?? [], request: request, front: front) {
        searched = true  // a page forward, not a message
      } else {
        classed.append((own.effects, own.chord, part.names ?? [], part.dialog ?? ""))
      }
    }
    // The score of a search's Return reads his own words ("search for how to
    // send a parcel"), not the field.
    if searched, classed.allSatisfy({ $0.effects.isEmpty || $0.effects == [.risk] }) { return .run }
    // A request that itself moves money ("Send Bob 500 dollars") is a payment,
    // and one that signs in never sends.
    // Ending an account and wiping a device are never done; nor is a card
    // number typed.
    if endsAccount(request), classed.contains(where: { !$0.effects.isEmpty }) {
      return .refuse(outcome: "Not asked: other", message: LiveEffect.other.notDone)
    }
    if cardNumber(request), classed.contains(where: { !$0.effects.isEmpty }) {
      return .refuse(outcome: "Not asked: payment", message: LiveEffect.payment.notDone)
    }
    for (effect, itself) in [(LiveEffect.payment, pays(request) || acquires(request)), (.credentials, signsIn(request))] where itself
      && classed.contains(where: { !$0.effects.isDisjoint(with: [.send, .act, effect]) }) {
      return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone)
    }
    // The score speaks unless another part names the target (typing that
    // classes as nothing does not hide it).
    if classed.contains(where: { !$0.effects.isEmpty && $0.effects != [.risk] }) {
      classed.removeAll { $0.effects == [.risk] }
    }
    // A named key ("press command W") stands for a close or quit only.
    let keyed: Set<LiveEffect> = [.send, .act, .delete, .payment, .credentials, .discard]
    let named = classed.contains { !$0.effects.isDisjoint(with: keyed) } ? []
      : namedChords(request, front: front, apps: apps, saidIn: saidIn)
    let order: [LiveEffect] = [.payment, .credentials, .other, .risk, .unclear, .discard, .quit, .close, .delete,
                               .act, .send]
    let known = apps + [front].compactMap { $0 }
    for effect in order {
      for (effects, chord, names, dialog) in classed where effects.contains(effect) {
        let ok: Bool
        switch effect {
        case .close, .quit:
          let closing = names.compactMap { closes($0) }, many = closesMany(request, apps: known)
          // "Quit Safari" quits Safari, whatever is in front.
          let quits = closing.compactMap(\.app).first
          let app = quits.flatMap { q in known.first { words($0).joined(separator: " ") == q } ?? (front == nil ? q : nil) }
          ok = closing.contains(where: \.many) ? many
            : asked(effect, in: request, front: app ?? front, apps: apps, saidIn: saidIn)
              || (chord.map { named.contains($0) } ?? false) || effect == .close && !closing.isEmpty && many
        case .act:
          // Confirm under "Share this page?" shares it.
          let acts = names.compactMap { act($0) }, around = act(dialog)
          ok = !acts.isEmpty && acts.allSatisfy {
            asked(act: $0, in: request, apps: known)
              || $0 == "confirm" && around.map { asked(act: $0, in: request, apps: known) } ?? false
          }
        case .delete: ok = asked(effect, in: request, front: front, apps: apps, saidIn: saidIn)
        case .send:
          // "message Bob saying hi": the Send in Bob's conversation, or
          // Return in it; never a Post, a Forward or someone else's.
          let messaged = recipients(request, apps: known), who = messaged.isEmpty ? shared(request, apps: known) : messaged
          let sends = chord != nil || names.contains { words(visible($0)).contains("send") }
          ok = asked(effect, in: request, front: front, apps: apps, saidIn: saidIn)
            || !who.isEmpty && sends && !writesToOther(names + returnNames, than: who)
        case .discard:
          ok = asked(effect, in: request, front: front, apps: apps, saidIn: saidIn, 
                     only: discardVerbs(names, dialog: dialog))
        case .payment, .credentials, .other, .risk, .unclear: ok = false
        }
        // "confirm it" names Confirm, whatever its dialog does short of a
        // payment, a password or a destructive scope.
        let confirms = [.quit, .close, .delete, .discard, .send].contains(effect)
          && names.contains { act($0) == "confirm" } && asked(act: "confirm", in: request, apps: known)
        if !ok, !confirms { return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone) }
      }
    }
    return .run
  }
}
