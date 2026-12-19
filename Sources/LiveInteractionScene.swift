import AppKit

/// Opaque AX identity, valid only in the current process/window. Never journal these.
struct LiveControlRef: @unchecked Sendable, Equatable {
  let raw: CFTypeRef

  static func == (lhs: Self, rhs: Self) -> Bool {
    CFEqual(lhs.raw, rhs.raw)
  }

  var ax: AXUIElement? {
    guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
    return (raw as! AXUIElement)
  }
}

/// A bounded, in-memory view of one foreground window. No coordinates, screen
/// images, global search results, browser DOM, clipboard, or conversation history
/// are serialized. AX controls are matched by their role and parent landmark.
struct LiveConversationScene: Sendable {
  /// Some accessibility clients echo their prompt as AXValue even though
  /// the underlying editor reports zero characters. Never trim a draft or
  /// infer emptiness from a missing value, a caret or a placeholder alone.
  enum RangeEvidence { case unavailable, emptyAtStart, containsText }

  /// A rich-text editor may supply a presentation-only trailing line break
  /// or a zero-width marker. Only consider these when the native text APIs
  /// separately establish that the editable document is empty.
  static func presentationOnly(_ text: String) -> Bool {
    ["\u{200B}", "\u{FEFF}", "\n", "\r\n", "\u{2028}", "\u{2029}"].contains(text)
  }

  /// A label can identify the message box. It never establishes emptiness.
  static func composerLabel(_ text: String) -> Bool {
    let key = Node.normal(text)
    return ["message", "ask anything", "do anything", "do anything…", "do anything...",
            "ask for follow-up changes", "ask codex", "message chatgpt", "prompt",
            "compose message", "describe a task", "chat input", "send a message",
            "type a message", "what can i help with?"].contains(key)
      || key.hasPrefix("ask codex ") || key.hasPrefix("ask for follow-up")
  }

  static func editorValue(_ text: String?, count: Int?, placeholder: String?,
                          evidence: RangeEvidence = .unavailable) -> String? {
    if evidence == .containsText { return text?.isEmpty == false ? text : nil }
    guard let text else { return count == 0 ? "" : nil }
    if text.isEmpty { return (count ?? 0) == 0 ? "" : nil }
    guard count == nil || count == 0 else { return text }
    // The other source of truth is the actual text range, not the visual
    // label. Keep any genuine newline or whitespace, even in a new chat.
    if evidence == .emptyAtStart, presentationOnly(text) { return "" }
    guard let placeholder, !placeholder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          text.utf16.elementsEqual(placeholder.utf16) else { return text }
    return count == 0 || evidence == .emptyAtStart ? "" : text
  }

  struct Node: Sendable {
    let ref: LiveControlRef
    let parent: Int?
    let role: String
    var subrole = ""
    var name = ""
    var value: String?
    var placeholder = ""
    var selected = false
    var enabled = true
    var expanded: Bool?
    var visible = true
    var busy = false
    var roleDescription = ""
    var unverifiedPlaceholder = false
    var presentationMarker = false
    // Kept only for a single structural character from a rich chat editor.
    // No user text or arbitrary whitespace may be stored here.
    var emptyLineMarker: String?
    enum CharacterCount: String, Sendable { case unavailable, zero, matched, inconsistent }
    enum Caret: String, Sendable { case unavailable, start, end, other }
    var markerCount: CharacterCount = .unavailable
    var markerCaret: Caret = .unavailable
    var richChat = false
    var checkTicket: String?

    var action: Bool {
      ["AXButton", "AXLink", "AXRow", "AXRadioButton", "AXTab", "AXDisclosureTriangle",
       "AXPopUpButton"].contains(role)
    }
    var text: String { role == "AXStaticText" ? value ?? name : name }
    var key: String { Self.normal(text) }
    static func normal(_ input: String) -> String {
      if input.first?.isWhitespace == true || input.last?.isWhitespace == true {
        return input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      }
      return input.lowercased()
    }
  }

  let pid: pid_t
  let window: LiveControlRef
  let nodes: [Node]
  let focused: LiveControlRef?
  typealias Failure = LiveInteractionFailure

  // Build ancestry and control indices once on the AX reader queue. Long
  // conversations shouldn't trigger a fresh tree walk for each project label.
  private struct Path: Sendable {
    var webRoot: Int?
    var nav = false
    var toolbar = false
    var message = false
    var excludeText = false
    var speaker: (owner: Int, assistant: Bool)?
  }
  private let paths: [Path]
  private let sidebar: [Int]
  private let selectedRows: [Int]
  private let actions: [Int]
  private let headers: [Int]
  private let excerpts: [Int]
  private let currentThreads: Set<String>
  private let currentProjects: Set<String>
  private let webRoots: [Int]
  private let conversationEvidence: [Int]
  var hasNavigation: Bool { !sidebar.isEmpty }

  init(pid: pid_t, window: LiveControlRef, nodes: [Node], focused: LiveControlRef?) {
    self.pid = pid
    self.window = window
    self.nodes = nodes
    self.focused = focused
    var paths = [Path](), sidebar = [Int](), selectedRows = [Int](), actions = [Int](), headers = [Int](), excerpts = [Int]()
    var currentThreads = Set<String>(), currentProjects = Set<String>()
    var webRoots = [Int](), conversationEvidence = [Int]()
    paths.reserveCapacity(nodes.count)
    for (i, node) in nodes.enumerated() {
      var path = Path()
      if let p = node.parent, p >= 0, p < i {
        let ancestor = nodes[p]
        path = paths[p]
        path.nav = path.nav || Self.isNav(ancestor)
        path.toolbar = path.toolbar || ancestor.role == "AXToolbar"
        path.message = path.message || Self.isMessage(ancestor)
        path.excludeText = path.excludeText || ancestor.action ||
          ["AXTextArea", "AXTextField", "AXBlockQuote", "AXCode"].contains(ancestor.role) ||
          ["AXCode", "AXBlockQuote", "AXDocumentBlockQuote", "AXPreformatted"].contains(ancestor.subrole)
        if path.speaker == nil, let author = Self.speaker(ancestor) { path.speaker = (p, author) }
      }
      if node.visible && node.role == "AXWebArea" {
        path.webRoot = i
        webRoots.append(i)
      }
      paths.append(path)
      if path.nav && !path.message {
        sidebar.append(i)
        if node.selected { selectedRows.append(i) }
        if node.role == "AXHeading" || node.expanded != nil { headers.append(i) }
      }
      if node.action && !path.message { actions.append(i) }
      if node.visible && !path.message && !path.nav && !path.toolbar &&
         (Self.isMessage(node) || (["AXStaticText", "AXHeading"].contains(node.role) && Self.freshNames.contains(node.key))) {
        conversationEvidence.append(i)
      }
      if node.visible && !path.message && !path.nav &&
         (node.role == "AXHeading" || node.role == "AXPopUpButton" || path.toolbar ||
          (node.role == "AXStaticText" && node.key.hasPrefix("current project: "))) {
        let key = node.key
        for prefix in ["current project: ", "project: ", "workspace: ", "section: "] where key.hasPrefix(prefix) {
          currentProjects.insert(String(key.dropFirst(prefix.count)))
          conversationEvidence.append(i)
        }
        for prefix in ["current conversation: ", "current thread: ", "current chat: "] where key.hasPrefix(prefix) {
          currentThreads.insert(String(key.dropFirst(prefix.count)))
        }
      }
      if node.role == "AXStaticText", !path.nav, !path.toolbar, !path.excludeText, path.speaker != nil {
        excerpts.append(i)
      }
    }
    self.paths = paths
    self.sidebar = sidebar
    self.selectedRows = selectedRows
    self.actions = actions
    self.headers = headers
    self.excerpts = excerpts
    self.currentThreads = currentThreads
    self.currentProjects = currentProjects
    self.webRoots = webRoots
    self.conversationEvidence = conversationEvidence
  }

  private static let navNames: Set<String> = [
    "sidebar", "projects", "project sidebar", "workspaces", "recent chats", "chat history",
    "chats", "navigation", "project navigation", "folders", "sections"
  ]
  private static let newNames: Set<String> = [
    "new chat", "new conversation", "new thread", "start new chat", "start a new chat",
    "start new conversation", "start a new conversation", "new task", "create chat",
    "create new chat", "create new thread", "compose new chat"
  ]
  private static func isScopedNew(_ key: String) -> Bool {
    newNames.contains { key.hasPrefix($0 + " in ") || key.hasPrefix($0 + " for ") }
  }
  /// A title supplied by a user or generated for a conversation is data.
  /// It must never double as the name of a sidebar management action.
  private static func navigable(_ node: Node) -> Bool {
    guard ["AXLink", "AXRow", "AXTab", "AXRadioButton", "AXButton", "AXDisclosureTriangle"].contains(node.role),
          !Self.newNames.contains(node.key), !node.key.isEmpty, !Self.isScopedNew(node.key) else { return false }
    let first = node.key.split(whereSeparator: { !$0.isLetter }).first ?? ""
    return !["delete", "remove", "hide", "rename", "move", "approve", "allow", "accept", "reject",
      "clear", "send", "submit", "close", "archive", "unarchive", "share", "publish", "settings",
      "sign", "logout", "cancel", "confirm", "pin", "unpin", "more", "options", "upgrade",
      "install", "purchase", "restore", "export", "manage", "edit", "reset"].contains(first)
  }

  private static let busyNames: Set<String> = [
    "stop", "stop generating", "stop generation", "stop response", "stop task", "stop turn",
    "stop running", "stop agent", "cancel task", "interrupt", "interrupt turn"
  ]
  private static let sendNames: Set<String> = [
    "send", "send prompt", "send message", "send now", "submit prompt", "submit message",
    "send follow-up", "send follow up"
  ]
  private static let freshNames: Set<String> = [
    "new chat", "new conversation", "new thread", "new task", "what can i help with?",
    "what should we build?", "what would you like to work on?", "what would you like to do?",
    "what are you working on?", "how can i help?", "do anything", "do anything…", "do anything..."
  ]

  /// Some rich editors expose the entire welcome prompt on the editable
  /// control. This establishes the kind of editor, never the destination or
  /// the absence of a draft. Both need independent evidence.
  private func welcomeEditor(_ index: Int) -> Bool {
    let n = nodes[index]
    guard n.richChat, n.role == "AXTextArea", isComposerCandidate(index),
          paths[index].webRoot != nil, webRoots.count == 1 else { return false }
    let names = ["do anything", "do anything…", "do anything..."]
    return names.contains(n.key) || names.contains(Node.normal(n.placeholder))
  }

  private func welcomePane(_ index: Int) -> Bool {
    guard welcomeEditor(index) else { return false }
    return conversationEvidence.allSatisfy { i in
      nodes[i].role == "AXPopUpButton" && Self.pickerName(nodes[i]).qualified && sharedForm(index, i)
    }
  }

  // A web input, project picker and send action may each have small
  // wrapper groups. Never treat a whole web page, sidebar or split
  // view as the message form. A named action strip needs an explicit
  // project control in addition to the editor's welcome prompt.
  private func sharedForm(_ field: Int, _ control: Int) -> Bool {
    guard nodes[field].richChat, nodes[field].role == "AXTextArea",
          let web = paths[field].webRoot, paths[control].webRoot == web,
          inConversation(control), !paths[control].message, !paths[field].message else { return false }
    let fieldParents = ancestors(field), controlParents = ancestors(control)
    guard let shared = fieldParents.first(where: controlParents.contains),
          shared != web, ["AXGroup", "AXForm", "AXSection"].contains(nodes[shared].role),
          nodes[shared].subrole != "AXLandmarkMain" else { return false }
    func neutral(_ i: Int) -> Bool {
      let n = nodes[i]
      return ["AXGroup", "AXForm", "AXSection", "AXScrollArea", "AXClipView"].contains(n.role)
        && (n.name.isEmpty || isComposerGroup(n)) && n.subrole != "AXLandmarkMain"
    }
    guard let a = fieldParents.firstIndex(of: shared), let b = controlParents.firstIndex(of: shared),
          a < 10, b < 10 else { return false }
    let wrappers = Array(fieldParents.prefix(a+1)) + controlParents.prefix(b)
    if !wrappers.allSatisfy(neutral) {
      let n = nodes[control]
      let specific = n.role == "AXPopUpButton" && Self.pickerName(n).qualified &&
        n.key.components(separatedBy: ": ").first?.contains("project") == true
      let send = n.role == "AXButton" && Self.recognizedSend(n)
      guard a < 6, b < 7, specific || send,
            wrappers.allSatisfy({ i in
              let wrapper = nodes[i]
              guard ["AXGroup", "AXForm", "AXSection", "AXScrollArea", "AXClipView"].contains(wrapper.role),
                    !wrapper.subrole.hasPrefix("AXLandmark"), !Self.isNav(wrapper), !Self.isMessage(wrapper)
              else { return false }
              return !["preview", "notes", "inspector", "sidebar", "history", "search", "settings", "terminal",
                       "document", "attachments", "suggestions"].contains(where: wrapper.key.contains)
            }) else { return false }
      if send {
        // A named strip may contain a send action only when it also
        // contains the explicit project selector for this message form.
        guard actions.contains(where: { i in
          let candidate = nodes[i]
          return candidate.role == "AXPopUpButton" && candidate.key.contains("project: ") &&
            Self.pickerName(candidate).qualified && trustedControl(i) && ancestors(i).contains(shared) &&
            sharedForm(field, i)
        }) else { return false }
      }
    }
    return !nodes.indices.contains { i in
      let n = nodes[i]
      guard i != field, n.visible,
            Self.isNav(n) || Self.isMessage(n) || n.role == "AXTextArea" || n.role == "AXTextField" else { return false }
      return ancestors(i).contains(shared)
    }
  }

  /// A selected project may be shown in the message form's project picker
  /// instead of being highlighted in the sidebar. A matching static label
  /// elsewhere, including in a thread title, is never sufficient.
  private enum ProjectChoice: Equatable {
    case absent, confirmed(LiveControlRef), conflict
  }

  /// Accessibility may render a project selector as an instruction with
  /// its current choice. Strip only recognized picker chrome, never take a
  /// substring, a chat title or a path component as proof of the selection.
  private static let pickerLabels: Set<String> = [
    "project", "workspace", "section", "folder", "directory", "working directory",
    "current project", "current workspace", "current folder", "current directory",
    "selected project", "selected workspace", "selected folder",
    "choose project", "choose a project", "select project", "select a project",
    "change project", "switch project", "switch projects", "project selector", "project picker",
    "choose workspace", "select workspace", "change workspace", "switch workspace",
    "select folder", "choose folder", "change folder", "select working directory",
    "choose working directory", "change working directory", "work in", "working in",
    "work locally in", "new chat in", "new thread in", "new task in", "local project",
    "local", "work locally", "local workspace", "in", "project selected", "selected"
  ]

  private static func pickerName(_ node: Node) -> (name: String, qualified: Bool) {
    let key = node.key
    guard node.role == "AXPopUpButton", !key.isEmpty else { return (key, false) }
    for separator in [": ", ", ", " · ", " — ", " – ", " • ", "\n"] {
      let pair = key.components(separatedBy: separator)
      guard pair.count == 2 else { continue }
      let first = Node.normal(pair[0]), last = Node.normal(pair[1])
      if pickerLabels.contains(first), !last.isEmpty { return (last, true) }
      if pickerLabels.contains(last), !first.isEmpty { return (first, true) }
    }
    for prefix in ["work locally in ", "work in ", "working in ", "new chat in ",
                   "new thread in ", "new task in ", "select project ", "choose project ",
                   "change project ", "switch project ", "current project ", "project "] where key.hasPrefix(prefix) {
      let choice = String(key.dropFirst(prefix.count))
      if !choice.isEmpty { return (choice, true) }
    }
    return (key, false)
  }

  private func richProjectPicker(_ name: String) -> ProjectChoice {
    let areas = nodes.indices.filter { nodes[$0].richChat && nodes[$0].role == "AXTextArea" && needsDraftCheck($0) }
    guard areas.count == 1, let field = areas.first else { return .absent }
    let wanted = Node.normal(name)
    let labels = Set(sidebar.compactMap { i -> String? in
      let n = nodes[i]
      return n.expanded != nil || n.role == "AXHeading" || n.role == "AXGroup" ||
        n.role == "AXDisclosureTriangle" || n.role == "AXRow" ? n.key : nil
    })
    let candidates = actions.compactMap { i -> Int? in
      let n = nodes[i]
      guard n.visible, ["AXButton", "AXPopUpButton"].contains(n.role), !n.key.isEmpty,
            inConversation(i), !paths[i].message else { return nil }
      let choice = Self.pickerName(n)
      guard choice.name == wanted || labels.contains(choice.name) || choice.qualified,
            sharedForm(field, i) else { return nil }
      return i
    }
    guard !candidates.isEmpty else { return .absent }
    guard candidates.count == 1, let picker = candidates.first,
          Self.pickerName(nodes[picker]).name == wanted, trustedControl(picker) else { return .conflict }
    guard welcomeEditor(field) ||
      (focused == nodes[field].ref && nodes[field].name.isEmpty && nodes[field].placeholder.isEmpty),
      !hasMessages, !isBusy, (try? newAction(project: name)) != nil else { return .absent }
    return .confirmed(nodes[picker].ref)
  }

  private func ancestors(_ index: Int) -> [Int] {
    var output = [Int]()
    var current = nodes[index].parent
    while let next = current, next >= 0, next < index, output.count < 64 {
      output.append(next)
      current = nodes[next].parent
    }
    return output
  }

  private static func isNav(_ n: Node) -> Bool {
    ["AXLandmarkNavigation", "AXSidebar"].contains(n.subrole) || n.role == "AXOutline" ||
      n.roleDescription.lowercased() == "sidebar" ||
      (["AXGroup", "AXList", "AXScrollArea", "AXSplitGroup", "AXToolbar"].contains(n.role)
        && Self.navNames.contains(n.key))
  }

  private func inNav(_ i: Int) -> Bool {
    paths[i].nav
  }

  private static func isMessage(_ n: Node) -> Bool {
    Self.speaker(n) != nil || n.role == "AXArticle" || n.subrole == "AXDocumentArticle"
  }

  private static func speaker(_ n: Node) -> Bool? {
    guard ["AXGroup", "AXArticle", "AXSection", "AXListItem"].contains(n.role) else { return nil }
    let key = n.key.isEmpty ? Node.normal(n.roleDescription) : n.key
    switch key {
    case "you", "user", "your message", "user message", "you said", "you said:": return false
    case "assistant", "assistant message", "assistant response", "response",
         "chatgpt said", "chatgpt said:": return true
    case "chatgpt", "codex":
      // An app or window container can have the provider's name too.
      guard n.role == "AXArticle" || n.subrole == "AXDocumentArticle" ||
            ["message", "article", "assistant message"].contains(Node.normal(n.roleDescription))
      else { return nil }
      return true
    default: return nil
    }
  }

  private func trustedControl(_ i: Int) -> Bool {
    let node = nodes[i]
    guard node.visible, node.enabled, node.action else { return false }
    return !paths[i].message
  }

  private func unique(_ indices: [Int], missing: Failure) throws -> Int {
    guard indices.count < 2 else { throw Failure.ambiguous }
    guard let match = indices.first else { throw missing }
    return match
  }

  /// An exact project label in navigation, not a matching sentence in a chat.
  /// A collapsed project stays eligible if its disclosure control is visible.
  func project(_ name: String) throws -> Int {
    guard webRoots.count <= 1 else { throw Failure.ambiguous }
    let wanted = Node.normal(name)
    guard !wanted.isEmpty else { throw Failure.project }
    let accepted = [wanted, "project: " + wanted, "project " + wanted, "section: " + wanted]
    func matches(_ i: Int) -> Bool {
      let n = nodes[i]
      guard n.visible else { return false }
      let key = n.key
      guard accepted.contains(key) else {
        return false
      }
      if n.expanded != nil || key != wanted || ["AXHeading", "AXDisclosureTriangle", "AXGroup"].contains(n.role) {
        return true
      }
      // A conversation row with the same title as a project must not be
      // mistaken for the section header. Plain labels must precede the rows.
      guard ["AXStaticText", "AXButton", "AXRow", "AXListItem"].contains(n.role) else { return false }
      let parent = projectContainer(i)
      return parent < i && !nodes[(parent + 1)..<i].contains {
        $0.expanded != nil || $0.role == "AXHeading" || ($0.action && !$0.name.isEmpty && $0.key != key)
      }
    }
    // Chromium often exposes a label both on the button and on its only child.
    // Every ancestor index precedes its child in sidebar order. A later
    // match can never remove a second independent root.
    var seen = Set<Int>()
    var root: Int?
    for i in sidebar where matches(i) {
      if root == nil { root = i }
      else if !ancestors(i).contains(where: seen.contains) { throw Failure.ambiguous }
      seen.insert(i)
    }
    guard let root else { throw Failure.project }
    return root
  }

  private func projectContainer(_ i: Int) -> Int {
    if ["AXGroup", "AXListItem", "AXRow"].contains(nodes[i].role) { return i }
    for p in ancestors(i) {
      let n = nodes[p]
      if Self.isNav(n) { break }
      if ["AXGroup", "AXListItem", "AXRow"].contains(n.role) { return p }
    }
    return i
  }

  /// Never associate a global New button with the nearest project by position.
  private func belongs(_ control: Int, to project: Int) -> Bool {
    let container = projectContainer(project)
    guard ancestors(control).contains(container), inNav(control) else { return false }
    // A generic group holding multiple project headers is not a project scope.
    for i in headers where i != project && ancestors(i).contains(container) {
      if nodes[i].key != nodes[project].key { return false }
    }
    return true
  }

  func projectAction(_ name: String) throws -> Int {
    let i = try project(name)
    if trustedControl(i) && Self.navigable(nodes[i]) { return i }
    if let control = ancestors(i).first(where: { trustedControl($0) }), inNav(control),
       Self.navigable(nodes[control]), nodes[control].key == nodes[i].key { return control }
    let buttons = actions.filter {
      let n = nodes[$0]
      return trustedControl($0) && (n.role == "AXDisclosureTriangle" || (n.expanded != nil &&
        Self.navigable(n) && n.key == nodes[i].key)) && belongs($0, to: i)
    }
    if !buttons.isEmpty { return try unique(buttons, missing: .project) }

    // Some native sidebars use a named group containing a same-name
    // header button, a scoped New button and then threads.
    // Only accept that specific order. A thread sharing a project title
    // or a nested group must never provide a substitute for the header.
    let key = Node.normal(name)
    guard nodes[i].role == "AXGroup", nodes[i].key == key, !Self.isMessage(nodes[i]),
          let parent = nodes[i].parent, Self.isNav(nodes[parent]) else { throw Failure.project }
    let children = nodes.indices.filter { nodes[$0].parent == i && nodes[$0].visible }
    guard children.count >= 2, children.allSatisfy({ nodes[$0].role == "AXButton" }) else {
      throw Failure.project
    }
    let header = children[0], create = children[1]
    for index in [i, header] {
      let role = (nodes[index].subrole + " " + nodes[index].roleDescription).lowercased()
      guard !["thread", "conversation", "chat", "message"].contains(where: role.contains) else {
        throw Failure.project
      }
    }
    guard trustedControl(header), Self.navigable(nodes[header]), nodes[header].key == key,
          belongs(header, to: i), Self.isScopedNew(nodes[create].key),
          try newAction(project: name) == create else { throw Failure.project }
    guard children.dropFirst(2).allSatisfy({ index in
      let label = nodes[index].key
      return label != key && !Self.newNames.contains(label) && !Self.isScopedNew(label)
    }), !sidebar.contains(where: { index in
      let node = nodes[index]
      return node.parent != i && (node.action || Self.isMessage(node) || node.role == "AXGroup") &&
        ancestors(index).contains(i)
    }) else {
      throw Failure.ambiguous
    }
    return header
  }

  func projectActive(_ name: String) -> Bool {
    guard let root = try? project(name) else { return false }
    return projectActive(name, root: root, choice: richProjectPicker(name))
  }

  private func projectActive(_ name: String, root i: Int, choice: ProjectChoice) -> Bool {
    let wanted = Node.normal(name)
    guard choice != .conflict, currentProjects.isEmpty || currentProjects == [wanted] else { return false }
    if currentProjects == [wanted] {
      return conversationEvidence.allSatisfy { paths[$0].webRoot == webRoots.first }
    }
    guard paths[i].webRoot == webRoots.first else { return false }
    if nodes[i].selected || nodes[projectContainer(i)].selected { return true }
    if case .confirmed = choice { return true }
    return (try? projectAction(name)).map { nodes[$0].selected } ?? false
  }

  func threadAction(project name: String, title: String) throws -> Int {
    let root = try project(name)
    let key = Node.normal(title)
    guard !key.isEmpty, key != Node.normal(name) else { throw Failure.thread }
    let matches = actions.filter {
      $0 != root && trustedControl($0) && nodes[$0].key == key && Self.navigable(nodes[$0])
        && nodes[$0].expanded == nil && belongs($0, to: root)
    }
    return try unique(matches, missing: .thread)
  }

  func activeThread(in projectName: String) -> String? {
    guard let root = try? project(projectName) else { return nil }
    let selected = selectedRows.filter {
      let n = nodes[$0]
      return n.action && !n.key.isEmpty && n.key != Node.normal(projectName)
        && !Self.newNames.contains(n.key) && belongs($0, to: root)
    }
    // Some native apps report the current title in the toolbar instead of
    // marking a sidebar row as selected. Require exact agreement if both exist.
    guard selected.count < 2, currentThreads.count < 2 else { return nil }
    let title: String
    if let index = selected.first {
      guard currentThreads.first.map({ $0 == nodes[index].key }) ?? true else { return nil }
      title = nodes[index].name
    } else {
      guard let heading = currentThreads.first, projectActive(projectName),
            let index = try? threadAction(project: projectName, title: heading) else { return nil }
      title = nodes[index].name
    }
    guard title.count <= 180, !title.contains(where: { $0.isNewline }),
      (try? threadAction(project: projectName, title: title)) != nil else { return nil }
    return title
  }

  func sameProject(_ name: String) -> Bool {
    guard let root = try? project(name) else { return false }
    return sameProject(name, root: root)
  }

  // A selection can only exclude candidates. It never establishes identity.
  private func compatible(_ root: Int, name: String) -> Bool {
    guard currentProjects.isEmpty || currentProjects == [Node.normal(name)] else { return false }
    guard paths[root].webRoot == webRoots.first || !currentProjects.isEmpty else { return false }
    let container = projectContainer(root)
    return !selectedRows.contains { index in
      let node = nodes[index]
      guard index != root, index != container,
            node.action || node.role == "AXHeading" || node.expanded != nil || node.role == "AXGroup"
      else { return false }
      // Stale project highlights and a selected thread elsewhere must not
      // override one another while a client redraws its sidebar.
      return !belongs(index, to: root)
    }
  }

  private func sameProject(_ name: String, root: Int) -> Bool {
    guard compatible(root, name: name) else { return false }
    let choice = richProjectPicker(name)
    guard choice != .conflict else { return false }
    if !currentThreads.isEmpty { return activeThread(in: name) != nil }
    return projectActive(name, root: root, choice: choice) || activeThread(in: name) != nil
  }

  func unassigned(in name: String) -> Bool {
    guard currentThreads.isEmpty, let root = try? project(name), sameProject(name, root: root) else { return false }
    return !selectedRows.contains { index in
      index != root && nodes[index].action &&
        nodes[index].key != nodes[root].key && belongs(index, to: root)
    }
  }

  /// "This project" is available only with a unique selected, named project
  /// in the sidebar. A guessed context must never route by thread title alone.
  func currentProject() throws -> String {
    let candidates = sidebar.filter { i in
      let n = nodes[i]
      guard n.visible, inNav(i), !n.name.isEmpty,
            ["AXHeading", "AXGroup", "AXButton", "AXRow", "AXDisclosureTriangle"].contains(n.role),
            n.role == "AXGroup" || n.role == "AXHeading" || n.expanded != nil else { return false }
      guard compatible(i, name: n.name), (try? project(n.name)) == i,
            sameProject(n.name, root: i) else { return false }
      return n.expanded != nil || (try? newAction(project: n.name)) != nil
    }
    return nodes[try unique(candidates, missing: .project)].name
  }

  func newAction(project name: String) throws -> Int {
    let key = Node.normal(name)
    let root = try project(name)
    let aliases = Set<String>(Self.newNames.flatMap { verb -> [String] in
      [verb + " in " + key, verb + " in project " + key, verb + " for " + key]
    })
    let candidates = actions.filter { i in
      let n = nodes[i]
      guard n.role == "AXButton", trustedControl(i) else { return false }
      if aliases.contains(n.key) { return inNav(i) || paths[i].toolbar }
      guard Self.newNames.contains(n.key) else { return false }
      return belongs(i, to: root)
    }
    return try unique(candidates, missing: .newConversation)
  }

  private func inConversation(_ index: Int) -> Bool {
    !inNav(index) && !paths[index].toolbar
  }

  var isBusy: Bool {
    nodes.indices.contains { i in
      guard !inNav(i) else { return false }
      let n = nodes[i]
      if n.busy && (paths[i].message || Self.isMessage(n) || n.role == "AXWebArea") { return true }
      return trustedControl(i) && Self.busyNames.contains(n.key)
    }
  }

  var blocker: Failure? {
    if webRoots.count > 1 { return .ambiguous }
    if nodes.contains(where: { n in
      n.visible && (["AXSheet", "AXDialog", "AXPopover", "AXMenu", "AXAlert"].contains(n.role)
        || ["AXDialog", "AXSystemDialog", "AXAlertDialog", "AXApplicationAlertDialog"].contains(n.subrole))
    }) { return .dialog }
    for i in nodes.indices where nodes[i].visible && inConversation(i) {
      let n = nodes[i]
      if n.action && ["allow once", "approve once", "approve", "allow this session", "grant access",
                      "sign in", "log in", "request approval", "resume after approval"].contains(n.key) {
        return .approval
      }
      if n.role == "AXStaticText" && ["rate limit reached", "you've hit your usage limit",
        "reconnecting", "connection lost", "network error", "unable to send", "response interrupted",
        "failed to send", "something went wrong"].contains(where: n.key.hasPrefix) { return .interrupted }
    }
    return nil
  }

  // Bind the field and Send to one form. Native controls may be direct
  // siblings. Web clients often nest them in an explicitly named composer.
  // Never promote unrelated sibling groups to their common window.
  private func composerGroup(_ i: Int) -> Int? {
    guard webRoots.count <= 1, paths[i].webRoot == webRoots.first else { return nil }
    let parents = ancestors(i)
    if let form = parents.first(where: { isComposerGroup(nodes[$0]) }) { return form }
    return parents.first { !["AXScrollArea", "AXClipView"].contains(nodes[$0].role) }
  }

  private func isComposerGroup(_ n: Node) -> Bool {
    ["AXGroup", "AXForm", "AXSection"].contains(n.role) &&
      ["composer", "message composer", "prompt composer", "chat input", "compose message"].contains(n.key)
  }

  private func containsConversation(_ group: Int) -> Bool {
    // The active conversation needs its own landmark, welcome prompt or
    // transcript. A sibling notes, search or preview pane is not evidence.
    guard !conversationEvidence.isEmpty else { return false }
    let pane = isComposerGroup(nodes[group]) ? nodes[group].parent : group
    guard let pane else { return false }
    return conversationEvidence.allSatisfy { i in
      guard paths[i].webRoot == paths[group].webRoot else { return false }
      for parent in ancestors(i) {
        if parent == pane { return true }
        let n = nodes[parent]
        if n.role == "AXSplitGroup" || n.role == "AXPane" || n.subrole == "AXLandmarkMain" { return false }
        if n.role == "AXGroup", !n.name.isEmpty,
           !["conversation", "chat", "messages", "message history", "conversation history", "thread"].contains(n.key) {
          return false
        }
      }
      return false
    }
  }

  private static func recognizedSend(_ n: Node) -> Bool {
    if sendNames.contains(n.key) { return true }
    guard n.richChat else { return false }
    return ["submit", "send (enter)", "send (return)", "send message (enter)", "send message (return)",
            "send prompt (enter)", "send prompt (return)", "send message ⏎", "send message ↵",
            "send message, enter", "send message, return"].contains(n.key)
  }

  private var sendControls: [Int] {
    actions.filter {
      let n = nodes[$0]
      return n.visible && n.role == "AXButton" && inConversation($0) && Self.recognizedSend(n)
    }
  }

  func isSendControl(_ index: Int) -> Bool {
    let buttons = sendControls
    return buttons.count == 1 && buttons.first == index && trustedControl(index)
  }

  /// In-memory only, scoped to typing one prompt into a freshly verified
  /// editor. A client may remove its welcome heading on the first keystroke.
  struct FreshDraft {
    fileprivate let pid: pid_t
    fileprivate let window, projectRow, editor: LiveControlRef
    fileprivate let parents: [LiveControlRef]
    fileprivate let send: LiveControlRef?
    fileprivate let picker: LiveControlRef?
    fileprivate let project, text: String
  }

  func pinFreshDraft(project name: String, text: String) throws -> FreshDraft {
    guard !text.isEmpty, fresh, unassigned(in: name) else { throw Failure.newConversation }
    let field = try requireEmpty()
    return try pin(project: name, text: text, field: field)
  }

  func pendingCheckTicket(project name: String) -> String? {
    guard let (field, send) = try? composition(), welcomeEditor(field), !isBusy, !hasMessages,
          !hasAttachment, blocker == nil, unassigned(in: name),
          case .confirmed = richProjectPicker(name), send != nil else { return nil }
    return nodes[field].checkTicket ?? nodes[field].value.flatMap(LiveDeliveryCheck.ticket(in:))
  }

  /// Only the exact one-off generated check, still in the matching new
  /// conversation and still focused, may enter review without typing.
  func reviewTestDraft(project name: String, text: String) throws -> FreshDraft {
    guard let ticket = LiveDeliveryCheck.ticket(in: text), ticket == pendingCheckTicket(project: name),
          !hasTicket(ticket) else { throw Failure.draft }
    let field = try composer()
    guard nodes[field].value?.utf16.elementsEqual(text.utf16) == true else { throw Failure.editorChanged }
    let draft = try pin(project: name, text: text, field: field)
    _ = try sendButton(draft: draft)
    return draft
  }

  private func pin(project name: String, text: String, field: Int) throws -> FreshDraft {
    guard focused == nodes[field].ref else { throw Failure.editorFocus }
    var picker: LiveControlRef?
    if case .confirmed(let ref) = richProjectPicker(name) { picker = ref }
    return FreshDraft(pid: pid, window: window, projectRow: nodes[try project(name)].ref,
      editor: nodes[field].ref, parents: ancestors(field).map { nodes[$0].ref },
      send: sendControls.first.map { nodes[$0].ref }, picker: picker, project: name, text: text)
  }

  private func verifyDraft(_ draft: FreshDraft, field: Int, button: Int?) throws {
    guard pid == draft.pid, window == draft.window else { throw Failure.windowChanged }
    guard let row = try? project(draft.project), nodes[row].ref == draft.projectRow,
          unassigned(in: draft.project) else { throw Failure.project }
    if let picker = draft.picker, richProjectPicker(draft.project) != .confirmed(picker) {
      throw Failure.project
    }
    guard !isBusy, blocker == nil, !hasMessages else { throw Failure.newConversation }
    try requireNoAttachments()
    guard focused == draft.editor, nodes[field].ref == draft.editor,
          ancestors(field).map({ nodes[$0].ref }) == draft.parents,
          nodes[field].value?.utf16.elementsEqual(draft.text.utf16) == true else { throw Failure.lostFocus }
    // A probe can clear its exact text even if no Send button ever appears.
    // A previously pinned button must still be unique, enabled and identical.
    if let send = draft.send {
      guard let button else { throw Failure.sendButton }
      guard nodes[button].ref == send else { throw Failure.lostFocus }
    }
    for i in nodes.indices where i != field && nodes[i].visible && inConversation(i) {
      let n = nodes[i]
      if n.role == "AXTextArea" || (n.role == "AXTextField" && n.value != "") { throw Failure.ambiguous }
      if n.action && Self.messageActions.contains(n.key) { throw Failure.newConversation }
    }
  }

  private static let messageActions: Set<String> = ["copy response", "copy message", "edit message", "regenerate response"]

  private func isComposerCandidate(_ i: Int, pinned: LiveControlRef? = nil) -> Bool {
    let n = nodes[i]
    guard n.visible, n.enabled, inConversation(i),
      ["AXTextArea", "AXTextField"].contains(n.role), !n.subrole.lowercased().contains("secure"),
      !paths[i].message else { return false }
    if Self.composerLabel(n.name) || Self.composerLabel(n.placeholder) { return true }
    guard n.role == "AXTextArea", n.name.isEmpty, n.placeholder.isEmpty else { return false }
    // The welcome name can disappear on input. Only this focused, pinned
    // editor may bypass the group label, subject to verifyDraft below.
    return ancestors(i).contains { isComposerGroup(nodes[$0]) } || (n.ref == pinned && n.ref == focused)
  }

  func composer(draft: FreshDraft? = nil) throws -> Int {
    try composition(draft: draft).field
  }

  private func composition(draft: FreshDraft? = nil) throws -> (field: Int, send: Int?) {
    guard webRoots.count <= 1 else { throw Failure.ambiguous }
    let fields = nodes.indices.filter { isComposerCandidate($0, pinned: draft?.editor) }
    let index = try unique(fields, missing: .composer)
    let welcome = welcomeEditor(index)
    if welcome {
      guard !nodes.indices.contains(where: { $0 != index && needsDraftCheck($0) }) else { throw Failure.ambiguous }
    }
    guard nodes[index].value != nil, let group = composerGroup(index),
          containsConversation(group) || welcomePane(index) || (conversationEvidence.isEmpty && draft != nil)
    else { throw Failure.composer }
    let buttons = sendControls
    guard buttons.count < 2, buttons.allSatisfy({ composerGroup($0) == group ||
      ((welcome || draft != nil) && sharedForm(index, $0)) }) else { throw Failure.ambiguous }
    let send = buttons.first(where: trustedControl)
    if let draft { try verifyDraft(draft, field: index, button: send) }
    return (index, send)
  }

  func requireEmpty() throws -> Int {
    let (index, send) = try composition()
    guard !nodes[index].richChat || send == nil else { throw Failure.draft }
    guard nodes[index].value == "" || verifiedMarker(index) != nil else { throw Failure.draft }
    try requireNoAttachments()
    return index
  }

  // Some rich editors expose their one empty paragraph as a real AX
  // character, even to AXStringForRange. Do not clear, replace or trim it.
  // Only a uniquely scoped message box with no actionable Send control
  // can represent an empty paragraph. Typing rechecks the exact marker,
  // editor identity and zero caret. Sending never uses this exception.
  func verifiedMarker(_ index: Int) -> String? {
    let n = nodes[index]
    guard n.presentationMarker, let marker = n.emptyLineMarker,
          Self.presentationOnly(marker), n.value == marker, !isBusy, !hasAttachment,
          blocker == nil, isComposerCandidate(index), let form = try? composition(), form.field == index,
          form.send == nil,
          !nodes.indices.contains(where: { $0 != index && needsDraftCheck($0) && nodes[$0].value != "" })
    else { return nil }
    return marker
  }

  private func needsDraftCheck(_ i: Int) -> Bool {
    let node = nodes[i]
    return inConversation(i) && !paths[i].message && node.visible && node.enabled &&
      (node.role == "AXTextArea" ||
       (node.role == "AXTextField" && (node.ref == focused || isComposerCandidate(i))))
  }

  var hasUnreadableEditor: Bool {
    guard !hasAttachment else { return false }
    var unreadable = false
    for i in nodes.indices where needsDraftCheck(i) {
      if let text = nodes[i].value {
        if !text.isEmpty { return false }
      } else { unreadable = true }
    }
    return unreadable
  }

  // Check and the actual foreground handoff use the same decision. The
  // explanation is strictly categorical, never a field label or its contents.
  private var navigationBlock: (failure: Failure, reason: String)? {
    if isBusy { return (.busy, "The current chat is active. Wait for it to finish or open an idle chat.") }
    if hasAttachment {
      return (.draft, "The current chat has an attachment control. Keep that chat and open a new one.")
    }
    // Every composer candidate also needs a draft check, including focused
    // text fields. Inspect each exactly once before resolving ambiguity.
    for index in nodes.indices where needsDraftCheck(index) {
      let node = nodes[index]
      if node.richChat, node.value == "" || node.presentationMarker,
         isComposerCandidate(index), sendControls.contains(where: trustedControl) {
        return (.draft, "Send is already enabled. Check the current chat for a draft or attachment.")
      }
      if node.value == "" || verifiedMarker(index) != nil { continue }
      let field = node.ref == focused ? "The focused editor" : "Another editor in the window"
      if node.value == nil {
        return (.draft, field + " is unreadable. Click the empty message box and check again.")
      }
      if node.unverifiedPlaceholder {
        return (.draft, field + " reports placeholder text but does not confirm an empty range. Try a fresh message box.")
      }
      if node.presentationMarker {
        return (.draft, field + " reports a line break or invisible text without an empty range. No text was changed.")
      }
      if isComposerCandidate(index) {
        return (.draft, field + " is the message box and reports text beyond the placeholder. No text was changed.")
      }
      return (.draft, field + " reports text. Leave the draft intact and open a blank chat.")
    }
    do {
      _ = try composer()
      return nil
    } catch Failure.composer {
      return nil  // A landing page without a recognized editor.
    } catch {
      let failure = error as? Failure ?? .ambiguous
      return (failure, failure.localizedDescription)
    }
  }

  var navigationIssue: String? { navigationBlock?.reason }

  // Fixed diagnostic vocabulary. An unknown role must never disclose its label.
  private static let commonRoles = [
    "AXGroup": "group", "AXButton": "button", "AXHeading": "heading", "AXStaticText": "text", "AXLink": "link"
  ]
  private static let editorRoles = ["AXPopUpButton": "picker", "AXTextArea": "editor"]
  private static let receiptRoles = [
    "AXWebArea": "web", "AXList": "list", "AXListItem": "list", "AXWindow": "window", "AXArticle": "article"
  ]

  /// A local check may explain a failed handoff using categories only.
  /// Never include editor contents, user labels, paths or conversation text.
  func editorReadiness(project: String) -> String {
    let fields = nodes.indices.filter(needsDraftCheck)
    let status = unassigned(in: project) ? "new project chat" :
      (sameProject(project) ? "existing project chat" : "project unconfirmed")
    guard let field = fields.first(where: { nodes[$0].ref == focused }) ?? fields.first else {
      return "No editable message area. \(status)."
    }
    let n = nodes[field]
    let label = Self.composerLabel(n.placeholder) ? "prompt" : Self.composerLabel(n.name) ? "named" :
      (n.name.isEmpty && n.placeholder.isEmpty ? "unlabelled" : "other label")
    let kind = n.role == "AXTextArea" ? "area" : "field"
    let marker = n.presentationMarker ? "count \(n.markerCount.rawValue), caret \(n.markerCaret.rawValue)" :
      (n.value == "" ? "empty" : "unverified")
    let group = composerGroup(field)
    let matched = group.map(containsConversation) == true || welcomePane(field)
    let parents = ancestors(field)
    func location(_ i: Int) -> String {
      let path = ancestors(i)
      guard let p = parents.firstIndex(where: path.contains) else { return "outside" }
      let common = parents[p]
      let f = parents.prefix(p + 1).filter { !nodes[$0].name.isEmpty }.count
      let a = path.prefix(while: { $0 != common })
      let b = a.filter { !nodes[$0].name.isEmpty }.count
      return "\(p+1)/\(a.count+1)" + (f+b == 0 ? "" : " named") + (sharedForm(field, i) ? " form" : "")
    }
    let relevant = nodes.indices.filter {
      let node = nodes[$0]
      return node.visible && !paths[$0].message && !inNav($0) && !Self.isMessage(node)
    }
    let wanted = Node.normal(project)
    let projectMarks = relevant.filter { nodes[$0].key == wanted }
    let related = relevant.filter { nodes[$0].action && !wanted.isEmpty && nodes[$0].key != wanted &&
      nodes[$0].key.contains(wanted) }
    let prompts = relevant.filter { Self.freshNames.contains(nodes[$0].key) }
    let buttons = sendControls
    let send = buttons.first.map { (nodes[$0].enabled ? "enabled " : "disabled ") + location($0) } ?? "absent"
    func descriptor(_ i: Int) -> String {
      let role = Self.commonRoles[nodes[i].role] ?? Self.editorRoles[nodes[i].role] ?? "other"
      return role + " " + location(i) + (paths[i].toolbar ? " toolbar" : "") +
        (parents.contains(i) ? " ancestor" : "") + (nodes[i].expanded == nil ? "" : " disclosure")
    }
    let projectMark = projectMarks.isEmpty ? "none" : projectMarks.prefix(5).map(descriptor).joined(separator: ", ")
    let welcome = prompts.isEmpty ? "none" : prompts.prefix(3).map(descriptor).joined(separator: ", ")
    let scope = matched ? "matched" : "unconfirmed"
    let origin = n.richChat ? "Chat" : "App"
    let attachments = relevant.filter { nodes[$0].action && nodes[$0].key.contains("attach") }
    let others = relevant.filter { nodes[$0].role == "AXButton" && !nodes[$0].enabled }
    let projectContext = related.prefix(3).map { i -> String in
      let item = nodes[i]
      let key = item.key
      guard let r = key.range(of: wanted) else { return descriptor(i) }
      let before = key[..<r.lowerBound], after = key[r.upperBound...]
      func kind(_ part: Substring) -> String {
        if part.isEmpty { return "none" }
        let key = String(part)
        let vocabulary = ["project", "workspace", "folder", "worktree", "directory", "local",
                          "section", "repository", "branch", "chat", "work", "select", "current", "new"]
        let tags = vocabulary.filter { key.contains($0) }
        let separator = key.contains("/") ? "path" : key.contains(":") ? "colon" :
          key.contains(",") ? "comma" : key.contains("\n") ? "break" : "plain"
        return (tags + [separator]).joined(separator: "+")
      }
      let parsed = Self.pickerName(item).name == wanted ? "exact" : "different"
      return descriptor(i) + " " + parsed + " (" + kind(before) + "/" + kind(after) + ")"
    }.joined(separator: ", ")
    let disabled = others.prefix(3).map { i in
      let n = nodes[i], key = n.key
      let meaning = key.isEmpty ? "unnamed" : key.contains("send") ? "send" : key.contains("submit") ? "submit" : "other"
      return meaning + " " + location(i)
    }.joined(separator: ", ")
    let extras = "Related [\(projectContext)], disabled [\(disabled)], selected rows \(selectedRows.count)."
    let formButtons = actions.filter { i in inConversation(i) && sharedForm(field, i) }
    let controls = "Form actions \(formButtons.count), attachments \(attachments.count), web areas \(webRoots.count)."
    let pickerState: String
    switch richProjectPicker(project) {
    case .absent: pickerState = "absent"
    case .confirmed: pickerState = "confirmed"
    case .conflict: pickerState = "conflict"
    }
    let potential = relevant.filter { i in
      let c = nodes[i]
      return c.action && ["send", "submit", "run task", "start task", "send prompt"].contains(where: c.key.hasPrefix)
    }.prefix(3).map { i in descriptor(i) + (Self.recognizedSend(nodes[i]) ? " send" : " other") }
    let scopeState = "Project selector \(pickerState), submission controls [\(potential.joined(separator: ", "))]."
    return "\(origin) \(kind) \(label), \(marker). Editors \(fields.count), candidates \(nodes.indices.filter { isComposerCandidate($0) }.count). Pane \(scope), Send \(send). \(status), project label \(projectMark), welcome \(welcome). \(extras) \(controls) \(scopeState)"
  }

  func requireSafeNavigation() throws {
    if let block = navigationBlock { throw block.failure }
  }

  private var hasAttachment: Bool {
    nodes.indices.contains {
      let n = nodes[$0]
      return n.action && inConversation($0) && (n.key.hasPrefix("remove attachment")
        || n.key.hasPrefix("remove file") || n.key.hasPrefix("remove image"))
    }
  }

  func requireNoAttachments() throws {
    guard !hasAttachment else { throw Failure.draft }
  }

  var fresh: Bool {
    guard !isBusy, blocker == nil, (try? requireEmpty()) != nil else { return false }
    var freshIndicator = nodes.indices.contains(where: welcomeEditor)
    for i in nodes.indices where inConversation(i) && nodes[i].visible {
      let n = nodes[i]
      if Self.isMessage(n) || (n.action && Self.messageActions.contains(n.key)) { return false }
      if ["AXStaticText", "AXHeading"].contains(n.role) && Self.freshNames.contains(n.key) {
        freshIndicator = true
      }
    }
    return freshIndicator
  }

  func sendButton(draft: FreshDraft? = nil) throws -> Int {
    guard let send = try composition(draft: draft).send else { throw Failure.sendButton }
    return send
  }
}

extension LiveConversationScene {
  /// Only a real assistant turn can acknowledge a ticket. Ignore toolbar text,
  /// quoted/code blocks, user prompts, composer drafts, examples and older turns.
  private func fragments(usersOnly: Bool = false) -> some Sequence<(Int, Bool, String)> {
    excerpts.reversed().lazy.compactMap { i -> (Int, Bool, String)? in
      guard let (owner, assistant) = self.paths[i].speaker, !usersOnly || !assistant else { return nil }
      let body = self.nodes[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
      return body.isEmpty ? nil : (owner, assistant, body)
    }
  }

  private static let separators = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).inverted
  static func includesTicket(_ text: String, _ ticket: String) -> Bool {
    // Never allow partial matches such as ticket-1 versus ticket-10.
    text.components(separatedBy: separators).contains { $0 == ticket || $0 == ticket + "." }
  }

  func hasTicket(_ ticket: String, latestOnly: Bool = false) -> Bool {
    // Fragments were joined by a newline, always a token separator.
    var user: Int?
    for (owner, assistant, body) in fragments(usersOnly: !latestOnly) {
      if latestOnly, let user, owner != user { break }
      if assistant { continue }
      if Self.includesTicket(body, ticket) { return true }
      user = owner
    }
    return false
  }

  var hasMessages: Bool { nodes.contains(where: Self.isMessage) }

  /// Process-local comparison only. A changing answer with an identical last
  /// line is still streaming even if the provider briefly hides Stop.
  var responseRevision: Int {
    var digest = Hasher()
    if let last = excerpts.last, let owner = paths[last].speaker?.owner {
      for i in excerpts.reversed() {
        guard paths[i].speaker?.owner == owner else { break }
        digest.combine(nodes[i].text)
      }
    }
    return digest.finalize()
  }

  func result(ticket: String, marker: String, reviewingDraft: Bool = false) -> LiveInteraction.Observation {
    if let issue = blocker { return .blocked(issue.localizedDescription) }
    guard hasTicket(ticket, latestOnly: true) else { return .unavailable(Failure.ticket.localizedDescription) }
    // Stop/interrupt belongs to the currently visible thread. It is not
    // evidence of this assignment until its user turn is visible as well.
    if isBusy { return .working }
    guard reviewingDraft || (try? requireEmpty()) != nil else { return .unavailable(Failure.draft.localizedDescription) }
    let blocked = marker + " " + ticket + " BLOCKED", done = marker + " " + ticket + " DONE"
    var speaker: Int?, isBlocked: Bool?
    for (owner, assistant, body) in fragments() {
      guard assistant, speaker == nil || speaker == owner else { break }
      speaker = owner
      for line in body.split(whereSeparator: \.isNewline).reversed() {
        if line == done || line == blocked {
          guard isBlocked == nil else { return .blocked(Failure.ambiguous.localizedDescription) }
          isBlocked = line == blocked
        } else if isBlocked == nil { return .waiting }
      }
    }
    guard let isBlocked else { return .waiting }
    // Do not retain response bodies, paths, or model-provided instructions in
    // diagnostics. Independent local evidence is required by the coordinator.
    return .completed(blocked: isBlocked, summary: isBlocked
      ? "Ticket marked blocked. Inspect the local evidence."
      : "Ticket acknowledged. Verify the local evidence.")
  }
}

extension LiveConversationScene {
  /// Read-only evidence for the predefined delivery check. Never use this
  /// to choose a destination, resume an assignment or authorize a write.
  struct CheckObservation: Equatable, Sendable {
    let matchedReply: Bool
    let thread: String?
    let detail: String
  }

  // Keep all spaces, punctuation and invisible characters. Some clients
  // expose a single final paragraph separator on an otherwise exact turn.
  private func checkText(_ i: Int) -> String {
    let value = nodes[i].text
    return value.last == "\n" || value.last == "\r\n" ? String(value.dropLast()) : value
  }

  private var checkLines: [Int] {
    nodes.indices.filter { i in
      let n = nodes[i], path = paths[i]
      guard n.role == "AXStaticText", n.visible, !path.excludeText, inConversation(i),
            path.webRoot == webRoots.first, !n.text.isEmpty else { return false }
      return !ancestors(i).contains { p in
        let parent = nodes[p]
        return !parent.visible || isComposerGroup(parent) ||
          ["AXSearchField", "AXMenu", "AXTextArea", "AXTextField"].contains(parent.role) ||
          ["AXLandmarkSearch", "AXLandmarkComplementary"].contains(parent.subrole) ||
          (parent.role == "AXGroup" &&
           ["preview", "notes", "search", "terminal", "inspector", "attachments"].contains(parent.key))
      }
    }
  }

  /// A lookup key for an existing local receipt only. The key alone is
  /// neither proof of delivery nor authority to send or repeat a check.
  func visibleCheckTicket(marker: String) -> String? {
    return checkTicket(in: checkLines, marker: marker)
  }

  private func checkTicket(in lines: @autoclosure () -> [Int], marker: String) -> String? {
    guard webRoots.count <= 1, blocker == nil else { return nil }
    let checks = lines().compactMap { i -> String? in
      let body = checkText(i)
      guard paths[i].speaker?.assistant != true, let id = LiveDeliveryCheck.ticket(in: body),
            body.utf8.elementsEqual(LiveDeliveryCheck.prompt(ticket: id, marker: marker).utf8) else { return nil }
      return id
    }
    return checks.count == 1 ? checks.first : nil
  }

  func checkObservation(project name: String, ticket: String, marker: String) -> CheckObservation {
    let wanted = Node.normal(name)
    let prompt = LiveDeliveryCheck.prompt(ticket: ticket, marker: marker)
    let done = marker + " " + ticket + " DONE"
    let lines = checkLines
    let questions = lines.filter { checkText($0).utf8.elementsEqual(prompt.utf8) }
    let replies = lines.filter { checkText($0).utf8.elementsEqual(done.utf8) }
    let mentions = lines.filter { nodes[$0].text.contains(ticket) }
    let fields = nodes.indices.filter(needsDraftCheck)
    let empty = fields.count == 1 && fields.allSatisfy { i in
      let n = nodes[i]
      return n.role == "AXTextArea" && paths[i].webRoot == webRoots.first &&
        (n.value == "" || (n.richChat && n.presentationMarker && n.markerCount == .matched &&
         n.markerCaret == .start && n.value == n.emptyLineMarker && n.emptyLineMarker.map(Self.presentationOnly) == true))
    }
    let idle = !isBusy && blocker == nil && !hasAttachment && !sendControls.contains(where: trustedControl)
    let root = try? project(name)
    let selected = selectedRows
    let scope = sameProject(name) && (!selected.isEmpty || currentProjects == [wanted])
    let current = scope ? activeThread(in: name) : nil
    let rows = sidebar.filter { i in
      guard let root, i != root, trustedControl(i), nodes[i].expanded == nil,
            nodes[i].key != wanted, Self.navigable(nodes[i]) else { return false }
      return belongs(i, to: root)
    }
    let outside = nodes.indices.filter { i in
      let n = nodes[i]
      return n.visible && !inNav(i) && !paths[i].message && !paths[i].excludeText &&
        !Self.isMessage(n) && !n.key.isEmpty
    }
    let titles = Set(rows.map { nodes[$0].key })
    let labels = outside.filter { nodes[$0].key == wanted }
    let echoes = outside.filter { titles.contains(nodes[$0].key) }
    let headerMatches = echoes.filter { paths[$0].toolbar || nodes[$0].role == "AXHeading" || nodes[$0].role == "AXWindow" }
    // If selection is missing, only an explicitly identified current
    // thread and a globally unique row in the exact project can replace
    // it. A project label, unqualified heading or disclosure never can.
    let scopedTitle: String? = {
      guard selected.isEmpty, let root, paths[root].webRoot == webRoots.first,
            currentProjects.isEmpty || currentProjects == [wanted],
            richProjectPicker(name) != .conflict, currentThreads.count == 1,
            let key = currentThreads.first,
            let row = try? threadAction(project: name, title: key), rows.contains(row),
            sidebar.filter({ nodes[$0].key == key && nodes[$0].action }).count == 1,
            nodes[row].name.count <= 180, !nodes[row].name.contains(where: { $0.isNewline })
      else { return nil }
      return nodes[row].name
    }()

    // A partial mention may help describe the layout but never counts
    // as either of the two exact matches required for confirmation.
    let q = questions.first ?? mentions.first
    let a = replies.first ?? mentions.last(where: { $0 != q })
    let qPath = q.map(ancestors) ?? [], aPath = a.map(ancestors) ?? []
    let shared = qPath.first(where: aPath.contains)
    func branch(_ path: [Int]) -> Int? {
      guard let shared, let depth = path.firstIndex(of: shared), depth > 0 else { return nil }
      return path[depth - 1]
    }
    let left = branch(qPath), right = branch(aPath)
    func within(_ index: Int, _ parent: Int?) -> Bool {
      guard let parent else { return false }
      return ancestors(index).contains(parent)
    }
    func nearby(_ parent: Int?) -> Set<String> {
      var set = Set<String>()
      for i in nodes.indices where nodes[i].visible && nodes[i].role == "AXButton" && within(i, parent) {
        switch nodes[i].key {
        case "edit message": set.insert("edit-message")
        case "copy response", "regenerate response": set.insert("response")
        case "copy message": set.insert("copy-message")
        case "copy", "edit", "retry", "regenerate": set.insert(nodes[i].key)
        default: set.insert("other")
        }
      }
      return set
    }
    let leftButtons = nearby(left), rightButtons = nearby(right)
    func author(_ i: Int?) -> String {
      guard let i, let speaker = paths[i].speaker else { return "unknown" }
      return speaker.assistant ? "assistant" : "user"
    }
    let speakers = author(q) == "user" && author(a) == "assistant"
    let separateActions = author(q) == "unknown" && author(a) == "unknown" &&
      leftButtons.contains("edit-message") && !leftButtons.contains("response") &&
      rightButtons.contains("response") && !rightButtons.contains("edit-message")
    let pane = shared.map { group in
      let n = nodes[group]
      guard let field = fields.first, ["AXGroup", "AXSection", "AXList", "AXScrollArea"].contains(n.role),
            !Self.isMessage(n), !paths[group].message, inConversation(group) else { return false }
      let transcript = [group] + ancestors(group), editor = ancestors(field)
      guard let common = transcript.first(where: editor.contains),
            ["AXGroup", "AXPane", "AXSection"].contains(nodes[common].role) else { return false }
      return [transcript, editor].allSatisfy { path in
        !path.prefix(while: { $0 != common }).contains { i in
          let node = nodes[i]
          return ["AXPane", "AXSplitGroup"].contains(node.role) || node.subrole.hasPrefix("AXLandmark")
        }
      }
    } ?? false
    let ordered = if let q, let a, let left, let right, let shared {
      q < a && left != right && lines.filter { within($0, shared) } == [q, a] &&
        !nodes.indices.contains { i in
          nodes[i].visible && Self.isMessage(nodes[i]) && inConversation(i) &&
            !qPath.contains(i) && !aPath.contains(i)
        }
    } else { false }
    let confirmed = idle && empty && (scope || scopedTitle != nil) && pane && ordered &&
      (current != nil || !rows.contains { nodes[$0].selected }) &&
      (speakers || separateActions) && questions.count == 1 && replies.count == 1 && mentions.count == 2 &&
      checkTicket(in: lines, marker: marker) == ticket
    func role(_ i: Int?) -> String {
      guard let i else { return "none" }
      return Self.commonRoles[nodes[i].role] ?? Self.receiptRoles[nodes[i].role] ?? "other"
    }
    func shape(_ i: Int?, _ parent: Int?, _ path: [Int], _ buttons: Set<String>) -> String {
      let d = shared.flatMap(path.firstIndex) ?? 0
      return "\(author(i))/\(role(parent))/\(d) [\(buttons.sorted().joined(separator: ","))]"
    }
    func landmark(_ i: Int) -> String {
      let path = ancestors(i)
      let position = paths[i].toolbar ? "toolbar" : qPath.contains(i) ? "ancestor" :
        within(i, shared) ? "inside" : "outside"
      let state = nodes[i].expanded.map { $0 ? "+" : "-" } ?? ""
      return "\(role(i))\(state)/\(position)/\(path.count)"
    }
    let overlap = Set(sidebar.filter { nodes[$0].action }.map { nodes[$0].key })
    let unscoped = outside.filter { overlap.contains(nodes[$0].key) && !titles.contains(nodes[$0].key) }
    let named = outside.filter { nodes[$0].role != "AXStaticText" && nodes[$0].text.contains(ticket) }
    let detail = [
      "Check prompt \(questions.count), reply \(replies.count), mentions \(mentions.count), text \(lines.count), labels \(named.count).",
      "Turns \(shape(q, left, qPath, leftButtons)) → \(shape(a, right, aPath, rightButtons)), shared \(role(shared)), pane \(pane), ordered \(ordered).",
      "Project \(role(root)), confirmed \(scope), marks [\(labels.prefix(4).map(landmark).joined(separator: ","))], selected \(selected.count).",
      "Rows \(rows.count), title matches \(echoes.count) [\(echoes.prefix(4).map(landmark).joined(separator: ","))], headers \(headerMatches.count), explicit \(currentThreads.count), unscoped \(unscoped.count).",
      "Editors \(fields.count), empty \(empty), idle \(idle)."
    ].joined(separator: " ")
    return CheckObservation(matchedReply: confirmed, thread: confirmed ? current ?? scopedTitle : nil, detail: detail)
  }
}
