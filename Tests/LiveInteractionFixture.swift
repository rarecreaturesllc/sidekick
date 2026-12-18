// Isolated in-process AppKit fixture. No app activation, windows on screen, AX
// permission or messages to another application. Build with swiftc:
// swiftc -parse-as-library Sources/LiveInteraction{,Scene}.swift Tests/LiveInteractionFixture.swift -o .build/conversation-check
import AppKit

@MainActor private final class ConversationFixture: NSObject, LiveConversationPort {
  typealias Scene = LiveConversationScene
  typealias Failure = LiveInteractionFailure
  enum Fault {
    case none, missingProject, duplicateProject, ambiguousEditor, dialog, attached, focus, changedEditor,
         network, rateLimit, approval, expired, staleWindow, uncertainSend, secure, inactive, hiddenSend,
         conflictingSelection, staleProject, quotedReply, unknownDraft, headingOnly, conflictingHeading
  }

  let projectName = "Project A"
  let project = NSButton(title: "Project A", target: nil, action: nil)
  let new = NSButton(title: "New chat", target: nil, action: nil)
  let thread = NSButton(title: "Isolated review", target: nil, action: nil)
  let groupedHeaders = ["Polaris", "Amber"].map { NSButton(title: $0, target: nil, action: nil) }
  var groupedSelection: Int?
  var groupedPresses = [String]()
  let editor = NSTextView(frame: CGRect(x: 0, y: 0, width: 470, height: 120))
  let send = NSButton(title: "Send", target: nil, action: nil)
  let stop = NSButton(title: "Stop generating", target: nil, action: nil)
  let web = NSObject()
  let pane = NSObject()
  let window = NSObject()
  let otherWindow = NSObject()
  var focused = false
  var hideWelcomeOnInput = false
  var hideFieldPromptOnInput = false
  var replacePane = false
  var replaceProject = false
  var omitWelcome = false
  var selected = true
  var busy = false
  var active = false
  var unreadableReads = 0
  var composerPrompt = ""
  var structuralLine: String?
  var retainsLineOnInput = false
  var enabledEmptySend = false
  var treeRequests = 0
  var access = LiveConversationTree()
  var sends = 0
  var inputs = 0
  var openCount = 0
  var permit = true
  var checkpoint = false
  var messages: [(String, String)] = []
  var fault: Fault = .none
  private var buttons = [Int: NSButton]()

  override init() {
    super.init()
    for control in [project, new, thread, send, stop] + groupedHeaders { control.setAccessibilityRole(.button) }
    new.target = self
    new.action = #selector(openNew)
    send.target = self
    send.action = #selector(sendMessage)
    editor.isRichText = false
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
  }

  @objc func openNew() {
    precondition(editor.string.isEmpty)
    messages = []
    openCount += 1
    focused = false
    selected = true
  }

  @objc func sendMessage() {
    precondition(checkpoint && focused && !editor.string.isEmpty)
    sends += 1
    messages.append(("User", editor.string))
    editor.string = ""
    busy = true
  }

  func requestTree(_ bundleID: String) throws {
    guard bundleID == "local.fixture" else { throw Failure.unavailable }
    treeRequests += 1
    access.remember(LiveControlRef(raw: window))
  }

  func activate(_ bundleID: String) async throws {
    guard bundleID == "local.fixture" else { throw Failure.unavailable }
    active = true
  }

  func read(_ bundleID: String, foreground: Bool) async throws -> Scene {
    guard bundleID == "local.fixture", fault != .inactive else { throw Failure.unavailable }
    if foreground && active && access.needsRequest(LiveControlRef(raw: window)) { try requestTree(bundleID) }
    var nodes = [Scene.Node]()
    buttons.removeAll()
    @discardableResult func add(_ parent: Int?, _ role: String, _ name: String = "",
                               raw: NSObject? = nil, selected: Bool = false,
                               value: String? = nil) -> Int {
      var n = Scene.Node(ref: LiveControlRef(raw: raw ?? NSObject()), parent: parent, role: role)
      n.name = name
      n.selected = selected
      n.value = value
      nodes.append(n)
      return nodes.count - 1
    }
    @discardableResult func button(_ p: Int, _ button: NSButton, selected: Bool = false) -> Int {
      let i = add(p, button.accessibilityRole()?.rawValue ?? "AXButton", button.title, raw: button, selected: selected)
      nodes[i].enabled = button.isEnabled
      buttons[i] = button
      return i
    }
    let windowIndex = add(nil, "AXWindow", raw: window)
    let root = add(windowIndex, "AXGroup", "ChatGPT", raw: replacePane ? web : pane)
    let nav = add(root, "AXGroup", "Sidebar")
    if let groupedSelection {
      for (index, header) in groupedHeaders.enumerated() {
        let current = groupedSelection == index
        let group = add(nav, "AXGroup", header.title, selected: current)
        button(group, header, selected: current)
        add(group, "AXButton", "New chat in " + header.title)
        add(group, "AXButton", header.title + " review 1", selected: current && !messages.isEmpty)
      }
      let title = groupedHeaders[groupedSelection].title
      add(root, "AXHeading", "Current project: " + title)
      if !messages.isEmpty { add(root, "AXHeading", "Current conversation: " + title + " review 1") }
    } else {
      for _ in 0..<(fault == .duplicateProject ? 2 : fault == .missingProject ? 0 : 1) {
        let group = add(nav, "AXGroup")
        let projectIndex = button(group, project, selected: selected)
        if replaceProject {
          nodes[projectIndex] = Scene.Node(ref: LiveControlRef(raw: otherWindow), parent: group, role: "AXButton")
          nodes[projectIndex].name = project.title
          nodes[projectIndex].selected = selected
        }
        nodes[projectIndex].expanded = true
        button(group, new)
        if !messages.isEmpty { button(group, thread, selected: selected && fault != .headingOnly) }
      }
    }
    if fault == .headingOnly {
      add(root, "AXHeading", "Current project: " + project.title)
      add(root, "AXHeading", "Current conversation: " + thread.title)
    }
    if fault == .conflictingHeading { add(root, "AXHeading", "Current conversation: Another review") }
    if fault == .conflictingSelection || (fault == .staleProject && checkpoint) {
      let other = add(nav, "AXGroup")
      let header = add(other, "AXButton", "Project B")
      nodes[header].expanded = true
      add(other, "AXLink", "Another conversation", selected: true)
    }
    if fault == .dialog { add(root, "AXSheet") }
    if fault == .approval { add(root, "AXButton", "Allow once") }
    if fault == .network { add(root, "AXStaticText", "Reconnecting…") }
    if fault == .rateLimit { add(root, "AXStaticText", "Rate limit reached") }
    if messages.isEmpty && !omitWelcome && (!hideWelcomeOnInput || editor.string.isEmpty) {
      add(root, "AXHeading", "New chat")
    }
    for message in messages {
      let group = add(root, "AXGroup", message.0)
      let container = fault == .quotedReply && message.0 == "Assistant" ? add(group, "AXBlockQuote") : group
      add(container, "AXStaticText", value: message.1)
    }
    let field = add(root, editor.accessibilityRole()?.rawValue ?? "AXTextArea",
                    composerPrompt.isEmpty ? "Message" : "", raw: editor,
                    value: editor.string)
    if !composerPrompt.isEmpty {
      nodes[field].placeholder = composerPrompt
      nodes[field].value = editor.string.isEmpty
        ? Scene.editorValue(composerPrompt, count: nil, placeholder: composerPrompt, evidence: .emptyAtStart)
        : Scene.editorValue(editor.string, count: editor.string.utf16.count, placeholder: composerPrompt, evidence: .containsText)
    }
    if hideFieldPromptOnInput && !editor.string.isEmpty {
      nodes[field].name = ""
      nodes[field].placeholder = ""
    }
    if let line = structuralLine, editor.string.isEmpty {
      nodes[field].value = line
      nodes[field].presentationMarker = true
      nodes[field].emptyLineMarker = line
    } else if let line = structuralLine, retainsLineOnInput {
      nodes[field].value = editor.string + line
    }
    if unreadableReads > 0 {
      nodes[field].value = nil
      unreadableReads -= 1
    }
    if fault == .secure { nodes[field].subrole = "AXSecureTextField" }
    if fault == .ambiguousEditor { add(root, "AXTextArea", "Message", value: "") }
    if fault == .unknownDraft { add(root, "AXTextArea", "Notes", value: "My story") }
    if fault == .attached && inputs > 0 { add(root, "AXButton", "Remove attachment") }
    if busy { button(root, stop) }
    if (enabledEmptySend || !editor.string.isEmpty) && fault != .hiddenSend { button(root, send) }
    let stale = fault == .staleWindow && checkpoint
    let focus = (fault == .focus && checkpoint) ? web : editor
    return Scene(pid: 7, window: LiveControlRef(raw: stale ? otherWindow : window),
                 nodes: nodes, focused: focused ? LiveControlRef(raw: focus) : nil)
  }

  func press(_ index: Int, in scene: Scene) throws {
    guard let button = buttons[index] else { throw Failure.action }
    if let header = groupedHeaders.firstIndex(where: { $0 === button }) {
      groupedSelection = header
      groupedPresses.append(button.title)
      messages.removeAll()
      return
    }
    if button === thread { selected = true; return }
    guard button === new else { throw Failure.project }
    button.performClick(nil)
  }

  func focus(_ index: Int, in scene: Scene) throws {
    guard scene.nodes[index].ref.raw === editor else { throw Failure.composer }
    focused = true
  }

  func type(_ text: String, at index: Int, in scene: Scene, authorized: @escaping () -> Bool) async throws {
    guard authorized(), focused, active, editor.string.isEmpty else { throw Failure.unauthorized }
    inputs += 1
    editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
    if fault == .expired { permit = false }
  }

  func clearProbe(field: Int, in scene: Scene, exact: String) throws {
    guard focused, editor.string == exact, scene.nodes[field].ref.raw === editor else { throw Failure.insertion }
    editor.replaceCharacters(in: NSRange(location: 0, length: editor.string.utf16.count), with: "")
  }

  func submit(_ button: Int, field: Int, in scene: Scene, exact: String, authorized: () -> Bool) throws {
    guard authorized(), focused, editor.string == exact, scene.nodes[field].ref.raw === editor,
          buttons[button] === send else { throw Failure.insertion }
    send.performClick(nil)
    if fault == .uncertainSend { throw Failure.delivery }
  }

  func response(_ text: String) {
    messages.append(("Assistant", text))
    busy = false
  }
}

/// This port can only inspect the same unsent draft and record a simulated
/// Send. Any attempt to prepare another editor is a regression.
@MainActor private final class UnsentCheckPort: LiveConversationPort {
  typealias Scene = LiveConversationScene
  var scene: Scene
  var submissions = 0
  var checkpoints = 0
  init(_ scene: Scene) { self.scene = scene }
  func requestTree(_ bundleID: String) throws {}
  func activate(_ bundleID: String) async throws {}
  func read(_ bundleID: String, foreground: Bool) async throws -> Scene { scene }
  func press(_ index: Int, in scene: Scene) throws { fatalError("Navigated away from unsent check") }
  func focus(_ index: Int, in scene: Scene) throws { fatalError("Refocused the editor") }
  func type(_ text: String, at index: Int, in scene: Scene, authorized: @escaping () -> Bool) async throws {
    fatalError("Retyped an unsent check")
  }
  func clearProbe(field: Int, in scene: Scene, exact: String) throws { fatalError("Cleared a draft") }
  func submit(_ button: Int, field: Int, in scene: Scene, exact: String, authorized: () -> Bool) throws {
    precondition(authorized() && checkpoints == 1 && submissions == 0)
    precondition(scene.nodes[field].ref == scene.focused && scene.nodes[field].value == exact)
    precondition(scene.nodes[button].name == "Send" && scene.nodes[button].enabled)
    submissions += 1
  }
}

@main struct ConversationFixtureChecks {
  typealias Target = LiveInteraction.Target
  typealias Failure = LiveInteractionFailure

  static func activationChecks() throws {
    let original = LiveControlRef(raw: NSObject()), other = LiveControlRef(raw: NSObject())
    var handoff = LiveWindowHandoff(expected: original)
    let transitions: [(Bool, Bool, LiveControlRef?)] = [
      (false, false, nil), (true, false, nil), (true, true, nil),
      (true, true, other), (true, true, original)
    ]
    for (active, front, focused) in transitions {
      let ready = try handoff.ready(active: active, frontmost: front, window: focused)
      precondition(!ready)
    }
    let settled = try handoff.ready(active: true, frontmost: true, window: original)
    precondition(settled)
    do {
      _ = try handoff.ready(active: true, frontmost: true, window: other)
      fatalError("Accepted a different conversation window")
    } catch Failure.windowChanged {}
    do {
      _ = try handoff.ready(active: false, frontmost: false, window: original)
      fatalError("Reclaimed focus after losing the approved app")
    } catch Failure.foreground {}
    var stalled = LiveWindowHandoff(expected: original)
    _ = try stalled.ready(active: false, frontmost: true, window: nil)
    precondition(stalled.failure == .activation)
    _ = try stalled.ready(active: true, frontmost: true, window: other)
    precondition(stalled.failure == .windowFocus)
    print("Verified staged foreground activation, window identity and interruption handling")
  }

  @MainActor static func disappearingWelcome(_ target: Target, prompt: String) async throws {
    let app = target.bundleID, project = target.project
    let fixture = ConversationFixture()
    let driver = LiveInteraction(port: fixture)
    fixture.hideWelcomeOnInput = true
    try await driver.probe(bundleID: app, project: project, authorized: { true })
    precondition(fixture.editor.string.isEmpty && fixture.inputs == 1 && fixture.sends == 0)
    try await driver.dispatch(prompt, to: target, authorized: { true }) {
      precondition(fixture.editor.string == prompt)
      fixture.checkpoint = true
    }
    precondition(fixture.inputs == 2 && fixture.sends == 1 && fixture.messages.first?.1 == prompt)

    let late = ConversationFixture()
    try await LiveInteraction(port: late).dispatch(prompt, to: target, authorized: { true }) {
      late.checkpoint = true
      late.hideWelcomeOnInput = true
    }
    precondition(late.inputs == 1 && late.sends == 1)

    // A rich editor may expose its prompt as either the accessible name or
    // placeholder, then lose that cue and the welcome heading together.
    for (hint, hideHeading) in [("", true), ("Do anything", true), ("Do anything", false)] {
      let changing = ConversationFixture()
      changing.focused = true
      changing.composerPrompt = hint
      changing.hideWelcomeOnInput = hideHeading
      changing.hideFieldPromptOnInput = true
      try await LiveInteraction(port: changing).dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
        precondition(changing.editor.string == prompt)
        changing.checkpoint = true
      }
      precondition(changing.openCount == 0 && changing.inputs == 1 && changing.sends == 1)
      precondition(changing.messages.first?.1 == prompt)
    }

    let staged = ConversationFixture()
    staged.focused = true
    staged.hideWelcomeOnInput = true
    staged.omitWelcome = true
    let unknown = try await staged.read(app, foreground: true)
    precondition(!unknown.fresh && (try? unknown.pinFreshDraft(project: project, text: prompt)) == nil)
    staged.omitWelcome = false
    let empty = try await staged.read(app, foreground: true)
    let pin = try empty.pinFreshDraft(project: project, text: prompt)
    staged.inputs = 1
    staged.editor.string = String(prompt.prefix(1))
    let partial = try await staged.read(app, foreground: true)
    precondition((try? partial.composer()) == nil && (try? partial.composer(draft: pin)) == nil)
    staged.editor.string = prompt
    let complete = try await staged.read(app, foreground: true)
    precondition(!complete.fresh && (try? complete.composer()) == nil && (try? complete.sendButton()) == nil)
    precondition((try? complete.sendButton(draft: pin)) != nil)
    staged.hideFieldPromptOnInput = true
    let anonymous = try await staged.read(app, foreground: true)
    let original = try anonymous.composer(draft: pin)
    precondition(anonymous.nodes[original].name.isEmpty && anonymous.nodes[original].placeholder.isEmpty)
    precondition((try? anonymous.composer()) == nil && (try? anonymous.sendButton()) == nil)
    precondition((try? anonymous.sendButton(draft: pin)) != nil)
    func rejectAnonymous(_ nodes: [LiveConversationScene.Node], focused: LiveControlRef?) {
      let other = LiveConversationScene(pid: anonymous.pid, window: anonymous.window, nodes: nodes, focused: focused)
      precondition((try? other.sendButton(draft: pin)) == nil)
    }
    var unrelated = anonymous.nodes
    let decoy = LiveControlRef(raw: NSObject())
    unrelated[original] = .init(ref: decoy, parent: unrelated[original].parent, role: "AXTextArea", value: prompt)
    rejectAnonymous(unrelated, focused: decoy)
    var additional = anonymous.nodes
    additional.append(.init(ref: decoy, parent: additional[original].parent, role: "AXTextArea", value: ""))
    rejectAnonymous(additional, focused: anonymous.focused)
    var renamed = anonymous.nodes
    renamed[original].name = "Notes"
    rejectAnonymous(renamed, focused: anonymous.focused)
    var edited = anonymous.nodes
    edited[original].value = prompt + " "
    rejectAnonymous(edited, focused: anonymous.focused)
    staged.hideFieldPromptOnInput = false
    // An identical-looking, focused replacement must not inherit the draft.
    var swapped = complete.nodes
    let field = try complete.composer(draft: pin)
    let replacement = LiveControlRef(raw: NSObject())
    swapped[field] = .init(ref: replacement, parent: swapped[field].parent, role: swapped[field].role,
                           name: "Message", value: prompt)
    let changed = LiveConversationScene(pid: complete.pid, window: complete.window,
                                        nodes: swapped, focused: replacement)
    precondition((try? changed.sendButton(draft: pin)) == nil)
    staged.checkpoint = true
    for fault in [ConversationFixture.Fault.ambiguousEditor, .secure, .focus, .unknownDraft, .attached,
                  .staleProject, .staleWindow, .hiddenSend, .approval, .dialog, .conflictingSelection] {
      staged.fault = fault
      let unsafe = try await staged.read(app, foreground: true)
      precondition((try? unsafe.sendButton(draft: pin)) == nil, "Lost draft protection for \(fault)")
    }
    staged.fault = .none
    staged.busy = true
    let busy = try await staged.read(app, foreground: true)
    precondition((try? busy.sendButton(draft: pin)) == nil)
    staged.busy = false
    staged.messages = [("User", "Another message")]
    let stale = try await staged.read(app, foreground: true)
    precondition((try? stale.sendButton(draft: pin)) == nil)

    // A retained or returning label cannot certify the identity of the draft.
    for initialHeading in [true, false] {
      for finalHeading in [true, false] {
        for replaceProject in [false, true] {
          let moved = ConversationFixture()
          moved.hideWelcomeOnInput = !initialHeading
          do {
            try await LiveInteraction(port: moved).dispatch(prompt, to: target, authorized: { true }) {
              moved.checkpoint = true
              moved.replaceProject = replaceProject
              moved.replacePane = !replaceProject
              moved.hideWelcomeOnInput = !finalHeading
            }
            fatalError("Accepted a draft moved to another pane or project")
          } catch Failure.project where replaceProject {
          } catch Failure.lostFocus where !replaceProject {}
          precondition(moved.checkpoint && moved.inputs == 1 && moved.sends == 0 && moved.editor.string == prompt)
        }
      }
    }
    print("Verified disappearing welcome heading, exact single draft, pane continuity and risk checks")
  }

  static func boundaries() {
    typealias Scene = LiveConversationScene
    enum Shape {
      case normal, plainHeading, scopedHeading, namedAction, decoySend, decoyForm, decoyProject,
           anonymous, otherWeb, native
    }
    func sample(_ shape: Shape) -> Scene {
      var n = [Scene.Node]()
      @discardableResult func add(_ p: Int?, _ role: String, _ text: String = "") -> Int {
        var node = Scene.Node(ref: LiveControlRef(raw: NSObject()), parent: p, role: role)
        node.name = text
        if role == "AXTextArea" { node.value = "" }
        n.append(node)
        return n.count - 1
      }
      let w = add(nil, "AXWindow")
      let root = shape == .native ? add(w, "AXGroup", "Local fixture") : add(w, "AXWebArea")
      let nav = add(root, "AXGroup", "Sidebar")
      let project = add(add(nav, "AXGroup"), "AXButton", "Polaris")
      n[project].expanded = true
      n[project].selected = shape != .plainHeading && shape != .scopedHeading && shape != .decoyProject
      add(add(root, "AXToolbar"), "AXButton", shape == .namedAction ? "New chat in Polaris" : "New chat")
      let body = add(root, "AXGroup", "Conversation")
      if shape != .decoyProject { add(body, "AXHeading", shape == .plainHeading ? "Polaris" : "Current project: Polaris") }
      add(body, "AXHeading", "New chat")
      let other = shape == .otherWeb ? add(w, "AXWebArea") : add(root, "AXGroup", "Preview")
      if shape == .decoyProject { add(add(other, "AXToolbar"), "AXStaticText", "Current project: Polaris") }
      let form = shape == .decoyForm ? other : shape == .native ? root : body
      add(form, "AXTextArea", shape == .anonymous ? "" : "Message")
      add(shape == .decoySend || shape == .otherWeb ? other : form, "AXButton", "Send")
      return Scene(pid: 7, window: n[w].ref, nodes: n, focused: nil)
    }
    let plain = sample(.plainHeading)
    precondition(!plain.sameProject("Polaris") && !plain.projectActive("Polaris"))
    precondition((try? plain.newAction(project: "Polaris")) == nil)
    precondition((try? sample(.normal).newAction(project: "Polaris")) == nil)
    precondition((try? sample(.normal).newAction(project: "")) == nil)
    precondition((try? sample(.namedAction).newAction(project: "Polaris")) != nil)
    for shape in [Shape.normal, .scopedHeading, .native] {
      let scene = sample(shape)
      precondition(scene.sameProject("Polaris") && scene.fresh && (try? scene.sendButton()) != nil)
    }
    for shape in [Shape.decoySend, .decoyForm, .decoyProject, .anonymous, .otherWeb] {
      let scene = sample(shape)
      precondition(!scene.fresh && (try? scene.composer()) == nil && (try? scene.sendButton()) == nil)
    }
    precondition(sample(.otherWeb).blocker == .ambiguous)
    print("Verified scoped projects, composer boundaries and decoy pane rejection")
  }

  static let checkTicket = "A78192C4-C126-44F6-A054-7693B3D5128F"
  static let otherTicket = "E4360CEF-28EC-4EFA-8AFB-FA607DB21D56"

  static func deliveryCheckFormat() {
    let ticket = checkTicket
    let text = "Sidekick delivery check, ticket \(ticket). Do not use tools or change any files. " +
      "Reply on a separate final line with SM \(ticket) DONE"
    precondition(LiveDeliveryCheck.prompt(ticket: ticket, marker: "SM") == text)
    precondition(LiveDeliveryCheck.ticket(in: text) == ticket)
    for invalid in [
      "", ticket, "A note containing " + ticket, " " + text, text + " ", text + "\n", text + "\u{200B}",
      text + " then do more work", String(text.dropLast()), text + text,
      text.replacingOccurrences(of: "Sidekick", with: "sidekick"),
      text.replacingOccurrences(of: "DONE", with: "done"),
      text.replacingOccurrences(of: "Do not", with: "Do"),
      text.replacingOccurrences(of: ticket, with: ticket.lowercased()),
      text.replacingOccurrences(of: ticket, with: "not-a-uuid"),
      text.replacingOccurrences(of: ticket + " DONE", with: otherTicket + " DONE")
    ] {
      precondition(LiveDeliveryCheck.ticket(in: invalid) == nil, "Accepted a modified delivery check")
    }
    let reason = "Accessibility could not verify a Press action for the target control."
    for status in ["Delivery uncertain", "Send not invoked"] {
      let receipt = "\(status) · \(ticket)\n\(reason)"
      precondition(LiveDeliveryCheck.neverPressed(receipt, ticket: ticket))
      precondition(!LiveDeliveryCheck.recordedAttempt(receipt, ticket: ticket))
      precondition(!LiveDeliveryCheck.neverPressed(receipt, ticket: otherTicket))
      for invalid in [
        " " + receipt, receipt + "\n", receipt + " ", receipt + "\nAttempted", receipt + receipt,
        receipt.replacingOccurrences(of: status, with: status.lowercased()),
        receipt.replacingOccurrences(of: "Press", with: "press"),
        receipt.replacingOccurrences(of: ticket, with: ticket.lowercased()),
        receipt.replacingOccurrences(of: ticket, with: otherTicket),
        "\(status) · \(ticket)\nSubmission is uncertain.", "\(status) · \(ticket)", reason,
        "Attempted · \(ticket)\n\(reason)", "No send attempted · \(ticket)\n\(reason)"
      ] {
        precondition(!LiveDeliveryCheck.neverPressed(invalid, ticket: ticket), "Unsafe test receipt")
      }
    }
    for receipt in ["Attempted · \(ticket) · never repeat automatically",
                    "Delivery uncertain · \(ticket)\nCannot verify the exact project in the sidebar.",
                    "Verified one new conversation, exact message\n\(ticket)\n1/1"] {
      precondition(LiveDeliveryCheck.recordedAttempt(receipt, ticket: ticket))
      precondition(!LiveDeliveryCheck.recordedAttempt(receipt, ticket: otherTicket))
      precondition(!LiveDeliveryCheck.neverPressed(receipt, ticket: ticket))
    }
    print("Verified exact delivery-check prompts, matching UUIDs and pre-press receipts")
  }

  // A new Codex chat can have no selected sidebar row and no standalone
  // welcome heading. The project picker lives next to the composer.
  @MainActor static func codexComposer() async throws {
    typealias Scene = LiveConversationScene
    enum Shape {
      case button, picker, noSend, label, differentSelection, extraEditor, detachedSend
      case staleSelection, multiplePickers, switchedPicker
      case selectProject, workIn, archivedProject, otherProject, actionStrip, unrelatedPicker
    }
    let project = "Polaris", prompt = "Fixture ticket 673018"
    let pickerLabels: [Shape: String] = [
      .selectProject: "Select project, Polaris", .workIn: "Work in Polaris",
      .archivedProject: "Select project, Polaris Archive", .otherProject: "Project: Not Polaris",
      .actionStrip: "Select project: Polaris", .unrelatedPicker: "Select project: Polaris"
    ]
    func sample(_ shape: Shape) -> (scene: Scene, field: Int, controls: Int, send: Int?) {
      var nodes = [Scene.Node]()
      @discardableResult func add(_ parent: Int?, _ role: String, _ name: String = "") -> Int {
        nodes.append(.init(ref: .init(raw: NSObject()), parent: parent, role: role, name: name))
        return nodes.count - 1
      }
      let window = add(nil, "AXWindow"), web = add(window, "AXWebArea")
      let nav = add(web, "AXGroup", "Sidebar"), row = add(nav, "AXGroup")
      let header = add(row, "AXButton", project)
      nodes[header].expanded = true
      add(row, "AXButton", "New chat in " + project)
      if [.differentSelection, .staleSelection, .multiplePickers, .switchedPicker].contains(shape) {
        let other = add(add(nav, "AXGroup"), "AXButton", "Amber")
        nodes[other].expanded = true
        nodes[other].selected = shape == .differentSelection
        nodes[header].selected = shape != .differentSelection
      }
      let main = add(web, "AXGroup")
      nodes[main].subrole = "AXLandmarkMain"
      let form = add(add(main, "AXGroup"), "AXGroup")
      let field = add(add(form, "AXGroup"), "AXTextArea", "Do anything")
      nodes[field].richChat = true
      nodes[field].value = "\n"
      nodes[field].emptyLineMarker = "\n"
      nodes[field].presentationMarker = true
      nodes[field].markerCount = .matched
      nodes[field].markerCaret = .start
      if shape == .extraEditor {
        let second = add(form, "AXTextArea", "Notes")
        nodes[second].value = ""
      }
      let controls = add(form, "AXGroup", shape == .actionStrip ? "Composer controls" : shape == .unrelatedPicker ? "Preview" : "")
      let picker = pickerLabels[shape] != nil || [.picker, .staleSelection, .switchedPicker].contains(shape)
      let role = shape == .label ? "AXStaticText" : picker ? "AXPopUpButton" : "AXButton"
      add(controls, role, pickerLabels[shape] ?? (shape == .staleSelection ? "Amber" : project))
      if shape == .multiplePickers { add(controls, "AXButton", "Amber") }
      let actions = shape == .detachedSend ? add(main, "AXGroup", "Preview") : add(controls, "AXGroup")
      let send = shape == .noSend ? nil : add(actions, "AXButton", "Send")
      if let send { nodes[send].enabled = false }
      let scene = Scene(pid: 7, window: nodes[window].ref, nodes: nodes, focused: nodes[field].ref)
      return (scene, field, actions, send)
    }
    // Reopening a draft requires an independently verified test prompt and
    // the original destination. No typing or submission occurs in this test.
    let check = LiveDeliveryCheck.prompt(ticket: checkTicket, marker: "SM")
    func prepared(_ shape: Shape, value: String = check, focus: Bool = true,
                  edit: (inout [Scene.Node], Int, Int?) -> Void = { _, _, _ in }) -> Scene {
      let (scene, field, _, send) = sample(shape)
      var nodes = scene.nodes
      nodes[field].value = value
      nodes[field].presentationMarker = false
      nodes[field].emptyLineMarker = nil
      nodes[field].markerCount = .unavailable
      nodes[field].markerCaret = .unavailable
      if let send { nodes[send].enabled = true }
      edit(&nodes, field, send)
      return Scene(pid: scene.pid, window: scene.window, nodes: nodes, focused: focus ? scene.focused : nil)
    }
    let ready = prepared(.actionStrip)
    let receipt = "Delivery uncertain · \(checkTicket)\nAccessibility could not verify a Press action for the target control."
    let target = Target(bundleID: "local.fixture", project: project, ticket: checkTicket)
    enum Retry { case once, badReceipt, changed }
    for attempt in [Retry.once, .badReceipt, .changed] {
      let port = UnsentCheckPort(ready)
      let driver = LiveInteraction(port: port)
      let issues = await driver.preflight(bundleID: target.bundleID, projects: [project], inspectProject: project)
      precondition(issues.isEmpty && driver.pendingTest == checkTicket && !driver.preparedChatMatches)
      precondition(LiveDeliveryCheck.neverPressed(receipt, ticket: checkTicket))
      if attempt == .changed {
        var updated = ready.nodes
        updated[try ready.composer()].value = check + " user edit"
        port.scene = Scene(pid: ready.pid, window: ready.window, nodes: updated, focused: ready.focused)
      }
      do {
        try await driver.dispatch(check, to: target, reviewedUnsentReceipt: attempt == .badReceipt ? receipt + " " : receipt,
                                  authorized: { true }) {
          precondition(attempt == .once && port.submissions == 0)
          port.checkpoints += 1
        }
        precondition(attempt == .once && port.submissions == 1 && driver.pendingTest == nil)
        // The simulated scene still contains the draft. A new preflight
        // must never allow replay of the already submitted ticket.
        _ = await driver.preflight(bundleID: target.bundleID, projects: [project], inspectProject: project)
        try await driver.dispatch(check, to: target, reviewedUnsentReceipt: receipt, authorized: { true }) {
          fatalError("Repeated an existing test checkpoint")
        }
        fatalError("Repeated an existing test")
      } catch Failure.duplicate where attempt == .once || attempt == .badReceipt {
      } catch Failure.draft where attempt == .changed {}
      precondition(port.submissions == (attempt == .once ? 1 : 0) && port.checkpoints == port.submissions)
    }
    print("Verified reviewed delivery dispatch, no retyping, changed draft, wrong receipt and duplicate rejection")
    let reviewed = try ready.reviewTestDraft(project: project, text: check)
    let approved = try ready.sendButton(draft: reviewed)
    precondition(ready.nodes[approved].name == "Send" && ready.nodes[approved].enabled)
    precondition((try? ready.reviewTestDraft(project: "Amber", text: check)) == nil)
    precondition((try? ready.reviewTestDraft(project: project,
      text: LiveDeliveryCheck.prompt(ticket: otherTicket, marker: "SM"))) == nil)
    for edit in [String(check.dropLast()), check + " ", check + "\n", check + "\u{200B}",
                 check.replacingOccurrences(of: "Do not", with: "Do"), "A personal draft"] {
      let changed = prepared(.actionStrip, value: edit)
      precondition((try? changed.reviewTestDraft(project: project, text: check)) == nil)
      precondition((try? changed.reviewTestDraft(project: project, text: edit)) == nil)
    }
    for invalid in [
      prepared(.actionStrip, focus: false), prepared(.extraEditor), prepared(.differentSelection),
      prepared(.archivedProject), prepared(.unrelatedPicker), prepared(.noSend), prepared(.detachedSend),
      prepared(.actionStrip) { nodes, field, _ in nodes[field].name = "Notes" },
      prepared(.actionStrip) { nodes, _, send in nodes[send!].enabled = false },
      prepared(.actionStrip) { nodes, _, send in nodes[send!].name = "Share" },
      prepared(.actionStrip) { nodes, field, _ in
        nodes.append(.init(ref: .init(raw: NSObject()), parent: nodes[field].parent,
                           role: "AXButton", name: "Remove attachment"))
      },
      prepared(.actionStrip) { nodes, field, _ in
        nodes.append(.init(ref: .init(raw: NSObject()), parent: nodes[field].parent,
                           role: "AXGroup", name: "User"))
      }
    ] {
      precondition((try? invalid.reviewTestDraft(project: project, text: check)) == nil,
                   "Reviewed a test draft without verifying its destination, editor and Send control")
    }
    print("Verified review of an exact unsent check in an idle, focused project chat")
    for kind in [Shape.button, .picker, .noSend, .switchedPicker, .selectProject, .workIn, .actionStrip] {
      let (scene, field, actions, send) = sample(kind)
      precondition((try? scene.newAction(project: project)) != nil)
      precondition(scene.unassigned(in: project) && scene.fresh && scene.navigationIssue == nil, "\(kind)")
      precondition((try? scene.requireEmpty()) == field && (try? scene.sendButton()) == nil)
      let pin = try scene.pinFreshDraft(project: project, text: prompt)
      if let send {
        var mismatched = scene.nodes
        mismatched[send].enabled = true
        mismatched[field].value = ""
        mismatched[field].presentationMarker = false
        mismatched[field].emptyLineMarker = nil
        let enabled = Scene(pid: scene.pid, window: scene.window, nodes: mismatched, focused: scene.focused)
        precondition(enabled.navigationIssue != nil && !enabled.fresh && (try? enabled.requireEmpty()) == nil)
      }
      var typed = scene.nodes
      typed[field].value = prompt
      typed[field].presentationMarker = false
      typed[field].emptyLineMarker = nil
      typed[field].markerCount = .unavailable
      typed[field].markerCaret = .unavailable
      if let send { typed[send].enabled = true }
      else { typed.append(.init(ref: .init(raw: NSObject()), parent: actions, role: "AXButton", name: "Send")) }
      let review = Scene(pid: scene.pid, window: scene.window, nodes: typed, focused: scene.focused)
      precondition((try? review.sendButton(draft: pin)) == (send ?? typed.count - 1), "\(kind)")
      if kind == .switchedPicker || kind == .selectProject || kind == .workIn {
        // Change only the picker's label. The selected project row, editor,
        // exact draft and enabled Send control all keep their identities.
        guard let picker = typed.firstIndex(where: { $0.role == "AXPopUpButton" }) else {
          fatalError("Missing project picker")
        }
        let changed: Shape = kind == .selectProject ? .archivedProject : .otherProject
        typed[picker].name = kind == .switchedPicker ? "Amber" : pickerLabels[changed]!
        let switched = Scene(pid: scene.pid, window: scene.window, nodes: typed, focused: scene.focused)
        precondition(!switched.sameProject(project), "Stale project selection after typing")
        precondition((try? switched.sendButton(draft: pin)) == nil, "Picker switched before Send")
      }
    }
    for kind in [Shape.label, .differentSelection, .staleSelection, .multiplePickers, .extraEditor,
                 .detachedSend, .archivedProject, .otherProject, .unrelatedPicker] {
      let scene = sample(kind).scene
      if [.staleSelection, .multiplePickers, .archivedProject, .otherProject].contains(kind) {
        precondition(!scene.sameProject(project), "Stale or ambiguous project before typing: \(kind)")
      }
      precondition((try? scene.pinFreshDraft(project: project, text: prompt)) == nil, "\(kind)")
    }
    // An editor can have two related controls. Only the explicit project
    // picker supplies a destination. A second label containing the name
    // must not serve as a substitute if the picker is removed or changes.
    let (layout, field, _, _) = sample(.actionStrip)
    var nested = layout.nodes
    let picker = nested.firstIndex { $0.role == "AXPopUpButton" }!
    let strip = nested[picker].parent!
    let form = nested[strip].parent!
    let helper = Scene.Node(ref: .init(raw: NSObject()), parent: form, role: "AXPopUpButton",
                            name: project + " extra information")
    nested.append(helper)
    nested[picker].name = "Switch project: " + project
    func captured() -> Scene {
      Scene(pid: layout.pid, window: layout.window, nodes: nested, focused: layout.focused)
    }
    let valid = captured()
    let pinned = try valid.pinFreshDraft(project: project, text: prompt)
    nested[picker].name = "Switch project: " + project + " Archive"
    precondition(!captured().sameProject(project))
    nested[picker].name = ""
    precondition(!captured().sameProject(project))
    nested[picker].name = "Switch project: " + project
    nested[field].value = prompt
    nested[field].emptyLineMarker = nil
    nested[field].presentationMarker = false
    nested[field].name = ""
    let action = nested.firstIndex { $0.name == "Send" }!
    nested[action].enabled = true
    precondition((try? captured().sendButton(draft: pinned)) == action)
    nested[picker] = .init(ref: .init(raw: NSObject()), parent: strip, role: "AXPopUpButton",
                            name: "Switch project: " + project)
    precondition((try? captured().sendButton(draft: pinned)) == nil)
    print("Verified rich Codex composer, scoped project picker, nested Send and conflicting controls")
  }

  static func navigationDiagnostics() throws {
    typealias Scene = LiveConversationScene
    let cue = "Ask for follow-up changes"
    for prompt in ["Do anything", "Do anything…", "Do anything..."] {
      precondition(Scene.composerLabel(prompt))
      precondition(Scene.editorValue(prompt, count: nil, placeholder: prompt, evidence: .emptyAtStart) == "")
      precondition(Scene.editorValue(prompt, count: 0, placeholder: prompt, evidence: .containsText) == prompt)
      precondition(Scene.editorValue(prompt, count: prompt.utf16.count, placeholder: prompt,
                                     evidence: .emptyAtStart) == prompt)
      precondition(Scene.editorValue(prompt, count: nil, placeholder: prompt) == prompt)
      precondition(Scene.editorValue(prompt, count: nil, placeholder: nil, evidence: .emptyAtStart) == prompt)
    }
    precondition(!Scene.composerLabel("Do anything else"))
    for mark in ["\u{200B}", "\u{FEFF}", "\n", "\r\n", "\u{2028}", "\u{2029}"] {
      precondition(Scene.presentationOnly(mark))
      precondition(Scene.editorValue(mark, count: nil, placeholder: "Do anything", evidence: .emptyAtStart) == "")
      precondition(Scene.editorValue(mark, count: nil, placeholder: "Do anything", evidence: .containsText) == mark)
      precondition(Scene.editorValue(mark, count: mark.utf16.count, placeholder: "Do anything",
                                     evidence: .unavailable) == mark)
      precondition(!Scene.presentationOnly(mark + "draft"))
    }
    precondition(!Scene.presentationOnly(" ") && !Scene.presentationOnly("\n\n"))
    precondition(Scene.editorValue(nil, count: nil, placeholder: cue) == nil)
    precondition(Scene.editorValue(nil, count: 0, placeholder: cue) == "")
    precondition(Scene.editorValue("", count: 1, placeholder: cue) == nil)
    precondition(Scene.editorValue(cue, count: 0, placeholder: cue) == "")
    precondition(Scene.editorValue(cue, count: nil, placeholder: cue) == cue)
    precondition(Scene.editorValue(cue, count: cue.utf16.count, placeholder: cue) == cue)
    precondition(Scene.editorValue(cue, count: 0, placeholder: cue + " ") == cue)
    for exact in [" ", "\n", " \r\n", "🧪", "unrelated text"] {
      precondition(Scene.editorValue(exact, count: 0, placeholder: cue) == exact)
      if exact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        precondition(Scene.editorValue(exact, count: 0, placeholder: exact) == exact)
      }
    }
    let privateLabel = "fixture-private-731"
    func scene(_ role: String, _ name: String, value: String? = nil,
               focused: Bool = false, busy: Bool = false) -> Scene {
      let window = LiveControlRef(raw: NSObject()), control = LiveControlRef(raw: NSObject())
      let nodes: [Scene.Node] = [
        .init(ref: window, parent: nil, role: "AXWindow"),
        .init(ref: .init(raw: NSObject()), parent: 0, role: "AXHeading", name: "New chat"),
        .init(ref: control, parent: 0, role: role, name: name, value: value, busy: busy)
      ]
      return Scene(pid: 7, window: window, nodes: nodes, focused: focused ? control : nil)
    }
    @discardableResult
    func blocked(_ snapshot: Scene, _ failure: Failure, _ words: [String]) throws -> String {
      guard let issue = snapshot.navigationIssue else { fatalError("Missing navigation diagnostic") }
      precondition(words.contains { issue.lowercased().contains($0) })
      precondition(!issue.lowercased().contains(privateLabel))
      let readiness = snapshot.editorReadiness(project: privateLabel)
      precondition(!readiness.lowercased().contains(privateLabel), "Check exposed private text")
      do {
        try snapshot.requireSafeNavigation()
        fatalError("Navigation ignored a blocking diagnostic")
      } catch let actual as Failure { precondition(actual == failure) }
      return issue
    }
    for safe in [scene("AXTextArea", "Message", value: ""),
                 scene("AXTextField", "Search", value: privateLabel)] {
      precondition(safe.navigationIssue == nil)
      try safe.requireSafeNavigation()
    }
    try blocked(scene("AXButton", "Stop generating"), .busy, ["busy", "active"])
    try blocked(scene("AXTextField", "Message"), .draft, ["unreadable"])
    try blocked(scene("AXTextField", "Message", value: privateLabel), .draft, ["text"])
    try blocked(scene("AXWebArea", privateLabel, busy: true), .busy, ["busy", "active"])
    for action in ["Remove attachment", "Remove file", "Remove image"] {
      try blocked(scene("AXButton", action + " " + privateLabel), .draft, ["attachment"])
    }
    // The same unfamiliar single-line field only blocks while focused. A
    // multiline editor must be protected even when focus moved elsewhere.
    for (role, focused) in [("AXTextField", true), ("AXTextArea", false)] {
      try blocked(scene(role, privateLabel, focused: focused), .draft, ["unreadable"])
      let draft = scene(role, privateLabel, value: privateLabel, focused: focused)
      let explanation = try blocked(draft, .draft, ["text"])
      for contents in [" ", "\n", " \t\r\n", "another private draft\nsecond line"] {
        let other = scene(role, privateLabel, value: contents, focused: focused)
        let reason = try blocked(other, .draft, ["text"])
        precondition(reason == explanation, "Diagnostic varied with editor content")
      }
    }
    print("Verified private navigation diagnostics and busy, attachment and draft guards")
  }

  @MainActor static func groupedNavigation() async throws {
    typealias Scene = LiveConversationScene
    let fixture = ConversationFixture(), app = "local.fixture"
    fixture.groupedSelection = 0
    fixture.messages = [("User", "Review"), ("Assistant", "Complete")]
    let driver = LiveInteraction(port: fixture)
    let initial = try await fixture.read(app, foreground: true)
    precondition(initial.activeThread(in: "Polaris") == "Polaris review 1")
    let group = try initial.project("Amber"), header = try initial.projectAction("Amber")
    let create = try initial.newAction(project: "Amber")
    let thread = try initial.threadAction(project: "Amber", title: "Amber review 1")
    precondition(initial.nodes[header].ref.raw === fixture.groupedHeaders[1])
    precondition((try? initial.threadAction(project: "Amber", title: "Amber")) == nil)
    precondition((try? initial.threadAction(project: "Amber", title: "New chat in Amber")) == nil)
    func reject(_ mutate: (inout [Scene.Node]) -> Void) {
      var nodes = initial.nodes
      mutate(&nodes)
      let scene = Scene(pid: initial.pid, window: initial.window, nodes: nodes, focused: nil)
      precondition((try? scene.projectAction("Amber")) == nil)
    }
    reject { $0[header].enabled = false }
    reject { $0[header].roleDescription = "thread button" }
    reject { $0[group].subrole = "AXChatMessage" }
    reject { $0[header].name = "Polaris" }
    reject { $0[thread].name = "Amber" }
    reject { $0[create].name = "New chat" }
    reject { $0[create].name = "New chat in Polaris" }
    reject { $0[thread].name = "New chat for Polaris" }
    reject { $0.swapAt(header, thread) }
    reject { $0.append(.init(ref: .init(raw: NSObject()), parent: group, role: "AXGroup", name: "User")) }
    reject { $0.append(.init(ref: .init(raw: NSObject()), parent: group, role: "AXGroup", name: "Other")) }
    reject { $0.append(.init(ref: .init(raw: NSObject()), parent: header, role: "AXLink", name: "Amber")) }
    reject { $0.append(.init(ref: .init(raw: NSObject()), parent: initial.nodes[group].parent, role: "AXGroup", name: "Amber")) }
    try await driver.navigate(bundleID: app, project: "Amber", authorized: { true })
    let changed = try await fixture.read(app, foreground: true)
    precondition(changed.sameProject("Amber") && !changed.sameProject("Polaris"))
    try await driver.navigate(bundleID: app, project: "Amber", authorized: { true })
    try await driver.navigate(bundleID: app, project: "Polaris", authorized: { true })
    let returned = try await fixture.read(app, foreground: true)
    precondition(returned.sameProject("Polaris") && !returned.sameProject("Amber"))
    precondition(fixture.groupedPresses == ["Amber", "Polaris"])
    precondition(fixture.inputs == 0 && fixture.openCount == 0 && fixture.sends == 0)
    print("Verified native grouped project navigation, return switch and decoy rejection")
  }

  @MainActor static func main() async throws {
    _ = NSApplication.shared
    LiveInteraction.check()
    try activationChecks()
    boundaries()
    deliveryCheckFormat()
    try await codexComposer()
    try navigationDiagnostics()
    try await groupedNavigation()
    let app = "local.fixture", project = "Project A", ticket = "fixture-000001"
    let prompt = "Review synthetic data — ticket " + ticket + ". Keep everything local."
    let target = Target(bundleID: app, project: project, ticket: ticket)
    let existing = ConversationFixture()
    let inspector = LiveInteraction(port: existing)
    let previous = Target(bundleID: app, project: project, ticket: checkTicket)
    existing.messages = [("User", LiveDeliveryCheck.prompt(ticket: checkTicket, marker: "SM") + "\n"),
                         ("Assistant", "SM " + checkTicket + " DONE")]
    inspector.onAction = { _ in fatalError("Recheck should never navigate or write") }
    inspector.onPing = { _ in fatalError("Recheck should never show a click") }
    _ = await inspector.preflight(bundleID: app, projects: [project], inspectProject: project, checkMarker: "SM")
    let observed = try await inspector.recheck(previous, authorized: { true })
    precondition(observed.matchedReply && observed.thread == existing.thread.title)
    do {
      _ = try await inspector.recheck(previous, authorized: { false })
      fatalError("A revoked read should stop")
    } catch Failure.unauthorized {}
    existing.messages.removeLast()
    let missingReply = try await inspector.recheck(previous, authorized: { true })
    precondition(!missingReply.matchedReply)
    precondition(existing.inputs == 0 && existing.sends == 0 && existing.openCount == 0 && !existing.active)
    print("Read-only ticket checks verified an existing reply without activation, pointer or submission")
    let prepared = ConversationFixture()
    prepared.composerPrompt = "Do anything"
    prepared.focused = true
    let tested = LiveInteraction(port: prepared)
    let resolved = await tested.preflight(bundleID: app, projects: [project], inspectProject: project)
    precondition(resolved.isEmpty && tested.directNewChatCount == 1 && tested.navigationIssue == nil)
    precondition(tested.preparedChatMatches && tested.checkDetail?.contains(project) == false)
    precondition(prepared.inputs == 0 && prepared.sends == 0 && prepared.openCount == 0 && !prepared.active)
    let cancelled = await tested.preflight(bundleID: app, projects: [project], inspectProject: project,
                                           allowAccessibility: { false })
    precondition(cancelled[project] != nil && !tested.preparedChatMatches && tested.checkDetail == nil)
    try await tested.dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
      prepared.checkpoint = true
    }
    precondition(prepared.sends == 1 && prepared.openCount == 0 && prepared.inputs == 1)
    prepared.response("SM " + ticket + " DONE")
    _ = await tested.observe(target)
    guard case .completed(false, _) = await tested.observe(target) else {
      fatalError("Returning placeholder blocked a verified reply")
    }
    let literal = ConversationFixture()
    literal.composerPrompt = "Do anything"
    literal.editor.string = "Do anything"
    literal.focused = true
    do {
      try await LiveInteraction(port: literal).dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
        fatalError("Literal placeholder text is a draft")
      }
      fatalError("Literal draft overwritten")
    } catch Failure.draft {}
    precondition(literal.openCount == 0 && literal.sends == 0 && literal.inputs == 0 && literal.editor.string == "Do anything")
    print("Do anything placeholder and literal draft distinguished before typing and after delivery")
    for candidate in ["\n", "\u{200B}", "\r\n", "\u{FEFF}"] {
      let empty = ConversationFixture()
      empty.focused = true
      empty.composerPrompt = "Do anything"
      empty.structuralLine = candidate
      let driver = LiveInteraction(port: empty)
      let ready = try await empty.read(app, foreground: true)
      precondition(ready.fresh && ready.navigationIssue == nil)
      try await driver.dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
        precondition(empty.editor.string == prompt)
        empty.checkpoint = true
      }
      precondition(empty.inputs == 1 && empty.sends == 1 && empty.openCount == 0)
      empty.response("SM " + ticket + " DONE")
      _ = await driver.observe(target)
      guard case .completed(false, _) = await driver.observe(target) else { fatalError("No receipt with empty paragraph") }
    }
    for sample in ["\n", " ", "\n\n", "draft\n", "Do anything", "\u{200B}draft"] {
      let unsafe = ConversationFixture()
      unsafe.focused = true
      unsafe.composerPrompt = "Do anything"
      unsafe.structuralLine = sample
      unsafe.enabledEmptySend = sample == "\n"
      do {
        try await LiveInteraction(port: unsafe).dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
          fatalError("Submitted a nonstructural draft")
        }
        fatalError("Accepted a nonstructural draft")
      } catch Failure.draft {}
      precondition(unsafe.inputs == 0 && unsafe.sends == 0 && unsafe.openCount == 0)
    }
    print("Verified empty paragraph handling, literal data, enabled Send, scope and reply")
    let retained = ConversationFixture()
    retained.composerPrompt = "Do anything"
    retained.structuralLine = "\n"
    retained.retainsLineOnInput = true
    retained.focused = true
    do {
      try await LiveInteraction(port: retained).dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
        fatalError("A non-identical prompt reached the send checkpoint")
      }
      fatalError("A retained line ending was silently trimmed")
    } catch Failure.insertion {}
    precondition(retained.editor.string == prompt && retained.inputs == 1 && retained.sends == 0)
    print("Retained marker after insertion prevented submission without clearing the draft")
    for value in ["", "my saved draft"] {
      let loading = ConversationFixture()
      loading.focused = true
      loading.editor.string = value
      loading.unreadableReads = 1
      let check = LiveInteraction(port: loading)
      do {
        try await check.dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
          loading.checkpoint = true
        }
        precondition(value.isEmpty && loading.sends == 1 && loading.openCount == 0)
      } catch Failure.draft {
        precondition(!value.isEmpty && loading.editor.string == value && loading.inputs == 0 && loading.sends == 0)
      }
    }
    let inaccessible = ConversationFixture()
    inaccessible.unreadableReads = 8
    let check = LiveInteraction(port: inaccessible)
    do {
      try await check.dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
        fatalError("Reached an unreadable editor")
      }
      fatalError("Used an unreadable editor")
    } catch Failure.draft {}
    precondition(inaccessible.openCount == 0 && inaccessible.inputs == 0 && inaccessible.sends == 0)
    precondition(check.navigationIssue?.contains("unreadable") == true)
    for hasThread in [false, true] {
      let notPrepared = ConversationFixture()
      notPrepared.focused = hasThread
      if hasThread { notPrepared.messages = [("User", "An existing thread")] }
      let newChat = LiveInteraction(port: notPrepared)
      try await newChat.dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
        precondition(notPrepared.openCount == 1 && notPrepared.messages.isEmpty)
        notPrepared.checkpoint = true
      }
      precondition(notPrepared.sends == 1 && notPrepared.inputs == 1)
    }
    for fault in [ConversationFixture.Fault.unknownDraft, .none] {
      let preserved = ConversationFixture()
      preserved.focused = true
      preserved.fault = fault
      if fault == .none { preserved.editor.string = "Real draft" }
      let blocked = LiveInteraction(port: preserved)
      let results = await blocked.preflight(bundleID: app, projects: [project])
      precondition(results.isEmpty && blocked.navigationIssue != nil)
      do {
        try await blocked.dispatch(prompt, to: target, useBlank: true, authorized: { true }) {
          fatalError("A real draft reached the send checkpoint")
        }
        fatalError("A draft was treated as an empty chat")
      } catch Failure.draft {}
      precondition(preserved.inputs == 0 && preserved.sends == 0 && preserved.openCount == 0)
    }
    print("Verified prepared blank chat, project controls, placeholder and unrelated draft protection")
    try await disappearingWelcome(target, prompt: prompt)
    let f = ConversationFixture()
    let unknown = ConversationFixture()
    unknown.selected = false
    do {
      try await LiveInteraction(port: unknown).navigate(bundleID: app, project: "", newConversation: true, authorized: { true })
      fatalError("Accepted global New without a unique current project")
    } catch Failure.project {}
    precondition(unknown.openCount == 0)
    let driver = LiveInteraction(port: f)
    let available = await driver.preflight(bundleID: app, projects: [project, "Missing"])
    precondition(available.count == 1 && available["Missing"] != nil && !f.active && f.treeRequests == 0)
    let refused = await driver.preflight(bundleID: app, projects: [project], allowAccessibility: { false })
    precondition(driver.directNewChatCount == 0 && driver.navigationIssue == nil)
    precondition(refused[project] == Failure.unauthorized.rawValue && !f.active && f.treeRequests == 0)
    let approved = await driver.preflight(bundleID: app, projects: [project], allowAccessibility: { true })
    precondition(approved.isEmpty && !f.active && f.treeRequests == 1)
    try await driver.probe(bundleID: app, project: project, authorized: { true })
    precondition(f.sends == 0 && f.inputs == 1 && f.editor.string.isEmpty && f.treeRequests == 2)
    try await driver.dispatch(prompt, to: target, authorized: { true }, beforeSend: {
      precondition(f.sends == 0 && f.inputs == 2 && f.editor.string == prompt)
      f.checkpoint = true
    })
    precondition(f.sends == 1 && f.busy && f.messages.first?.1 == prompt)
    let running = await driver.observe(target)
    precondition(running == .working)
    let title = await driver.currentThread(target)
    precondition(title == f.thread.title)
    f.busy = false
    let incomplete = await driver.observe(target)
    precondition(incomplete == .waiting)
    f.response("SM fixture-000001 DONE and more text")
    let malformed = await driver.observe(target)
    precondition(malformed == .waiting)
    f.response("Finished.\nSM fixture-000001 DONE")
    let first = await driver.observe(target)
    precondition(first == .waiting)
    f.response("Updated result.\nSM fixture-000001 DONE")
    guard case .waiting = await driver.observe(target) else { fatalError("Accepted a changing answer") }
    guard case .completed(false, _) = await driver.observe(target) else { fatalError("Missing completion") }
    do {
      try await driver.dispatch(prompt, to: target, authorized: { true }, beforeSend: { fatalError() })
      fatalError("Duplicate submission accepted")
    } catch Failure.duplicate {}
    let next = Target(bundleID: app, project: project, ticket: "fixture-000002", previousTicket: ticket,
                      thread: title)
    f.selected = false
    try await driver.navigate(bundleID: app, project: project, thread: title, authorized: { true })
    try await driver.navigate(bundleID: app, project: "", thread: title, authorized: { true })
    try await driver.dispatch("Second ticket fixture-000002", to: next, authorized: { true }, beforeSend: {})
    precondition(f.sends == 2 && f.openCount == 2)
    f.response("Unable to continue\nSM fixture-000002 BLOCKED")
    _ = await driver.observe(next)
    guard case .completed(true, _) = await driver.observe(next) else { fatalError("Missing blocked receipt") }
    let shifted = ConversationFixture()
    shifted.messages = [("User", prompt), ("Assistant", "SM fixture-000001 DONE")]
    do {
      try await LiveInteraction(port: shifted).dispatch("Second ticket fixture-000002", to: next, authorized: { true }) {
        shifted.checkpoint = true
        shifted.messages.append(("User", "Another task"))
      }
      fatalError("Unrelated turn arrived before send")
    } catch Failure.ticket {}
    precondition(shifted.sends == 0 && shifted.inputs == 1)
    print("AppKit conversation fixture: probe, dispatch, stable completion, reuse and deduplication passed")

    let errors: [(ConversationFixture.Fault, Failure)] = [
      (.missingProject, .project), (.duplicateProject, .ambiguous), (.dialog, .dialog),
      (.focus, .lostFocus), (.staleWindow, .windowChanged), (.attached, .draft), (.approval, .approval),
      (.network, .interrupted), (.rateLimit, .interrupted), (.expired, .unauthorized),
      (.inactive, .unavailable), (.uncertainSend, .delivery), (.changedEditor, .lostFocus),
      (.unknownDraft, .draft), (.staleProject, .project)
    ]
    for (fault, expected) in errors {
      let fixture = ConversationFixture()
      let driver = LiveInteraction(port: fixture)
      fixture.fault = fault
      do {
        try await driver.dispatch(prompt, to: target, authorized: { fixture.permit }, beforeSend: {
          fixture.checkpoint = true
          if fault == .changedEditor { fixture.editor.string = "Personal draft" }
        })
        fatalError("Unexpected dispatch for \(fault)")
      } catch let e as Failure {
        precondition(e == expected, "\(fault): \(e)")
      }
      precondition(fixture.sends == (fault == .uncertainSend ? 1 : 0))
      if fault == .uncertainSend {
        do {
          try await driver.dispatch(prompt, to: target, authorized: { true }, beforeSend: { fatalError() })
          fatalError("Uncertain send repeated")
        } catch Failure.duplicate {}
      }
      if fault == .changedEditor { precondition(fixture.editor.string == "Personal draft") }
    }
    let secure = ConversationFixture()
    for fault in [ConversationFixture.Fault.secure, .ambiguousEditor] {
      secure.fault = fault
      let scene = try await secure.read(app, foreground: false)
      precondition((try? scene.composer()) == nil && !scene.fresh)
    }
    let draft = ConversationFixture()
    draft.editor.string = "Unsent"
    let withDraft = try await draft.read(app, foreground: false)
    guard let reason = withDraft.navigationIssue?.lowercased() else { fatalError("Unreported draft") }
    precondition(reason.contains("text"))
    precondition(draft.editor.string == "Unsent" && draft.openCount == 0)
    do {
      try await LiveInteraction(port: draft).dispatch(prompt, to: target, authorized: { true }, beforeSend: { fatalError() })
      fatalError("Existing draft overwritten")
    } catch Failure.draft {}
    precondition(draft.editor.string == "Unsent" && draft.sends == 0 && draft.inputs == 0)
    precondition(draft.openCount == 0)
    print("AppKit conversation fixture: draft protection, focus, approval, ambiguity, outage, duplicate and interruption checks passed")

    let unsendable = ConversationFixture()
    unsendable.fault = .hiddenSend
    do {
      try await LiveInteraction(port: unsendable).probe(bundleID: app, project: project, authorized: { true })
      fatalError("Hidden Send button accepted")
    } catch Failure.sendButton {}
    precondition(unsendable.inputs == 1 && unsendable.sends == 0 && unsendable.editor.string.isEmpty)

    let denied = ConversationFixture()
    let stopped = LiveInteraction(port: denied)
    do {
      try await stopped.dispatch(prompt, to: target, authorized: { false }, beforeSend: { fatalError() })
      fatalError("Unapproved activation")
    } catch Failure.unauthorized {}
    precondition(!denied.active && denied.inputs == 0)
    do {
      try await stopped.dispatch(prompt, to: target, authorized: { true }, beforeSend: { throw Failure.interrupted })
      fatalError("Missing durable receipt")
    } catch Failure.interrupted {}
    precondition(denied.inputs == 1 && denied.sends == 0 && denied.editor.string == prompt)

    let active = ConversationFixture()
    let live = LiveInteraction(port: active)
    active.messages = [("User", prompt), ("Assistant", "SM fixture-000001 DONE")]
    active.fault = .conflictingSelection
    guard case .unavailable = await live.observe(target) else { fatalError("Conflicting sidebar selection") }
    do {
      try await live.navigate(bundleID: app, project: "", thread: active.thread.title, authorized: { true })
      fatalError("Ambiguous project selected")
    } catch Failure.project {}
    active.fault = .headingOnly
    let titled = await live.currentThread(target)
    precondition(titled == active.thread.title)
    active.fault = .conflictingHeading
    guard case .unavailable = await live.observe(target) else { fatalError("Conflicting current title") }
    active.fault = .quotedReply
    for _ in 1...3 {
      guard case .waiting = await live.observe(target) else { fatalError("Quoted receipt accepted") }
    }
    active.fault = .none
    let requests = active.treeRequests
    LiveConversationTree.released()
    let recovered = LiveInteraction(port: active)
    _ = await recovered.observe(target)
    guard case .completed = await recovered.observe(target) else { fatalError("Interrupted task not recovered") }
    precondition(active.treeRequests == requests + 1 && active.inputs == 0 && active.openCount == 0)
    let custom = Target(bundleID: app, project: project, ticket: ticket, marker: "RUN")
    let wrong = await live.observe(custom)
    precondition(wrong == .waiting)
    active.response("RUN fixture-000001 DONE")
    _ = await live.observe(custom)
    guard case .completed = await live.observe(custom) else { fatalError("Explicit marker did not work") }
    active.messages = [("User", "ticket fixture-000001.\nSM fixture-000001 DONE")]
    let echo = await live.observe(target)
    precondition(echo == .waiting)
    active.response("SM fixture-000001 DONE\nSM fixture-000001 BLOCKED")
    guard case .blocked = await live.observe(target) else { fatalError("Contradictory receipt accepted") }
    active.messages = [("User", prompt), ("Assistant", "SM fixture-000001 DONE"), ("User", "another request")]
    guard case .unavailable = await live.observe(target) else { fatalError("Stale receipt accepted") }
    active.busy = true
    guard case .unavailable = await live.observe(target) else { fatalError("Unrelated work counted as this ticket") }
    active.messages = [("User", "ticket fixture-0000010")]
    guard case .unavailable = await live.observe(target) else { fatalError("Partial ticket counted as work") }
    active.messages = []
    guard case .unavailable = await live.observe(target) else { fatalError("Busy without ticket") }
    active.busy = false
    active.messages = [("User", prompt), ("Assistant", "SM fixture-000001 DONE")]
    active.thread.title = "Delete chat"
    do {
      try await live.navigate(bundleID: app, project: project, thread: "Delete chat", authorized: { true })
      fatalError("Management button interpreted as a thread")
    } catch is Failure {}
    precondition(active.sends == 0 && active.inputs == 0)
    print("Conversation recovery, alternate markers, cancellation and uncertain checkpoint checks passed")
  }
}
