import Foundation

enum LiveControl: Equatable, Sendable {
  case stop, cancel, pause, resume, stopListening
  /// Seconds. A nil duration is an open-ended pause.
  case wait(Int?)
}

enum LiveRoute: Equatable, Sendable {
  case actions([LiveAction])
  case control(LiveControl)
  case clarify(String)
  case planner
  /// Exact installed-name lookup only. No action until the bundle is pinned.
  case lookup(String, following: [LiveAction], explicit: Bool)

  /// A command following a discarded turn cannot rely on its app or focus change.
  var requiresCurrentTarget: Bool {
    switch self {
    case .planner: return true
    case .lookup(_, _, let explicit): return !explicit  // A miss can fall back to screen planning.
    case .actions(let actions):
      for action in actions {
        switch action {
        case .media, .volume: continue  // Can precede a click without selecting a target.
        case .screenshot: return true
        default: return action.descriptor.isContextual
        }
      }
      return false
    case .control, .clarify: return false
    }
  }

  // A second, immediate edit still depends on a focus or selection step
  // that was withheld. An explicit app change establishes a new target.
  func dependsOnMissingTarget(editsOnly: Bool) -> Bool {
    guard editsOnly else { return requiresCurrentTarget }
    guard case .actions(let actions) = self else { return false }
    for action in actions {
      switch action {
      case .openApp: return false
      case .edit, .insert, .insertDraft, .replaceSelection: return true
      default: continue
      }
    }
    return false
  }

  var isSafetyControl: Bool {
    switch self {
    case .control(.stop), .control(.stopListening), .control(.pause), .control(.cancel), .control(.wait(nil)):
      return true
    default: return false
    }
  }
}

/// Tracks only routing identity. Never store spoken words or desktop content.
struct LiveSpeechTargets {
  enum Decision { case admit, stale, repeatTarget }

  private var destination: (id: UUID, token: Int)?
  private var missing: (token: Int, part: Int, editsOnly: Bool)?
  private var withheldEpoch: Int?

  mutating func submitted(_ id: UUID, token: Int, automatic: Bool, destinationLead: @autoclosure () -> Bool) {
    if !automatic { destination = nil }
    else if destinationLead() { destination = (id, token) }
  }

  mutating func failed(_ id: UUID, token: Int, part: Int) {
    guard let owner = destination, owner.id == id, owner.token == token else { return }
    destination = nil
    // Other speech can be queued behind a failed launch. Protect the
    // current segment, even when the original request was several turns ago.
    missing = (token, part, false)
  }

  mutating func completedManualTurn() { missing = nil }

  mutating func review(_ route: @autoclosure () -> LiveRoute, token: Int, part: Int, next: Int,
                       epoch: Int, current: Int, automatic: Bool, onset: Double?) -> Decision {
    if epoch != current && !route().isSafetyControl {
      if automatic {
        if withheldEpoch != epoch {
          missing = (token, next, false)
        } else if let missed = missing, missed.editsOnly, missed.token == token, missed.part == part {
          // A stale decode cannot establish a new focus for a later edit.
          missing = (token, next, true)
        }
      }
      return .stale
    }
    guard let missed = missing else { return .admit }
    missing = nil
    guard missed.token == token, missed.part == part, automatic, let onset, onset < 2.25,
          route().dependsOnMissingTarget(editsOnly: missed.editsOnly) else { return .admit }
    withheldEpoch = epoch
    missing = (token, next, true)
    return .repeatTarget
  }
}

enum LiveAction: Hashable, Sendable {
  enum Window: String, CaseIterable, Sendable {
    case previousApp, hide, minimize, maximize, fullScreen, exitFullScreen, desktop
    case left, right, center, otherDisplay, larger, smaller, previousWindow, nextWindow, newWindow, tile, showAllWindows, closeWindow
  }
  enum Browser: String, CaseIterable, Sendable {
    case address, newTab, closeTab, reopenTab, nextTab, previousTab, back, forward, reload
    case find, zoomIn, zoomOut, resetZoom, top, bottom
  }
  enum Edit: String, CaseIterable, Sendable {
    case copy, paste, cut, undo, redo, selectAll, bold, italic, underline, newLine, beginning, end
    case save, findReplace
  }
  enum Media: String, CaseIterable, Sendable {
    case play, pause, next, previous, louder, quieter, mute, unmute, brighter, dimmer
  }
  enum Finder: String, CaseIterable, Sendable {
    case newFolder, rename, info, preview, openSelected, enclosingFolder
    case sortName, sortDate, sortSize, sortKind
  }
  case openApp(String)
  /// Quit one running app by its catalog name (never Sidekick, Finder or a
  /// protected app). The app may ask about unsaved changes: that is left to the user.
  case quitApp(String)
  case openFolder(String)
  case settings(String)
  case window(Window)
  case browser(Browser)
  case url(URL)
  case webSearch(String)
  case findOnPage(String)
  case click(String)
  /// A named button directly below a uniquely identified empty Message field.
  case messageButton(String)
  case focusField(String)
  /// Signed notch count, positive for down. Keep whole pages distinct
  /// from equal counts of notches, lines or repeated scrolls.
  case scroll(Int, byPage: Bool = false)
  case edit(Edit)
  case insertDraft(String)
  case insert(String)
  case replaceSelection(String)
  case media(Media)
  case volume(Int)
  case screenshot
  case finder(Finder)
  case findFile(String)
  case revealFile(String)
  case newFolder(String)
  case rename(String)
  case project(String)
  case conversation(String)
  case newConversation
  case openProject(String, editor: String?)
  case runRecipe(String)
}

enum LiveRisk: String, Sendable {
  case navigation, localChange, sensitive
}

struct LiveActionDescriptor: Equatable, Sendable {
  let id: String
  let isContextual: Bool
  let risk: LiveRisk
  /// Representative phrases. Parameterized grammars and aliases live alongside their parsers.
  let phrases: [String]

  /// Additional dispatch requirements after Live consent. A tier change never grants access.
  enum Requirement: Sendable { case workspace, accessibility, audioOutput, authorizedWorkflow }
  enum Parameter: Sendable {
    case none, appName, folder, pane, link, search, scrollSteps, literal, percentage
    case filePath, filename, projectFolder, destination, recipeLabel, controlLabel
  }
  /// Evidence required to call a result verified. Event delivery alone isn't proof.
  enum Evidence: Sendable {
    case appIdentity, windowState, focusedField, fieldReadback, clipboardChange, audioReadback
    case fileIdentity, playbackState, workflowCheckpoint, dispatchOnly
  }
  let requirement: Requirement
  let parameter: Parameter
  let evidence: Evidence
}

enum LiveSettingsPane: String, CaseIterable, Sendable {
  case general = "General", wifi = "Wi-Fi", bluetooth = "Bluetooth", network = "Network"
  case notifications = "Notifications", sound = "Sound", focus = "Focus", screenTime = "Screen Time"
  case appearance = "Appearance", accessibility = "Accessibility", privacy = "Privacy & Security"
  case displays = "Displays", wallpaper = "Wallpaper", battery = "Battery", keyboard = "Keyboard"
  case trackpad = "Trackpad", mouse = "Mouse", storage = "Storage", about = "About"
  case softwareUpdate = "Software Update", desktop = "Desktop & Dock", lockScreen = "Lock Screen"
  case dateTime = "Date & Time", printers = "Printers & Scanners", controlCenter = "Control Center"
}

// The same registry supplies exact matches and context/risk metadata. Descriptors never
// contain user data, including URLs, text, queries or filenames. The executor revalidates
// the target, permissions and parameters at dispatch before applying the action.
extension LiveAction {
  static let fixedActions: [LiveAction] = {
    var actions = Window.allCases.map(LiveAction.window)
    actions += Browser.allCases.map(LiveAction.browser)
    actions += Edit.allCases.map(LiveAction.edit)
    actions += Media.allCases.map(LiveAction.media)
    actions += Finder.allCases.map(LiveAction.finder)
    actions.append(.screenshot)
    return actions
  }()
  private static let fixedMetadata = Dictionary(uniqueKeysWithValues: fixedActions.map { ($0, $0.makeDescriptor()) })

  var descriptor: LiveActionDescriptor {
    switch self {
    case .window, .browser, .edit, .media, .finder, .screenshot:
      return Self.fixedMetadata[self] ?? makeDescriptor()
    default: return makeDescriptor()
    }
  }

  private func makeDescriptor() -> LiveActionDescriptor {
    typealias D = LiveActionDescriptor
    func make(_ id: String, _ contextual: Bool, _ risk: LiveRisk, _ requirement: D.Requirement,
              _ parameter: D.Parameter, _ evidence: D.Evidence, _ phrases: [String]) -> D {
      D(id: id, isContextual: contextual, risk: risk, phrases: phrases,
        requirement: requirement, parameter: parameter, evidence: evidence)
    }
    switch self {
    case .openApp: return make("app.open", false, .navigation, .workspace, .appName, .appIdentity,
      ["open <application>", "switch to <application>"])
    case .quitApp: return make("app.quit", false, .localChange, .workspace, .appName, .appIdentity,
      ["quit <application>", "close <application>"])
    case .openFolder: return make("folder.open", false, .navigation, .workspace, .folder, .fileIdentity, ["open <folder>"])
    case .settings: return make("settings.open", false, .navigation, .workspace, .pane, .dispatchOnly, ["open <pane> settings"])
    case .window(let op):
      let proof: D.Evidence = op == .showAllWindows ? .dispatchOnly : .windowState
      return make("window." + op.rawValue, true, op.risk, .accessibility, .none, proof, op.phrases)
    case .browser(let op):
      let proof: D.Evidence = op == .address || op == .find ? .focusedField : .dispatchOnly
      return make("browser." + op.rawValue, true, op == .closeTab ? .sensitive : .navigation,
        .accessibility, .none, proof, op.phrases)
    case .url: return make("browser.visit", false, .navigation, .workspace, .link, .dispatchOnly, ["go to <website>"])
    case .webSearch: return make("browser.search", true, .navigation, .accessibility, .search, .dispatchOnly, ["search for <query>"])
    case .findOnPage: return make("browser.findText", true, .navigation, .accessibility, .search, .fieldReadback, ["find <text> on this page"])
    case .click, .messageButton: return make("control.press", true, .navigation, .accessibility, .controlLabel, .dispatchOnly,
      ["click <navigation label>", "click on the <label> button"])
    case .focusField: return make("control.focus", true, .navigation, .accessibility, .controlLabel, .focusedField,
      ["focus the <label> field", "click the search box"])
    case .scroll: return make("scroll", true, .navigation, .accessibility, .scrollSteps, .windowState, ["scroll <direction> <count>"])
    case .edit(let op):
      let proof: D.Evidence = switch op {
      case .beginning, .end, .selectAll: .fieldReadback
      case .copy, .cut: .clipboardChange
      default: .dispatchOnly
      }
      return make("edit." + op.rawValue, true, op.risk, .accessibility, .none, proof, op.phrases)
    case .insertDraft: return make("edit.insertDraft", true, .localChange, .accessibility, .literal, .fieldReadback,
      ["for my draft, type the words <text>"])
    case .insert: return make("edit.insert", true, .localChange, .accessibility, .literal, .fieldReadback,
      ["type <text>", "insert the words <text>"])
    case .replaceSelection: return make("edit.replace", true, .sensitive, .accessibility, .literal, .fieldReadback,
      ["replace selected text with <text>"])
    case .media(let op):
      let policy: (requirement: D.Requirement, proof: D.Evidence) = switch op {
      case .louder, .quieter, .mute, .unmute: (.audioOutput, .audioReadback)
      case .play, .pause: (.accessibility, .playbackState)
      default: (.accessibility, .dispatchOnly)
      }
      return make("media." + op.rawValue, false, .localChange, policy.requirement,
        .none, policy.proof, op.phrases)
    case .volume: return make("media.volume", false, .localChange, .audioOutput, .percentage, .audioReadback, ["set volume to <percent>"])
    case .screenshot: return make("screen.capture", false, .sensitive, .accessibility, .none, .dispatchOnly,
      ["take a screenshot", "capture the screen", "screenshot", "take a screen shot", "capture my screen", "take a screenshot of my screen"])
    case .finder(let op): return make("finder." + op.rawValue, true, op.risk, .accessibility, .none, .dispatchOnly, op.phrases)
    case .findFile: return make("finder.search", true, .navigation, .accessibility, .search, .fieldReadback, ["search for a file named <name>"])
    case .revealFile: return make("finder.reveal", false, .navigation, .workspace, .filePath, .fileIdentity, ["show <path> in finder"])
    case .newFolder: return make("finder.create", true, .sensitive, .accessibility, .filename, .fileIdentity, ["create a folder named <name>"])
    case .rename: return make("finder.renameItem", true, .sensitive, .accessibility, .filename, .fileIdentity, ["rename this file to <name>"])
    case .project: return make("project.select", true, .navigation, .authorizedWorkflow, .destination, .workflowCheckpoint,
      ["switch to the <name> project in ChatGPT"])
    case .conversation: return make("conversation.select", true, .navigation, .authorizedWorkflow, .destination, .workflowCheckpoint,
      ["resume the conversation named <name>"])
    case .newConversation: return make("conversation.new", true, .localChange, .authorizedWorkflow, .none, .workflowCheckpoint,
      ["create a new conversation", "new chat"])
    case .openProject: return make("project.open", false, .sensitive, .workspace, .projectFolder, .dispatchOnly,
      ["open the project <path> in <editor>"])
    case .runRecipe: return make("recipe.run", true, .sensitive, .authorizedWorkflow, .recipeLabel, .workflowCheckpoint,
      ["run approved build", "run the approved test suite"])
    }
  }
}

// Combine a few literal alternatives at initialization, rather than testing every alias
// at request time. Each key is a whole utterance. This is intentionally not fuzzy matching.
private func variants(_ parts: [String]...) -> [String] {
  parts.reduce([""]) { phrases, choices in
    phrases.flatMap { head in choices.map { $0.isEmpty ? head : head.isEmpty ? $0 : head + " " + $0 } }
  }
}

private let article = ["", "the", "this", "my", "the current", "current"]
private let reference = ["", "that", "it", "this"]

private extension LiveAction.Window {
  var risk: LiveRisk {
    switch self {
    case .previousApp, .desktop, .previousWindow, .nextWindow, .showAllWindows: return .navigation
    case .closeWindow: return .sensitive
    default: return .localChange
    }
  }

  var phrases: [String] {
    let window = ["window"]
    switch self {
    case .previousApp:
      return variants(["go back to", "switch to", "switch back to", "return to", "bring back"],
                      ["the", "my", ""], ["previous", "last"], ["app", "application"])
        + variants(["return to", "switch back to"], ["the app", "the application"], ["i was just in", "i was just using"])
        + ["switch back", "switch apps", "last app", "previous app", "previous application",
           "switch back to the app i was just using", "switch back to the app i was using",
           "take me back to the last app i used", "go back to the last app i used"]
    case .hide:
      return variants(["hide"], article, ["application", "app"]) + ["hide this", "hide it", "hide the app i'm using"]
    case .minimize: return variants(["minimize", "minimise"], article, window) + ["minimize", "minimize it"]
    case .maximize:
      return variants(["maximize", "maximise", "zoom", "fill"], article, window) + ["maximize", "maximize it"]
    case .fullScreen:
      return variants(["enter", "go", "go to", "go into", "switch to", "make this window", "make this", ""],
                      ["fullscreen", "full screen", "full screen mode"])
        + variants(["put", "get"], ["this app", "the app", "this window", "the window"], ["in", "into"], ["full screen", "fullscreen"])
    case .exitFullScreen:
      return variants(["exit", "leave", "get out of", "get me out of", "go out of"], ["fullscreen", "full screen", "full screen mode"])
    case .desktop:
      return variants(["show", "reveal", "show me", "go to", "go back to", "switch to"], ["", "my", "the"], ["desktop"])
        + ["take me to the desktop", "take me to my desktop"]
    case .left, .right:
      let side = rawValue
      return variants(["move", "tile", "snap", "put"], article, window, ["to the", "to", "on the", ""],
                      [side, side + " side", side + " half"])
        + variants(["move", "tile", "snap", "put"], ["this", "the", "my"], window, ["to the", "on the"],
                   [side + " half", side + " side", side], ["of the", "of my"], ["display", "screen"])
        + variants(["get", "move", "put"], ["this window", "the window"], ["onto the"], [side + " half of the screen", side + " half of the display"])
        + ["move it to the " + side, "tile " + side, "move window " + side + " half of screen"]
    case .center:
      return variants(["center", "centre"], article + ["the active"], window)
        + variants(["move"], article, window, ["to the center", "to the middle"])
        + variants(["put", "move"], ["the window", "this window"], ["in the center", "in the middle"], ["of the screen", "of the display"])
    case .otherDisplay:
      return variants(["move", "send"], article, window, ["to the", "to my", "to"], ["other", "next", "second"], ["display", "screen", "monitor"])
    case .larger, .smaller:
      let size = self == .larger ? ["larger", "bigger", "wider"] : ["smaller", "narrower"]
      return variants(["make"], article, window, ["", "a bit", "a little"], size) + variants(["make it", "make this"], size)
        + variants([self == .larger ? "enlarge" : "shrink"], article, window)
    case .previousWindow, .nextWindow:
      let which = self == .nextWindow ? ["next"] : ["previous", "last"]
      return variants(["switch to", "switch me to", "go to", "move to", ""], ["", "the"], which, window)
        + variants(["bring the"], which, window, ["forward", "to the front"])
        + variants(["switch windows,", "switch windows within this app,"], which, ["one"])
    case .closeWindow: return variants(["close"], article, window)
    case .newWindow:
      return variants(["open", "create", ""], ["a new", "new", "another", "a separate", "a separate new"], window)
    case .tile:
      return variants(["tile", "arrange", "put"], ["these", "the", "both", "my", ""], ["windows side by side"])
    case .showAllWindows: return ["show all windows", "show my windows", "open mission control", "mission control"]
    }
  }
}

private extension LiveAction.Browser {
  var phrases: [String] {
    switch self {
    case .address:
      return variants(["select", "focus", "focus on", "open", "go to", "click", "click on", "click in", "click into", "highlight", ""],
                      ["", "the", "my", "the browser", "browser"], ["url", "url bar", "url field", "url box",
                       "address bar", "address field", "address box", "location bar", "location field", "omnibox"])
    case .newTab:
      return variants(["open", "create", "add", "make", "give me", ""], ["a new", "new", "a fresh", "another", "one more"], ["tab", "browser tab"])
        + variants(["open", "create", "add", "make"], ["a tab", "a browser tab"])
    case .closeTab:
      return variants(["close"], article + ["that", "the new", "that new", "this new"], ["tab", "browser tab"])
    case .reopenTab:
      return variants(["reopen", "re open", "restore", "bring back", "open"], ["the", "my", ""],
                      ["last closed", "most recently closed", "previously closed"], ["tab"])
        + ["restore the last tab", "reopen the last tab", "undo close tab", "reopen closed tab", "reopen the tab i just closed", "restore the tab i just closed"]
    case .nextTab, .previousTab:
      return variants(["go to", "switch to", "move to", "jump to", "select", ""], ["", "the"],
                      self == .nextTab ? ["next"] : ["previous", "prev"], ["tab", "browser tab"])
        + variants(["jump over to", "switch to", "move to", "go to"], ["the tab on the"],
                   [self == .nextTab ? "right" : "left"])
        + (self == .previousTab ? ["go back to the previous tab", "go back one tab"] : ["go forward one tab"])
    case .back: return ["back", "go back", "go back in the browser", "go back a page", "go back one page", "navigate back", "take me back one page", "previous page"]
    case .forward: return ["go forward", "go forward in the browser", "go forward a page", "go forward one page", "navigate forward", "take me forward one page", "next page"]
    case .reload:
      return variants(["refresh", "reload"], article, ["page", "webpage", "web page", "tab"]) + ["refresh", "reload"]
    case .find:
      return ["find", "open find", "open the find bar", "show the find bar", "search this page",
              "bring up find on page", "find in page", "find on page", "find on this page", "search on this page", "find in this page"]
    case .zoomIn: return ["zoom in", "zoom in on this page", "increase zoom", "zoom into this page"]
    case .zoomOut: return ["zoom out", "zoom out of this page", "zoom out on this page", "decrease zoom"]
    case .resetZoom:
      return variants(["reset"], ["", "the"], ["zoom", "page zoom"], ["", "to 100%", "to 100 percent"])
        + ["actual size", "zoom to actual size", "zoom to 100%", "zoom to 100 percent"]
    case .top, .bottom:
      return variants(["scroll", "go", "jump", "take me", "scroll all the way", "take me all the way"], ["to the", "to"], [rawValue],
                      ["", "of the page", "of this page", "of the website"])
        + variants(["go to the", "jump to the"], self == .top ? ["top", "start"] : ["bottom", "end"],
                   ["of this webpage", "of the webpage", "of this web page", "of the web page"])
        + variants(["back to the", "back to the very"], [rawValue], ["of the page", "of this page"])
    }
  }
}

private extension LiveAction.Edit {
  var risk: LiveRisk {
    switch self {
    case .cut, .paste, .save: return .sensitive
    case .beginning, .end, .selectAll, .findReplace: return .navigation
    default: return .localChange
    }
  }
  var phrases: [String] {
    let selection = ["the selection", "my selection", "the selected text", "selected text", "this text", "the highlighted text",
                     "the highlighted words", "the selected words", "what i selected", "what i've selected",
                     "what i highlighted", "what i've highlighted"]
    switch self {
    case .copy, .cut, .bold, .underline:
      return variants([rawValue], reference + selection)
        + (self == .copy ? variants(["put", "copy"], ["the selection", "the selected text"], ["on the clipboard", "to the clipboard"]) : [])
        + (self == .bold ? variants(["make"], ["this", "it", "that"] + selection, ["bold"]) + ["toggle bold"] : [])
    case .paste:
      return variants(["paste"], reference, ["", "here", "into the current text field", "into this field", "in this field"])
        + ["paste from the clipboard", "paste clipboard", "paste what i copied"]
    case .undo, .redo:
      return variants([rawValue], reference)
        + variants([rawValue], ["the last", "my last", "that last", "last"], ["action", "edit", "change"])
        + variants([rawValue], ["the last"], ["change", "edit"], ["i made"])
        + (self == .redo ? ["do that edit over again with redo", "redo that edit"] : [])
    case .selectAll:
      return variants(["select all", "select everything", "select all text", "select all the text", "highlight everything"],
                      ["", "in this field", "in the current field"])
    case .italic:
      return variants(["italicize", "italicise"], reference + selection)
        + variants(["make"], selection, ["italic", "italics"])
        + ["italic", "italics", "make this italic", "make this italics", "make it italic", "toggle italics"]
    case .newLine: return variants(["create", "add", "insert", "start", ""], ["a", ""], ["new line", "line break"]) + ["newline"]
    case .beginning, .end:
      return variants(["go to", "move to", "move the cursor to", "jump to", ""], ["the", ""],
                      self == .end ? ["end"] : ["beginning", "start"], ["of the", "of this", "of"], ["document"])
    case .save: return variants(["save"], article, ["document", "file"]) + ["save", "save it", "save this"]
    case .findReplace: return variants(["", "open", "open up", "show"], ["find and replace"])
    }
  }
}

private extension LiveAction.Media {
  var phrases: [String] {
    let sound = ["volume", "the volume", "my volume", "system volume", "the system volume", "sound", "the sound"]
    let light = ["brightness", "the brightness", "screen brightness", "the screen brightness", "display brightness"]
    switch self {
    case .play: return variants(["play", "resume"], ["music", "the music", "audio", "playback", "the song", "the video"]) + ["play"]
    case .pause: return variants(["pause"], ["music", "the music", "audio", "playback", "the song", "the video", "this song"])
    case .next, .previous:
      return variants(["go to", "play", "skip to", ""], ["the", ""], [rawValue], ["track", "song"])
        + (self == .next ? ["skip", "skip track", "skip this song", "skip this track"] : ["go back a track", "previous song", "go back to the previous track", "go back to the previous song"])
    case .louder, .quieter, .brighter, .dimmer:
      let up = self == .louder || self == .brighter
      let target = self == .louder || self == .quieter ? sound : light
      return variants(up ? ["increase", "raise", "turn up"] : ["decrease", "lower", "reduce", "turn down"], target)
        + variants(["turn", "bring", ""], target, [up ? "up" : "down"])
        + variants(["make it", ""], [rawValue])
    case .mute, .unmute: return variants([rawValue], sound + ["", "audio", "the audio", "my audio", "system audio", "the computer audio", "computer audio", "my speakers", "the speakers"])
    }
  }
}

private extension LiveAction.Finder {
  var risk: LiveRisk {
    switch self {
    case .newFolder, .rename, .openSelected: return .sensitive
    case .info, .preview, .enclosingFolder: return .navigation
    default: return .localChange
    }
  }

  var phrases: [String] {
    let item = ["item", "file", "folder"]
    switch self {
    case .newFolder: return variants(["new", "create a new", "create a", "make a", "make a new", "add a new"], ["folder"])
    case .rename:
      return variants(["rename"], ["this", "that", "the selected", "the", "selected", "an"], item)
        + ["rename", "rename this", "rename the selection"]
    case .info:
      return variants(["get info", "get information", "show info"], ["on", "for", "about"], ["this", "that", "the selected", "an", "the"], item)
        + ["get info", "show info", "get information", "get info on this"]
    case .preview: return variants(["preview", "quick look"], ["the selected", "selected", "a selected", "this", "that", "the"], item)
        + variants(["preview", "quick look"], ["the"], item, ["i have selected", "i selected"])
        + ["quick look", "preview the selection"]
    case .openSelected:
      return variants(["open"], ["that", "this", "selected", "the selected"], item)
        + ["open selection", "open the selection"]
    case .enclosingFolder: return ["go up a folder", "go up one folder", "open the folder one level up", "open the folder one level above", "go to parent folder", "open the parent folder", "open the enclosing folder", "show enclosing folder"]
    case .sortName, .sortDate, .sortSize, .sortKind:
      let key: [String]
      switch self {
      case .sortName: key = ["name", "filename", "file name"]
      case .sortDate: key = ["date", "date modified", "modified date", "modification date"]
      case .sortSize: key = ["size", "file size"]
      default: key = ["kind", "type", "file type"]
      }
      return variants(["sort", "arrange"], ["files", "the files", "these files", "this folder", "items", ""], ["by"], key)
    }
  }
}
