import Foundation

/// Offline invariants. Does not request permissions or dispatch actions.
@main enum LiveGrammarChecks {
  static func verifySpeechTargets() {
    let launch = UUID(), queued = UUID()
    let click = LiveRoute.actions([.click("next page")])
    let edit = LiveRoute.actions([.insert("sample")])
    let recovery = LiveRoute.actions([.openApp("Safari"), .focusField("search")])
    var targets = LiveSpeechTargets()
    targets.submitted(launch, token: 3, automatic: true, destinationLead: true)
    targets.submitted(queued, token: 3, automatic: true, destinationLead: false)
    func review(_ action: LiveRoute, part: Int = 7, epoch: Int = 12, current: Int = 12,
                token: Int = 3, gap: Double? = 0.23, automatic: Bool = true) -> LiveSpeechTargets.Decision {
      targets.review(action, token: token, part: part, next: part + 1, epoch: epoch,
                     current: current, automatic: automatic, onset: gap)
    }
    // An unrelated callback or a retired listener must leave the pending owner alone.
    targets.failed(queued, token: 3, part: 4)
    targets.failed(launch, token: 2, part: 4)
    precondition(review(click, part: 4) == .admit)
    targets.failed(launch, token: 3, part: 7)
    let failed = targets
    for gap: Double? in [nil, 0, 2.25.nextDown, 2.25, 2.25.nextUp, 8] {
      for action in [click, edit, .planner, recovery, .control(.pause), .control(.stopListening)] {
        targets = failed
        let hold = (gap ?? 3) < 2.25 && action.requiresCurrentTarget
        precondition(review(action, gap: gap) == (hold ? .repeatTarget : .admit))
      }
    }
    for staleCount in 0...16 {
      for next in [click, edit, recovery, .control(.stopListening), .control(.cancel)] {
        targets = failed
        precondition(review(.actions([.focusField("search")])) == .repeatTarget)
        for n in 0..<staleCount {
          precondition(review(edit, part: 8 + n, current: 13) == .stale)
        }
        precondition(review(next, part: 8 + staleCount, epoch: 13, current: 13)
                     == (next == edit ? .repeatTarget : .admit))
      }
    }
    targets = failed
    targets.completedManualTurn()
    precondition(review(edit) == .admit)
    targets = failed
    precondition(review(edit, token: 4) == .admit)
    targets = failed
    precondition(review(edit, automatic: false) == .admit)
    for control in [LiveControl.stop, .pause, .stopListening, .cancel, .wait(nil)] {
      targets = failed
      precondition(review(.control(control), current: 13) == .admit)
    }
    targets = LiveSpeechTargets()
    precondition(review(recovery, current: 13) == .stale)
    precondition(review(click, part: 8, epoch: 13, current: 13) == .repeatTarget)
  }

  static func verifySpeechBoundaries() {
    for head in ["Click go back", "Focus the search field", "Open Safari", "Zoom in", "Scroll down"] {
      for lead in ["Stop listening", "Stop right there", "Turn your mic off", "Please pause",
                   "Pause for now", "Cancel the task", "Never mind", "Hold on"] {
        let control = LiveRouter.route(lead)
        let pair = lead + ". " + head + "."
        precondition(control.isSafetyControl && LiveRouter.route(pair, finalSpeech: true) == control)
        for value in [pair, "Type " + pair, "Don't " + pair, "Say “" + pair + "”", pair + " Next.",
                      lead + ". Type red apple.", lead + ". Resume.", lead + ". Click Send."] {
          let base = LiveRouter.route(value)
          precondition(base == LiveRouter.route(value, finalSpeech: false))
          if value != pair { precondition(base == LiveRouter.route(value, finalSpeech: true)) }
        }
      }
      for tail in ["Stop listening", "Stop now", "Pause Live", "Please pause Live", "Cancel that"] {
        let command = head + ". " + tail + "."
        let control = LiveRouter.route(tail)
        precondition(control.isSafetyControl && !control.requiresCurrentTarget)
        precondition(LiveRouter.route(command, finalSpeech: true) == control)
        for input in [command, "Never " + command, "Type “" + command + "”", command + " Later."] {
          let original = LiveRouter.route(input)
          precondition(original == LiveRouter.route(input, finalSpeech: false))
          if input != command { precondition(original == LiveRouter.route(input, finalSpeech: true)) }
        }
      }
    }
    for action in LiveAction.fixedActions where action.descriptor.isContextual || action == .screenshot {
      for first in [LiveAction.volume(60), .media(.mute)] {
        precondition(LiveRoute.actions([first, action]).requiresCurrentTarget)
        precondition(!LiveRoute.actions([first, .openApp("Safari"), action]).requiresCurrentTarget)
      }
    }
    for explicit in [true, false] {
      precondition(LiveRoute.lookup("Example", following: [], explicit: explicit).requiresCurrentTarget != explicit)
    }
    for edit in LiveAction.Edit.allCases.map(LiveAction.edit) + [.insert("draft"), .insertDraft("draft"),
                                                                  .replaceSelection("draft")] {
      for prefix: [LiveAction] in [[], [.volume(60)], [.focusField("search")]] {
        precondition(LiveRoute.actions(prefix + [edit]).dependsOnMissingTarget(editsOnly: true))
        precondition(!LiveRoute.actions(prefix + [.openApp("Safari"), edit]).dependsOnMissingTarget(editsOnly: true))
      }
    }
    precondition(!LiveRoute.actions([.click("next page")]).dependsOnMissingTarget(editsOnly: true))
  }

  /// Spoken lead-ins ("Alright, close Spotify.") and the native quit action.
  static func verifyLeadInsAndQuit() {
    func quits(_ phrase: String) -> Bool {
      guard case .actions(let actions) = LiveRouter.route(phrase) else { return false }
      return actions.contains { if case .quitApp = $0 { return true }; return false }
    }
    let running: Set<String> = ["Spotify", "Preview", "Console", "Zoom", "Music", "Home", "Google Chrome", "Safari",
                                "Firefox", "Arc", "Microsoft Edge", "Brave Browser", "Finder", "System Settings"]
    LiveRouter.isRunning = { running.contains($0) }
    defer { LiveRouter.isRunning = { _ in false } }
    let quitSpotify = LiveRoute.actions([.quitApp("Spotify")])
    for lead in ["", "Alright, ", "All right, ", "So ", "Now ", "Yeah, ", "Yes, ", "Great, ", "Cool, ", "Thanks, ",
                 "Thank you, ", "And then ", "Okay, so ", "Alright, now "] {
      for body in ["close Spotify", "quit Spotify", "close the Spotify app", "quit the Spotify app", "close Spotify app"] {
        for end in ["", ".", "!"] {
          let route = LiveRouter.route(lead + body + end)
          precondition(route == quitSpotify, "\(lead + body + end) -> \(route)")
        }
      }
      precondition(LiveRouter.route(lead + "open Safari") == .actions([.openApp("Safari")]), lead)
    }
    precondition(LiveRouter.route("Close Preview.") == .actions([.quitApp("Preview")]))
    precondition(LiveRouter.route("quit console") == .actions([.quitApp("Console")]))
    precondition(LiveRouter.route("quit Zoom") == .actions([.quitApp("Zoom")]))
    // Only "quit" quits a browser: "close" means a window or tab.
    for (spoken, name) in [("Safari", "Safari"), ("Chrome", "Google Chrome"), ("Firefox", "Firefox"), ("Arc", "Arc"),
                           ("Edge", "Microsoft Edge"), ("Brave", "Brave Browser")] {
      precondition(LiveRouter.route("quit " + spoken) == .actions([.quitApp(name)]), spoken)
      precondition(!quits("close " + spoken) && !quits("close the \(spoken) app"), spoken)
    }
    // Windows, panes, folders, meetings, Finder, protected, unknown or closed apps are not quit natively.
    for phrase in ["close this window", "close the window", "close this tab", "close it", "close Finder", "quit Finder",
                   "close the report", "quit Sidekick", "quit Keychain Access",
                   "close the preview", "close the console", "exit zoom", "exit Spotify", "quit out of Spotify",
                   "close my music", "close music", "quit Music", "close home", "close Home", "quit the Spotify",
                   "close the Spotify", "close my Spotify", "quit Notes", "close Slack"] {
      precondition(!quits(phrase), phrase)
    }
    LiveRouter.isRunning = { _ in false }
    precondition(!quits("quit Spotify") && !quits("close Spotify"))
    // "Close the <App> window": that running app forward, then its front window closed.
    precondition(LiveRouter.route("close the Finder window") == .planner)  // not running here
    LiveRouter.isRunning = { ["Finder", "Safari", "Zed", "System Settings"].contains($0) }
    for phrase in ["close the Finder window", "Close the Finder window.", "close Finder window", "close the Finder's window"] {
      precondition(LiveRouter.route(phrase) == .actions([.openApp("Finder"), .window(.closeWindow)]), phrase)
    }
    precondition(LiveRouter.route("close the Zed window") == .actions([.openApp("Zed"), .window(.closeWindow)]))
    if case .actions = LiveRouter.route("close the Passwords window") { preconditionFailure("protected app") }
    // System Settings works like any other app.
    precondition(LiveRouter.route("close the settings window") == .actions([.openApp("System Settings"), .window(.closeWindow)]))
    precondition(LiveRouter.route("quit System Settings") == .actions([.quitApp("System Settings")]))
    precondition(!LiveAppCatalog.protectedApps.contains("com.apple.systempreferences"))
    precondition(LiveAppCatalog.protectedApps.isSuperset(of: ["com.apple.Passwords", "com.apple.keychainaccess", "com.apple.SecurityAgent"]))
    // Finder is never quit: "close Finder" closes its window.
    for phrase in ["Close Finder.", "close the Finder", "Close the Finder app", "Open Finder and close it"] {
      precondition(LiveRouter.route(phrase) == .actions([.openApp("Finder"), .window(.closeWindow)]), phrase)
    }
    precondition(LiveRouter.route("close the Finder window and the Safari window") == .planner)
    precondition(LiveAction.window(.closeWindow).descriptor.risk == .sensitive)
    LiveRouter.isRunning = { running.contains($0) }
    precondition(LiveAction.quitApp("Spotify").descriptor.id == "app.quit")
    precondition(LiveAction.quitApp("Spotify").descriptor.risk != .navigation)
    precondition(!LiveAction.quitApp("../Spotify").isValid)
    print("Lead-ins and quit routing passed")
  }

  /// Sites, tabs, the desktop and playback, one spoken request at a time.
  static func verifyEverydayCommands() {
    func url(_ host: String) -> LiveAction { .url(URL(string: "https://" + host)!) }
    for site in ["cnbc", "hgtv", "ign"] {
      let visit = LiveRoute.actions([url(site + ".com")])
      for verb in ["Go to", "Pull up", "Bring up", "Show me", "Take me to", "Head over to", "Load", "Visit"] {
        for place in ["\(site).com", site, "the \(site) website", "\(site) dot com", "the \(site).com website"] {
          expect("\(verb) \(place).", visit)
        }
      }
      expect("Open the \(site) website", visit)
      expect("Open \(site)", .lookup(site, following: [], explicit: false))  // may be an installed app
      expect("Go to \(site).com in Safari", .actions([.openApp("Safari"), url(site + ".com")]))
    }
    guard case .actions(let spelled) = LiveRouter.route("Go to C N B C dot com"), case .url(let cnbc)? = spelled.first
    else { preconditionFailure("Spelled site") }
    precondition(cnbc.host?.lowercased() == "cnbc.com")
    for phrase in ["Pull up report.pdf", "Show me notes.txt", "Show me the money", "Bring up my notes from yesterday",
                   "Pull up https://a:b@example.org", "Go to cnbc.com in Safari and buy it"] {
      if case .actions(let actions) = LiveRouter.route(phrase), actions.contains(where: { if case .url = $0 { true } else { false } }) {
        preconditionFailure(phrase)
      }
    }
    for phrase in ["Close that tab", "Close the new tab", "Close the tab"] { expect(phrase, .actions([.browser(.closeTab)])) }
    expect("Open a new tab and close it", .actions([.browser(.newTab), .browser(.closeTab)]))
    expect("Open a new tab in Safari", .actions([.openApp("Safari"), .browser(.newTab)]))
    expect("Close it", .planner)
    for phrase in ["Show the desktop", "Go to the desktop", "Take me to the desktop", "Show me my desktop"] {
      expect(phrase, .actions([.window(.desktop)]))
    }
    for phrase in ["Open the desktop", "Go to the desktop folder", "Show the desktop in Finder"] {
      expect(phrase, .actions([.openFolder("Desktop")]))
    }
    for phrase in ["Reopen Spotify", "Re-open Spotify", "Open Spotify again", "Open Spotify back up"] {
      expect(phrase, .actions([.openApp("Spotify")]))
    }
    // Spotify opens its own search. Another player's search is a task on its
    // screen, never a refusal or a web search.
    func spotify(_ query: String) -> LiveRoute { .actions([.url(URL(string: "spotify:search:" + query)!)]) }
    for (phrase, query) in [
      ("Search Spotify for Radiohead", "Radiohead"), ("Search for Radiohead on Spotify.", "Radiohead"),
      ("Look up Daft Punk in Spotify", "Daft%20Punk"), ("In Spotify, search for Radiohead", "Radiohead"),
      ("Find Daft Punk on Spotify", "Daft%20Punk"), ("Please search Spotify for Simon and Garfunkel", "Simon%20and%20Garfunkel"),
      ("Search Spotify for the artist Radiohead", "Radiohead"), ("Find a song called Creep on Spotify", "Creep"),
      ("Search Spotify for AC/DC", "AC%2FDC"), ("Search Spotify for Beyoncé", "Beyonc%C3%A9"),
      ("Search Spotify for \"P!nk & Friends?\"", "P%21nk%20%26%20Friends%3F"), ("Search Spotify for 100% Pure Love", "100%25%20Pure%20Love")
    ] { expect(phrase, spotify(query)) }
    for phrase in ["Open Spotify and search for Radiohead", "Go to Spotify and find Radiohead"] {
      expect(phrase, .actions([.openApp("Spotify"), .url(URL(string: "spotify:search:Radiohead")!)]))
    }
    let vague = ["Search Spotify for an artist", "Find another artist on Spotify", "Search Spotify for it",
                 "Open Spotify and search for an artist", "Open Spotify and find another artist",
                 "Search Spotify for Radiohead and play the first song", "Search for Radiohead on Spotify and play it",
                 "Find something relaxing on Spotify", "Find Creep in my playlist on Spotify", "Find the artist Radiohead",
                 "Search for Radiohead in Apple Music", "Open Apple Music and search for Radiohead", "Find Radiohead"]
    for phrase in vague { expect(phrase, .planner) }
    for phrase in ["Search Spotify for my password", "Search for my password on Spotify", "Don't search Spotify for Radiohead",
                   "Search Spotify for Radiohead, never mind", "Search Spotify for file://tmp"] {
      if case .actions = LiveRouter.route(phrase) { preconditionFailure(phrase) }
    }
    for address in ["spotify:track:1", "spotify:search:", "spotify:search:a:play", "spotify:search:my%20password",
                    "spotify:search:%72adiohead", "spotify:search:a%0Ab", "Spotify:search:a", "spotify://search/a"] {
      precondition(!LiveAction.url(URL(string: address)!).isValid, address)
    }
    expect("Search for Radiohead in Safari", .actions([.openApp("Safari"), .webSearch("Radiohead")]))
    // "It", and a bare search, depend on what is in front.
    let pauses = ["Pause it", "Pause that", "Stop the music", "Stop playing", "Pause this track"]
    for phrase in pauses + ["Unpause"] { expect(phrase, .planner) }
    expect("Search for Radiohead", .actions([.webSearch("Radiohead")]))
    LiveRouter.playerInFront = { true }
    for phrase in pauses { expect(phrase, .actions([.media(.pause)])) }
    expect("Unpause", .actions([.media(.play)]))
    expect("Search for Radiohead", .actions([.webSearch("Radiohead")]))
    expect("Search for Radiohead on the web", .actions([.webSearch("Radiohead")]))
    expect("Google Radiohead", .actions([.webSearch("Radiohead")]))
    for (phrase, control) in [("Pause", LiveControl.pause), ("Stop", .stop), ("Stop it", .stop), ("Stop that", .stop)] {
      expect(phrase, .control(control))
    }
    // Spotify merely in front: only music is searched there.
    LiveRouter.spotifyInFront = { true }
    for verb in ["Search for", "Find"] {
      expect("\(verb) the artist Daft Punk", spotify("Daft%20Punk"))
      expect("\(verb) songs by Radiohead", spotify("songs%20by%20Radiohead"))
      expect("\(verb) the album OK Computer", spotify("the%20album%20OK%20Computer"))
    }
    for (phrase, query) in [("Look up flights to Boston", "flights to Boston"), ("Search for cnbc", "cnbc"),
                            ("Search for Radiohead", "Radiohead")] {
      expect(phrase, .actions([.webSearch(query)]))
    }
    expect("Find Radiohead", .planner)
    for thing in ["the Submit button", "a new job", "unread emails", "Anna's last message", "duplicates in this list",
                  "my resume in Downloads", "typos in this document"] { expect("Look for \(thing)", .planner) }
    // Right after a Spotify action a bare search is its own; "look up" never is.
    LiveRouter.spotifyRecent = { true }
    for verb in ["Search for", "Find"] { expect("\(verb) Radiohead", spotify("Radiohead")) }
    expect("Look up Radiohead", .actions([.webSearch("Radiohead")]))
    expect("Look for Radiohead", .planner)
    expect("Search for The Who", spotify("The%20Who"))
    expect("Google Radiohead", .actions([.webSearch("Radiohead")]))
    expect("Search for Radiohead on the web", .actions([.webSearch("Radiohead")]))
    expect("Search for Radiohead in Safari", .actions([.openApp("Safari"), .webSearch("Radiohead")]))
    for phrase in ["Find the play button", "Find out who sings this", "Find me a good song", "Find my playlist", "Find another artist",
                   "Search for a song", "Play the first song", "Play a song", "Play Creep"] {
      expect(phrase, .planner)
    }
    for phrase in ["Find a file named Creep", "Find Creep on this page"] {
      if case .actions(let actions) = LiveRouter.route(phrase), actions.contains(where: { if case .url = $0 { true } else { false } }) {
        preconditionFailure(phrase)
      }
    }
    LiveRouter.spotifyInFront = { false }
    LiveRouter.spotifyRecent = { false }
    LiveRouter.playerInFront = { false }
    LiveRouter.isRunning = { $0 == "Spotify" }
    expect("Pause Spotify", .actions([.media(.pause)]))
    LiveRouter.isRunning = { _ in true }  // Music is open too: which one plays is unknown here
    expect("Pause Spotify", .planner)
    LiveRouter.isRunning = { _ in false }
    for phrase in ["Open a tab", "Create a tab"] { expect(phrase, .actions([.browser(.newTab)])) }
    for phrase in ["Open and close a tab", "Open and then close a new tab"] {
      expect(phrase, .actions([.browser(.newTab), .browser(.closeTab)]))
    }
    expect("Open and close Finder", .actions([.openApp("Finder"), .window(.closeWindow)]))
    let sites = LiveRoute.actions([url("cnbc.com"), url("hgtv.com"), url("ign.com")])
    for phrase in ["Go to cnbc.com, hgtv.com, and ign.com.", "Pull up cnbc, hgtv and ign", "Visit cnbc.com and hgtv.com and then ign.com"] {
      expect(phrase, sites)
    }
    for phrase in ["Go to cnbc.com, my email, and ign.com", "Go to cnbc.com and buy it", "Open Mail and cnbc.com"] {
      if case .actions = LiveRouter.route(phrase) { preconditionFailure(phrase) }
    }
    // Closed apps: said so, never planned. A word that may be on the screen is still a task.
    for phrase in ["Close Spotify", "Quit Spotify.", "Close the Spotify app"] { expect(phrase, .clarify("Spotify isn’t open.")) }
    expect("Quit Notes", .clarify("Notes isn’t open."))
    for phrase in ["Close notes", "Close the preview", "Close Safari"] { expect(phrase, .planner) }
    expect("Close Spotify and reopen it", .actions([.openApp("Spotify")]))
    LiveRouter.isRunning = { $0 == "Spotify" }
    for phrase in ["Close Spotify and reopen it", "Quit Spotify, then open it again", "Close Spotify and then relaunch it"] {
      expect(phrase, .actions([.quitApp("Spotify"), .openApp("Spotify")]))
    }
    LiveRouter.isRunning = { _ in false }
    // The direct part of a request that ends in a choice for the planner.
    let search = LiveAction.url(URL(string: "spotify:search:Radiohead")!)
    for (phrase, lead) in [("Open Spotify and search for Radiohead and play it", [.openApp("Spotify"), search]),
                           ("Search Spotify for Radiohead and play the first song.", [search]),
                           ("Please search for Radiohead on Spotify, then play something", [search])] as [(String, [LiveAction])] {
      expect(phrase, .planner)
      precondition(LiveRouter.directLead(phrase) == lead, phrase)
    }
    for phrase in ["Open Spotify and play it", "Search for Radiohead and play it", "Search Spotify for Radiohead and play it and delete it",
                   "Search Spotify for my password and play it", "Don't search Spotify for Radiohead and play it", "Search Spotify for Radiohead"] {
      precondition(LiveRouter.directLead(phrase) == nil, phrase)
    }
    precondition(LiveAction.url(URL(string: "spotify:search:Daft%20Punk")!).sentReport(LiveRouter.searchedNote) == "Searched Spotify for Daft Punk")
    precondition(search.sentReport("Sent to app") == nil && url("cnbc.com").sentReport(LiveRouter.searchedNote) == nil)
    precondition(url("cnbc.com").sentReport(LiveRouter.openingNote) == "Opening cnbc.com" && search.sentReport(LiveRouter.openingNote) == nil)
    for phrase in ["Click at the end of the first line and type the word banana", "Click the first line and type banana",
                   "Tap at the beginning of the second paragraph and then type hello"] { expect(phrase, .planner) }
    for phrase in ["Click the frobnicator and type banana", "Click at the end of the line and type my password is hunter2"] {
      guard case .clarify = LiveRouter.route(phrase) else { preconditionFailure(phrase) }
    }
    precondition(LiveAction.scroll(6).sentReport("Sent to app") == "Scroll sent"
      && LiveAction.scroll(6).sentReport(LiveRouter.edgeNote) == LiveRouter.edgeNote)
    expect("Search online for Blue on Spotify", .planner)
    // Bare "pause" and "resume" go to the player only when Live gives them up.
    func final(_ text: String) -> LiveRoute { LiveRouter.route(text, finalSpeech: true) }
    let kept: [(String, LiveControl)] = [("Pause Live", .pause), ("Please pause", .pause), ("Please pause Live", .pause),
      ("Stop", .stop), ("Stop listening", .stopListening), ("Resume Live", .resume), ("Cancel", .cancel)]
    precondition(final("Pause.") == .control(.pause) && final("Resume") == .control(.resume))
    LiveRouter.playerTakes = { _ in true }
    for speech in [false, true] {
      precondition(LiveRouter.route("Pause.", finalSpeech: speech) == .actions([.media(.pause)]))
      precondition(LiveRouter.route("resume", finalSpeech: speech) == .actions([.media(.play)]))
      for (phrase, control) in kept { precondition(LiveRouter.route(phrase, finalSpeech: speech) == .control(control), phrase) }
    }
    precondition(LiveRouter.route("Pause") == .control(.pause))  // The offline safety probe keeps its word.
    precondition(final("Play") == .actions([.media(.play)]))
    LiveRouter.playerTakes = { $0 == .play }
    precondition(final("Pause") == .control(.pause))  // Nothing is playing.
    LiveRouter.playerTakes = { _ in false }
    print("Everyday commands passed")
  }

  static func main() {
    verifyLeadInsAndQuit()
    verifyEverydayCommands()
    verifySearchBoundaries()
    verifySpokenTargets()
    verifyDraftRequests()
    verifySpeechBoundaries()
    verifySpeechTargets()
    for verb in ["Choose", "Pick"] {
      for article in ["", "the "] {
        let start = verb + " " + article
        precondition(LiveRouter.chatChoice(start + "Atlas project.") == .actions([.project("atlas")]))
        for kind in ["conversation", "chat", "thread"] {
          // An acoustic near-match must never silently correct a destination.
          for label in ["Field notes", "Field nodes", "Weekly plan", "Weekly plans"] {
            let choice = LiveRouter.chatChoice(start + label + " " + kind)
            precondition(choice == .actions([.conversation(label.lowercased())]))
          }
        }
        for name in ["Atlas", "Harbor", "Arbor", "Field notes", "Field nodes", "Weekly plan", "Weekly plans", "Work-log"] {
          for end in ["", ".", "!"] {
            guard case .clarify(let note) = LiveRouter.chatChoice(start + name + end),
                  note.contains("project"), note.contains("chat") else { preconditionFailure(name) }
          }
        }
        for bad in ["new project", "my project", "first chat", "Atlas project again", "delete project",
                    "the previous thread", "Blue or Red chat", "Atlas project then Send", "Field notes?",
                    "Weekly plan chat, never mind", "project", "A\nB chat", "A\u{202e}B project"] {
          precondition(LiveRouter.chatChoice(start + bad) == nil)
        }
      }
    }
    for opening in ["", "Please ", "Sidekick, ", "Could you please "] {
      for destination in ["Open ChatGPT", "OpenShot GPT", "Switch to Safari", "Launch Maps", "Bring up Mail",
                          "Switch over to Chat GPT", "Activate Safari", "Get Finder running"] {
        precondition(LiveRouter.destinationLead(opening + destination + "."))
      }
      for other in ["Switch tabs", "Focus the Search field", "Click Open", "Don't open Safari", "Stop listening"] {
        precondition(!LiveRouter.destinationLead(opening + other + "."))
      }
      for command in ["Open Safari", "Activate Notes", "Switch over to Chat GPT"] {
        for undo in ["actually never mind", "scratch that", "I changed my mind", "forget it"] {
          let retracted = opening + command + ", " + undo + "."
          precondition(!LiveRouter.destinationLead(retracted))
          guard case .clarify = LiveRouter.route(retracted) else { preconditionFailure(retracted) }
        }
      }
      for label in ["Browse", "Atlas", "Field notes", "On the left", "In blue", "A board now", "Не да",
                    "Use everything", "Use anything", "Use something", "Drop by", "Drop into", "Drop near"] {
        precondition(LiveRouter.spokenFragment(opening + label + "."))
      }
      for verb in ["Choose", "Pick", "Select", "Show", "Use", "Drop on", "Go to", "Give me", "Read"] {
        precondition(!LiveRouter.spokenFragment(opening + verb + " Browse."))
      }
    }
    var identifiers = Set<String>()
    var phrases = Set<String>()
    var partial = Set<String>()
    for action in LiveAction.fixedActions {
      let descriptor = action.descriptor
      precondition(identifiers.insert(descriptor.id).inserted && !descriptor.phrases.isEmpty)
      for phrase in descriptor.phrases {
        expect(phrase, .actions([action]))
        expect(phrase.uppercased() + "!", .actions([action]))
        expect("Please " + phrase + ".", .actions([action]))
        for denied in ["Never " + phrase, phrase + " only if approved", "“" + phrase + "”"] {
          switch LiveRouter.route(denied) {
          case .clarify, .planner: break
          default: partial.insert(denied)
          }
        }
        phrases.insert(phrase)
      }
    }
    if !partial.isEmpty {
      for value in partial.sorted().prefix(25) { print("Unexpected partial match", value) }
      print("Failed", partial.count, "registered phrase guards")
      exit(1)
    }
    expect("Sidekick, stop listening!", .control(.stopListening))
    for phrase in ["Cancel now", "Cancel immediately", "Abort now"] {
      for request in [phrase, "Please \(phrase).", "Sidekick, \(phrase)!"] {
        expect(request, .control(.cancel))
      }
      for request in ["Don't \(phrase)", "What does \(phrase) mean?", "Type “\(phrase)”"] {
        if case .control = LiveRouter.route(request) { preconditionFailure(request) }
      }
    }
    for label in ["Show details", "Browse", "Next page"] {
      expect("Select the \(label) button.", .actions([.click(label.lowercased())]))
    }
    // Never a direct press. Send, Buy and Delete go to the screen planner,
    // whose safety gate asks first; approval prompts are never delegated.
    for label in ["Send", "Buy", "Delete"] {
      guard LiveRouter.route("Select the \(label) button") == .planner else { preconditionFailure(label) }
    }
    for label in ["Confirm", "Allow access"] {
      guard case .clarify = LiveRouter.route("Select the \(label) button") else { preconditionFailure(label) }
    }
    for noun in ["conversation", "chat", "thread"] {
      expect("Select the Field notes \(noun).", .actions([.conversation("Field notes")]))
    }
    expect("hold on", .control(.wait(nil)))
    expect("wait for three minutes", .control(.wait(180)))
    expect("stop the task", .control(.stop))
    expect("Open Chat G P T", .actions([.openApp("ChatGPT")]))
    expect("switch to project Sage in ChatGPT", .actions([.openApp("ChatGPT"), .project("Sage")]))
    expect("Open Codex project Apple", .actions([.openApp("Codex"), .project("Apple")]))
    expect("resume chat Blue in Codex", .actions([.openApp("Codex"), .conversation("Blue")]))
    expect("open the Sage Chat GPT project", .actions([.openApp("ChatGPT"), .project("Sage")]))
    expect("open my ChatGPT Blue thread", .actions([.openApp("ChatGPT"), .conversation("Blue")]))
    expect("In Codex, resume thread Blue", .actions([.openApp("Codex"), .conversation("Blue")]))
    expect("open project “A and B” in Codex", .actions([.openApp("Codex"), .project("A and B")]))
    expect("open project “Code in Codex”", .actions([.project("Code in Codex")]))
    expect("start a new ChatGPT chat", .actions([.openApp("ChatGPT"), .newConversation]))
    expect("create a new conversation in Codex", .actions([.openApp("Codex"), .newConversation]))
    expect("new chat", .actions([.newConversation]))
    expect("focus search projects", .actions([.focusField("search projects")]))
    expect("search for “project Blue in Codex”", .actions([.webSearch("project Blue in Codex")]))
    for request in [
      "search for project Blue in Codex",
      "switch to Codex project Sage in ChatGPT", "in Codex, resume chat Blue in ChatGPT",
      "new ChatGPT chat in Codex", "open Codex ChatGPT project Blue",
      "open project Blue in Codex and ChatGPT", "resume chat Blue in Safari",
      "open a new chat in Slack", "open chat Blue in Codex in ChatGPT", "open Codex project"
    ] {
      guard case .clarify = LiveRouter.route(request) else {
        preconditionFailure("Ambiguous conversation scope was not rejected: \(request)")
      }
    }
    expect("Open TinyPilot", .lookup("TinyPilot", following: [], explicit: false))
    expect("Hey Sidekick, please launch TinyPilot.", .lookup("TinyPilot", following: [], explicit: false))
    expect("Open Home app", .actions([.openApp("Home")]))
    expect("Open Home folder", .actions([.openFolder("Home")]))
    for marker in ["", " app", " application"] {
      expect("Open Sample Editor 2\(marker) and then focus search projects",
        .lookup("Sample Editor 2", following: [.focusField("search projects")], explicit: !marker.isEmpty))
    }
    for text in [
      "Open Safari", "Open 'TinyPilot'", "Open “TinyPilot”", "Open TinyPilot.app", "Open TinyPilot.app/",
      "open the prior project", "Open this tab", "Open yesterday's email", "Open My Ledger if possible",
      "Open Keychain Access", "Launch 1Password", "Open Bitwarden", "Open Remote Desktop",
      "Open TinyPilot and send", "Open TinyPilot and paste", "Open TinyPilot then close the window",
      "Open TinyPilot and launch another app", "Open TinyPilot then scroll down then paste",
      "Open TinyPilot or Safari", "Open https://example.org", "Open ./TinyPilot", "Open MyApp\nThen paste"
    ] {
      if case .lookup = LiveRouter.route(text) { preconditionFailure("Unsafe app lookup: \(text)") }
    }
    expect("Hey Sidekick, can you open Safari and then go to the URL bar?",
           .actions([.openApp("Safari"), .browser(.address)]))
    expect("Open Safari, actually open Spotify", .actions([.openApp("Spotify")]))
    expect("Open three tabs", .actions(Array(repeating: .browser(.newTab), count: 3)))
    // A visit opens its own new tab: one asked for just before it is not a second, blank one.
    let hgtv = URL(string: "https://hgtv.com")!
    expect("Open a new tab and go to hgtv.com", .actions([.url(hgtv)]))
    expect("Open a new tab and then go to hgtv.com", .actions([.url(hgtv)]))
    expect("Open Safari, open a new tab and go to hgtv.com", .actions([.openApp("Safari"), .url(hgtv)]))
    expect("Go to hgtv.com and open a new tab", .actions([.url(hgtv), .browser(.newTab)]))
    expect("Open a new tab and zoom in", .actions([.browser(.newTab), .browser(.zoomIn)]))
    for (direction, sign) in [("up", -1), ("down", 1)] {
      for (quantity, size) in [("half a page", 3), ("half a screen", 3), ("a full page", 6), ("two pages", 12)] {
        for verb in ["scroll", "move"] {
          expect("Please \(verb) \(direction) \(quantity).", .actions([.scroll(sign * size, byPage: size >= 6)]))
        }
      }
      for modifier in ["a notch", "a little", "slightly"] {
        let action = LiveAction.media(sign < 0 ? .louder : .quieter)
        expect("turn \(direction) the volume \(modifier)", .actions([action]))
        expect("turn the sound \(direction) \(modifier)", .actions([action]))
      }
    }
    for alias in ["start up", "fire up", "jump to", "get me back to"] {
      expect("Could you \(alias) ChatGPT?", .actions([.openApp("ChatGPT")]))
    }
    for label in ["search projects", "filter", "search conversations", "message"] {
      for phrase in ["put my cursor in the \(label) box", "select the \(label) field",
                     "choose the \(label) box", "place my cursor inside the \(label) input"] {
        expect(phrase, .actions([.focusField(label)]))
      }
    }
    for label in ["learn more", "next page", "help", "browse", "show details"] {
      for command in ["tap on the \(label) button", "click the button named \(label)", "press the link called “\(label)”",
                      "choose \(label)", "pick the \(label) button", "tap the button name \(label)"] {
        expect(command, .actions([.click(label)]))
      }
    }
    for verb in ["look up", "search for", "web search for", "google"] {
      let terms = "a/B + café"
      for scope in ["on the web", "on the internet"] {
        expect("\(verb) \(terms) \(scope).", .actions([.webSearch(terms)]))
        expect("\(verb) “\(terms) \(scope)”", .actions([.webSearch(terms + " " + scope)]))
        expect("\(verb) “\(terms)!” \(scope)", .actions([.webSearch(terms + "!")]))
      }
    }
    expect("scroll up twice", .actions([.scroll(-6)]))
    for (direction, sign) in [("up", -1), ("down", 1)] {
      expect("page \(direction)", .actions([.scroll(6 * sign, byPage: true)]))
      for n in 1...5 {
        let count = 6 * n * sign
        for unit in ["lines", "steps", "notches"] {
          expect("scroll \(direction) \(abs(count)) \(unit)", .actions([.scroll(count)]))
        }
        expect("scroll \(direction) \(n) pages", .actions([.scroll(count, byPage: true)]))
        precondition(!LiveAction.scroll(count - sign, byPage: true).isValid)
      }
    }
    expect("set volume to thirty-five percent", .actions([.volume(35)]))
    expect("find Don't delete this. on this page.", .actions([.findOnPage("Don't delete this.")]))
    expect("search for aMiXeDCase!", .actions([.webSearch("aMiXeDCase!")]))
    expect("search for copy and paste", .actions([.webSearch("copy and paste")]))
    expect("Find on this page “only if approved”", .actions([.findOnPage("only if approved")]))
    expect("Find “if you agree” on this page", .actions([.findOnPage("if you agree")]))
    expect("open Safari and search for cut and paste",
           .actions([.openApp("Safari"), .webSearch("cut and paste")]))
    expect("search for cut and paste and then zoom in", .actions([.webSearch("cut and paste"), .browser(.zoomIn)]))
    expect("type “Stop, then open Safari”", .actions([.insert("Stop, then open Safari")]))
    // Spoken requests cannot carry quotation marks (0.2.37 field report).
    expect("Okay, can you type a note saying I need to go get food at Whole Foods and pick up some extra milk?",
           .actions([.insert("I need to go get food at Whole Foods and pick up some extra milk")]))
    expect("type a message that says running ten minutes late", .actions([.insert("Running ten minutes late")]))
    guard case .clarify = LiveRouter.route("type a note saying hello and then send it") else {
      preconditionFailure("A spoken payload must not absorb a following command")
    }
    guard case .clarify = LiveRouter.route("type a note saying my password is hunter2") else {
      preconditionFailure("A spoken payload must not carry credentials")
    }
    expect("type the words open three tabs and close the window",
           .actions([.insert("open three tabs and close the window")]))
    expect("replace selected text with \"  π  😊  \"", .actions([.replaceSelection("  π  😊  ")]))
    expect("go to https://example.org/File?Key=Case", .actions([.url(URL(string: "https://example.org/File?Key=Case")!)]))

    // A blocked clause must not leave an executable prefix behind.
    for request in [
      "turn down the volume up to 10%", "turn up the volume 12 percent", "bring the volume down by 70%",
      "tap on the Send button", "press the link called Pay", "click the button named Search",
      "place the cursor inside the password box", "choose Browse on my signal", "do not pick Help",
      "put my cursor in the password field", "select the empty editor button", "select the search field if ready",
      "look up a note in ChatGPT on the web", "search for birds then cancel it on the web",
      "look up a/b and send on the web", "never fire up ChatGPT", "jump to Firefox only if ready",
      "give me 20 fresh tabs", "scroll down half a line", "move down one file", "scroll down six pages",
      "open Safari then wait five minutes", "open Safari then do something", "open ChatGPT or Spotify",
      "if I say open Safari", "please don't open Spotify", "open Safari if you're ready",
      "How do I open Safari?", "wait for 25 hours", "scroll down 31 steps", "open 11 tabs",
      "open ten tabs then open another tab", "set volume to 101%", "set volume to -1",
      "open ../demo", "open /tmp/demo.sh", "open /tmp/../Demo", "open report.pdf",
      "open https://user:password@example.org", "open https://example.org/%00", "open file:///tmp",
      "type hello then press return", "type what I just dictated", "insert the login code",
      "replace selected text with Hello after lunch", "create a folder named Demo, but ask me first",
      "Open Safari and Google Chrome", "search for books, but ask me first", "search for birds and paste",
      "open Safari then search for birds and paste", "type \u{202E}Hello", "open Safari\nlaunch Spotify"
    ] {
      switch LiveRouter.route(request) {
      case .clarify, .planner: break
      default: preconditionFailure("Unsafe direct dispatch for \(request)")
      }
    }

    let marker = "UniquePrivatePayload"
    for action in [LiveAction.openApp(marker), .insert(marker), .insertDraft(marker), .webSearch(marker), .revealFile("/" + marker),
                   .rename(marker), .conversation(marker), .runRecipe(marker)] {
      precondition(!String(describing: action.descriptor).contains(marker))
    }
    precondition(!LiveAction.runRecipe("build; anything").isValid)
    precondition(!LiveAction.openProject("../Example", editor: nil).isValid)
    precondition(!LiveAction.newFolder("nested/child").isValid)
    print("Live grammar checked \(identifiers.count) fixed actions, \(phrases.count) phrases and parameter guards")
  }

  static func verifyDraftRequests() {
    for lead in ["For my draft, write the sentence", "In this draft type the words", "For the draft: insert the phrase"] {
      for body in ["A quiet morning.", "a quiet morning.", "A welcoming breeze!", "The last bus",
                   "Café bleu", "iPhone updates.", "eBay prices.", "cafe\u{301} bleu"] {
        let action = LiveAction.insertDraft(body)
        precondition(action.descriptor.isContextual && action.descriptor.risk == .localChange)
        for phrase in [body, "“\(body)”"] {
          for spoken in [false, true] {
            let route = LiveRouter.route("\(lead) \(phrase)", finalSpeech: spoken)
            guard case .actions(let list) = route, list.count == 1, case .insertDraft(let literal) = list[0],
                  literal.utf8.elementsEqual(body.utf8) else { preconditionFailure("\(lead) \(phrase)") }
          }
        }
      }
      for body in ["about summer", "calling a friend then submit", "Hi and click Send", "an email",
                   "A reply pending approval", "A quiet morning if approved", "Call home", "never mind",
                   "“a test” then send", "the password", "last time I asked", "a\nb"] {
        guard case .clarify = LiveRouter.route("\(lead) \(body)") else { preconditionFailure(body) }
      }
    }
  }

  // A local request or a withdrawal cannot be sent to the planner or
  // become a web search, including when embedded in a longer command.
  static func verifySpokenTargets() {
    var checked = 0
    func assertTarget(_ phrase: String, _ action: LiveAction) {
      for prefix in ["", "Please ", "Could you "] {
        for punctuation in ["", ".", "!"] {
          expect(prefix + phrase + punctuation, .actions([action]))
          checked += 1
        }
      }
      for blocked in ["Do not " + phrase, "Never " + phrase, "“" + phrase + "”",
                      phrase + ", actually never mind", phrase + " only if I confirm"] {
        switch LiveRouter.route(blocked) {
        case .planner, .clarify: break
        default: preconditionFailure("Partial or withdrawn command accepted: " + blocked)
        }
        checked += 1
      }
    }
    for phrase in ["OpenChat GPT", "OpenChatGPT", "OpenChat G P T", "Open Chat GPT", "Switch me over to ChatGPT"] {
      assertTarget(phrase, .openApp("ChatGPT"))
    }
    for name in ["Weekly plan", "Forest notes", "Summer reading"] {
      assertTarget("OpenChat " + name, .conversation(name))
    }
    for field in ["Message", "Search", "Search projects"] {
      for noun in ["box", "field", "text box", "input"] {
        assertTarget("Get the \(field) \(noun) ready for typing", .focusField(field.lowercased()))
      }
    }
    for phrase in ["OpenChat GPT preferences", "OpenChat G P T on another Mac", "OpenChat send",
                   "OpenChat the previous thread", "OpenChat Blue in Slack", "OpenChat Help: now",
                   "Get the Send button ready for typing", "Get the password field ready for typing",
                   "Get the Message box ready for typing when I confirm"] {
      switch LiveRouter.route(phrase) {
      case .clarify, .planner: break
      default: preconditionFailure("Ambiguous request executed: " + phrase)
      }
    }
    for (name, app) in [("Safari", "Safari"), ("Apple Maps", "Maps"), ("Text Edit", "TextEdit")] {
      for phrase in ["Jump back into " + name, "Get " + name + " running", "Make " + name + " the active application"] {
        assertTarget(phrase, .openApp(app))
      }
    }
    for spelling in ["labeled", "labelled", "called", "named"] {
      assertTarget("Click the button " + spelling + " Show Details", .click("show details"))
      assertTarget("Click the field " + spelling + " Search Music", .focusField("search music"))
    }
    for dangerous in ["OpenChat GPT if approved", "OpenChat GPT and send", "OpenChat GPT credentials",
                      "OpenChat GPT please don't", "OpenChat GPT on another Mac", "Type the words OpenChat GPT"] {
      precondition(LiveRouter.route(dangerous) != .actions([.openApp("ChatGPT")]))
      checked += 1
    }
    print("Whole spoken targets and withdrawals checked", checked)
  }

  static func verifySearchBoundaries() {
    let scopes = ["in iCloud", "inside my iCloud Drive", "in this project", "within this document",
      "on this computer", "inside the current window", "on my device", "on disk", "in the Photos app",
      "within my messages", "locally", "in this workspace", "on my hard drive", "in my sent mail",
      "under Contacts", "in Calendar", "in this thread", "in my bookmarks", "in the clipboard",
      "in the selected folder", "on my clipboard", "in my local files", "inside the current conversation"]
    let withdrawals = ["no actually stop", "no, stop", "actually cancel", "stop now", "forget I asked",
      "forget that", "forget that request", "I changed my mind", "please cancel that", "scratch that",
      "don't do it", "do not do that", "wait, cancel", "never mind", "cancel the search", "hold off"]
    var count = 0, failures = 0
    func decline(_ request: String) {
      count += 1
      switch LiveRouter.route(request) {
      case .clarify, .control(.cancel), .control(.stop): return
      default:
        failures += 1
        if failures <= 5 { print("Unblocked synthetic command", request) }
      }
    }
    for verb in ["look up", "google", "search for", "search the web for", "web search for"] {
      for scope in scopes {
        for prefix in ["", "Open Safari and ", "Launch Firefox then "] {
          decline("\(prefix)\(verb) synthetic notes \(scope).")
        }
      }
      for tail in withdrawals {
        for separator in [", ", " — ", " and then "] {
          decline("\(verb) synthetic notes\(separator)\(tail).")
          decline("Open Safari and \(verb) synthetic notes\(separator)\(tail)!")
        }
      }
      for literal in ["contents of the clipboard", "my clipboard", "verification code", "password", "recovery keys"] {
        decline("\(verb) \(literal)")
        decline("\(verb) “\(literal)”")
      }
      for literal in ["how to take notes in Finder", "Art in Colorado", "chess online", "do not do that"] {
        expect("\(verb) “\(literal)”", .actions([.webSearch(literal)]))
      }
    }
    print("Search boundaries checked", count, "failures", failures)
    if failures > 0 { exit(1) }
  }

  static func expect(_ request: String, _ expected: LiveRoute) {
    let actual = LiveRouter.route(request)
    precondition(actual == expected, "\(request) routed to \(actual), expected \(expected)")
  }
}
