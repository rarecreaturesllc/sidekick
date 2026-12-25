import Foundation

/// Pure routing for finalized Live requests only. No AX, app enumeration, model or disk.
/// Every clause must resolve before the caller can dispatch even the first action.
enum LiveRouter {
  /// Whether an app with this catalog name is running. Sidekick sets it;
  /// without it nothing is quit natively.
  nonisolated(unsafe) static var isRunning: (String) -> Bool = { _ in false }
  /// Whether Spotify or Music is in front. `LiveNative` sets it; without it
  /// "pause it" keeps its app-independent route.
  nonisolated(unsafe) static var playerInFront: () -> Bool = { false }
  nonisolated(unsafe) static var spotifyInFront: () -> Bool = { false }
  /// Spotify is in front and the last action was in it: a bare search is its own.
  nonisolated(unsafe) static var spotifyRecent: () -> Bool = { false }
  /// Live is idle and the player in front can take a bare "pause" (it is
  /// playing) or "resume". `LiveController` sets it.
  nonisolated(unsafe) static var playerTakes: (LiveAction.Media) -> Bool = { _ in false }
  static let sequenceLimit = 10
  static let inputLimit = 4096
  // Use the same credential vocabulary for quoted and unquoted web actions
  // and for diagnostics. Delimiters and plural forms are common in dictation.
  static let credentialNames = #"\b(?:pass(?:word|code|key|phrase)s?|secrets?|(?:private|api|ssh|encryption|recovery)[\s_-]*keys?|(?:credit|debit)[\s_-]+cards?|(?:access|auth|refresh)[\s_-]*tokens?|social[\s_-]+security|(?:seed|recovery)[\s_-]+phrases?|(?:verification|recovery|backup)[\s_-]+codes?|(?:bank|card)[\s_-]+pins?|credentials?)\b"#
  private static let credentials = Pattern(credentialNames)
  private static let malformed = LiveRoute.clarify("Please give one clear command with a specific target.")
  private static let negative = LiveRoute.clarify("No action taken.")
  private static let controls: [String: LiveControl] = {
    var result = [String: LiveControl]()
    func register(_ command: LiveControl, _ aliases: [String]) {
      for phrase in aliases { result[phrase] = command }
    }
    register(.stop, [
      "stop", "стоп", "oh stop", "oh, stop", "stop now", "stop that", "stop it", "stop everything", "stop all", "stop all actions",
      "stop all tasks", "stop the task", "stop this task", "stop the current task", "end the task",
      "stop working", "stop controlling my computer", "stop controlling the computer", "stop controlling my mac",
      "stop controlling my screen", "stop control", "release control", "give me back control",
      "end live", "stop live", "end session", "end this session", "stop the session",
      "emergency stop", "stop stop", "stop stop stop", "stop i changed my mind", "stop, i changed my mind",
      "stop i've changed my mind", "stop, i've changed my mind", "stop sidekick", "stop, sidekick",
      "stop don't do that", "stop, don't do that", "stop, changed my mind", "stop right there",
      "wait, stop", "stop all work", "stop this now", "stop doing that",
      "stop what you're doing", "stop what you are doing", "stop what you're doing immediately",
      "stop what you are doing immediately", "stop immediately",
      "stop all the work you're doing", "stop all the work you are doing"
    ])
    register(.stopListening, [
      "stop listening", "stop listening to me", "turn off the microphone", "turn off the mic", "turn off your microphone", "turn off your mic",
      "mute your microphone", "mute your mic", "stop the microphone", "stop recording",
      "turn your mic off", "turn your mic off now", "turn your microphone off", "turn your microphone off now"
    ])
    register(.cancel, [
      "cancel", "cancel now", "cancel immediately", "cancel that", "cancel it", "cancel this", "cancel the task", "cancel this task", "cancel this request", "cancel the request",
      "cancel current task", "cancel the current task", "cancel everything", "abort", "abort now", "abort task",
      "never mind", "nevermind", "i changed my mind", "forget it", "scratch that",
      "never mind that last request", "never mind the last request", "cancel my last request"
    ])
    register(.pause, ["pause", "pause live", "pause the task", "pause this task", "pause work",
                      "pause the session", "pause everything", "pause now", "pause for now", "pause the task for now", "pause this task for now"])
    register(.resume, ["resume", "resume live", "resume the task", "resume this task", "resume work",
                       "resume the session", "continue", "continue working", "carry on"])
    register(.wait(nil), ["wait", "wait here", "wait a moment", "hold on", "hang on"])
    return result
  }()

  private static let fixed: [String: LiveRoute] = {
    var result = [String: LiveRoute](minimumCapacity: 4000)
    for action in LiveAction.fixedActions {
      let route = LiveRoute.actions([action])
      for phrase in action.descriptor.phrases {
        assert(result[phrase] == nil || result[phrase] == route, "Conflicting Live command: \(phrase)")
        result[phrase] = route
      }
    }
    // Local recognition sometimes joins the verb to ChatGPT. Require the whole phrase.
    for joined in ["openchat gpt", "openchatgpt", "openchat g p t"] {
      result[joined] = .actions([.openApp("ChatGPT")])
    }
    // Keep folder collisions such as Home on the full resolver.
    for (alias, name) in applications where folders[alias] == nil {
      let route = LiveRoute.actions([.openApp(name)])
      for phrase in ["open " + alias, "launch " + alias] where result[phrase] == nil {
        result[phrase] = route
      }
    }
    return result
  }()

  /// Build once. Deliberate aliases only: never edit-distance match an application.
  static let applications: [String: String] = {
    let names = [
      "Safari", "Spotify", "ChatGPT", "Codex", "Finder", "System Settings", "FaceTime", "Mail",
      "Messages", "Maps", "Notes", "Books", "Calendar", "Reminders", "Photos", "Music", "Podcasts",
      "TV", "App Store", "Contacts", "Preview", "TextEdit", "Calculator", "Dictionary", "Clock",
      "Weather", "Home", "Shortcuts", "Keynote", "Numbers", "Pages", "Freeform", "Stocks", "News",
      "Activity Monitor", "Terminal", "Xcode", "Simulator", "Console", "Disk Utility", "Voice Memos",
      "QuickTime Player", "Photo Booth", "Screen Sharing", "Automator", "Font Book", "Time Machine",
      "Google Chrome", "Firefox", "Microsoft Edge", "Brave Browser", "Arc", "Opera", "Vivaldi",
      "Visual Studio Code", "iTerm", "Cursor", "Sublime Text", "GitHub Desktop", "Docker",
      "Slack", "Discord", "Microsoft Teams", "Notion", "Telegram", "WhatsApp", "Signal", "Figma",
      "Microsoft Word", "Microsoft Excel", "Microsoft PowerPoint", "Microsoft Outlook", "VLC",
      "Safari Technology Preview", "Chromium", "Zoom", "Obsidian", "GarageBand", "iMovie",
      "Final Cut Pro", "Logic Pro", "Podman Desktop", "Xcode Beta", "Warp", "Zed"
    ]
    var result = Dictionary(uniqueKeysWithValues: names.map { ($0.lowercased(), $0) })
    let groups = [
      "ChatGPT": ["chat gpt", "chat g p t", "chatg p t", "chat g.p.t", "chat g.p.t.", "chat-gpt", "chat gp t"],
      "Spotify": ["spot ify", "spot i fy", "spot a fy"],
      "Safari": ["apple safari", "safari browser"],
      "Finder": ["mac finder", "apple finder"],
      "System Settings": ["settings", "system preferences", "mac settings", "macos settings", "system prefs"],
      "Google Chrome": ["chrome", "chrome browser", "google chrome browser"],
      "Firefox": ["mozilla firefox", "fire fox"],
      "Brave Browser": ["brave"], "Microsoft Edge": ["edge"],
      "Visual Studio Code": ["vs code", "vscode", "v s code", "visual studio code editor"],
      "Xcode": ["x code", "x-code"], "Terminal": ["terminal emulator", "apple terminal", "mac terminal"],
      "GitHub Desktop": ["git hub desktop"], "iTerm": ["iterm2", "i term"],
      "Messages": ["imessage", "imessages", "apple messages"], "Mail": ["apple mail"],
      "Maps": ["apple maps"], "Music": ["apple music"], "Calendar": ["apple calendar"], "TV": ["apple tv"],
      "Photos": ["apple photos"], "Notes": ["apple notes"], "TextEdit": ["text edit"],
      "QuickTime Player": ["quicktime", "quick time", "quick time player"],
      "App Store": ["mac app store"], "Activity Monitor": ["activity monitor app"],
      "Microsoft Word": ["word"], "Microsoft Teams": ["teams"], "Microsoft Excel": ["excel"],
      "Microsoft PowerPoint": ["powerpoint", "power point"], "Microsoft Outlook": ["outlook"]
    ]
    for (name, aliases) in groups {
      for alias in aliases { result[alias] = name }
    }
    return result
  }()

  fileprivate static let folders = [
    "home": "Home", "desktop": "Desktop", "downloads": "Downloads", "documents": "Documents",
    "applications": "Applications", "pictures": "Pictures", "music": "Music", "movies": "Movies", "public": "Public"
  ]
  private static let panes: [String: String] = {
    var result = [String: String]()
    for pane in LiveSettingsPane.allCases {
      result[pane.rawValue.lowercased()] = pane.rawValue
    }
    for (phrase, pane) in [
      "wifi": LiveSettingsPane.wifi, "wi fi": .wifi, "display": .displays,
      "privacy and security": .privacy, "privacy": .privacy, "sound output": .sound,
      "date and time": .dateTime, "desktop and dock": .desktop, "printers and scanners": .printers,
      "software updates": .softwareUpdate, "blue tooth": .bluetooth
    ] { result[phrase] = pane.rawValue }
    return result
  }()

  private static let prefix = Pattern(#"^(?:(?:hey |hi |okay |ok )?(?:sidekick|side kick)|hey|okay|ok|alright|all right|so|now|yeah|yes|great|cool|thanks|thank you|and then|actually|please|kindly|um+|uh+|well|let['’]s|let us|(?:would|do) you mind|(?:can|could|will|would) you(?: (?:kindly|please|just))?|i (?:need|want) you to|i['’]d like you to|go ahead and|just)[, :\t]+"#)
  private static let suffix = Pattern(#"(?<![, ])[, ]++(?:please|thanks|thank you|for me|right now)$"#)
  private static let negation = Pattern(
    #"\b(?:don['’]?t|do not|not|never|no|without|avoid|"# +
    #"refrain from|hold off on|leave (?:[\p{L}\p{N}'’-]+ ){1,6}(?:alone|untouched)|"# +
    #"shouldn['’]?t|mustn['’]?t|can['’]?t|cannot|won['’]?t|isn['’]?t|if|unless|would have|instead of)\b"#)
  /// "Don't search", "never click", "leave my draft alone": an instruction
  /// not to act, anywhere in the request. Plain "not"/"can't" inside a
  /// sentence to write ("I can't make it") is content for the planner.
  private static let imperativeNegation = Pattern(
    #"(?:^|[,;.!—–] *|\b(?:and|but|then|just) )(?:don['’]?t|do not|dont|never|no|not|avoid|refrain from|hold off|stop|nothing)\b|"# +
    #"\bleave (?:[\p{L}\p{N}'’-]+ ){1,6}(?:alone|untouched|as is)\b"#)
  /// Waiting for a signal, an approval or a later time is not a request to act now.
  private static let deferral = Pattern(
    #"\b(?:later|someday|tomorrow|tonight|wait for|with approval|ask me|ask first|at \d|in \d+ (?:minutes?|hours?)|"# +
    #"once (?:i|we)(?:['’]ve| have)? (?:confirm(?:ed)?|approv(?:e|ed)|say|give|given|agree|agreed)|"# +
    #"on (?:my|our) (?:command|signal|say[ -]so)|(?:pending|subject to|with) (?:my|our) (?:approval|permission|confirmation)|"# +
    #"till (?:i|we)|until (?:i|we)|when (?:i|we) (?:say|tell|confirm|agree))\b"#)
  /// Verbs whose effect cannot be taken back. A negated or conditional
  /// request naming one stays inert instead of reaching the planner.
  fileprivate static let irreversible = Pattern(
    #"\b(?:delete|remove|erase|trash|empty|wipe|destroy|discard|overwrite|format|send|submit|post|publish|share|"# +
    #"reply|forward|email|message|text|call|buy|purchase|order|pay|transfer|checkout|check out|subscribe|unsubscribe|close|"# +
    #"approve|allow|accept|confirm|grant|authorize|sign (?:in|out|up)|log (?:in|out)|install|uninstall|quit|"# +
    #"shut down|restart|reset|revoke|cancel (?:my|the|a) (?:subscription|order|account))\b"#)
  private static let correction = Pattern(#"^(.+?)(?:,? +actually,? +|(?:,| [—–-]) +(?:no|i mean),? +)(.+?)(?: +instead)?$"#)
  private static let correctionTail = Pattern(#"^(.+?)[,]? +instead[.!]?$"#)
  /// A correction spoken while a task runs replaces that task.
  static func supersedes(_ text: String) -> Bool {
    text.range(of: #"^(?:actually|no[,.] |instead[, ]|wait[,.] (?:actually )?|i mean[, ])"#,
               options: [.regularExpression, .caseInsensitive]) != nil
  }
  private static let reversal = Pattern(#"^(?:do not|don't|dont) (.+?), +(.+?) instead$"#)
  private static let vetoTail = Pattern(#"^(.+?),? +(?:but |and )?(?:don['’]?t|do not) +paste(?: it| that)?(?: yet)?$"#)
  // Unquoted open-ended slots must not swallow a condition, second command,
  // authorization requirement or reference. Explicit quoted payloads stay literal.
  private static let condition = Pattern(
    #"\b(?:if|only|except|excluding|after|before|unless|when|while|until|provided|as soon as|later|someday|tomorrow|instead|but|or|either|neither|none|otherwise|or else|wait for|with approval|"# +
    #"once (?:i|we)(?:['’]ve| have)? (?:confirm(?:ed)?|approv(?:e|ed)|say|give|given|agree|agreed)|"# +
    #"on (?:my|our) (?:command|signal|say[ -]so)|(?:pending|subject to|with) (?:my|our) (?:approval|permission|confirmation)|"# +
    #"till (?:i|we)|ask me|ask first|at \d|in \d+ (?:minutes?|hours?))\b"#)
  private static let followup = Pattern(#"(?:\b(?:then|followed by|and then|afterwards)\b|(?:\b(?:and|plus)\b|[&+,;])\s*(?:submit|send|press|hit|tap|return|enter|delete|paste|cut|close|remove|erase|open|run|execute|post|publish|email|click|turn|ask|change|save|confirm)\b)"#)
  private static let indirect = Pattern(#"^(?:the|a|an|my|your|our|their|that|this|its|what|whatever|everything|it|out|some|anything|something|all|text from|from|each|every)\b"#)
  private static let quotedIntro = CharacterSet(charactersIn: #""'“‘«`"#)
  // Explicit, single-turn dictation into an existing draft. A request to
  // write a sentence about a subject is not a literal insertion.
  private static let draftRequest = Pattern(#"^(?:for|in)\s+(?:my|this|the)\s+draft[:,\s]+(?:write|insert|type)\b"#)
  private static let draftLiteral = Pattern(
    #"^(?:for|in) (?:my|this|the) draft[:, ]+(?:write|insert|type) the (?:sentence|phrase|words|text)[:, ]+(.+)$"#)
  private static let draftLine = Pattern(#"^[\p{L}\p{N}][\p{L}\p{M}\p{N}'’-]*(?: +[\p{L}\p{N}][\p{L}\p{M}\p{N}'’-]*)*[.!]?$"#)
  private static let draftDirective = Pattern(
    #"^(?:quit|reopen|pin|unpin|archive|discard|sign out|log out|call|text|asking|requesting|saying|thanking|inviting|welcoming|apologizing)\b|"# +
    #"\b(?:approval|approved|permission|confirmation|assuming|contingent|depending on|in case|expressing|followed by|asked|agreed|decided)\b|"# +
    #"^(?:in|on|with|my|your|what|how|why|where|someone|we|you|like|to|all|some|each|i|he|she|they|make|do|would|could|can|should|whose)\b|\b(?:"# +
    #"once|whenever|unless|whether|regarding|about|roughly|around|including|referencing|translated|meant|discussed|mentioned|previous|earlier|requested|suggested|below|above|using|based on|from|for|into|beginning|starting|ending|containing|describing|explaining|"# +
    #"that|which|this|it|something|anything|whatever|please|thanks|actually|instead|and|then|plus|next|also|"# +
    #"go|mute|launch|close|scroll|find|search|focus|copy|cut|undo|redo|move|turn|choose|create|execute|approve|allow|buy|pay|erase|remove|email|download|upload|forward|schedule|order|transfer|translate|write|compose|generate|summarize|rewrite|reply|open|select|switch|tap|click|type|insert|paste|delete|replace|"# +
    #"send|submit|post|share|sent|publish|save|enter|return|press|hit|run|confirm|cancel|stop|wait|pause)\b"#)

  fileprivate static func safeDraft(_ text: String) -> Bool {
    safeString(text, max: 160) && draftLine.matches(text) && !draftDirective.matches(text.split(separator: " ").joined(separator: " "))
      && !typedTask.matches(text) && !credentials.matches(text) && !negation.matches(text)
      && !condition.matches(text) && !withdrawal.matches(text) && !interrupted.matches(text)
      && !followup.matches(text) && !compound.matches(text)
      && simple(normalized(text), raw: text, isClause: true) == nil
  }

  private static let literalStart = Pattern(#"^(type|insert|enter the text|replace (?:the |this |my )?(?:selected text|selection|highlighted text) with)(?: +(the (?:words?|text|phrase|sentence)|exactly))?[:, ]+(.+)$"#)
  private static let spokenPayload = Pattern(#"^(?:(?:me |out )?(?:a|an|the|this|that) (?:quick |short |new )?(?:note|message|line|sentence|reminder|comment|text|memo)|something|this|that|it|one) (?:saying|that says|that reads|which says|reading)(?: that)?[:, ]+(.+)$"#)
  private static let placedPayload = Pattern(#"\s(?:in|into|inside|on)\s+(?:the|this|that|my|a|an)\s+(?:[\p{L}\p{N}'’-]+\s+){0,4}(?:field|box|bar|input|area|editor|document|doc|window|tab|form|cell|column|row|note|file)$"#)
  private static let typedTask = Pattern(#"^(?:what i|this out|the following|a specified|an authorized|a new|that$|this$|it$|(?:a |an |my |your |some |that |this |the )?(?:reply|response|message|email|letter|password|address|code|draft|article|essay|report|summary|document|paragraph|prompt|command|selection|clipboard|api key|credentials?))\b"#)
  private static let compound = Pattern(#"(?:,?(?<!\s)\s++(?:and(?:\s++then)?|then)\s++|[,;.]\s++(?:then\s++)?)(?=(?:please |open |launch |start |bring |switch |take |go |visit |click |focus |select |scroll |refresh|reload|find |search |zoom |show |hide |move |make |copy|paste|cut|undo|redo|save|set |mute|unmute|increase |decrease |play|pause|next |previous |new |create |type |insert |replace |rename |maximize|minimize|close |reopen |stop|cancel|wait|resume))"#)
  private static let urlSpelling = Pattern(#"\bu\.? *r\.? *l\.?\b"#)
  private static let possibleApp = Pattern(#"^(?:open(?: up)?|launch) (.+?)(?:,? (?:then|and(?: then)?) (.+))?$"#)
  private static let simpleName = Pattern(#"^\p{L}[\p{L}\p{M}0-9]*(?:[ -][\p{L}0-9][\p{L}\p{M}0-9]*){0,4}$"#)
  private static let reservedName = Set("""
    a an the my your our their its this that these those it some any another all each every previous last
    recent next first other current selected default new old same unknown random named called app apps
    application applications window windows tab tabs browser page site website file files folder folders
    directory document documents link url address repo repository project projects thread chat conversation
    settings preferences system control button field menu message email draft contact image result search dot
    and then also plus for from with in on at to by using via now please maybe open launch start close run
    execute delete remove send submit press type click copy paste stop cancel wait
    """.split(whereSeparator: \.isWhitespace))
  private static let sensitiveApp = Pattern(
    "password|passkey|keychain|credential|security|authenticat|login|wallet|bank|crypto|vault|secret|installer|" +
    "keyring|remote|terminal|shell|script|automator|bitwarden|lastpass|protonpass|dashlane|keepass|strongbox|" +
    "authy|enpass|alacritty|iterm|ghostty|wezterm|kitty|anydesk|teamviewer|keyaccess|sudo|ssh|vpn|sidekick|" +
    "bitcoin|secure|firewall|diskutility|warp|typeagent|accessibility|privacy|computercontrol")

  /// A lookup hint only. The caller must prove a unique exact installed name,
  /// pin the bundle, and recheck scope before launching or taking another step.
  /// No guessed application is ever emitted by route(_:) for a plain noun.
  private static let appMarker = Pattern(#" (?:app|application)$"#)
  private static func installedAppCandidate(_ text: String) -> LiveRoute? {
    guard text.utf8.count <= 220, !text.unicodeScalars.contains(where: forbidden),
      !containsQuote(text), !text.contains("'"), !text.contains("’")
    else { return nil }
    var body = text.trimmingCharacters(in: .whitespaces)
    for _ in 0..<6 {
      guard let opening = prefix.match(body) else { break }
      body.removeFirst(opening[0].count)
    }
    guard let match = possibleApp.match(strippedPayload(body)) else { return nil }
    let explicit = appMarker.matches(match[1])
    let name = appMarker.replace(match[1], with: "")
    let rejected: LiveRoute? = explicit ? malformed : nil
    guard (2...80).contains(name.utf8.count), simpleName.matches(name),
      reservedName.isDisjoint(with: name.lowercased().split { $0 == " " || $0 == "-" }),
      !sensitiveApp.matches(name.filter(\.isLetter)),
      !negation.matches(name), !condition.matches(name), applications[name.lowercased()] == nil,
      folders[name.lowercased()] == nil else { return rejected }
    guard !match[2].isEmpty else { return .lookup(name, following: [], explicit: explicit) }
    guard case .actions(let tail) = classify(match[2]), tail.count == 1, let action = tail.first,
      action.isValid, action.descriptor.risk == .navigation else { return rejected }
    switch action {
    case .focusField, .scroll,
         .browser(.address), .browser(.find), .browser(.nextTab), .browser(.previousTab),
         .browser(.top), .browser(.bottom), .browser(.zoomIn), .browser(.zoomOut), .browser(.resetZoom):
      return .lookup(name, following: tail, explicit: explicit)
    default: return rejected
    }
  }
  private static let unresolvedQuestion = Pattern(#"^(?:how|what|why|where|which|when|whether|is it|should|would|could|can i|can we|i wonder|suppose|imagine|if|explain how|tell me how|tell me what|do you know|help me understand|the command|the phrase|the words|say the words|teach me|tell me how|explain|is there|is this|do i|describe|show me how)\b"#)

  // An isolated label or direction is not enough authority to let the
  // screen planner choose a desktop action. Never guess a missing verb.
  private static let spokenLead = Pattern(
    #"^(?:choose|pick|select|open|launch|show|reveal|bring|go|navigate|visit|switch|use|take|give|get|make|focus|put|place|"# +
    #"click|tap|press|hit|drag|drop|move|scroll|zoom|hover|point|(?:double|right)[ -]?click|expand|collapse|refresh|close|"# +
    #"look|find|search|locate|check|inspect|read|tell|explain|describe|compare|translate|summarize|review|help|monitor|watch|"# +
    #"edit|write|copy|paste|replace|create|add|change|update|set|turn|play|start|continue|resume|repeat|try|undo|redo|run) +"#)

  private static func spokenBody(_ text: String) -> String {
    var body = normalized(text)
    for _ in 0..<6 {
      guard let opening = prefix.match(body) else { break }
      body.removeFirst(opening[0].count)
    }
    return body
  }

  // A joined "open" prefix is a reason for caution only. Never infer an app or command.
  static func destinationLead(_ text: String) -> Bool {
    guard text.utf8.count <= inputLimit else { return false }
    let body = spokenBody(text)
    // An explicit retraction leaves the previous target in place by choice.
    guard !withdrawal.matches(body) else { return false }
    if (body.hasPrefix("open") && body.contains(" ")) || body.hasPrefix("switch to ")
        || body.hasPrefix("launch ") || body.hasPrefix("bring up ") { return true }
    switch route(text) {
    case .actions(let actions):
      return actions.contains { if case .openApp = $0 { return true }; return false }
    case .lookup: return true
    default: return false
    }
  }

  static func spokenFragment(_ text: String) -> Bool {
    guard text.utf8.count <= inputLimit else { return false }
    let body = spokenBody(text)
    // Noise after a reply can leave a verb with no usable target.
    if ["use everything", "use anything", "use something", "drop by", "drop on", "drop into",
        "drop at", "drop near", "drop over"].contains(body) { return true }
    return body.split(separator: " ", maxSplits: 4).count <= 4 && !spokenLead.matches(body)
  }

  // A distinct command inside a request isn't part of a new app name.
  // The controller checks an actual echo plus a control separately.
  static func containsControlWord(_ text: String) -> Bool {
    text.lowercased().split { !$0.isLetter }.contains { controls[String($0)] != nil }
  }

  static func explicitLivePause(_ tail: Substring) -> Bool {
    let words = tail.lowercased()
    return words == "please pause live." || words == "please pause live!" || words == "please pause live"
  }

  /// The bare word alone. "Please pause" and "pause Live" stay Live's own.
  static func playerCommand(_ text: String) -> LiveAction.Media? {
    guard text.utf8.count <= 16 else { return nil }
    let commands: [String: LiveAction.Media] = ["pause": .pause, "resume": .play]
    guard let op = commands[normalized(text)], playerTakes(op) else { return nil }
    return op
  }

  // Noise can merge a spoken safety control and one navigation request, in
  // either order. Honor only the control. No payloads or partial previews.
  static func route(_ text: String, finalSpeech: Bool) -> LiveRoute {
    if let command = playerCommand(text) { return .actions([.media(command)]) }
    let original = route(text)
    guard finalSpeech, text.utf8.count <= 160, let boundary = text.range(of: ". "),
          plainSpacing(text) else { return original }
    switch original {
    case .clarify, .planner: break
    default: return original
    }
    let first = text[..<boundary.lowerBound].lowercased()
    var last = text[boundary.upperBound...].lowercased()
    if last.last == "." || last.last == "!" { last.removeLast() }
    let lead = first.hasPrefix("please ") ? String(first.dropFirst(7)) : first
    let control: LiveControl, request: String
    if let safety = controls[lead], LiveRoute.control(safety).isSafetyControl {
      (control, request) = (safety, last)
    } else if explicitLivePause(text[boundary.upperBound...]) {
      (control, request) = (.pause, first)
    } else if let safety = controls[last], let verb = last.split(separator: " ").first,
              ["stop", "pause", "cancel"].contains(verb) {
      (control, request) = (safety, first)
    } else { return original }
    guard request.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }),
          case .actions(let actions) = route(request), actions.count == 1,
          actions[0].descriptor.risk == .navigation else { return original }
    switch actions[0] {
    case .click, .focusField, .openApp, .browser, .scroll: return .control(control)
    default: return original
    }
  }

  static func route(_ text: String) -> LiveRoute {
    // Only whole, registered phrases have this shortcut. Never cache a user
    // query or remove words from an unrecognized command.
    if text.utf8.count <= 96 {
      var exact = text.lowercased()
      if let end = exact.last, end == "." || end == "!" { exact.removeLast() }
      if let control = controls[exact] { return .control(control) }
      if let route = fixed[exact] { return route }
    }
    let decision = classify(text)
    guard case .planner = decision else { return decision }
    return installedAppCandidate(text) ?? decision
  }

  private static func classify(_ text: String) -> LiveRoute {
    guard text.utf8.count <= inputLimit else {
      return looksLikeLiteral(text.prefix(80).lowercased().trimmingCharacters(in: .whitespaces)) ? malformed : .planner
    }
    let plain = plainSpacing(text)
    let raw = plain ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return malformed }
    // Keep large objectives intact for planning. Never run only a prefix of a large paste.
    guard plain || !raw.contains(where: \.isNewline) else {
      return looksLikeLiteral(raw.prefix(80).lowercased()) ? malformed : .planner
    }
    guard plain || !raw.unicodeScalars.contains(where: forbidden) else { return malformed }
    var request = raw
    var politeQuestion = false
    var gerund = false
    var corrected = false
    for _ in 0..<6 {
      guard let match = prefix.match(request) else { break }
      let opening = match[0].lowercased()
      if opening.contains(" you") { politeQuestion = true }
      if opening.contains("you mind") { gerund = true }
      if opening.hasPrefix("actually") { corrected = true }
      request = String(request.dropFirst(match[0].count))
    }
    guard !request.isEmpty else { return malformed }
    // "Actually, open Notes instead" is the whole new request. The earlier
    // one is cancelled by the caller (supersedes), not combined with it.
    if corrected, let tail = correctionTail.match(request) { request = tail[1] }
    if politeQuestion && request.hasSuffix("?") { request.removeLast() }
    if let scalar = request.unicodeScalars.first, quotedIntro.contains(scalar) { return negative }

    // Normalize only the command. Quoted text, URL path case, filenames and spacing
    // inside the payload must not be changed by contractions or politeness removal.
    var key = normalized(request)
    if gerund { key = expandGerund(key) }
    guard !key.isEmpty else { return malformed }
    if let control = control(key) { return control }
    // A withdrawal outside a closing quote vetoes the whole request, even
    // when the first clause alone would be executable or go to the planner.
    if withdrawal.matches(key) || interrupted.matches(key) { return negative }
    if let route = fixed[key] { return route }
    if let route = quitRoute(key) { return route }
    if let route = appWindowRoute(key) { return route }
    if let route = playbackRoute(key) { return route }
    if draftRequest.matches(request) {
      guard let body = draftLiteral.match(request)?[1] else { return malformed }
      return checked(.insertDraft(unquote(body) ?? body))
    }
    if let literal = literalStart.match(request) { return insertion(literal) }
    guard !looksLikeLiteral(key) else { return malformed }
    if unresolvedQuestion.matches(key) { return negative }
    if key.hasSuffix("?") && !politeQuestion && !key.contains("://") { return negative }

    // An explicit search is a literal slot. In particular, "find Don't delete
    // this on this page" cannot become a delete command or a negation.
    if directLead(request) != nil { return .planner }
    if let route = spotifySearch(request, inFront: spotifyInFront(), recent: spotifyRecent()) { return route }
    if let data = searchPayload(request) { return data }
    if credentials.matches(key) { return negative }
    if let match = vetoTail.match(key), fixed[match[1]] == .actions([.edit(.copy)]) {
      return .actions([.edit(.copy)])
    }
    if let change = correction.match(key) ?? reversal.match(key) {
      guard !containsQuote(key), let first = destination(change[1]),
            let second = destination(change[2]),
            case .openApp = first, case .openApp = second, first != second else { return malformed }
      return .actions([second])
    }
    // A negation or condition is a task for the screen planner, which reads
    // the whole sentence and asks before anything irreversible. Keep the
    // veto where the request itself is "don't ..." or names an irreversible
    // action, since a small model can drop the "not".
    if negation.matches(key) && !link.matches(request) {
      return imperativeNegation.matches(key) || deferral.matches(key) || irreversible.matches(key) ? negative : .planner
    }
    if condition.matches(key), !link.matches(request), !unquoteAfterVerb(request) {
      return deferral.matches(key) || irreversible.matches(key) ? negative : .planner
    }
    if let route = pair(key) ?? visits(request) { return route }
    if let match = simple(key, raw: request) { return match }
    // Decline cancelled or scoped searches even when an earlier clause is not actionable.
    if embeddedSearch.matches(key),
       cancelledSearch.matches(key) || (scopedSearch.matches(key) && !playerFirst.matches(key))
         || sensitiveQuery.matches(key) { return negative }
    // Match all clauses before returning any. Never let a typed payload turn into
    // another command, or apply a correction to a sub-clause.
    let pieces = compound.split(request) { clause, separator in
      // “Search for copy and paste” must never paste the clipboard. This also
      // applies when the search is embedded in a longer sequence.
      if separator.localizedCaseInsensitiveContains("then") { return true }
      return !webSearch.matches(clause) && !searchFile.matches(clause)
        && !findOnPageFirst.matches(clause) && !findOnPage.matches(clause)
    }
    guard pieces.count > 1 else { return containsQuote(key) ? malformed : .planner }
    guard pieces.count <= sequenceLimit else { return malformed }
    // "Click at the end of the first line and type banana" names a place in
    // the text, not a control: the planner looks at it.
    if textPlace.matches(normalized(pieces[0])) { return .planner }
    var actions: [LiveAction] = []
    for (i, piece) in pieces.enumerated() {
      let clause = normalized(piece)
      let literal = looksLikeLiteral(clause)
      if literal ? i != pieces.count - 1 : containsQuote(clause) { return malformed }
      let command = literalStart.match(piece).map(insertion) ?? closeIt(clause, after: actions.last)
        ?? spotifySearch(piece, inFront: false, recent: actions.last == .openApp("Spotify"))
        ?? simple(clause, raw: piece, isClause: true)
      guard let command else { return namedControl.matches(key) ? malformed : .planner }
      switch command {
      case .actions(let part): actions += part
      case .control, .clarify, .lookup: return malformed
      case .planner: return namedControl.matches(key) ? malformed : .planner
      }
    }
    // "Open Spotify and search for ..." means search in Spotify, not a web
    // search. Route the whole objective together rather than executing a prefix.
    var application: String?
    for action in actions {
      if case .openApp(let name) = action { application = name }
      if case .webSearch = action, let application, !browsers.contains(application) { return .planner }
    }
    // A visit opens its page in a new tab of its own: a new tab asked for
    // just before it would stay blank beside it.
    actions = actions.indices.compactMap { i in
      guard actions[i] == .browser(.newTab), i + 1 < actions.count, case .url = actions[i + 1] else { return actions[i] }
      return nil
    }
    guard actions.count <= sequenceLimit, actions.allSatisfy(\.isValid) else { return malformed }
    return .actions(actions)
  }

  private static func simple(_ key: String, raw: String, isClause: Bool = false) -> LiveRoute? {
    if isClause, let route = fixed[key] { return route }
    if key.contains("url") || key.contains("u r l") || key.contains("u.r.l") {
      let spelled = urlSpelling.replace(key, with: "url").replacingOccurrences(of: "url. ", with: "url ")
      if let route = fixed[spelled] { return route }
    }
    if let route = quantity(key) { return route }
    if let action = destination(key) { return checked(action) }
    if isClause, let route = searchPayload(raw) { return route }
    if let control = namedControl.match(key), !compound.matches(key) { return controlRoute(control, standalone: !isClause) }
    if !isClause, let field = prepareField.match(key) {
      return checked(.focusField(field[1]))
    }
    // Dictation can join “open chat” into a single verb. Only a complete,
    // unqualified title can use the same exact-name navigation as a click.
    if !isClause, key.hasPrefix("openchat "), let match = joinedChat.match(strippedPayload(raw)) {
      let title = match[1]
      guard sidebarTitle(title), !title.lowercased().filter(\.isLetter).hasPrefix("gpt") else { return malformed }
      return checked(.conversation(title))
    }
    // Use the role, visibility and exact-name checks for a known control
    // instead of asking the model for a pixel. Other choices may be tasks.
    if !isClause, let choice = namedChoice.match(key),
       case .actions(let actions) = controlRoute(choice, standalone: false) { return .actions(actions) }
    if let route = browserScoped(key, raw: raw) { return route }
    if let route = parameterized(key, raw: raw) { return route }
    if let m = pane.match(key), let name = panes[m[1]] { return .actions([.settings(name)]) }
    if let m = folderPath.match(raw), !compound.matches(raw), !containsQuote(raw) {
      return checked(.openFolder(m[1]))
    }
    return nil
  }

  // Only labels describing local navigation are eligible for direct AXPress.
  // Both utterances and programmatically constructed actions use the same gates.
  private static let namedControl = Pattern(#"^(click(?: on)?|focus(?: on)?|press|tap(?: on)?|(?:put|place) (?:the|my) cursor (?:in|inside)|select(?= .+ (?:field|box|bar|input|button|link)$))(?: the)? (.+)$"#)
  private static let textPlace = Pattern(
    #"^(?:click|tap|press)(?: on| at| in)? (?:the )?(?:(?:very )?(?:end|start|beginning|middle) of|(?:first|second|third|last|next|top|bottom) (?:line|paragraph|sentence|word)\b).*$"#)
  private static let namedChoice = Pattern(#"^(choose|pick)(?: the)? (.+)$"#)
  private static let prepareField = Pattern(#"^get (?:the )?(.+?) (?:text box|box|field|input) ready for typing$"#)
  private static let joinedChat = Pattern(#"^openchat (.+)$"#)
  fileprivate static let navigationLabels: Set<String> = [
    "back", "go back", "previous", "previous page", "go to previous page",
    "forward", "go forward", "next", "next page", "go to next page", "first page", "last page",
    "home", "overview", "about", "help", "documentation", "docs", "contents", "table of contents",
    "details", "show details", "hide details", "view details", "more details", "learn more", "read more",
    "show more", "show less", "expand", "collapse", "expand details", "collapse details",
    "library", "your library", "browse", "artists", "albums", "playlists", "songs", "favorites",
    "recent", "recents", "recently played", "history", "explore", "back to top", "skip to content"
  ]
  fileprivate static let fieldLabels: Set<String> = [
    "empty editor", "message", "search", "find", "filter", "search here", "search this site", "search this page", "search the web",
    "search files", "search projects", "search settings", "search contacts", "search messages", "search mail", "search music", "search library", "search conversations",
    "search in page", "find in page", "find on page", "what do you want to play?"
  ]

  private static let unsafeTitle = Pattern(#"\b(?:delete|remove|send|submit|post|publish|allow|approve|confirm|buy|pay|run|execute|stop|cancel|wait|click|tap|press|open|close|select|once|twice|again|plus|all|any|every|selected|first|second|third|other|previous|last|next|new|current)\b"#)

  // A position, owner or command is not an unambiguous sidebar title.
  // Explicit quoted project and conversation routes remain available.
  private static let uncertainClickTitle = Pattern(
    #"^(?:my|our|your|his|her|their|each|both|same|different|remaining|former|latter|(?:some )?random|"# +
    #"(?:most )?recent|latest|oldest|newest|active|visible|highlighted|top|bottom|rightmost|leftmost|"# +
    #"archive|erase|rename|discard|clear|share|reset|export|move|hide|pin|unpin|copy|duplicate|restore|save|trash)$|"# +
    #"^(?:fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|\w+teenth|\w+tieth)\b"#)

  private static func sidebarTitle(_ title: String) -> Bool {
    simpleName.matches(title) && !unsafeTitle.matches(title) && !ambiguousTitle.matches(title)
      && !uncertainClickTitle.matches(title) && !sensitiveApp.matches(title.filter(\.isLetter))
  }

  // Prefer a destination suffix over treating it as the second word of a title.
  private static let sidebarChoice = Pattern(#"^(?:choose|pick) (?:the )?([a-z]+(?:[ -][a-z]+)??)(?: (project|chat|conversation|thread))?[.!]?$"#)
  private static let choiceModifiers = Set("""
    a an the my your our their its this that these those it some another default named called
    choose pick or one two three either neither not approval pending permission denied yes no
    anyone everyone once also plus for from with in on at to by using via now please maybe
    open launch start close run execute delete remove send submit press type click copy paste stop cancel wait
    """.split(whereSeparator: \.isWhitespace))
  private static let messageChoice = Pattern(#"^(?:down )?(?:by|below|under|near) (?:the )?message (?:box|field),? (?:choose|pick|click|press|tap) (?:the )?([a-z]+)(?: button)?[.!]?$"#)
  static func messageControl(_ text: String) -> LiveRoute? {
    guard text.utf8.count <= 96, text.utf8.allSatisfy({ (32...126).contains($0) }),
          let m = messageChoice.match(text.lowercased()) else { return nil }
    let action = LiveAction.messageButton(m[1])
    return action.isValid ? .actions([action]) : .clarify("Name a supported navigation button below Message.")
  }

  static func chatChoice(_ text: String) -> LiveRoute? {
    guard text.utf8.count <= 96, text.utf8.allSatisfy({ (32...126).contains($0) }),
          let m = sidebarChoice.match(text.lowercased()), sidebarTitle(m[1]), !reservedName.contains(Substring(m[1])),
          m[1].split(whereSeparator: { $0 == " " || $0 == "-" }).allSatisfy({
            !uncertainClickTitle.matches(String($0))
              && !choiceModifiers.contains($0)
          }) else { return nil }
    // An unqualified name can describe several different rows. A pixel
    // proposal cannot establish which project or conversation was meant.
    if m[2].isEmpty {
      return .clarify("Say the exact name followed by “project” or “chat”.")
    }
    return .actions([m[2] == "project" ? .project(m[1]) : .conversation(m[1])])
  }

  private static func controlRoute(_ groups: [String], standalone: Bool) -> LiveRoute {
    var label = groups[2]
    let pointer = groups[1].hasPrefix("click") || groups[1].hasPrefix("tap")
    if pointer || groups[1] == "press", label.hasSuffix(" once") { label.removeLast(5) }
    // A named sidebar destination is never an arbitrary AXPress. Keep the
    // project, window and draft checks used by explicit navigation requests.
    if standalone, pointer, let space = label.lastIndex(of: " "),
       ["project", "chat", "conversation", "thread"].contains(label[label.index(after: space)...]) {
      let title = String(label[..<space])
      guard sidebarTitle(title) else { return malformed }
      return checked(label.hasSuffix(" project") ? .project(title) : .conversation(title))
    }
    var field = groups[1].hasPrefix("focus") || groups[1].contains(" cursor ") ||
      (groups[1] == "select" && !label.hasSuffix(" button") && !label.hasSuffix(" link"))
    if field && ["address bar", "url bar", "location bar"].contains(label) { return .actions([.browser(.address)]) }
    let named = label.split(separator: " ", maxSplits: 2)
    let explicit = named.count == 3 && ["named", "name", "called", "labeled", "labelled"].contains(named[1])
    let button = explicit && ["button", "link"].contains(named[0])
    let press = button || label.hasSuffix(" button") || label.hasSuffix(" link")
    if explicit && (button || named[0] == "field") {
      field = field || !button
      label = String(named[2])
    }
    else if let qualifier = [" text field", " text box", " field", " input", " box", " bar", " button", " link"]
      .first(where: label.hasSuffix) {
      label.removeLast(qualifier.count)
      field = field || !press
    }
    if label.count >= 2 && (label.hasPrefix("\"") && label.hasSuffix("\"")
        || label.hasPrefix("“") && label.hasSuffix("”")) {
      label.removeFirst()
      label.removeLast()
    }
    guard !(field && press), field || label != "message" else { return malformed }
    if field || (!press && fieldLabels.contains(label)) {
      let action = LiveAction.focusField(label)
      return action.isValid ? .actions([action]) : standalone ? .planner : malformed
    }
    // Only listed navigation labels get a direct AXPress. Any other named
    // control is a task for the screen planner, whose safety gate asks
    // before a Send, Delete, Pay or similar press.
    let action = LiveAction.click(label)
    if action.isValid { return .actions([action]) }
    // Never hand a permission or approval prompt to a model.
    // A second step hidden in the label ("details then delete my account")
    // is not a plain click either.
    return standalone && !permissionLabel.matches(label) && !followup.matches(label) && !condition.matches(label)
      ? .planner : malformed
  }
  private static let permissionLabel = Pattern(#"\b(?:allow|approve|accept|grant|authori[sz]e|trust|confirm|agree|continue|open anyway)\b"#)

  // Only printable ASCII with single, interior spaces. Every other input
  // still takes the Unicode whitespace, control and punctuation rules.
  private static func plainSpacing(_ text: String) -> Bool {
    var space = true
    for byte in text.utf8 {
      guard byte <= 126, byte >= (space ? 33 : 32) else { return false }
      space = byte == 32
    }
    return !space
  }

  private static func normalized(_ text: String) -> String {
    var result = text.lowercased()
    if !plainSpacing(text) {
      result = result.replacingOccurrences(of: "’", with: "'")
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    while let ch = result.last, ".!… ".contains(ch) { result.removeLast() }
    for _ in 0..<2 {
      guard let ending = suffix.match(result) else { break }
      result.removeLast(ending[0].count)
    }
    if result.hasSuffix(",") { result.removeLast() }
    return result
  }

  private static let present: [String: String] = [
    "opening": "open", "launching": "launch", "starting": "start", "bringing": "bring",
    "pulling": "pull", "showing": "show", "switching": "switch", "taking": "take",
    "going": "go", "moving": "move", "making": "make", "setting": "set", "playing": "play",
    "minimizing": "minimize", "maximizing": "maximize", "closing": "close", "scrolling": "scroll",
    "muting": "mute", "unmuting": "unmute", "copying": "copy", "pasting": "paste",
    "reopening": "reopen", "selecting": "select", "refreshing": "refresh", "reloading": "reload"
  ]

  private static func expandGerund(_ text: String) -> String {
    let first = text.prefix { $0 != " " }
    if let base = present[String(first)] { return base + text.dropFirst(first.count) }
    return text
  }

  private static func looksLikeLiteral(_ key: String) -> Bool {
    draftRequest.matches(key) || key == "type" || key.hasPrefix("type ") || key == "insert" || key.hasPrefix("insert ")
      || key.hasPrefix("replace selected text") || key.hasPrefix("replace the selected text")
  }

  static func quotedTyping(_ value: String) -> String? {
    guard value.lowercased().hasPrefix("type ") else { return nil }
    return unquote(String(value.dropFirst(5)))
  }

  private static func insertion(_ match: [String]) -> LiveRoute {
    let replace = match[1].lowercased().hasPrefix("replace ")
    let body = match[3].trimmingCharacters(in: .whitespaces)
    let explicit = !match[2].isEmpty
    let literal: String
    if let quoted = unquote(body) {
      literal = quoted
    } else if !replace, !explicit, let said = spokenPayload.match(body)?[1], !containsQuote(said) {
      // Speech has no quotation marks: "type a note saying I need milk" names its text.
      guard said.utf8.count <= 512, !compound.matches(said), !followup.matches(said),
        !sensitiveQuery.matches(said), !credentials.matches(said) else {
        return .clarify("Say the exact text to type after \"type\".")
      }
      literal = said.prefix(1).uppercased() + said.dropFirst()
    } else {
      guard !containsQuote(body) else { return malformed }
      if !explicit {
        // "Type John in the name field" names a destination, not literal text.
        if placedPayload.matches(body) { return .planner }
        guard body.utf8.count <= 512, !body.hasSuffix("?"), !compound.matches(body),
          !correction.matches(body), !negation.matches(body), !condition.matches(body),
          !followup.matches(body), !indirect.matches(body), !typedTask.matches(body),
          !sensitiveQuery.matches(body) else {
          return .clarify("Say \"type\" followed by the exact words, or \"type a note saying\" and the words.")
        }
      }
      literal = body
    }
    return checked(replace ? .replaceSelection(literal) : .insert(literal))
  }
}

private extension LiveRouter {
  static let counts = [
    "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
    "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
    "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20,
    "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    "one hundred": 100, "a hundred": 100
  ]

  static func number(_ source: String) -> Int? {
    if !source.isEmpty && source.utf8.count <= 5 && source.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
      return Int(source)
    }
    if let value = counts[source] { return value }
    let pair = source.split(omittingEmptySubsequences: false) { $0 == " " || $0 == "-" || $0 == "‑" }
    guard pair.count == 2, let tens = counts[String(pair[0])], let ones = counts[String(pair[1])],
          (20...90).contains(tens), tens % 10 == 0, (1...9).contains(ones) else { return nil }
    return tens + ones
  }

  static let duration = Pattern(#"^(?:wait|pause|hold on|hang on)(?: for)? (.+?) (seconds?|secs?|minutes?|mins?|hours?|hrs?)$"#)
  static let stopSeparator = Pattern(#"(?:, *(?:and |then )?|[.!] +| +(?:and |then ))"#)
  static func control(_ key: String) -> LiveRoute? {
    if let immediate = controls[key] { return .control(immediate) }
    if key.hasPrefix("stop") || key.hasPrefix("cancel") || key.hasPrefix("abort") || key.hasPrefix("emergency ") {
      let clauses = stopSeparator.split(key) { _, _ in true }
      if clauses.count > 1, clauses.allSatisfy({ controls[$0] == .stop || controls[$0] == .cancel }) {
        return .control(clauses.contains { controls[$0] == .stop } ? .stop : .cancel)
      }
    }
    guard ["wait ", "pause ", "hold on ", "hang on "].contains(where: key.hasPrefix),
          let m = duration.match(key) else { return nil }
    let multiplier = m[2].hasPrefix("h") ? 3600 : m[2].hasPrefix("m") ? 60 : 1
    guard let n = m[1] == "a" || m[1] == "an" ? 1 : number(m[1]), (1...86_400).contains(n * multiplier)
    else { return .clarify("Choose a wait between one second and 24 hours.") }
    return .control(.wait(n * multiplier))
  }

  static let repeats = Pattern(#"^(.+?) (twice|once|[a-z0-9-]+ times?)$"#)
  static let smallStep = Pattern(#"^(.+) (?:a little|a bit|a notch|one notch|slightly)$"#)
  static let volume = Pattern(#"^(?:(set|change|adjust|turn(?: up| down)?|bring|increase|decrease|raise|lower|reduce) )?(?:(?:the|my) )?(?:system |output )?(?:volume|sound level|audio level)( to| at| level to| up to| down to)? (.+?)(?: ?%| percent| per cent)?$"#)
  static let tabs = Pattern(#"^(?:open(?: up)? |make |create |add |give me )?(.+?) (?:(?:new|fresh) )?(?:browser )?tabs?$"#)
  static let scroll = Pattern(#"^(?:scroll|page|move(?= .+ (?:pages?|screens?)$)) (up|down)(?: (?:by )?(.+?)(?: (times?|lines?|notches?|steps?|pages?|screens?))?)?$"#)

  static func quantity(_ key: String) -> LiveRoute? {
    if ["turn ", "bring ", "increase ", "decrease ", "raise ", "lower ", "reduce "].contains(where: key.hasPrefix),
       let m = smallStep.match(key),
       let route = fixed[m[1]], route == .actions([.media(.louder)]) || route == .actions([.media(.quieter)]) {
      return route
    }
    if let m = volume.match(key) {
      if compound.matches(key) { return nil }
      if m[2] == " up to" || m[2] == " down to" {
        guard ["turn", "bring", ""].contains(m[1]) else { return malformed }
      }
      if ["increase", "decrease", "raise", "lower", "reduce", "turn up", "turn down", "bring"].contains(m[1]), !m[2].hasSuffix(" to") {
        return .clarify("What volume should I set?")
      }
      guard let n = number(m[3]), (0...100).contains(n) else { return .clarify("Choose a volume from 0 to 100 percent.") }
      return .actions([.volume(n)])
    }
    if let m = repeats.match(key), case .actions(let actions) = fixed[m[1]], let base = actions.first,
       [.browser(.newTab), .browser(.zoomIn), .browser(.zoomOut), .browser(.previousTab), .browser(.nextTab),
        .media(.louder), .media(.quieter), .media(.brighter), .media(.dimmer)].contains(base) {
      let count = m[2] == "once" ? 1 : m[2] == "twice" ? 2 : number(String(m[2].prefix { $0 != " " }))
      guard let count, (1...sequenceLimit).contains(count) else { return malformed }
      return .actions(Array(repeating: base, count: count))
    }
    if key.hasPrefix("scroll ") || key.hasPrefix("page ") || key.hasPrefix("move ") {
      guard let m = scroll.match(key) else { return nil }
      let sign = m[1] == "up" ? -1 : 1
      let unit: Int
      switch m[3] {
      case "time", "times": unit = 3
      case "page", "pages", "screen", "screens": unit = 6
      default: unit = 1
      }
      let n: Int
      switch m[2] {
      case "": n = key.hasPrefix("page ") ? 6 : 3
      case "once": n = 3
      case "twice": n = 6
      case "a", "one full", "a full": n = unit
      case "a little", "a bit", "slightly", "a little bit", "a tiny bit": n = 1
      case "a lot": n = 10
      case "half a", "half":
        guard unit == 6 else { return nil }
        n = 3
      default:
        guard let amount = number(m[2]) else { return nil }
        n = amount * unit
      }
      guard (1...30).contains(n) else { return .clarify("Choose between 1 and 30 scroll steps.") }
      let wholePages = n.isMultiple(of: 6) && (unit == 6 || key.hasPrefix("page ") && m[2].isEmpty)
      return .actions([.scroll(n * sign, byPage: wholePages)])
    }
    if (key.hasSuffix(" tab") || key.hasSuffix(" tabs")), let m = tabs.match(key), !compound.matches(key) {
      guard let n = number(m[1]) else {
        return m[1].first?.isNumber == true || m[1].hasPrefix("-") ? malformed : nil
      }
      guard (1...sequenceLimit).contains(n) else { return .clarify("Open between one and ten tabs at once.") }
      return .actions(Array(repeating: .browser(.newTab), count: n))
    }
    return nil
  }

  static let open = Pattern(#"^(?:open(?: up)?|launch|start(?: up)?|fire up|activate|bring up|pull up|go to|navigate to|take me (?:over )?to|get me back to|jump to|jump (?:back )?into|switch (?:me )?(?:over )?to|visit|show me|show|focus(?: on)?|bring to front|open up in finder|go into|re-?open) (?:(?:the|my) )?(.+?)(?: again| back up)?$"#)
  static let bring = Pattern(#"^(?:bring|move) (?:(?:the|my) )?(.+?) (?:to the front|to front|to the foreground|forward|up)$"#)
  static let getOpen = Pattern(#"^get (?:(?:the|my) )?(.+?) (?:open|running)$"#)
  static let activate = Pattern(#"^make (?:the )?(.+?) (?:the )?active (?:app|application)$"#)
  static let pane = Pattern(#"^(?:open|go to|show|take me to|navigate to|open up|launch) (?:(?:the|my) )?(?:system settings (?:for |to )?)?(.+?)(?: (?:settings|preferences|settings pane|pane|in system settings|in settings))$"#)
  static let folderPath = Pattern(#"^(?:open|open up|go to|show|reveal) (?:(?:the |my )?folder (?:at )?)?((?:~/|/).+?)(?: in finder)?$"#)
  static let link = Pattern(#"^(?:open(?: up)?|visit|go to|navigate to|take me to|browse to|go online to) (?:(?:the )?(?:website|site) )?(\S+)$"#)

  /// "Quit Spotify", "quit the Spotify app", "close the Spotify app",
  /// "close Spotify": one running catalog app by its whole name or alias.
  /// Never Finder or a protected app, never a name that is also a folder
  /// ("close music" may mean the Music folder), never "the <name>" without
  /// "app" ("close the preview" is a pane), never "exit" ("exit Zoom" may
  /// mean a meeting), never an unknown name ("close the report" is a
  /// document). "Close" on a browser means a window or tab: the screen
  /// planner decides; only "quit <browser>" quits it.
  static let quit = Pattern(#"^(quit|close) (?:the (.+?) (?:app|application)|(.+?)(?: (?:app|application))?)$"#)
  static func quitRoute(_ key: String) -> LiveRoute? {
    guard let match = quit.match(key) else { return nil }
    let spoken = match[2].isEmpty ? match[3] : match[2]
    guard !spoken.hasPrefix("the "), !spoken.hasPrefix("my "), let name = applications[spoken],
          folders[spoken] == nil, folders[name.lowercased()] == nil, name != "Finder",
          !(LiveAppCatalog.identifiers[name.lowercased()] ?? []).contains(where: LiveAppCatalog.protectedApps.contains),
          match[1] == "quit" || !browsers.contains(name)
    else { return nil }
    if isRunning(name) { return .actions([.quitApp(name)]) }
    // "Close notes" may still mean something on the screen of another app.
    guard match[1] == "quit" || !match[2].isEmpty || key.hasSuffix(" app") || key.hasSuffix(" application")
            || (spoken == name.lowercased() && !ordinaryNames.contains(name)) else { return nil }
    return .clarify("\(name) isn’t open.")
  }
  static let ordinaryNames: Set<String> = [
    "Mail", "Messages", "Maps", "Notes", "Books", "Calendar", "Reminders", "Photos", "Music", "Podcasts", "TV", "Contacts",
    "Preview", "Calculator", "Dictionary", "Clock", "Weather", "Home", "Shortcuts", "Numbers", "Pages", "Stocks", "News",
    "Terminal", "Simulator", "Console", "Cursor", "Docker", "Notion", "Signal", "Zoom", "Warp", "System Settings", "Keynote",
    "Freeform", "Slack", "Time Machine", "Screen Sharing"
  ]

  /// Two steps on one thing: "open and close Finder", "close Spotify and reopen it".
  static let openAndClose = Pattern(#"^open(?: up)?,? (?:and(?: then)?|then) close (?:(?:a |the |another )?(?:new )?(?:browser )?(tab)|(?:the )?(finder)(?: app)?)$"#)
  static let closeAndReopen = Pattern(
    #"^((?:close|quit) .+?),? (?:and(?: then)?|then) (?:re-?open|re-?launch|restart|open|launch|start) it(?: again| back up)?$"#)
  static func pair(_ key: String) -> LiveRoute? {
    if let match = openAndClose.match(key) {
      return .actions(match[1].isEmpty ? [.openApp("Finder"), .window(.closeWindow)] : [.browser(.newTab), .browser(.closeTab)])
    }
    guard let first = closeAndReopen.match(key)?[1], let match = quit.match(first),
          let name = applications[match[2].isEmpty ? match[3] : match[2]] else { return nil }
    switch quitRoute(first) {
    case .actions(let actions): return .actions(actions + [.openApp(name)])
    case .clarify: return .actions([.openApp(name)])  // It is closed already.
    default: return nil
    }
  }

  /// "Go to cnbc.com, hgtv.com, and ign.com": each one a real address or a named site.
  static let visitList = Pattern(
    #"^(?:open(?: up)?|visit|go(?: over)? to|navigate to|take me to|browse to|pull up|bring up|show me|head(?: over)? to|load(?: up)?) (.+)$"#)
  static let listSeparator = Pattern(#",? (?:and(?: then)?|then) |, "#)
  static func visits(_ raw: String) -> LiveRoute? {
    guard let list = visitList.match(strippedPayload(raw))?[1] else { return nil }
    let places = listSeparator.split(list) { _, _ in true }
    guard (2...sequenceLimit).contains(places.count) else { return nil }
    var actions: [LiveAction] = []
    for place in places {
      guard case .actions(let visit)? = visitRoute("go to " + place.trimmingCharacters(in: .whitespaces)) else { return nil }
      actions += visit
    }
    return .actions(actions)
  }

  /// Playback of the player in front: "it" is what it plays. With another
  /// app in front the same words can mean a video there, for the planner.
  static let playback = Pattern(
    #"^(?:(pause|stop playing) (?:it|that|this|(?:(?:the|this|that|my) )?(?:track|song|music))|stop (?:(?:the|this|that|my) )?(?:music|song|track|playback)|stop playing|(unpause)(?: it| that| (?:the |this )?(?:music|song|track))?)$"#)
  static let namedPlayback = Pattern(#"^(pause|stop|unpause|resume) (spotify|apple music)$"#)
  static func playbackRoute(_ key: String) -> LiveRoute? {
    if let match = namedPlayback.match(key), let name = applications[match[2]], isRunning(name),
       !isRunning(name == "Spotify" ? "Music" : "Spotify") {
      return .actions([.media(["pause", "stop"].contains(match[1]) ? .pause : .play)])
    }
    guard let match = playback.match(key), playerInFront() else { return nil }
    return .actions([.media(match[2].isEmpty ? .pause : .play)])
  }

  /// "Close Finder" means its window: Finder itself is never quit.
  static let finderWindow = Pattern(#"^close (?:the )?(?:mac )?finder(?: app)?$"#)

  /// "Open a new tab and close it": only what the clause just before opened.
  static func closeIt(_ clause: String, after last: LiveAction?) -> LiveRoute? {
    guard ["close it", "close that", "close it again"].contains(clause) else { return nil }
    switch last {
    case .browser(.newTab): return .actions([.browser(.closeTab)])
    case .openApp("Finder"), .window(.newWindow): return .actions([.window(.closeWindow)])
    default: return nil
    }
  }

  static let appWindow = Pattern(
    #"^close (?:the |my )?(.+?)(?:['’]s)? (?:front |frontmost |current |active |open )?window$"#)

  /// "Close the Finder window": bring that running app forward, then close
  /// its front window, like "close this window" (the same review and window
  /// evidence). Not for protected apps, or an app that is not running.
  static func appWindowRoute(_ key: String) -> LiveRoute? {
    guard let spoken = finderWindow.matches(key) ? "finder" : appWindow.match(key)?[1], let name = applications[spoken],
          !(LiveAppCatalog.identifiers[name.lowercased()] ?? []).contains(where: LiveAppCatalog.protectedApps.contains),
          isRunning(name) else { return nil }
    let actions: [LiveAction] = [.openApp(name), .window(.closeWindow)]
    return actions.allSatisfy(\.isValid) ? .actions(actions) : nil
  }

  static func destination(_ key: String) -> LiveAction? {
    if key.hasPrefix("make "), let name = activate.match(key)?[1], let app = applications[name] { return .openApp(app) }
    let candidate = open.match(key) ?? bring.match(key) ?? getOpen.match(key)
    guard let match = candidate else { return nil }
    var name = match[1]
    let inFinder = name.hasSuffix(" in finder")
    if inFinder { name.removeLast(" in finder".count) }
    let isFolder = name.hasSuffix(" folder") || name.hasSuffix(" directory")
    let isApp = name.hasSuffix(" app") || name.hasSuffix(" application") || name.hasSuffix(".app")
    if isFolder || isApp {
      if name.hasSuffix(".app") { name.removeLast(4) }
      else if let i = name.lastIndex(of: " ") { name = String(name[..<i]) }
    }
    if isFolder && ["download", "document", "application", "picture", "movie"].contains(name) { name += "s" }
    if !isApp, (isFolder || inFinder || name != "music"), let folder = folders[name] {
      return .openFolder(folder)
    }
    if inFinder { return nil }
    if !isFolder, let app = applications[name] { return .openApp(app) }
    return nil
  }

  static let searchFile = Pattern(#"^(?:find|search for|look for) (?:(?:the|a) )?(?:file|folder)(?: called| named)? (.+)$"#)
  static let revealFile = Pattern(#"^(?:reveal|show) (?:the file |file )?((?:~/|/).+?) in finder$"#)
  static let createFolder = Pattern(#"^(?:make|create|add) (?:a )?(?:new )?folder (?:called|named) (.+)$"#)
  static let renameFile = Pattern(#"^rename (?:(?:the|my|a) )?(?:(?:selected|this|that) )?(?:item|file|folder|selection|it|this|that) to (.+)$"#)
  static let webSearch = Pattern(#"^(?:search(?: the web| the internet| online)? for|google|look up|web search for) (.+)$"#)
  static let trailingWebScope = Pattern(#"^(.+?) (?:on the (?:web|internet)|online)[.!]?$"#)
  static let embeddedSearch = Pattern(#"(?:\b(?:and|then)|[,;.]) +(?:google|web search for|look up|search(?: the web| the internet| online)? for) "#)
  static let withdrawal = Pattern(#"(?:[,;.!—–] *| )(?:i(?:'ve)? changed my mind|hold off|never ?mind|scratch that|forget (?:it|that|that request|i asked)|cancel (?:it|that|this|(?:the|that|this) (?:search|request|action|command))|stop (?:it|that|everything)|no wait|do nothing|(?:don't|do not) do (?:it|that))(?: for now)?$"#)
  // Standalone stop words can be a search term. A new clause withdrawing
  // the request takes precedence, but a closing quote keeps a literal intact.
  static let interrupted = Pattern(
    #"(?:[,;.!—–] *| (?:and |and then |then ))(?:(?:wait|no|actually|please)[, ]+){0,3}(?:stop|cancel|abort|"# +
    #"i (?:have changed|change) my mind|i take (?:it|that) back|(?:disregard|ignore|abort|cancel|belay) (?:that|this|(?:the|that|this|my) (?:last |previous )?(?:request|action|command|instruction))|"# +
    #"scratch (?:that|the) (?:last )?part|i(?:'ve)? changed my mind about (?:it|that))(?: now| please| immediately)?$"#)
  static let cancelledSearch = Pattern(#"\b(?:never ?mind|scratch that|forget it|cancel (?:that|the search)|(?:do not|don't|dont) (?:search|google|look up))\b|[,—–] *(?:stop|cancel|no|don't|dont|do not)$"#)
  static let scopedSearch: Pattern = {
    let apps = applications.keys.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|")
    return Pattern(#"\b(?:locally|offline|(?:in|inside|on|using|within|via|from|across|under) (?:(?:the|my|our|this|current|active|selected|local|sent) )*(?:\#(apps)|documents?|window|app|tab|folders?|files?|inbox|e-?mails?|messages?|chats?|drafts?|page|mac|computer|device|downloads|desktop|(?:hard )?drive|disk|icloud|project|workspace|threads?|conversations?|bookmarks?|clipboard))\b"#)
  }()
  static let searchTerms = Pattern(#"\b(?:(?:copy|cut) and paste|find and replace|save and close|open and close|play and pause|undo and redo)\b"#)
  static let findOnPage = Pattern(#"^(?:find|search for|look for) (.+?) (?:on|in) (?:this |the |the current |current )?page[.!]?$"#)
  static let findOnPageFirst = Pattern(#"^(?:find|search) (?:in |on )?(?:this |the |the current )?page(?: for)?:? (.+)$"#)
  static let conversationWord = Pattern(#"\b(?:project|conversation|chat|thread)\b"#)
  static let client = applications.filter { $0.value == "ChatGPT" || $0.value == "Codex" }
    .keys.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|")
  static let inClient = Pattern("^(.+) (?:in|on|using) (?:the )?(\(client))(?: app)?$")
  static let clientFirst = Pattern("^(?:in|on|using) (?:the )?(\(client))(?: app)?,? (.+)$")
  static let projectVerb = "^(?:open|show|go to|switch to|select) (?:the |my )?(?:(\(client)) )?"
  static let chatVerb = "^(?:open|select|resume|switch to|go to|reopen) (?:the |my )?(?:(\(client)) )?"
  static let project = Pattern(projectVerb + "project (?:called |named )?(.+)$")
  static let projectSuffix = Pattern(projectVerb + "(.+?)(?: (\(client)))? project$")
  static let chat = Pattern(chatVerb + "(?:conversation|chat|thread) (?:called |named )?(.+)$")
  static let chatSuffix = Pattern(chatVerb + "(.+?)(?: (\(client)))? (?:conversation|chat|thread)$")
  static let newChat = Pattern("^(?:(?:open|create|start|make) )?(?:(\(client)) )?(?:a )?new (?:(\(client)) )?(?:conversation|chat|thread)$")
  static let ambiguousTitle = Pattern(#"\b(?:in|on|via|inside|using|with|from|called|named|codex|chatgpt|chat|thread|conversation|project|and|then)\b"#)
  static let unclearClient = Pattern(#"^(?:open|show|switch to|go to|select|resume|reopen|start|create|make|new) .*\b(?:in|on|via|using|codex|chatgpt|chat gpt)\b"#)
  static let openRepo = Pattern(#"^open (?:the |my )?(?:(?:project|repo|repository)(?: at)? )?((?:~/|/).+?)(?: (?:in|with) (.+))?$"#)
  static let recipe = Pattern(#"^(?:run|start) (?:the |an |a )?(?:approved |authorized |registered )(build|test suite|tests|test|recipe)(?: (?:called |named )?(.+))?$"#)

  static let incompleteFinderSearch = Pattern(#"^(?:find|search for|look for) (?:(?:the|a) )?(?:file|folder)(?: called| named)?[.!]?$"#)
  static let sensitiveQuery = Pattern(credentialNames + #"|://|^(?:file|javascript|data|mailto):|\b(?:my|the|this|system|your) clipboard\b"#)
  static let browsers: Set<String> = ["Safari", "Google Chrome", "Firefox", "Microsoft Edge", "Brave Browser",
      "Arc", "Opera", "Vivaldi", "Safari Technology Preview", "Chromium"]

  static func checkedLiteral(_ text: String, _ action: (String) -> LiveAction) -> LiveRoute {
    if let content = unquote(text) { return checked(action(content)) }
    guard !containsQuote(text), !followup.matches(text), !condition.matches(text) else { return malformed }
    return checked(action(text))
  }

  static func searchPayload(_ raw: String) -> LiveRoute? {
    let verb = raw.prefix { $0 != " " }.lowercased()
    guard ["search", "google", "look", "find", "web"].contains(verb) else { return nil }
    if incompleteFinderSearch.matches(raw) { return malformed }
    if searchFile.matches(raw) { return nil }
    // A trailing page scope already bounds the literal. A bare "find on
    // page" command must not consume a later qualifier or instruction.
    if let m = findOnPage.match(raw) {
      return checked(.findOnPage(unquote(m[1]) ?? m[1]))
    }
    if let m = findOnPageFirst.match(raw) { return checkedLiteral(m[1], LiveAction.findOnPage) }
    if let m = webSearch.match(raw) {
      // Strip a final explicit scope without normalizing query spelling or punctuation.
      let query = trailingWebScope.match(m[1])?[1] ?? m[1]
      if let quoted = unquote(query) { return checked(.webSearch(quoted)) }
      // An app-scoped query must not silently leave the device. Preserve
      // explicit quoted literals and page searches handled above.
      if let scope = appScope.match(query), !containsQuote(query), let app = applications[scope[2].lowercased()],
         !cancelledSearch.matches(normalized(scope[1])), !sensitiveQuery.matches(scope[1]) {
        if players.contains(app) { return .planner }
        if case .actions(let search)? = searchPayload("search the web for " + scope[1]) { return .actions([.openApp(app)] + search) }
      }
      let terms = normalized(query)
      guard !cancelledSearch.matches(terms), !scopedSearch.matches(terms) else { return negative }
      let remainder = searchTerms.replace(query, with: "term")
      if let separator = compound.match(remainder)?.first {
        return separator.localizedCaseInsensitiveContains("then") ? nil : malformed
      }
      guard !condition.matches(remainder), !followup.matches(remainder), !containsQuote(query) else { return malformed }
      return checked(.webSearch(query))
    }
    return nil
  }

  private static let spotifyForms: [Pattern] = {
    let app = "(?:the )?(?:\(names { $0 == "Spotify" }))(?: app)?"
    let verb = "(search for|search|look up|look for|find)"
    return [
      Pattern("^(search)(?: on| in)? \(app) for (.+?)[.!?]?$"),
      Pattern("^\(verb) (.+) (?:on|in|using) \(app)[.!?]?$"),
      Pattern("^(?:on|in|using) \(app),? \(verb) (.+?)[.!?]?$")
    ]
  }()
  private static let spotifyThen = Pattern(
    "^(?:search for|search|look up|look for|find) .+ (?:on|in|using) (?:the )?(?:\(names { $0 == "Spotify" }))(?: app)?,? and .+$")
  private static let spotifyFront = Pattern("^(search for|find) (.+?)[.!?]?$")
  /// Said of music whatever came before: "songs by Radiohead", "the artist Radiohead".
  private static let musicShaped = Pattern(
    #"^(?:(?:the|an?) )?(?:artist|singer|band|album|song|track|playlist) .+|^(?:songs?|music|albums?|tracks?) (?:by|from) .+|.+ (?:album|playlist|discography)$"#)
  /// "the artist Radiohead", "a song called Creep": the name alone.
  private static let namedMusic = Pattern(
    #"^(?:(?:the|an?) )?(?:(?:artist|singer)(?: called| named)?|(?:band|song|track|album|playlist|podcast) (?:called|named)) (.+)$"#)
  /// No name to search for ("another artist"): a choice for the planner.
  private static let vagueMusic = Pattern(
    #"^(?:(?:the|an?|my|this|that|some|any|another|other|new|good|different|more|random|first|next|same) )*(?:artists?|singers?|bands?|musicians?|songs?|tracks?|albums?|playlists?|podcasts?|music|ones?|shows?|episodes?|something|anything|someone|it|this|that|them|him|her)(?: else)?$"#)
  /// "Find" is also said of things on the screen, and of questions.
  private static let vagueFind = Pattern(
    #"^(?:me|out|my|your|some|any|another|something|it|this|that|these|an?|where|who|what|how|which|whether|similar|more|new|the (?:button|menu|settings?|window|search|play|first|last|next|lyrics|queue|current))\b|\b(?:button|menu|settings?|page|tab|window|lyrics|queue)$"#)
  private static let ownMusic = Pattern(
    #"\b(?:in|on|from) (?:(?:my|your|the|this|current) )*(?:library|playlists?|liked songs|queue|collection)$|\b(?:on|in|at) (?:\#(sites.keys.sorted().joined(separator: "|")))(?:\.com)?$"#)

  /// "Search online for Blue on Spotify": two places at once.
  private static let webScoped = Pattern(#"^(?:online|the web|the internet) for "#)
  static let thenPlay = Pattern(#"^(.+?),? (?:and(?: then)?|then) (play(?: .+?)?)[.!]?$"#)

  /// A search in Spotify for one plain name. Anything else (two steps, a
  /// condition, a quote, no real name) keeps the route it had.
  static func spotifySearch(_ raw: String, inFront: Bool, recent: Bool) -> LiveRoute? {
    guard !searchFile.matches(raw), !findOnPage.matches(raw), !findOnPageFirst.matches(raw),
          !sensitiveQuery.matches(raw) else { return nil }
    // "... on Spotify and play it": two steps on its screen, for the planner.
    let whole = normalized(raw)
    if spotifyThen.matches(raw), !followup.matches(whole), !cancelledSearch.matches(whole), !containsQuote(raw) { return .planner }
    guard let match = spotifyForms.lazy.compactMap({ $0.match(raw) }).first
            ?? (recent || inFront ? spotifyFront.match(raw) : nil).flatMap({ recent || musicShaped.matches($0[2]) ? $0 : nil })
    else { return nil }
    var query = match[2].trimmingCharacters(in: .whitespaces)
    if let quoted = unquote(query) { query = quoted }
    else {
      if let name = namedMusic.match(query)?[1] { query = name }
      else if match[1].lowercased() == "find", vagueFind.matches(query) { return nil }
      let terms = normalized(query)
      if vagueMusic.matches(terms) || webScoped.matches(terms) { return .planner }
      guard !containsQuote(query), !ownMusic.matches(terms), !trailingWebScope.matches(query),
            !compound.matches(query), !followup.matches(terms), !condition.matches(terms),
            !cancelledSearch.matches(terms), !scopedSearch.matches(terms) else { return nil }
    }
    return spotifyURL(query).map { .actions([.url($0)]) }
  }

  static let commonWebSuffixes: Set<String> = [
    "com", "org", "net", "gov", "edu", "mil", "int", "info", "biz", "museum", "travel", "name", "coop",
    "design", "tech", "dev", "cloud", "online", "site", "shop", "store", "xyz", "news", "space", "studio",
    "social", "blog", "wiki", "one", "live", "world", "systems", "tools", "digital", "company", "agency", "software",
    "io", "co", "me", "ai", "tv", "us", "ca", "uk", "au", "de", "fr", "ch", "nl", "it", "es", "se",
    "br", "dk", "fi", "cn", "in", "nz", "jp", "kr", "mx", "no", "be", "za", "eu", "to", "gg", "cc"
  ]
  static let fileSuffixes: Set<String> = [
    "app", "sh", "command", "pkg", "dmg", "zip", "iso", "py", "swift", "pdf", "txt", "json", "md", "csv",
    "png", "gif", "jpg", "jpeg", "webp", "tiff", "heic", "mp3", "mp4", "mov", "m4a", "doc", "docx", "xls",
    "xlsx", "ppt", "pptx", "pages", "numbers", "key", "html", "css", "js", "plist", "log", "webloc", "url",
    "exe", "bat", "zsh", "bash", "keychain", "p12", "pem", "env", "bak", "sql", "db", "jar", "rb", "rtf"
  ]
  static let players: Set<String> = ["Spotify", "Music", "Podcasts", "TV"]
  private static func names(where test: (String) -> Bool) -> String {
    applications.filter { test($0.value) }.keys.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|")
  }
  static let appScope = Pattern("^(.+) (?:in|on|using|with) (?:the )?(\(names { players.contains($0) || browsers.contains($0) }))(?: app)?[.!?]?$")
  static let playerFirst = Pattern("^(?:in|on|using) (?:the )?(?:\(names(where: players.contains)))(?: app)?,? ")

  /// "Open a new tab in Safari", "go to cnbc.com in Chrome": that browser
  /// first, then the one tab, page or address command.
  static let inBrowser = Pattern("^(.+) (?:in|on|using|with) (?:the )?(\(names(where: browsers.contains)))(?: app| browser)?[.!?]?$")
  static func browserScoped(_ key: String, raw: String) -> LiveRoute? {
    guard let match = inBrowser.match(strippedPayload(raw)), !compound.matches(match[1]), !containsQuote(match[1]),
          let app = applications[match[2].lowercased()] else { return nil }
    let body = normalized(match[1])
    guard case .actions(let actions)? = fixed[body] ?? parameterized(body, raw: match[1]), actions.count == 1 else { return nil }
    switch actions[0] {
    case .browser, .url: return .actions([.openApp(app)] + actions)
    default: return nil
    }
  }

  /// Well-known sites people name without an address. Whole names only.
  static let sites = [
    "cnbc": "cnbc.com", "hgtv": "hgtv.com", "ign": "ign.com", "cnn": "cnn.com", "espn": "espn.com", "bbc": "bbc.com",
    "youtube": "youtube.com", "reddit": "reddit.com", "wikipedia": "wikipedia.org", "amazon": "amazon.com",
    "ebay": "ebay.com", "github": "github.com", "google": "google.com", "netflix": "netflix.com"
  ]
  /// Casual verbs: only a real address or a named site is taken. Anything
  /// else ("pull up report.pdf") keeps its own route. A bare "open <name>"
  /// may be an installed app, so there the name needs "website".
  static let visit = Pattern(
    #"^(open(?: up)?|visit|go(?: over)? to|navigate to|take me to|browse to|pull up|bring up|show me|head(?: over)? to|load(?: up)?) (?:the )?(.+?)( (?:website|web site|site|home ?page))?$"#)
  static let spelledLetters = Pattern(#"^(?:[a-z][. ]+){2,}[a-z]\.?(?= dot |$|\.[a-z]{2,}$)"#)
  static func visitRoute(_ text: String) -> LiveRoute? {
    guard let match = visit.match(text) else { return nil }
    var place = match[2]
    if let letters = spelledLetters.match(place)?[0] {
      place = letters.filter(\.isLetter) + place.dropFirst(letters.count)
    }
    place = place.replacingOccurrences(of: " dot ", with: ".", options: .caseInsensitive)
    if place.contains(".") { return webURL(place).map { .actions([.url($0)]) } }
    guard !match[1].lowercased().hasPrefix("open") || !match[3].isEmpty, let host = sites[place.lowercased()],
          let url = webURL(host) else { return nil }
    return .actions([.url(url)])
  }

  static let spokenDomain = Pattern(#"^(?:open|visit|go to|navigate to|take me to|browse to) ((?:[a-z0-9-]+ dot )+[a-z]{2,12})$"#)

  static func parameterized(_ key: String, raw: String) -> LiveRoute? {
    let stripped = strippedPayload(raw)
    if let m = spokenDomain.match(key) {
      guard let url = webURL(m[1].replacingOccurrences(of: " dot ", with: ".")) else { return malformed }
      return .actions([.url(url)])
    }
    if let m = link.match(stripped) {
      let dest = m[1]
      if dest.contains("://") || dest.contains(".") || dest.contains(":") {
        if dest.hasPrefix("/") || dest.hasPrefix("~/") { return nil }
        if let url = webURL(dest) { return .actions([.url(url)]) }
        return malformed
      }
    }
    if let route = visitRoute(stripped) { return route }
    if let leading = clientFirst.match(stripped), conversationWord.matches(leading[2]) {
      guard !compound.matches(leading[2]) else { return malformed }
      return conversationRoute(leading[2], leading: leading[1]) ?? malformed
    }
    guard !compound.matches(raw) || unquoteAfterVerb(raw) else { return nil }
    if let m = recipe.match(stripped) {
      if !m[2].isEmpty { return checkedLiteral(m[2], LiveAction.runRecipe) }
      guard m[1].lowercased() != "recipe" else { return malformed }
      return .actions([.runRecipe(m[1].lowercased() == "build" ? "build" : "test")])
    }
    if let m = openRepo.match(raw) {
      if !m[2].isEmpty {
        guard let editor = applications[normalized(m[2])], editors.contains(editor) else { return malformed }
        return checked(.openProject(m[1], editor: editor))
      }
      if ["open project ", "open repo ", "open repository ", "open the project ", "open my project "].contains(where: key.hasPrefix) {
        return checked(.openProject(m[1], editor: nil))
      }
    }
    if let m = revealFile.match(raw) { return checked(.revealFile(m[1])) }
    if let m = createFolder.match(stripped) { return checkedLiteral(m[1], LiveAction.newFolder) }
    if let m = renameFile.match(stripped) { return checkedLiteral(m[1], LiveAction.rename) }
    if let m = searchFile.match(stripped) { return checkedLiteral(m[1], LiveAction.findFile) }
    return conversationRoute(stripped)
  }

  /// Qualifiers constrain the app used for the next navigation. A conflicting
  /// pair must never silently fall back to whichever app happened to have focus.
  static func conversationRoute(_ text: String, leading: String = "") -> LiveRoute? {
    guard conversationWord.matches(text) else { return nil }
    let suffix = inClient.match(text)
    let body = suffix?[1] ?? text
    func scoped(_ qualifiers: [String], _ action: LiveAction) -> LiveRoute {
      var app: String?
      for raw in qualifiers + [suffix?[2] ?? "", leading] where !raw.isEmpty {
        guard let name = applications[raw.lowercased()], app == nil || app == name else { return malformed }
        app = name
      }
      guard action.isValid else { return malformed }
      return .actions((app.map { [.openApp($0)] } ?? []) + [action])
    }
    if let match = newChat.match(body) { return scoped([match[1], match[2]], .newConversation) }
    func named(_ match: [String], _ action: (String) -> LiveAction) -> LiveRoute {
      let raw = match[2].trimmingCharacters(in: .whitespaces)
      let title: String
      if let quoted = unquote(raw) { title = quoted }
      else {
        guard !containsQuote(raw), !ambiguousTitle.matches(raw), !followup.matches(raw),
          !condition.matches(raw), !raw.contains("/"), !raw.contains(":") else { return malformed }
        title = raw
      }
      return scoped([match[1], match.count > 3 ? match[3] : ""], action(title))
    }
    if let match = project.match(body) ?? projectSuffix.match(body) { return named(match, LiveAction.project) }
    if let match = chat.match(body) ?? chatSuffix.match(body) { return named(match, LiveAction.conversation) }
    return suffix != nil || unclearClient.matches(text) ? malformed : nil
  }

  static func checked(_ action: LiveAction) -> LiveRoute {
    action.isValid ? .actions([action]) : malformed
  }

  static func strippedPayload(_ value: String) -> String {
    var text = value.trimmingCharacters(in: .whitespaces)
    if let last = text.last, ".!?".contains(last), !text.contains("://"),
      !text.contains("/"), !text.contains("#"), !text.contains("?") { text.removeLast() }
    if let ending = suffix.match(text) { text.removeLast(ending[0].count) }
    return text
  }

  static func unquote(_ value: String) -> String? {
    guard value.count >= 2, let first = value.first, let last = value.last,
          let end = [Character("\""): Character("\""), "'": "'", "“": "”", "‘": "’", "«": "»"][first]
      else { return nil }
    var tail = value.dropFirst()
    if ".!?".contains(last) { tail = tail.dropLast() }
    guard tail.last == end else { return nil }
    let body = tail.dropLast()
    guard !body.contains(end) else { return nil }
    return String(body)
  }

  static func containsQuote(_ value: String) -> Bool {
    value.contains { "\"“”‘«»`".contains($0) } || value.hasPrefix("'") || value.hasSuffix("'")
  }

  static func unquoteAfterVerb(_ value: String) -> Bool {
    if let start = value.firstIndex(where: { "\"“«".contains($0) }) {
      return unquote(String(value[start...])) != nil
    }
    return false
  }

  static func forbidden(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.generalCategory == .control
      || scalar.value == 0x2028 || scalar.value == 0x2029
      || scalar.properties.isBidiControl || scalar.value == 0x200B || scalar.value == 0xFEFF
  }

  static let editors: Set<String> = ["Xcode", "Visual Studio Code", "Cursor", "Sublime Text", "Zed", "TextEdit"]
  static func safeString(_ value: String, max: Int) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= max
      && !value.unicodeScalars.contains(where: forbidden)
  }

  static func validApp(_ value: String) -> Bool {
    safeString(value, max: 100) && value.first?.isLetter == true && !value.contains("..")
      && value.allSatisfy { $0.isLetter || $0.isNumber || " .&+-".contains($0) }
  }

  static func validPath(_ value: String) -> Bool {
    guard safeString(value, max: 1024), value.hasPrefix("/") || value.hasPrefix("~/"), !value.hasPrefix("//"),
      !value.contains("\\"), !value.contains(":"), !value.contains(";") else { return false }
    return !value.split(separator: "/").contains { $0 == ".." || $0 == "." }
  }

  static func webURL(_ candidate: String) -> URL? {
    guard safeString(candidate, max: 2048), !candidate.contains("\\"), !candidate.contains("@"),
          !candidate.contains(where: \.isWhitespace), let decoded = candidate.removingPercentEncoding,
          !decoded.unicodeScalars.contains(where: forbidden), !decoded.contains("\\"),
          !candidate.hasSuffix("?"), !candidate.hasSuffix(":") else { return nil }
    let explicit = candidate.contains("://")
    let text = explicit ? candidate : "https://" + candidate
    guard let url = URL(string: text, encodingInvalidCharacters: false),
          let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
          let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          parts.user == nil, parts.password == nil, let host = parts.percentEncodedHost,
          (1...253).contains(host.utf8.count), !host.contains("%"),
          parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
    guard !parts.path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count >= 2, let suffix = labels.last, suffix.count >= 2, suffix.allSatisfy(\.isLetter),
          labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-"
              && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
          }) else { return nil }
    if !explicit && !commonWebSuffixes.contains(suffix.lowercased()) { return nil }
    return url
  }
}

extension LiveRouter {
  /// Spotify opens a search from its own address, without any key press.
  static let spotifyScope = "spotify:search:"
  /// Spotify took the search and is in front, but its page is not readable.
  static let searchedNote = "Spotify opened the search"
  /// The browser took the address and is on its way there.
  static let openingNote = "The page is still loading"
  static let edgeNote = "Nothing more to scroll"
  /// "Search Spotify for Radiohead and play it": the search is direct, and
  /// choosing what to play is the planner's, with the whole request.
  static func directLead(_ text: String) -> [LiveAction]? {
    guard text.utf8.count <= 320, let match = thenPlay.match(text) else { return nil }
    let rest = normalized(match[2])
    guard !compound.matches(rest), !followup.matches(rest), !condition.matches(rest), !negation.matches(rest),
          !irreversible.matches(rest), !credentials.matches(rest), !containsQuote(rest),
          case .actions(let lead) = route(match[1]), case .url(let url)? = lead.last, spotifyQuery(url) != nil else { return nil }
    return lead
  }

  /// The clauses of a request for the planner, or nil when it holds a
  /// condition, a negation or quoted text: its effect is not plain then.
  static func plainClauses(_ text: String) -> [String]? {
    let raw = strippedPayload(text), key = normalized(raw)
    guard raw.utf8.count <= 320, !raw.contains(where: \.isNewline), !containsQuote(raw), !raw.hasSuffix("?"),
          !negation.matches(key), !condition.matches(key), !withdrawal.matches(key), !interrupted.matches(key)
    else { return nil }
    return compound.split(raw) { _, _ in true }
  }

  static func spotifyURL(_ query: String) -> URL? {
    let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    guard safeString(query, max: 200), query == query.trimmingCharacters(in: .whitespacesAndNewlines),
          !sensitiveQuery.matches(query), let encoded = query.addingPercentEncoding(withAllowedCharacters: plain)
    else { return nil }
    return URL(string: spotifyScope + encoded)
  }

  /// The words of an address made by `spotifyURL`; nil for any other one.
  static func spotifyQuery(_ url: URL) -> String? {
    let text = url.absoluteString
    guard text.hasPrefix(spotifyScope), let query = String(text.dropFirst(spotifyScope.count)).removingPercentEncoding,
          spotifyURL(query)?.absoluteString == text else { return nil }
    return query
  }
}

extension LiveAction {
  /// What to say of a search Spotify accepted but does not show to
  /// Accessibility, a page still loading, or a harmless scroll: sent, never
  /// verified. Nil for every other result.
  func sentReport(_ message: String) -> String? {
    if case .scroll = self { return message == LiveRouter.edgeNote ? message : "Scroll sent" }
    guard case .url(let url) = self else { return nil }
    if message == LiveRouter.searchedNote { return LiveRouter.spotifyQuery(url).map { "Searched Spotify for " + $0 } }
    return message == LiveRouter.openingNote ? url.host.map { "Opening " + $0 } : nil
  }

  var isValid: Bool {
    switch self {
    case .openApp(let value), .quitApp(let value): return LiveRouter.validApp(value)
    case .openFolder(let value):
      return LiveRouter.folders[value.lowercased()] != nil ||
        (LiveRouter.validPath(value) && !LiveRouter.fileSuffixes.contains((value as NSString).pathExtension.lowercased()))
    case .openProject(let value, let editor):
      return LiveRouter.validPath(value) && (editor.map(LiveRouter.editors.contains) ?? true)
    case .revealFile(let value): return LiveRouter.validPath(value)
    case .settings(let pane): return LiveSettingsPane(rawValue: pane) != nil
    case .url(let url): return LiveRouter.webURL(url.absoluteString) == url || LiveRouter.spotifyQuery(url) != nil
    case .scroll(let n, let pages): return (-30...30).contains(n) && n != 0 && (!pages || n.isMultiple(of: 6))
    case .volume(let level): return (0...100).contains(level)
    case .webSearch(let query):
      return LiveRouter.safeString(query, max: 512) && !LiveRouter.sensitiveQuery.matches(query)
    case .findOnPage(let query), .findFile(let query):
      return LiveRouter.safeString(query, max: 512)
    case .click(let label): return LiveRouter.navigationLabels.contains(label.lowercased())
    case .messageButton(let label):
      return ["browse", "explore", "library", "history"].contains(label) && LiveRouter.navigationLabels.contains(label)
    case .focusField(let label): return LiveRouter.fieldLabels.contains(label.lowercased())
    case .insertDraft(let text): return LiveRouter.safeDraft(text)
    case .insert(let text), .replaceSelection(let text): return LiveRouter.safeString(text, max: 4096)
    case .newFolder(let name), .rename(let name):
      return LiveRouter.safeString(name, max: 255) && !name.hasPrefix(".") && !name.contains("/")
        && !name.contains(":") && name == name.trimmingCharacters(in: .whitespaces)
    case .project(let name), .conversation(let name):
      return LiveRouter.safeString(name, max: 160) && !["this", "that", "a", "the", "last", "previous", "current",
        "specified", "a specified", "a specific", "another", "an", "next", "new", "other"].contains(name.lowercased())
    case .runRecipe(let label):
      return LiveRouter.safeString(label, max: 80) && label.first?.isLetter == true
        && label.allSatisfy { $0.isLetter || $0.isNumber || "-_ ".contains($0) }
    case .window, .browser, .edit, .media, .screenshot, .finder, .newConversation: return true
    }
  }
}

/// Immutable, compiled once per grammar; matches retain the original spelling of slots.
private struct Pattern: Sendable {
  private let expression: NSRegularExpression
  init(_ source: String) {
    expression = try! NSRegularExpression(pattern: source, options: [.caseInsensitive])
  }
  func match(_ input: String) -> [String]? {
    guard let m = expression.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) else { return nil }
    return (0..<m.numberOfRanges).map { i in
      guard let range = Range(m.range(at: i), in: input) else { return "" }
      return String(input[range])
    }
  }
  func matches(_ input: String) -> Bool {
    expression.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) != nil
  }
  func replace(_ input: String, with template: String) -> String {
    expression.stringByReplacingMatches(in: input, range: NSRange(input.startIndex..., in: input), withTemplate: template)
  }
  func split(_ input: String, at boundary: (String, String) -> Bool) -> [String] {
    let matches = expression.matches(in: input, range: NSRange(input.startIndex..., in: input))
    var start = input.startIndex
    var result = [String]()
    for m in matches {
      guard let range = Range(m.range, in: input) else { continue }
      let clause = String(input[start..<range.lowerBound])
      guard boundary(clause, String(input[range])) else { continue }
      result.append(clause)
      start = range.upperBound
    }
    result.append(String(input[start...]))
    return result
  }
}
