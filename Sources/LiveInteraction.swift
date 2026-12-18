import AppKit

/// The only draft a reviewed check may pick up after an interrupted
/// pre-submit validation. Never derive arbitrary commands from an editor.
enum LiveDeliveryCheck {
  private static let prefix = "Sidekick delivery check, ticket "

  static func prompt(ticket: String, marker: String) -> String {
    "\(prefix)\(ticket). Do not use tools or change any files. Reply on a separate final line with \(marker) \(ticket) DONE"
  }

  static func ticket(in text: String) -> String? {
    guard text.utf8.count <= 320, text.hasPrefix(prefix) else { return nil }
    let id = String(text.dropFirst(prefix.count).prefix(36))
    guard UUID(uuidString: id)?.uuidString == id else { return nil }
    let words = text.split(separator: " ")
    guard words.count >= 3 else { return nil }
    let marker = String(words[words.count-3])
    guard LiveInteraction.validMarker(marker),
          text.utf8.elementsEqual(prompt(ticket: id, marker: marker).utf8) else { return nil }
    return id
  }

  /// In 0.2.32 the durable checkpoint preceded examination of the Send
  /// control. This exact error came exclusively from the guard before
  /// AXUIElementPerformAction. An attempted press, timeout or any other
  /// uncertain result can never qualify for this path.
  static func neverPressed(_ receipt: String, ticket: String) -> Bool {
    guard UUID(uuidString: ticket)?.uuidString == ticket else { return false }
    return ["Delivery uncertain", "Send not invoked"].contains {
      receipt.utf8.elementsEqual("\($0) · \(ticket)\n\(LiveInteractionFailure.controlNoPress.rawValue)".utf8)
    }
  }

  /// A receipt is only a reason to inspect the existing conversation. It
  /// cannot grant a write or change an uncertain submission into a retry.
  static func recordedAttempt(_ receipt: String, ticket: String) -> Bool {
    guard UUID(uuidString: ticket)?.uuidString == ticket,
          !neverPressed(receipt, ticket: ticket) else { return false }
    return receipt == "Attempted · \(ticket) · never repeat automatically" ||
      receipt.hasPrefix("Delivery uncertain · \(ticket)\n") ||
      (receipt.hasPrefix("Verified one new conversation,") || receipt.hasPrefix("Reply verified,")) &&
      receipt.split(separator: "\n").dropFirst().first == Substring(ticket)
  }
}

/// All descriptions are constants. Do not interpolate chat names, drafts,
/// screen text, project paths or provider output into reports.
enum LiveInteractionFailure: String, LocalizedError, Equatable {
  case invalid = "The approved destination or ticket is invalid."
  case unauthorized = "The request was stopped or its approval expired."
  case unavailable = "The approved app is unavailable."
  case permission = "Accessibility access is required."
  case activation = "The approved app did not become frontmost."
  case foreground = "The approved app lost foreground control."
  case mainWindow = "The approved app has no available main window."
  case windowFocus = "The approved main window did not take keyboard focus."
  case windowChanged = "The approved conversation window changed."
  case controlIdentity = "The target control disappeared or changed its role."
  case controlDisabled = "The target control is disabled."
  case editorDisabled = "The message field did not confirm it was editable."
  case controlParent = "The target control left its verified pane."
  case controlWindow = "The target control no longer belongs to the approved window."
  case controlNoPress = "Accessibility could not verify a Press action for the target control."
  case controlLabel = "The target control’s label changed or became unreadable."
  case controlFrame = "Accessibility could not read the target control’s position and size."
  case controlSize = "The target control is too small to verify."
  case windowBounds = "Accessibility could not read the approved window’s bounds."
  case controlOffscreen = "The target control is outside the approved window. Scroll it into view."
  case navigationPress = "The app did not confirm the navigation press. Check the current view before trying again."
  case editorFocus = "The approved message field did not take keyboard focus."
  case editorChanged = "The message field changed before typing."
  case lostFocus = "The editor, message or Send control changed before submission."
  case tooLarge = "The accessibility tree exceeded its inspection budget."
  case interrupted = "The conversation service is interrupted or rate limited."
  case dialog = "A dialog is blocking the approved window."
  case approval = "The app is waiting for a human decision."
  case ambiguous = "More than one destination or action matched."
  case project = "Cannot verify the exact project in the sidebar."
  case thread = "Cannot verify the dedicated conversation."
  case newConversation = "Cannot verify a new conversation in that project."
  case draft = "An existing draft or attachment must be preserved."
  case composer = "Cannot verify a single writable message field."
  case sendButton = "Cannot identify an enabled Send button."
  case busy = "The conversation is still active."
  case ticket = "The previous ticket is absent or no longer current."
  case duplicate = "A send for this ticket may already have occurred."
  case delivery = "Submission is uncertain. Reconcile this ticket before proceeding."
  case insertion = "Could not verify the exact inserted text. The draft was preserved."
  case action = "The target did not accept the requested accessibility action."

  var errorDescription: String? { rawValue }
}

/// Application activation, workspace foreground state and AX focus can be
/// published on different run-loop turns after a permission sheet closes.
/// Require agreement on the original window across two separate samples.
struct LiveWindowHandoff {
  let expected: LiveControlRef
  private(set) var failure = LiveInteractionFailure.activation
  private var matched = false
  private var entered = false

  init(expected: LiveControlRef) { self.expected = expected }

  mutating func ready(active: Bool, frontmost: Bool, window: LiveControlRef?) throws -> Bool {
    guard active && frontmost else {
      if entered { throw LiveInteractionFailure.foreground }
      return false
    }
    entered = true
    failure = .windowFocus
    guard window == expected else {
      if matched { throw LiveInteractionFailure.windowChanged }
      return false
    }
    if matched { return true }
    matched = true
    return false
  }
}

@MainActor protocol LiveConversationPort: AnyObject {
  func requestTree(_ bundleID: String) throws
  func activate(_ bundleID: String) async throws
  func read(_ bundleID: String, foreground: Bool) async throws -> LiveConversationScene
  func approach(_ index: Int, in scene: LiveConversationScene, for action: LiveInteraction.Action,
                authorized: () -> Bool) async throws -> CGPoint?
  func confirmPoint(_ point: CGPoint, at index: Int, in scene: LiveConversationScene) throws
  func press(_ index: Int, in scene: LiveConversationScene) throws
  func focus(_ index: Int, in scene: LiveConversationScene) throws
  func type(_ text: String, at index: Int, in scene: LiveConversationScene,
            authorized: @escaping () -> Bool) async throws
  func clearProbe(field: Int, in scene: LiveConversationScene, exact: String) throws
  func submit(_ button: Int, field: Int, in scene: LiveConversationScene, exact: String, authorized: () -> Bool) throws
}

// An in-memory conversation has no screen or pointer. Only the macOS
// port supplies real geometry. A reported point always requires a recheck.
extension LiveConversationPort {
  func approach(_ index: Int, in scene: LiveConversationScene, for action: LiveInteraction.Action,
                authorized: () -> Bool) async throws -> CGPoint? { nil }
  func confirmPoint(_ point: CGPoint, at index: Int, in scene: LiveConversationScene) throws {
    throw LiveInteractionFailure.controlIdentity
  }
}

/// Foreground receipt polling can resume without activation after the
/// application's temporary AX tree was released. A previous process or
/// a prior grant cannot stand in for the current one.
@MainActor struct LiveConversationTree {
  private static var revision: UInt64 = 0
  private var requested: (app: LiveControlRef, revision: UInt64)?

  static func released() { revision &+= 1 }
  mutating func remember(_ app: LiveControlRef) { requested = (app, Self.revision) }
  func needsRequest(_ app: LiveControlRef) -> Bool {
    requested?.app != app || requested?.revision != Self.revision
  }
}

/// One foreground desktop conversation at a time. This driver never authorizes
/// operations itself. The objective owns the allowlist, time, and durable receipt.
@MainActor final class LiveInteraction {
  enum Action: String {
    case project = "Opening project", newChat = "Opening new chat", thread = "Opening chat"
    case field = "Focusing message", typing = "Typing…", sending = "Sending message"
    case checking = "Checking delivery", waiting = "Waiting for reply"
  }
  var onAction: ((Action) -> Void)?
  var onPing: ((CGPoint) -> Void)?
  struct Target: Codable, Equatable, Sendable {
    let bundleID: String
    let project: String
    let ticket: String
    let previousTicket: String?
    let thread: String?
    let marker: String

    init(bundleID: String, project: String, ticket: String,
         previousTicket: String? = nil, thread: String? = nil, marker: String = "SM") {
      self.bundleID = bundleID
      self.project = project
      self.ticket = ticket
      self.previousTicket = previousTicket
      self.thread = thread
      self.marker = marker
    }
  }

  enum Observation: Equatable, Sendable {
    case waiting
    case working
    case completed(blocked: Bool, summary: String)
    case blocked(String)
    case unavailable(String)
  }

  private typealias Scene = LiveConversationScene
  private typealias Failure = LiveInteractionFailure
  private let port: LiveConversationPort
  /// Counts and fixed text only. A sidebar match never proves a writable chat.
  private(set) var directNewChatCount = 0
  private(set) var navigationIssue: String?
  private(set) var checkDetail: String?
  private(set) var preparedChatMatches = false
  private(set) var pendingTest: String?
  private(set) var visibleTest: String?
  private var changing = false
  private var submitted: Set<String> = []
  private var submittedWindow: (ticket: String, window: LiveControlRef, pid: pid_t)?
  private var confirmation: (ticket: String, window: LiveControlRef, revision: Int, result: Observation)?

  init(port: LiveConversationPort) { self.port = port }

  private static func valid(_ name: String, max: Int = 180) -> Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf16.count <= max &&
      !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) ||
        CharacterSet.newlines.contains($0) }
  }

  private static func validTicket(_ ticket: String) -> Bool {
    (6...96).contains(ticket.utf8.count) && ticket.utf8.allSatisfy {
      ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) ||
        [45, 46, 95].contains($0)
    }
  }

  fileprivate nonisolated static func validMarker(_ marker: String) -> Bool {
    (1...24).contains(marker.utf8.count) && marker.utf8.allSatisfy {
      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 95].contains($0)
    }
  }

  private func permitted(_ authorized: () -> Bool) throws {
    guard !Task.isCancelled, authorized() else { throw Failure.unauthorized }
  }

  /// Does not activate the app, type, switch conversations or change system access.
  /// Without explicit opt-in, never request a temporary Chromium tree.
  /// Empty result means all requested project destinations resolved uniquely.
  func preflight(bundleID: String, projects: [String],
                 inspectProject: String? = nil, checkMarker: String? = nil,
                 allowAccessibility: (() -> Bool)? = nil) async -> [String: String] {
    var problems = [String: String]()
    directNewChatCount = 0
    pendingTest = nil
    visibleTest = nil
    preparedChatMatches = false
    checkDetail = nil
    navigationIssue = nil
    do {
      if let allowAccessibility {
        try permitted(allowAccessibility)
        try port.requestTree(bundleID)
        try permitted(allowAccessibility)
      }
      let scene = try await port.read(bundleID, foreground: false)
      if let allowAccessibility { try permitted(allowAccessibility) }
      if let issue = scene.blocker { throw issue }
      navigationIssue = scene.navigationIssue
      if let project = inspectProject, projects.contains(project), !scene.isBusy {
        checkDetail = scene.editorReadiness(project: project)
        preparedChatMatches = navigationIssue == nil && scene.fresh && scene.unassigned(in: project)
        pendingTest = scene.pendingCheckTicket(project: project)
        if let checkMarker, Self.validMarker(checkMarker) {
          visibleTest = scene.visibleCheckTicket(marker: checkMarker)
        }
      }
      for project in projects {
        do {
          do {
            _ = try scene.newAction(project: project)
            directNewChatCount += 1
          } catch Failure.newConversation {
            let control = try scene.projectAction(project)
            if scene.nodes[control].expanded == true { throw Failure.newConversation }
          }
        } catch { problems[project] = error.localizedDescription }
      }
    } catch {
      for project in projects { problems[project] = error.localizedDescription }
    }
    return problems
  }

  /// From Check only. Observe the same main window twice. This never
  /// activates, navigates, types, clicks or changes a workflow checkpoint.
  func recheck(_ target: Target, authorized: () -> Bool) async throws -> LiveConversationScene.CheckObservation {
    guard !changing, visibleTest == target.ticket, Self.validMarker(target.marker),
          UUID(uuidString: target.ticket)?.uuidString == target.ticket,
          target.thread == nil, target.previousTicket == nil else { throw Failure.invalid }
    func sample() async throws -> Scene {
      try permitted(authorized)
      let scene = try await port.read(target.bundleID, foreground: false)
      try permitted(authorized)
      guard !changing, scene.blocker == nil, !scene.isBusy,
            scene.visibleCheckTicket(marker: target.marker) == target.ticket else { throw Failure.ticket }
      return scene
    }
    let first = try await sample()
    let result = first.checkObservation(project: target.project, ticket: target.ticket, marker: target.marker)
    guard result.matchedReply else { return result }
    try await Task.sleep(for: .milliseconds(350))
    let second = try await sample()
    guard first.window == second.window, first.pid == second.pid, first.responseRevision == second.responseRevision,
          second.checkObservation(project: target.project, ticket: target.ticket, marker: target.marker) == result
    else { throw Failure.windowChanged }
    return result
  }

  private func read(_ bundleID: String, pinned: Scene? = nil,
                    authorized: () -> Bool) async throws -> Scene {
    try permitted(authorized)
    let scene = try await port.read(bundleID, foreground: true)
    try permitted(authorized)
    if let pinned, scene.pid != pinned.pid || scene.window != pinned.window { throw Failure.windowChanged }
    if let issue = scene.blocker { throw issue }
    return scene
  }

  /// Only observation is retried during a view transition, never the press.
  private func wait(_ bundleID: String, after prior: Scene, authorized: () -> Bool,
                    until match: (Scene) throws -> Bool, or failure: Failure) async throws -> Scene {
    let limit = ContinuousClock.now + .seconds(5)
    for delay in [0, 35, 65, 125, 225, 400, 650, 900, 1200] {
      if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
      let scene = try await read(bundleID, pinned: prior, authorized: authorized)
      if try match(scene) { return scene }
      if ContinuousClock.now >= limit { break }
    }
    throw failure
  }

  /// Navigation alone never authorizes composition or dispatch.
  func navigate(bundleID: String, project: String, thread: String? = nil,
                newConversation: Bool = false, authorized: @escaping () -> Bool) async throws {
    guard !changing else { throw Failure.busy }
    changing = true
    defer { changing = false }
    _ = try await open(bundleID, project, thread, newConversation, authorized)
  }

  private func press(_ index: Int, in scene: Scene, bundle: String, action: Action,
                     authorized: () -> Bool, resolve: (Scene) throws -> Int) async throws {
    try permitted(authorized)
    onAction?(action)
    let point = try await port.approach(index, in: scene, for: action, authorized: authorized)
    var current = scene, control = index
    if let point {
      current = try await read(bundle, pinned: scene, authorized: authorized)
      try current.requireSafeNavigation()
      control = try resolve(current)
      guard current.nodes[control].ref == scene.nodes[index].ref else { throw Failure.controlIdentity }
      try port.confirmPoint(point, at: control, in: current)
    }
    try permitted(authorized)
    try port.press(control, in: current)
    if let point { onPing?(point) }
  }

  private func open(_ bundle: String, _ project: String, _ thread: String?, _ new: Bool,
                    _ authorized: () -> Bool, useBlank: Bool = false) async throws -> Scene {
    navigationIssue = nil
    checkDetail = nil
    guard Self.valid(bundle), (Self.valid(project) || ((new || thread != nil) && project.isEmpty)),
          thread.map({ Self.valid($0) && !new }) ?? true else { throw Failure.invalid }
    try permitted(authorized)
    try await port.activate(bundle)
    try permitted(authorized)
    try port.requestTree(bundle)
    var scene = try await read(bundle, authorized: authorized)
    // The first snapshot after enabling accessibility can still be loading.
    // Re-read the same window before giving up on unreadable fields. Never
    // keep polling through an active chat, a real draft or an attachment.
    for delay in [75, 180, 350] where scene.hasUnreadableEditor && !scene.isBusy {
      try await Task.sleep(for: .milliseconds(delay))
      scene = try await read(bundle, pinned: scene, authorized: authorized)
    }
    navigationIssue = scene.navigationIssue
    if useBlank { checkDetail = scene.editorReadiness(project: project) }
    try scene.requireSafeNavigation()
    let explicit = !project.isEmpty
    let project = try explicit ? project : scene.currentProject()
    do {
      _ = try scene.project(project)
      if let thread, scene.sameProject(project),
         scene.activeThread(in: project)?.lowercased() == thread.lowercased() { return scene }
      if thread == nil && !new && scene.sameProject(project) { return scene }
      let needsProject: Bool
      if new { needsProject = (try? scene.newAction(project: project)) == nil }
      else if let thread { needsProject = (try? scene.threadAction(project: project, title: thread)) == nil }
      else { needsProject = true }
      if needsProject {
        guard explicit else { throw new ? Failure.newConversation : Failure.thread }
        let index = try scene.projectAction(project)
        guard scene.nodes[index].expanded != true else { throw Failure.project }
        try permitted(authorized)
        try await press(index, in: scene, bundle: bundle, action: .project, authorized: authorized) {
          let button = try $0.projectAction(project)
          guard $0.nodes[button].expanded != true else { throw Failure.project }
          return button
        }
        scene = try await wait(bundle, after: scene, authorized: authorized, until: { changed in
          if new { return (try? changed.newAction(project: project)) != nil }
          if let thread { return (try? changed.threadAction(project: project, title: thread)) != nil }
          return changed.sameProject(project)
        }, or: .project)
        navigationIssue = scene.navigationIssue
        try scene.requireSafeNavigation()
      }
    }
    if new {
      let index = try scene.newAction(project: project)
      // For a reviewed delivery test the user may already have prepared the
      // destination. Use only a positively identified, untitled, empty chat.
      // All focus, exact-text, project and send checks still run in compose.
      if useBlank, explicit, scene.unassigned(in: project), scene.fresh,
         let field = try? scene.requireEmpty(), scene.focused == scene.nodes[field].ref {
        return scene
      }
      try permitted(authorized)
      try await press(index, in: scene, bundle: bundle, action: .newChat, authorized: authorized) {
        try $0.newAction(project: project)
      }
      return try await wait(bundle, after: scene, authorized: authorized, until: { changed in
        let ready = changed.fresh && changed.unassigned(in: project)
        if useBlank && !ready { checkDetail = changed.editorReadiness(project: project) }
        return ready
      }, or: .newConversation)
    }
    if let thread {
      let index = try scene.threadAction(project: project, title: thread)
      try permitted(authorized)
      try await press(index, in: scene, bundle: bundle, action: .thread, authorized: authorized) {
        try $0.threadAction(project: project, title: thread)
      }
      return try await wait(bundle, after: scene, authorized: authorized,
        until: { $0.sameProject(project) && $0.activeThread(in: project)?.lowercased() == thread.lowercased() }, or: .thread)
    }
    return scene
  }

  private func verify(_ scene: Scene, _ target: Target, composed: Bool = false,
                      draft: Scene.FreshDraft? = nil) throws -> Int {
    guard !scene.isBusy else { throw Failure.busy }
    guard scene.sameProject(target.project) else { throw Failure.project }
    try scene.requireNoAttachments()
    guard !scene.hasTicket(target.ticket) else { throw Failure.duplicate }
    if let previous = target.previousTicket {
      guard target.thread == nil || scene.activeThread(in: target.project) == target.thread else { throw Failure.thread }
      // A new turn can arrive while composing. Check the last completed ticket
      // again even with our own verified draft in the composer.
      guard case .completed = scene.result(ticket: previous, marker: target.marker,
          reviewingDraft: composed) else { throw Failure.ticket }
    } else {
      guard target.thread == nil, scene.unassigned(in: target.project), !scene.hasMessages,
            composed || scene.fresh else { throw Failure.newConversation }
    }
    return try composed ? scene.composer(draft: draft) : scene.requireEmpty()
  }

  /// Explicit user test only. There is no submit operation on this path.
  /// Leave the draft untouched if identity or exact contents change.
  func probe(bundleID: String, project: String, authorized: @escaping () -> Bool) async throws {
    guard !changing else { throw Failure.busy }
    guard Self.valid(project) else { throw Failure.invalid }
    changing = true
    defer { changing = false }
    let ticket = UUID().uuidString
    let sample = "Sidekick input check " + ticket
    let target = Target(bundleID: bundleID, project: project, ticket: ticket)
    let (review, pin) = try await compose(sample, target: target, requireSend: false, authorized: authorized)
    let send = Result { try review.sendButton(draft: pin) }
    let field = try verify(review, target, composed: true, draft: pin)
    try permitted(authorized)
    try port.clearProbe(field: field, in: review, exact: sample)
    _ = try await wait(bundleID, after: review, authorized: authorized, until: { scene in
      guard scene.focused == review.nodes[field].ref, scene.projectActive(project),
            let cleared = try? scene.requireEmpty() else { return false }
      return scene.nodes[cleared].ref == review.nodes[field].ref
    }, or: .insertion)
    _ = try send.get()
  }

  private func compose(_ prompt: String, target: Target, requireSend: Bool = true, useBlank: Bool = false,
                       authorized: @escaping () -> Bool) async throws -> (Scene, Scene.FreshDraft?) {
    let initial = try await open(target.bundleID, target.project, target.thread, target.previousTicket == nil,
                                 authorized, useBlank: useBlank)
    let field = try verify(initial, target)
    let editor = initial.nodes[field].ref
    try permitted(authorized)
    if initial.focused != editor {
      onAction?(.field)
      if let point = try await port.approach(field, in: initial, for: .field, authorized: authorized) {
        let current = try await read(target.bundleID, pinned: initial, authorized: authorized)
        let index = try verify(current, target)
        guard current.nodes[index].ref == editor else { throw Failure.editorChanged }
        try port.confirmPoint(point, at: index, in: current)
        try permitted(authorized)
        try port.focus(index, in: current)
        onPing?(point)
      } else {
        try permitted(authorized)
        try port.focus(field, in: initial)
      }
    }
    let ready = try await wait(target.bundleID, after: initial, authorized: authorized,
      until: { $0.focused == editor }, or: .editorFocus)
    let active = try verify(ready, target)
    if useBlank { checkDetail = ready.editorReadiness(project: target.project) }
    guard ready.nodes[active].ref == editor else { throw Failure.editorChanged }
    // Stable labels alone cannot establish ownership across a redraw.
    // Keep the original project row, pane and editor through both reads.
    let pin = try target.previousTicket == nil ? ready.pinFreshDraft(project: target.project, text: prompt) : nil
    try permitted(authorized)
    onAction?(.typing)
    try await port.type(prompt, at: active, in: ready, authorized: authorized)
    let review = try await wait(target.bundleID, after: ready, authorized: authorized, until: { scene in
      try scene.requireNoAttachments()
      if useBlank {
        let exact = scene.nodes.contains { $0.ref == editor && $0.value?.utf16.elementsEqual(prompt.utf16) == true }
        checkDetail = (exact ? "Exact test draft. " : "Unverified draft. ") + scene.editorReadiness(project: target.project)
      }
      guard scene.focused == editor, let i = try? scene.composer(draft: pin), scene.nodes[i].ref == editor,
            scene.nodes[i].value?.utf16.elementsEqual(prompt.utf16) == true else { return false }
      return !requireSend || (try? scene.sendButton(draft: pin)) != nil
    }, or: .insertion)
    return (review, pin)
  }

  /// The caller's beforeSend closure must synchronously persist an uncertain-send
  /// checkpoint or throw. There is no automatic retry after that boundary.
  func dispatch(_ prompt: String, to target: Target, useBlank: Bool = false,
                reviewedUnsentReceipt: String? = nil, authorized: @escaping () -> Bool,
                beforeSend: @escaping () throws -> Void) async throws {
    guard !changing else { throw Failure.busy }
    guard Self.valid(target.project), Self.valid(target.bundleID), Self.validTicket(target.ticket), Self.validMarker(target.marker),
          target.previousTicket.map({ Self.validTicket($0) && $0 != target.ticket }) ?? true,
          target.thread == nil || target.previousTicket != nil,
          Self.valid(prompt, max: 6000), Scene.includesTicket(prompt, target.ticket)
      else { throw Failure.invalid }
    guard !submitted.contains(target.ticket) else { throw Failure.duplicate }
    changing = true
    defer { changing = false }
    let review: Scene
    let pin: Scene.FreshDraft?
    if let receipt = reviewedUnsentReceipt {
      guard !useBlank, target.previousTicket == nil, target.thread == nil,
            pendingTest == target.ticket,
            LiveDeliveryCheck.neverPressed(receipt, ticket: target.ticket),
            prompt == LiveDeliveryCheck.prompt(ticket: target.ticket, marker: target.marker)
      else { throw Failure.duplicate }
      // Do not navigate, focus a different field, clear a draft, or retype.
      pendingTest = nil
      try permitted(authorized)
      try await port.activate(target.bundleID)
      try permitted(authorized)
      try port.requestTree(target.bundleID)
      review = try await read(target.bundleID, authorized: authorized)
      checkDetail = review.editorReadiness(project: target.project)
      pin = try review.reviewTestDraft(project: target.project, text: prompt)
    } else {
      (review, pin) = try await compose(prompt, target: target, useBlank: useBlank, authorized: authorized)
    }
    let verified = try verify(review, target, composed: true, draft: pin)
    let send = try review.sendButton(draft: pin)
    try permitted(authorized)
    onAction?(.sending)
    let point = try await port.approach(send, in: review, for: .sending, authorized: authorized)
    try permitted(authorized)
    try beforeSend()
    submitted.insert(target.ticket)
    submittedWindow = (target.ticket, review.window, review.pid)
    confirmation = nil
    try permitted(authorized)
    let final = try await read(target.bundleID, pinned: review, authorized: authorized)
    let finalField = try verify(final, target, composed: true, draft: pin)
    let finalButton = try final.sendButton(draft: pin)
    guard final.nodes[finalField].ref == review.nodes[verified].ref,
          final.focused == review.nodes[verified].ref,
          final.nodes[finalButton].ref == review.nodes[send].ref,
          final.nodes[finalField].value?.utf16.elementsEqual(prompt.utf16) == true else { throw Failure.lostFocus }
    if let point { try port.confirmPoint(point, at: finalButton, in: final) }
    try permitted(authorized)
    try port.submit(finalButton, field: finalField, in: final, exact: prompt, authorized: authorized)
    if let point { onPing?(point) }
    onAction?(.waiting)
  }

  private func observed(_ target: Target) async throws -> Scene {
    guard Self.validTicket(target.ticket), Self.validMarker(target.marker) else { throw Failure.invalid }
    let scene = try await port.read(target.bundleID, foreground: true)
    if let pin = submittedWindow, pin.ticket == target.ticket,
      pin.pid != scene.pid || pin.window != scene.window { throw Failure.windowChanged }
    guard scene.sameProject(target.project) else { throw Failure.project }
    if let thread = target.thread, scene.activeThread(in: target.project) != thread { throw Failure.thread }
    return scene
  }

  func currentThread(_ target: Target) async -> String? {
    guard !changing, let scene = try? await observed(target), scene.hasTicket(target.ticket) else { return nil }
    return scene.activeThread(in: target.project)
  }

  /// Repeated idle polls must agree on window and ticket completion. This is
  /// additional evidence, never a substitute for a verified local artifact.
  func observe(_ target: Target) async -> Observation {
    guard !changing else { return .waiting }
    do {
      let scene = try await observed(target)
      let result = scene.result(ticket: target.ticket, marker: target.marker)
      guard case .completed = result else {
        confirmation = nil
        return result
      }
      let revision = scene.responseRevision
      if let prior = confirmation, prior.ticket == target.ticket, prior.window == scene.window,
         prior.revision == revision, prior.result == result { return result }
      confirmation = (target.ticket, scene.window, revision, result)
      return .waiting
    } catch {
      confirmation = nil
      return .unavailable(error.localizedDescription)
    }
  }

  static func check() {
    precondition(validTicket("sm-20261217.abc123") && !validTicket("SM ticket"))
    precondition(!valid("prompt\nsubmit") && !valid("", max: 12))
    precondition(Scene.includesTicket("ticket a-123456,", "a-123456"))
    precondition(!Scene.includesTicket("ticket a-1234567", "a-123456"))
    print("Scoped conversation ticket and content checks passed")
  }
}
