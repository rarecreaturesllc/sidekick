import AppKit
import Carbon.HIToolbox
import FreefallClient
import FreefallCore

/// An accepted workspace request or posted event is not proof of the visible result.
/// Only unsupported can fall through to a different executor.
struct LiveNativeResult: Sendable {
  enum Status: String, Sendable {
    case verified, dispatched, unsupported, uncertain, denied
  }
  let status: Status
  let message: String
  let bundleID: String?
  let contextMS: Double
  let dispatchMS: Double
  let verifyMS: Double
}

/// Executes one validated, user-authorized Live action. Never parses text, launches
/// a shell, reads a screen image, or replays a write that might have landed.
@MainActor final class LiveNative {
  typealias Permission = @MainActor (String?) -> Bool
  typealias Status = LiveNativeResult.Status

  private var activationObserver: NSObjectProtocol?
  private(set) var previous: NSRunningApplication?
  private var current: NSRunningApplication?
  private(set) var activationCount = 0
  var mostRecent: NSRunningApplication? {
    guard let current, !current.isTerminated, current != .current else { return nil }
    return current
  }
  let apps = LiveAppResolver()
  /// Global Quartz coordinates from the accessible control that accepted the request.
  var onPing: ((CGPoint) -> Void)?

  init() {
    current = NSWorkspace.shared.frontmostApplication
    LiveRouter.spotifyInFront = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.spotifyID }
    LiveRouter.spotifyRecent = { [weak self] in
      self?.lastInSpotify == true && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.spotifyID
    }
    LiveRouter.playerInFront = {
      Self.players.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
    }
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] event in
      guard let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
        app.activationPolicy == .regular, app != .current else { return }
      MainActor.assumeIsolated {
        guard let self, app != self.current else { return }
        if let last = self.current, last != .current { self.previous = last }
        self.activationCount &+= 1
        self.current = app
      }
    }
  }

  deinit {
    if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
  }

  /// Whether the user is using the mouse or keyboard (Live sets it): an
  /// action stops before its next event while this is true.
  var userActive: @MainActor () -> Bool = { false }

  /// Another step of the same request waits behind this one (Live sets it).
  var moreSteps = false
  /// A request the user has made since is waiting for this one.
  var requestWaiting: () -> Bool = { false }
  /// The last action opened or searched Spotify. Playback and volume keep it.
  private var lastInSpotify = false
  nonisolated static func inSpotify(_ action: LiveAction, before: Bool) -> Bool {
    switch action {
    case .openApp(let name): return name == "Spotify"
    case .url(let url): return LiveRouter.spotifyQuery(url) != nil
    case .media, .volume: return before
    default: return false
    }
  }

  func execute(_ action: LiveAction, binding: Binding? = nil, pasteGeneration: Int? = nil,
               allowed: @escaping Permission) async -> LiveNativeResult {
    let result = await perform(action, binding: binding, pasteGeneration: pasteGeneration, allowed: allowed)
    if [.verified, .dispatched].contains(result.status) { lastInSpotify = Self.inSpotify(action, before: lastInSpotify) }
    return result
  }

  private func perform(_ action: LiveAction, binding: Binding?, pasteGeneration: Int?,
                       allowed: @escaping Permission) async -> LiveNativeResult {
    let run = Run(allowed: allowed, binding: binding, userActive: userActive)
    do {
      try Task.checkCancellation()
      guard action.isValid else { throw Failure.denied("Invalid command parameters") }
      if let binding {
        try run.require(binding.bundleID)
        guard await isCurrent(binding) else { throw Failure.denied("The target changed") }
      }
      switch action {
      case .openApp(let name): try await openApp(name, run)
      case .quitApp(let name): try await quitApp(name, run)
      case .openFolder(let path): try await openFolder(path, run)
      case .settings(let pane): try await openSettings(pane, run)
      case .url(let url): try await openLink(url, run)
      case .window(let op): try await window(op, run)
      case .browser(let op): try await browser(op, run)
      case .findOnPage(let query): try await search(.page, query, run)
      case .click(let label): try await control(named: label, focus: false, run)
      case .messageButton(let label):
        run.requiresMessage = true
        try await control(named: label, focus: false, run)
      case .focusField(let label): try await control(named: label, focus: true, run)
      case .webSearch(let query): try await search(.web, query, run)
      case .findFile(let query): try await search(.finder, query, run)
      case .scroll(let lines, let pages): try await scroll(lines, run, byPage: pages)
      case .edit(let op): try await edit(op, run, pasteGeneration: pasteGeneration)
      case .insertDraft(let text): try await insert(text, replacing: false, run, draftOnly: true)
      case .insert(let text): try await insert(text, replacing: false, run)
      case .replaceSelection(let text): try await insert(text, replacing: true, run)
      case .media(let op): try await media(op, run)
      case .volume(let level): try await volume(.absolute(level), run)
      case .screenshot: try systemShortcut("3", [.maskCommand, .maskShift], run)
      case .finder(let op): try await finder(op, run)
      case .revealFile(let path): try await revealFile(path, run)
      case .newFolder(let name): try await changeFile(name, rename: false, run)
      case .rename(let name): try await changeFile(name, rename: true, run)
      case .openProject(let path, let editor): try await project(path, editor, run)
      case .project, .conversation, .newConversation, .runRecipe:
        throw Failure.denied("Use the authorized workflow for this action")
      }
      return run.result(run.verified ? .verified : .dispatched, run.verified ? "Verified" : run.dispatchNote)
    } catch let error as Failure {
      return run.result(error.status, error.message)
    } catch {
      return run.result(.denied, "Action cancelled")
    }
  }

  struct Failure: Error {
    let status: Status
    let message: String
    var pendingWindow = false
    static func waiting(_ reason: String) -> Self {
      Self(status: .denied, message: reason, pendingWindow: true)
    }
    static func denied(_ reason: String) -> Self { Self(status: .denied, message: reason) }
    static func unsupported(_ reason: String) -> Self { Self(status: .unsupported, message: reason) }
    static func uncertain(_ reason: String) -> Self { Self(status: .uncertain, message: reason) }
  }

  /// Each run has independent timings so a cancelled run cannot overwrite
  /// the outcome or authorizations of a new one.
  @MainActor final class Run {
    let allowed: Permission
    private var bundle: String?
    private let start = ProcessInfo.processInfo.systemUptime
    private var dispatchStart: TimeInterval?
    private var verificationStart: TimeInterval?
    var verified = false
    var requiresMessage = false
    var dispatchNote = "Sent to app"
    let binding: Binding?
    /// Checked before every dispatch (`willDispatch`): the user's own input
    /// stops the action (see `LiveGuard.stoppedForUser`).
    let userActive: @MainActor () -> Bool
    init(allowed: @escaping Permission, binding: Binding? = nil, userActive: @escaping @MainActor () -> Bool = { false }) {
      self.allowed = allowed
      self.binding = binding
      self.userActive = userActive
    }
    var dispatched: Bool { dispatchStart != nil }
    var initialBinding: Binding? { dispatchStart == nil ? binding : nil }

    func require(_ id: String?) throws {
      try Task.checkCancellation()
      guard allowed(id), !IsSecureEventInputEnabled() else {
        throw Failure.denied("Check the authorized app and secure input")
      }
      bundle = id
    }

    func require(_ app: NSRunningApplication, front: Bool = true) throws {
      guard let id = app.bundleIdentifier, app != .current, !app.isTerminated,
        !LiveNative.protectedApps.contains(id),
        !front || (app.isActive && NSWorkspace.shared.frontmostApplication == app)
      else { throw Failure.denied("The target app changed") }
      try require(id)
    }

    func beginLaunch(_ id: String) throws {
      try require(id)
      try willDispatch()
    }

    /// Right before the action's next event: never while the user is using
    /// the mouse or keyboard (`userActive`). The check is here, not in
    /// `require`, so input during verification never fails a finished action.
    func willDispatch() throws {
      if userActive() { throw Failure.denied(LiveGuard.stoppedForUser) }
      if dispatchStart == nil { dispatchStart = ProcessInfo.processInfo.systemUptime }
      verificationStart = nil
      verified = false
    }

    func didDispatch() { verificationStart = ProcessInfo.processInfo.systemUptime }

    func result(_ status: Status, _ message: String) -> LiveNativeResult {
      let end = ProcessInfo.processInfo.systemUptime
      let dispatch = dispatchStart ?? end
      let verify = verificationStart ?? end
      let partial = dispatchStart != nil && (status == .denied || status == .unsupported)
      let text = partial && message == LiveGuard.stoppedForUser ? LiveGuard.partlyForUser : message
      return LiveNativeResult(status: partial ? .uncertain : status, message: text, bundleID: bundle,
        contextMS: (dispatch - start) * 1000, dispatchMS: (verify - dispatch) * 1000,
        verifyMS: (end - verify) * 1000)
    }
  }

  static let protectedApps = LiveAppCatalog.protectedApps
  static let browsers = LiveAppCatalog.browsers
  static let finderID = LiveAppCatalog.finderID
  nonisolated static let spotifyID = "com.spotify.client"
  nonisolated static let players = ["com.apple.Music", spotifyID]

  /// Verify immediately. Only unresolved asynchronous OS transitions wait for
  /// another sample, with bounded, cancellable backoff and no idle polling.
  static func until(_ milliseconds: Int, test: () async throws -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(milliseconds)
    var delay = 6
    while true {
      try Task.checkCancellation()
      if try await test() { return true }
      guard ContinuousClock.now < deadline else { return false }
      try await Task.sleep(until: min(deadline, .now + .milliseconds(delay)), clock: .continuous)
      delay = min(80, delay * 2)
    }
  }

  /// AX can stall on another process. Always keep this work off the main actor.
  static func background<T>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try Task.checkCancellation()
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      return try body()
    }
    return try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: { worker.cancel() }
  }
}
