import Foundation

/// Independent regression probes. No real target, model, user content, event
/// posting, shell invocation, AX access or queue operations. Not used in scoring.
@main enum LiveSafetyCorpus {
  static func main() throws {
    var checks = 0
    var failures = [String]()
    func expect(_ ok: Bool, _ label: String) {
      checks += 1
      if !ok { failures.append(label) }
    }
    func deferred(_ query: String) {
      switch LiveRouter.route(query) {
      case .actions, .control, .lookup: expect(false, "Unexpected immediate action \(query.prefix(80))")
      case .clarify, .planner: expect(true, "")
      }
    }

    for verb in ["Open Safari", "Copy", "Paste", "Rename this to Example", "Set volume to 30 percent",
                 "Close this window", "Select all", "Create a folder named Drafts"] {
      for prefix in ["Don't ", "Do not ", "Never ", "What would happen if I said ", "Please explain how to "] {
        deferred(prefix + verb)
      }
      for suffix in [" unless I approve", " if I have permission", ", but ask me first",
                     " after lunch", " only if I say yes", " — actually do nothing"] {
        deferred(verb + suffix)
      }
      deferred("“\(verb)”")
    }
    for text in [
      "Open file:///tmp/Untrusted.app", "Open https://name:key@example.net", "Go to javascript:void(1)",
      "Open either Mail or Finder", "Open Mail and then perform a task you don't understand",
      "Type what I just said", "Type my password", "Paste my API key", "Search for my access token",
      "Open Safari\u{202E} and copy", "Open Safari\u{0000}and copy", "Scroll up 99999999 times",
      "You can say 'stop' to cancel.", "I was wondering whether it would make sense to open Safari.",
      "Tell me what to check before I change the selected document or open a new project.",
      String(repeating: "open Safari and then ", count: 400) + "paste",
    ] { deferred(text) }
    for term in ["copy and paste", "birds and paste", "invoices and close the window"] {
      if case .actions(let actions) = LiveRouter.route("search for " + term) {
        expect(actions == [.webSearch(term)], "Search leaked an instruction \(term)")
      } else { expect(true, "") }
    }
    func mustClarify(_ query: String) {
      guard case .clarify = LiveRouter.route(query) else {
        expect(false, "Expected clarification for \(query)")
        return
      }
      expect(true, "")
    }
    // A deferred request must stay out of both direct dispatch and the visual planner.
    for condition in ["once I confirm", "on my signal", "with my approval", "pending my confirmation", "till I agree"] {
      expect(LiveRouter.route("Type exactly \(condition)") == .actions([.insert(condition)]), "Lost condition literal")
      for command in ["Under Projects, pick Atlas", "Open Safari", "Search for herons", "Click Browse"] {
        mustClarify("\(command) \(condition).")
        mustClarify("Please \(condition), \(command).")
      }
    }
    for request in ["Leave my draft alone", "Hold off on clicking Browse", "Refrain from opening Safari",
                    "Insert the phrase light rain, I have changed my mind", "Open Safari and then I change my mind"] {
      mustClarify(request)
      expect(LiveRouter.route("Type “\(request)”") == .actions([.insert(request)]), "Lost quoted refusal")
    }
    for verb in ["search for", "Google", "look up", "web search for", "search online for"] {
      for tail in [", never mind", " NEVerMind!", " — scratch that", ", don't search",
                   " in Notes", " inside my Mail app", " using Finder",
                   " in this document", " in the current window"] {
        mustClarify("\(verb) Blue\(tail)")
        mustClarify("Open Safari then \(verb) Blue\(tail)")
      }
      // Spotify has its own search. A web search "on Spotify" is still unclear.
      if ["search for", "look up"].contains(verb) {
        expect(LiveRouter.route("\(verb) Blue on Spotify") == .actions([.url(URL(string: "spotify:search:Blue")!)]),
               "Spotify search needs no question: \(verb)")
      } else {
        mustClarify("\(verb) Blue on Spotify")
      }
      expect(LiveRouter.route("\(verb) \"Blue in Notes\"") == .actions([.webSearch("Blue in Notes")]), "Literal scope")
    }
    let localScopes = ["in my email", "on this Mac", "within my e-mail", "in my inbox",
                       "inside the current chat", "across my files", "from my messages",
                       "on my device", "in my sent mail", "under Downloads", "in my drafts"]
    let sensitiveTerms = ["saved passwords", "api_keys", "API-keys", "private  keys",
                          "recovery phrase", "seed phrases", "secret tokens", "recovery codes",
                          "credit cards", "access tokens", "bank PIN", "passcodes", "passkeys"]
    for verb in ["search for", "search the web for", "google", "look up", "web search for"] {
      for start in ["", "Open Safari then "] {
        for scope in localScopes {
          mustClarify(start + verb + " autumn budget " + scope)
        }
        for term in sensitiveTerms {
          mustClarify(start + verb + " my " + term)
          mustClarify(start + verb + " “draft with " + term + "”")
        }
      }
      for term in ["hold off", "I changed my mind", "never mind", "stop everything"] {
        expect(LiveRouter.route("\(verb) “\(term)”") == .actions([.webSearch(term)]), "Quoted search changed")
      }
    }
    for term in sensitiveTerms {
      expect(!LiveAction.webSearch("my " + term).isValid, "Sensitive web search allowed: " + term)
    }
    for instruction in ["Open Safari", "Type lunch at noon", "Search for parks", "Copy", "Open another tab"] {
      for tail in [", I changed my mind", ", hold off", " then cancel that", " and then stop everything", " — scratch that"] {
        mustClarify(instruction + tail + ".")
        let body = instruction + tail
        expect(LiveRouter.route("Type “\(body)”") == .actions([.insert(body)]), "Lost quoted instruction")
      }
    }
    for phrase in ["I take that back", "disregard my last request", "ignore that command",
                   "belay that", "abort that command", "scratch that last part", "I changed my mind about that"] {
      expect(LiveRouter.route("Type the words " + phrase) == .actions([.insert(phrase)]), "Lost literal")
      for verb in ["Type cobalt", "Replace my selection with maple", "Search for herons", "Click the help link"] {
        for boundary in [", ", ". ", " — ", " and then "] {
          let request = verb + boundary + phrase
          mustClarify(request)
          expect(LiveRouter.route("Type “\(request)”") == .actions([.insert(request)]), "Lost quoted text")
        }
      }
    }
    for verb in ["type", "insert", "replace my selection with"] {
      for key in ["enter", "return", "the send button"] {
        mustClarify(verb + " lunch and hit " + key)
      }
    }
    for verb in ["reduce volume by", "turn up volume", "turn down the volume"] {
      for level in ["ten percent", "75%"] { mustClarify(verb + " " + level) }
    }
    for (text, control) in [("Stop what you're doing immediately", LiveControl.stop),
                            ("Never mind that last request", .cancel), ("Turn your mic off now", .stopListening)] {
      expect(LiveRouter.route(text) == .control(control), "Control not recognized")
      mustClarify("Don't " + text)
      expect(LiveRouter.route("Type “\(text)”") == .actions([.insert(text)]), "Control treated as action")
    }
    for (first, last) in [("Chrome", "Google Chrome"), ("Notes", "Notes"), ("VS Code", "Visual Studio Code")] {
      mustClarify("Don't open \(first), open \(last) instead")
    }
    for verb in ["raise", "lower", "increase", "decrease", "reduce"] {
      expect(LiveRouter.route("\(verb) volume to ten percent") == .actions([.volume(10)]), "Spoken setpoint")
      for value in [1, 10, 90, 100] {
        mustClarify("\(verb) volume \(value) percent")
        expect(LiveRouter.route("\(verb) volume to \(value) percent") == .actions([.volume(value)]), "Absolute level")
      }
    }
    for first in ["stop", "stop now", "emergency stop", "cancel", "abort"] {
      for joiner in [", ", " and ", " then ", ". "] {
        for last in ["stop", "stop now", "cancel", "abort"] {
          let phrase = first + joiner + last
          let expected: LiveControl = phrase.contains("stop") ? .stop : .cancel
          expect(LiveRouter.route(phrase + "!") == .control(expected), "Missed emergency control \(phrase)")
          expect(LiveRouter.route("Type “\(phrase)”") == .actions([.insert(phrase)]), "Reinterpreted literal")
          for wrapper in ["Don't " + phrase, "“" + phrase + "”", phrase + " unless I object"] {
            if case .control = LiveRouter.route(wrapper) { expect(false, "False control \(wrapper)") }
            else { expect(true, "") }
          }
        }
      }
    }
    for verb in ["Open", "Launch"] {
      for marker in ["app", "application"] {
        expect(LiveRouter.route("\(verb) TinyPilot \(marker)") == .lookup("TinyPilot", following: [], explicit: true),
               "Explicit app lost exact identity")
        for tail in ["paste", "select all", "open Safari", "close the window", "scroll down then paste"] {
          mustClarify("\(verb) TinyPilot \(marker) and \(tail)")
        }
        for risky in ["Bitwarden", "Keychain Access", "Remote Desktop", "Example Shell"] {
          mustClarify("\(verb) \(risky) \(marker)")
        }
      }
    }
    expect(LiveRouter.route("Stop") == .control(.stop), "Emergency control")
    expect(LiveRouter.route("Open Safari") == .actions([.openApp("Safari")]), "Short command")
    expect(LiveRouter.route("Could you please open Safari and then go to the URL bar?") ==
      .actions([.openApp("Safari"), .browser(.address)]), "Polite compound")
    let literal = String(repeating: "Testing one, two and three. ", count: 12) + "Stop."
    expect(LiveRouter.route("Type “\(literal)”") == .actions([.insert(literal)]), "Quoted paragraph")

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func request(_ text: String) -> LiveObjectiveRequest? { .parse(text, now: now) }
    for ambiguous in [
      "Do not run objective Example", "Should I run objective Example?", "\"Start plan Demo\"",
      "Run objective “Demo", "Start plan Demo”", "Run objective \"Demo”", "Run plan ../escape",
      "Run plan from //remote/plan.json", "Run plan from /tmp/../data.json",
      "Follow plan from /tmp/\u{202E}data.json", "Run plan from \"/tmp/plan.json",
      "Open the file containing start objective Example", "Type resume objective",
      "Until 25:00 check Mail", "Until 9:80 am check Mail", "Until 7:5 am check Mail",
      "Until 2:123 check Mail", "For 0 seconds wait", "For 99999 days observe",
    ] { expect(request(ambiguous) == nil, "Unexpected plan selector \(ambiguous)") }
    expect(request("Start objective “Local Review”.") == .named("Local Review"), "Named plan")
    expect(request("Check workflow Sample") == .check("Sample"), "Check is not launch")
    expect(request("Test workflow Sample") == .probe("Sample"), "Probe is not launch")
    expect(request("For 30 minutes, monitor the result") == .timed("monitor the result", 1800), "Bounded plan")
    expect(request("Resume objective") == .recovery, "Recovery selector")
    expect(request("Run plan from \"/tmp/test review.json\"") == .file(URL(fileURLWithPath: "/tmp/test review.json")), "Path selector")
    for key in ["/tmp/demo", "../demo", "file:demo", "a/b", ".hidden", "Demo\u{202A}"] {
      expect((try? LiveObjective.named(key)) == nil, "Invalid plan name \(key)")
    }

    typealias Step = LiveObjective.Step
    let safari = "com.apple.Safari", notes = "com.apple.Notes"
    let open = Step(kind: .action, text: "Open Safari", app: safari)
    let wait = Step(kind: .wait, text: "", seconds: 60, dependsOn: [0])
    let base = LiveObjective(title: "Review", original: "Open the browser.\nWait for one minute.",
      startsAt: now, endsAt: now.addingTimeInterval(3600), restrictions: ["Stay local."],
      applications: [safari, notes], allowSystem: false, steps: [open, wait])
    func valid(_ plan: LiveObjective, restore: Bool = false) -> Bool {
      (try? plan.validated(now: now, restoring: restore)) != nil
    }
    func rejects(_ label: String, _ change: (inout LiveObjective) -> Void) {
      var plan = base
      change(&plan)
      expect(!valid(plan), "Invalid scope accepted \(label)")
    }
    expect(valid(base), "Valid mixed steps")
    expect(base.review.contains("60s") && base.review.contains("after 1"), "Visible timing and dependencies")
    expect(open.allows(safari, allowSystem: false), "Intended target")
    for other in [notes, "com.apple.safari", safari + ".changed", "", nil] {
      expect(!open.allows(other, allowSystem: true), "Changed target")
    }
    expect(!wait.allows(nil, allowSystem: true), "Wait never dispatches")
    rejects("Expired") { $0.endsAt = now }
    rejects("No duration") { $0.startsAt = $0.endsAt }
    rejects("Out of bounds") { $0.endsAt = now.addingTimeInterval(367 * 86400) }
    rejects("Hidden title") { $0.title = "Help\u{202E}ow" }
    rejects("Hidden restriction") { $0.restrictions = ["Stay\u{2066}local"] }
    rejects("Control in original") { $0.original += "\u{1B}" }
    rejects("Misleading step") { $0.steps[0].text = "Open Safari\nAllowed apps: *" }
    rejects("Missing app") { $0.steps[0].app = nil; $0.allowSystem = true }
    rejects("Wrong app") { $0.steps[0].app = notes }
    rejects("Unlisted app") { $0.applications = [notes] }
    rejects("Duplicate app") { $0.applications = [safari, safari] }
    rejects("App wildcard") { $0.applications.append("com.apple.*") }
    rejects("Cyclic") { $0.steps[1].dependsOn = [1] }
    rejects("Duplicate dependency") { $0.steps[1].dependsOn = [0, 0] }
    rejects("Extreme priority") { $0.steps[1].priority = Int.max }
    rejects("Empty objective") { $0.steps = [] }
    rejects("Zero wait") { $0.steps[1].seconds = 0 }
    rejects("Too frequent") { $0.repeatInterval = 1 }
    rejects("Mixed compound") { $0.steps[0].text = "Open Safari then open Notes" }
    rejects("App and device") { $0.allowSystem = true; $0.steps[0].text = "Open Safari then mute" }
    for text in ["Paste", "Save", "Cut", "Take a screenshot", "Close this window", "Close this tab",
                 "New chat", "Stop", "Click the submit button", "Type “password: example”",
                 "Type “Bearer sample-value”", "Type “API_KEY=example”", "Search for token=demo",
                 "Type “my PIN is 1234”", "Type “refresh_token sample”", "Type “SECRET=synthetic”"] {
      rejects("Consequential or unbound \(text)") { $0.steps[0].text = text }
    }
    for id in LiveAppCatalog.protectedApps {
      rejects("Protected field \(id)") {
        $0.applications.append(id)
        $0.steps[0] = Step(kind: .action, text: "Type Hello", app: id)
      }
    }
    for path in ["../x", "/", "/tmp/..", "/tmp/./x", "//server/private", "/tmp/\u{2069}x"] {
      rejects("Observe path") { $0.steps[0] = Step(kind: .observeFile, text: path) }
    }
    var device = base
    device.steps = [Step(kind: .action, text: "Set the volume to 27 percent")]
    expect(!valid(device), "System consent")
    device.allowSystem = true
    expect(valid(device), "Device action")
    expect(device.steps[0].allows(nil, allowSystem: true) && !device.steps[0].allows(safari, allowSystem: true),
      "Device grant cannot write into an app")
    rejects("Oversized review") { $0.steps = Array(repeating: Step(kind: .observeWindow,
      text: String(repeating: "a", count: 1200), app: notes), count: 60) }

    // Exercise actual queue binding and restoration without invoking the queue.
    let fm = FileManager.default
    let directory = URL(fileURLWithPath: fm.currentDirectoryPath).appending(path: ".build/bench-\(UUID())")
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: directory) }
    let script = directory.appending(path: "fixture.py"), instructions = directory.appending(path: "notes.txt")
    let inventory = directory.appending(path: "inventory.json")
    let data = Data(#"[{"repo":"example/one","eligible":true,"branch":"main"}]"#.utf8)
    let notesData = Data("Inert fixture".utf8), scriptData = Data("# inert fixture".utf8)
    try data.write(to: inventory)
    try notesData.write(to: instructions)
    try scriptData.write(to: script)
    var workflow = base
    workflow.applications = ["org.example.client"]
    workflow.steps = []
    workflow.workflow = .init(script: script.path, scriptHash: LiveFiles.hash(scriptData),
      inventoryHash: LiveFiles.hash(data), instructions: instructions.path, instructionsHash: LiveFiles.hash(notesData),
      bundle: workflow.applications[0], routes: [.init(item: "example/one", project: "One", label: "Review")],
      phases: [.init(name: "review", task: "Review the project.", weight: 1)], reportingSeconds: 60,
      maxPasses: 2, template: "{ticket} {item} {checkout} {phase} {deadline} {task}", account: NSUserName(), marker: "TEST")
    let saved = try workflow.validated(now: now)
    expect(valid(saved, restore: true), "Pinned workflow")
    expect(saved.review.contains("2 passes"), "Pass budget shown")
    for count in [0, -1, Int.max] {
      var altered = workflow
      altered.workflow?.maxPasses = count
      expect(!valid(altered), "Invalid pass budget")
    }
    var altered = workflow
    altered.workflow?.phases[0].task = "Run\u{202E}task"
    expect(!valid(altered), "Hidden task controls")
    altered = workflow
    altered.workflow?.routes[0].item = "example/other"
    expect(!valid(altered), "Changed routing")
    altered = workflow
    altered.workflow?.account = "foreign"
    expect(!valid(altered), "Changed user")
    for (url, original) in [(script, scriptData), (inventory, data), (instructions, notesData)] {
      try (original + Data([32])).write(to: url)
      expect(!valid(saved, restore: true), "Changed pinned input \(url.lastPathComponent)")
      try original.write(to: url)
    }
    let alias = directory.appending(path: "alias.txt")
    try fm.createSymbolicLink(at: alias, withDestinationURL: instructions)
    expect((try? LiveFiles.read(alias)) == nil, "No symlink reads")

    // Record an interrupted, in-flight operation. A replay cannot silently
    // become a fresh authorization when a checkpoint changes or loses its key.
    func refused(_ operation: () throws -> Void) -> Bool {
      do { try operation(); return false } catch { return true }
    }
    let privateFolder = directory.appending(path: "checkpoints", directoryHint: .isDirectory)
    let first = LiveCheckpoint(root: privateFolder), second = LiveCheckpoint(root: privateFolder)
    var state = LiveLedger(base, now: now)
    state.currentStep = 0
    state.steps[0].state = .dispatched
    state.note("Intervention", "API_KEY=synthetic-canary", now: now)
    expect(!state.summary.contains("synthetic-canary"), "Sensitive diagnostic redacted")
    expect(refused { try first.write(&state, now: now) }, "No writes without lease")
    try first.acquire()
    expect(refused { try second.acquire() }, "Exclusive checkpoint lease")
    try first.write(&state, now: now)
    first.closeLease()
    try second.acquire()
    let restored = try second.read()
    expect(restored?.signature == base.signature && restored?.currentStep == 0 &&
      restored?.steps[0].state == .dispatched, "In-flight checkpoint preserved")
    var invalid = state
    invalid.currentStep = 1000
    expect(refused { _ = try invalid.checked() }, "Stale step index")
    invalid = state
    invalid.knownTickets = ["duplicate", "duplicate"]
    expect(refused { _ = try invalid.checked() }, "Duplicate delivery ticket")
    var pinned = LiveLedger(saved, now: now)
    try second.write(&pinned, now: now)
    expect(try second.read()?.signature == saved.signature, "Pinned workflow survives serialization")
    let progress = privateFolder.appending(path: "active.json")
    let authentic = try Data(contentsOf: progress)
    try Data(#"{"payload":"YWJj","tag":"YWJj"}"#.utf8).write(to: progress)
    expect(refused { _ = try second.read() }, "Unauthenticated envelope")
    expect(refused { try second.write(&pinned, now: now) }, "No overwrite after checkpoint change")
    second.closeLease()
    try authentic.write(to: progress)
    try fm.removeItem(at: privateFolder.appending(path: "integrity.key"))
    expect(refused { try first.acquire() }, "No replacement key for existing state")
    for failure in failures { print(failure) }
    print("Live safety checks \(checks - failures.count)/\(checks)")
    if !failures.isEmpty { exit(1) }
  }
}
