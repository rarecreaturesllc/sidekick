import AppKit
import FreefallCore
import FreefallClient

/// Resolve only exact identities, never substrings. Launch Services knows about
/// moved bundles such as Safari's cryptex. Do not rescan /Applications per command.
actor LiveAppResolver {
  struct App: Sendable {
    let url: URL
    let id: String
  }

  private struct Entry {
    let app: App
    let expires: ContinuousClock.Instant
  }
  private var cache: [String: Entry] = [:]
  private let resolve = Executor(mode: .dryRun).resolveOpen

  static let identifiers = LiveAppCatalog.identifiers

  fileprivate static func installed(_ url: URL, expected: String? = nil) -> App? {
    let path = url.standardizedFileURL.resolvingSymlinksInPath()
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard path.pathExtension.lowercased() == "app",
      ["/Applications/", "/System/Applications/", "/System/Cryptexes/App/System/Applications/",
       "/System/Volumes/Preboot/Cryptexes/App/System/Applications/", "/System/Library/CoreServices/", home + "/Applications/"].contains(where: { path.path.hasPrefix($0) }),
      let id = Bundle(url: path)?.bundleIdentifier, expected == nil || id == expected,
      id != Bundle.main.bundleIdentifier, !id.isEmpty else { return nil }
    return App(url: path, id: id)
  }

  enum Lookup: Sendable {
    case missing, ambiguous, found(App)
  }

  /// Consult standard installation folders only for a literal app name. This
  /// never scans user documents or hands a partial name to Launch Services.
  func exactApplication(_ name: String) -> Lookup {
    let key = name.lowercased()
    guard !key.isEmpty, !key.contains("/"), !key.contains(":"), Self.identifiers[key] == nil else {
      return .missing
    }
    let fm = FileManager.default
    let roots = ["/Applications", "/Applications/Utilities", "/System/Applications",
                 "/System/Applications/Utilities", fm.homeDirectoryForCurrentUser.path + "/Applications"]
    var result: App?
    for directory in roots {
      guard let names = try? fm.contentsOfDirectory(atPath: directory) else { continue }
      for filename in names where filename.lowercased() == key + ".app" {
        let url = URL(fileURLWithPath: directory).appending(path: filename)
        guard let app = Self.installed(url), app.url.lastPathComponent.lowercased() == filename.lowercased(),
          !LiveAppCatalog.protectedApps.contains(app.id), app.id != Bundle.main.bundleIdentifier,
          app.url == url.resolvingSymlinksInPath(), !filename.hasPrefix("."),
          NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id)?.resolvingSymlinksInPath().path == app.url.path
        else { return .ambiguous }
        if let prior = result, prior.id != app.id || prior.url != app.url { return .ambiguous }
        result = app
      }
    }
    guard let result else { return .missing }
    // Pin the identity for immediate execution. LiveDrive also scopes every
    // subsequent action in this turn to the resolved bundle.
    if cache.count >= 96 { cache.removeAll(keepingCapacity: true) }
    cache[key] = Entry(app: result, expires: .now + .seconds(30))
    return .found(result)
  }

  func application(_ name: String) -> App? {
    let key = name.lowercased()
    guard !key.isEmpty, !key.contains("/"), !key.contains(":") else { return nil }
    if let hit = cache[key], hit.expires > .now, FileManager.default.fileExists(atPath: hit.app.url.path) {
      return hit.app
    }
    let result: App?
    if let ids = Self.identifiers[key] {
      result = ids.lazy.compactMap { id -> App? in
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        // Different releases use the same ID for two differently named
        // products. Do not silently open an older Codex build for “ChatGPT”.
        if key == "chatgpt", id == "com.openai.codex",
           url.deletingPathExtension().lastPathComponent.lowercased() != key,
           Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String != "ChatGPT" { return nil }
        return Self.installed(url, expected: id)
      }.first
    } else if case .app(let path) = resolve(name) {
      result = Self.installed(URL(fileURLWithPath: path))
    } else { result = nil }
    if cache.count >= 96 { cache.removeAll(keepingCapacity: true) }
    cache[key] = result.map { Entry(app: $0, expires: .now + .seconds(30)) }
    return result
  }

  func defaultBrowser(for url: URL) -> App? {
    guard let browser = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
    return Self.installed(browser)
  }
}

extension LiveNative {
  /// Quit one running app by its catalog name, as Command-Q would. Only a
  /// single matching regular app, never Sidekick, Finder or a protected app.
  /// An app that asks about unsaved changes stays open for the user to
  /// answer: that is reported as uncertain, never as done.
  /// Running regular apps (not Sidekick) with this catalog name or identifier.
  nonisolated static func runningApps(_ name: String) -> [NSRunningApplication] {
    let ids = Set(LiveAppCatalog.identifiers[name.lowercased()] ?? [])
    return NSWorkspace.shared.runningApplications.filter {
      !$0.isTerminated && $0.activationPolicy == .regular && $0 != .current &&
        ($0.bundleIdentifier.map(ids.contains) == true || $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame)
    }
  }

  func quitApp(_ name: String, _ run: Run) async throws {
    let running = Self.runningApps(name)
    guard let app = running.first else { throw Failure.unsupported("\(name) isn’t open") }
    guard running.count == 1, let id = app.bundleIdentifier else {
      throw Failure.unsupported("More than one open app matches \(name)")
    }
    guard id != Self.finderID, id != Bundle.main.bundleIdentifier, !Self.protectedApps.contains(id) else {
      throw Failure.denied("Sidekick doesn’t quit \(app.localizedName ?? name)")
    }
    try run.require(app, front: false)
    try run.willDispatch()
    let accepted = app.terminate()
    run.didDispatch()
    guard accepted else { throw Failure.uncertain("macOS didn’t accept the request to quit \(name)") }
    guard try await Self.until(Self.quitWait, test: { app.isTerminated }) else {
      throw Failure.uncertain("\(name) is still open. It may be asking about unsaved changes")
    }
    run.verified = true
  }
  static let quitWait = 5000

  func openApp(_ name: String, _ run: Run) async throws {
    guard let app = await apps.application(name) else {
      throw Failure.unsupported("I couldn’t identify that installed app")
    }
    try await launch(app, run)
  }

  /// A slow application may finish launching after Stop. The OS owns that
  /// launch. Cancel our waiter immediately and never chain a subsequent action.
  @MainActor private final class LaunchReceipt {
    private var pending: CheckedContinuation<NSRunningApplication, Error>?
    private var deadline: Task<Void, Never>?

    func wait(for app: LiveAppResolver.App, urls: [URL], run: Run) async throws -> NSRunningApplication {
      let config = NSWorkspace.OpenConfiguration()
#if SIDEKICK_LIVE_HARNESS
      // The test copy runs in a private home (CFFIXED_USER_HOME); apps it opens must use the real one.
      if let real = getpwuid(getuid())?.pointee.pw_dir { config.environment = ["CFFIXED_USER_HOME": String(cString: real)] }
#endif
      config.activates = true
      config.addsToRecentItems = false
      return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
          // Browser discovery can suspend after the initial authorization.
          do { try run.beginLaunch(app.id) }
          catch { continuation.resume(throwing: error); return }
          pending = continuation
          deadline = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self.resolve(.failure(Failure.uncertain("The app is taking too long to open")))
          }
          let receive: @Sendable (NSRunningApplication?, Error?) -> Void = { [weak self] app, error in
            Task { @MainActor [weak self] in
              if let app, error == nil { self?.resolve(.success(app)) }
              else { self?.resolve(.failure(Failure.uncertain("macOS couldn’t confirm the open request"))) }
            }
          }
          if urls.isEmpty {
            NSWorkspace.shared.openApplication(at: app.url, configuration: config, completionHandler: receive)
          } else {
            NSWorkspace.shared.open(urls, withApplicationAt: app.url, configuration: config, completionHandler: receive)
          }
          run.didDispatch()
        }
      } onCancel: {
        Task { @MainActor [weak self] in self?.resolve(.failure(CancellationError())) }
      }
    }

    private func resolve(_ result: Result<NSRunningApplication, Error>) {
      deadline?.cancel()
      deadline = nil
      pending?.resume(with: result)
      pending = nil
    }
  }

  /// Sending an 'open application' event to an already running browser can
  /// create a new window while the following command is checking the old one.
  /// Prefer activation of the existing verified window in that case.
  private func activateBrowser(_ app: LiveAppResolver.App, _ run: Run) async throws -> Bool {
    guard Self.browsers.contains(app.id), AXIsProcessTrusted() else { return false }
    // Already in front with nothing on screen: activation would change nothing.
    guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier != app.id else { return false }
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).filter {
      !$0.isTerminated && $0.activationPolicy == .regular && $0.bundleURL?.resolvingSymlinksInPath().path == app.url.path
    }
    guard instances.count == 1, let browser = instances.first else { return false }
    let pid = browser.processIdentifier
    guard let expected = try await Self.background({ () -> AXNode? in
      let root = Target.bounded(.application(pid: pid))
      guard let main = Target.child(root, kAXMainWindowAttribute), Target.normal(main, pid: pid) else { return nil }
      return main
    }) else { return false }
    try run.require(browser, front: false)
    try run.willDispatch()
    let accepted = LiveWindowActivation.request(browser)
    run.didDispatch()
    var sawBrowser = false
    let active = try await Self.until(1500) {
      try run.require(browser, front: false)
      guard browser.isActive && NSWorkspace.shared.frontmostApplication == browser else { return false }
      sawBrowser = true
      let same: Bool? = try await Self.background {
        guard let focused = Target.focusedWindow(pid), Target.normal(focused, pid: pid) else { return nil }
        return CFEqual(focused.element, expected.element)
      }
      return same == true
    }
    // In front is what was asked. Another window of it having focus, or none
    // reported, is for the next action's own window check.
    guard active || sawBrowser else {
      throw Failure.uncertain(accepted ? "The browser didn’t take focus" : "macOS couldn’t activate the existing browser")
    }
    try run.require(browser)
    run.verified = true
    return true
  }

  /// Milliseconds to wait for an opened app to come to the front: a running
  /// app activates at once, a cold launch only after it finishes launching.
  nonisolated static func focusWait(cold: Bool, finishedLaunching: Bool) -> Int {
    cold || !finishedLaunching ? 8000 : 1500
  }

  func launch(_ app: LiveAppResolver.App, _ run: Run, resource: URL? = nil, pane: String? = nil) async throws {
    try run.require(app.id)
    #if DEBUG
    // The review panel cannot launch a replacement process or open resources.
    if EditorCheck.enabled {
      guard resource == nil, pane == nil, let instance = EditorCheck.instance(app.id),
            instance.bundleURL?.resolvingSymlinksInPath().path == app.url.path else {
        throw Failure.denied("Expected the original running system application")
      }
      try run.require(instance, front: false)
      try run.willDispatch()
      let accepted = LiveWindowActivation.request(instance)
      run.didDispatch()
      guard accepted, try await Self.until(1500, test: {
        try run.require(instance, front: false)
        return instance.isActive && NSWorkspace.shared.frontmostApplication == instance
      }) else { throw Failure.uncertain("Activation unconfirmed") }
      try run.require(instance)
      run.verified = true
      return
    }
    #endif
    let active = NSWorkspace.shared.frontmostApplication
    if resource == nil, active?.bundleIdentifier == app.id,
      active?.bundleURL?.resolvingSymlinksInPath().path == app.url.path,
      let pid = active?.processIdentifier, Self.covering(Self.screenWindows(), displays: Self.displays(), only: pid) > 0 {
      run.verified = true
      return
    }
    if resource == nil, try await activateBrowser(app, run) { return }
    // A cold launch (Spotify took over 1.5 s) activates only once it has
    // finished launching: give it longer before calling focus uncertain.
    let cold = !NSRunningApplication.runningApplications(withBundleIdentifier: app.id).contains { !$0.isTerminated }
    // What the app's focused window showed before the request: an
    // observation that was already true then is not proof of this request.
    let before: Shown? = if let resource, pane == nil, !cold, AXIsProcessTrusted() {
      try await Self.background { Self.shown(app.id, resource) }
    } else { nil }
    let opened = try await LaunchReceipt().wait(for: app, urls: resource.map { [$0] } ?? [], run: run)
    let focusWait = Self.focusWait(cold: cold, finishedLaunching: opened.isFinishedLaunching)
    guard opened.bundleIdentifier == app.id, opened.bundleURL?.resolvingSymlinksInPath().path == app.url.path,
      try await Self.until(focusWait, test: { opened.isActive && NSWorkspace.shared.frontmostApplication == opened })
    else { throw Failure.uncertain(opened.isFinishedLaunching ? "The requested app didn’t take focus" : "The app is still launching") }
    try run.require(app.id)
    guard let resource else {
      // Finder is always running: only a window shows that it opened.
      let pid = opened.processIdentifier
      if app.id == Self.finderID {
        guard try await Self.until(1500, test: {
          Self.covering(Self.screenWindows(), displays: Self.displays(), only: pid) > 0
        }) else { throw Failure.uncertain("Finder is in front, but no Finder window opened") }
      }
      run.verified = true
      return
    }
    // A launch acknowledgment alone proves neither navigation nor the pane.
    // Avoid reading page contents, inferring success from a title substring,
    // or treating a redirect as proof of the requested URL.
    guard AXIsProcessTrusted() else { return }
    let pid = opened.processIdentifier
    let web = pane == nil && !resource.isFileURL
    let prior = before?.pid == pid ? before : nil
    // Unknown when the app was running but its window couldn't be read first.
    let baseline = cold || prior != nil
    let folderName = app.id == Self.finderID && resource.isFileURL
      ? FileManager.default.displayName(atPath: resource.path) : ""
    // The trace's stages split the open request (through focus) from the evidence wait.
    run.didDispatch()
    if web {
      // The browser took the page and the focus. He may switch away while
      // it loads: the visit is still judged by the browser's own window.
      let page = try await Self.untilPage(moveOn: { moreSteps || requestWaiting() }) {
        try run.require(opened, front: false)
        return try await Self.background {
          guard let window = Target.focusedWindow(pid), Target.normal(window, pid: pid) else { return .none }
          // A visit is proved by the navigation, not by the page finishing: the
          // window's page is on the requested site (https, www. and a front
          // page redirect included), even while it is still loading. Never
          // without a look first. A cold launch has none, and its restored
          // windows may already show the site: only its front page counts then.
          guard baseline, Self.showsSite(resource, in: window, stale: prior?.page, anyPage: !cold),
                let current = Target.focusedWindow(pid) else {
            return Self.pageLoading(window) || (prior?.page == nil && Self.heading(to: resource, in: window)) ? .loading : .none
          }
          return CFEqual(current.element, window.element) && Target.normal(current, pid: pid) ? .proved : .none
        }
      }
      run.verified = page == .proved
      if page == .loading { run.dispatchNote = LiveRouter.openingNote }
      return
    }
    run.verified = try await Self.until(650) {
      try run.require(app.id)
      guard opened.isActive, NSWorkspace.shared.frontmostApplication == opened
      else { throw Failure.uncertain("The destination app lost focus") }
      return try await Self.background {
        guard let window = Target.focusedWindow(pid), Target.normal(window, pid: pid) else { return false }
        if let pane { return window.title == pane }
        let document = window.attr(kAXDocumentAttribute) ?? window.attr(kAXURLAttribute)
        if document != nil && (document as? String)?.isEmpty != true {
          return Self.fileURL(document)?.resolvingSymlinksInPath().path == resource.resolvingSymlinksInPath().path
        }
        // macOS 27 Finder reads an empty AXDocument. Its window title is the
        // folder's display name: proof only in a window that didn't already show it.
        let same = prior?.window.map { CFEqual($0.element, window.element) } == true
        return baseline && Self.openedFolder(name: folderName, title: window.title, before: same ? prior?.title : nil)
      }
    }
  }

  enum PageEvidence { case proved, loading, none }
  /// A page with no sign of loading gets this long to show; one that is
  /// still loading gets `pageLimit`. Both end as soon as the page shows.
  static let pageWait = 1750
  static let pageLimit = 6000

  /// `moveOn`: another step waits, so a page under way gets no more than `pageWait`.
  static func untilPage(moveOn: () -> Bool = { false }, _ test: () async throws -> PageEvidence) async throws -> PageEvidence {
    let settled = ContinuousClock.now + .milliseconds(pageWait)
    var last = PageEvidence.none
    _ = try await until(pageLimit) {
      last = try await test()
      switch last {
      case .proved: return true
      case .loading: return moveOn() && ContinuousClock.now >= settled
      case .none: return ContinuousClock.now >= settled
      }
    }
    return last
  }

  /// The app's focused window before an open request, and the page in it
  /// that already showed the requested site.
  struct Shown: @unchecked Sendable {
    let pid: pid_t
    let window: AXNode?
    let title: String
    let page: AXNode?
  }

  nonisolated static func shown(_ id: String, _ resource: URL) -> Shown? {
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
    guard running.count == 1, let pid = running.first?.processIdentifier else { return nil }
    let window = Target.focusedWindow(pid)
    return Shown(pid: pid, window: window, title: window?.title ?? "",
                 page: resource.isFileURL ? nil : window.flatMap { siteArea(resource, in: $0) })
  }

  /// A Finder window titled with the folder's display name, unless that same
  /// window (`before`: its title then) already showed that name.
  nonisolated static func openedFolder(name: String, title: String, before: String?) -> Bool {
    !name.isEmpty && title == name && before != name
  }

  /// "Go to cnbc.com" asks for the site, and the browser lands on its https,
  /// www. or regional front page (https://www.cnbc.com/world/). Proof that it
  /// got there: the page is on the requested host (a leading "www." ignored on
  /// both sides), over https or the requested scheme, on the same port, with
  /// no credentials. A request that names a path or a query also needs that
  /// path and query (a trailing slash ignored). Another host is never proof.
  /// `anyPage` false: the site alone needs its front page, not another page of it.
  nonisolated static func reachedSite(_ requested: URL, _ raw: CFTypeRef?, anyPage: Bool = true) -> Bool {
    guard let actual = (raw as? URL) ?? (raw as? String).flatMap({ URL(string: $0) }),
      let lhs = URLComponents(url: requested, resolvingAgainstBaseURL: false),
      let rhs = URLComponents(url: actual, resolvingAgainstBaseURL: false),
      let asked = lhs.scheme?.lowercased(), ["http", "https"].contains(asked),
      let landed = rhs.scheme?.lowercased(), landed == asked || landed == "https",
      lhs.user == nil, lhs.password == nil, rhs.user == nil, rhs.password == nil,
      let wanted = lhs.host?.lowercased(), let got = rhs.host?.lowercased(), lhs.port == rhs.port
    else { return false }
    func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
    guard !bare(wanted).isEmpty, bare(wanted) == bare(got) else { return false }
    func page(_ value: URLComponents) -> String {
      var trimmed = value.percentEncodedPath
      while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
      return trimmed.isEmpty ? "/" : trimmed
    }
    // The site alone was asked for: any page of it is that site.
    if anyPage, page(lhs) == "/", lhs.percentEncodedQuery == nil { return true }
    return page(lhs) == page(rhs) && lhs.percentEncodedQuery == rhs.percentEncodedQuery
  }

  nonisolated static func sameWebDocument(_ requested: URL, _ raw: CFTypeRef?) -> Bool {
    guard let actual = (raw as? URL) ?? (raw as? String).flatMap({ URL(string: $0) }),
      let lhs = URLComponents(url: requested, resolvingAgainstBaseURL: false),
      let rhs = URLComponents(url: actual, resolvingAgainstBaseURL: false),
      let scheme = lhs.scheme?.lowercased(), ["http", "https"].contains(scheme),
      rhs.scheme?.lowercased() == scheme, lhs.user == nil, lhs.password == nil, rhs.user == nil, rhs.password == nil,
      let host = lhs.host?.lowercased(), !host.isEmpty, host == rhs.host?.lowercased(), lhs.port == rhs.port
    else { return false }
    func path(_ value: URLComponents) -> String { value.percentEncodedPath.isEmpty ? "/" : value.percentEncodedPath }
    return path(lhs) == path(rhs) && lhs.percentEncodedQuery == rhs.percentEncodedQuery
      && lhs.percentEncodedFragment == rhs.percentEncodedFragment
  }

  func openLink(_ url: URL, _ run: Run) async throws {
    if let query = LiveRouter.spotifyQuery(url) { return try await searchSpotify(query, url, run) }
    guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
      let decoded = url.absoluteString.removingPercentEncoding, !decoded.contains("\\"),
      decoded.rangeOfCharacter(from: .controlCharacters) == nil
    else { throw Failure.denied("Use a web address without credentials") }
    let browser: LiveAppResolver.App
    if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
      Self.browsers.contains(id), let path = app.bundleURL {
      guard let resolved = try await Self.background({ LiveAppResolver.installed(path, expected: id) }),
        app.isActive, NSWorkspace.shared.frontmostApplication == app
      else { throw Failure.denied("The selected browser changed") }
      browser = resolved
      // A new, blank tab is in front: use it, not another one beside it.
      // Until something was sent, opening it as usual is still possible.
      if try await blankTab(id, run) {
        do { return try await search(.web, url.absoluteString, run, visiting: url) }
        catch is Failure where !run.dispatched {}
      }
    } else if let handler = await apps.defaultBrowser(for: url), Self.browsers.contains(handler.id) {
      browser = handler
    } else { throw Failure.unsupported("Open the browser you want to use first") }
    try await launch(browser, run, resource: url)
  }

  /// Spotify opens its own search address: never a browser, never a key press.
  private func searchSpotify(_ query: String, _ url: URL, _ run: Run) async throws {
    guard let app = await apps.application("Spotify"), app.id == Self.spotifyID, Self.handles("spotify", app.url)
    else { throw Failure.unsupported("Spotify isn’t installed") }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first { !$0.isTerminated }
    // A search it already showed is not proof of this one.
    var shown = false
    if let pid = running?.processIdentifier, AXIsProcessTrusted() {
      askForTree(pid)
      shown = try await Self.background { Self.searchField(query, pid) == .holds }
    }
    let opened = try await LaunchReceipt().wait(for: app, urls: [url], run: run)
    guard opened.bundleIdentifier == app.id, opened.bundleURL?.resolvingSymlinksInPath().path == app.url.path,
      try await Self.until(Self.focusWait(cold: running == nil, finishedLaunching: opened.isFinishedLaunching), test: {
        opened.isActive && NSWorkspace.shared.frontmostApplication == opened
      })
    else { throw Failure.uncertain("Spotify didn’t take focus") }
    run.didDispatch()
    guard AXIsProcessTrusted() else { return }
    let pid = opened.processIdentifier
    if running == nil { askForTree(pid) }
    let settled = ContinuousClock.now + .milliseconds(400)
    var window = false, field = SearchField.unreadable
    run.verified = try await Self.until(running == nil ? 5000 : 1500) {
      try run.require(opened, front: false)
      (window, field) = try await Self.background {
        (Self.covering(Self.screenWindows(), displays: Self.displays(), only: pid) > 0, Self.searchField(query, pid))
      }
      // Its page may never be readable: no use waiting for it then.
      if window, shown || field == .unreadable, ContinuousClock.now >= settled { return true }
      return window && !shown && field == .holds
    } && !shown && field == .holds
    if !run.verified, window, shown || field == .unreadable { run.dispatchNote = LiveRouter.searchedNote }
  }

  /// Spotify is a Chromium shell: ask for its tree as for the other ones.
  /// Set back when Live ends (`LiveInteraction.restoreAccessibility`).
  private func askForTree(_ pid: pid_t) {
    LiveInteraction.prepareAccessibility()
    guard SecureFieldMask.manualStateFile != nil else { return }
    SecureFieldMask.enableManualAccessibility(pid: pid, force: true)
  }

  nonisolated static func handles(_ scheme: String, _ app: URL) -> Bool {
    let types = Bundle(url: app)?.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? []
    return types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains(scheme) == true }
  }

  /// Proof of a search is its own field holding the words. The window title
  /// or other text is not: both can name the song that is playing.
  nonisolated static func searchField(_ role: String, _ value: String?, holds query: String) -> Bool {
    ["AXTextField", "AXSearchField", "AXComboBox"].contains(role)
      && value.map(spotifyWords) == spotifyWords(query)
  }
  /// Spotify can show the words of its address as "Daft+Punk".
  nonisolated private static func spotifyWords(_ text: String) -> String {
    LiveControlQuery.normalized(text.replacingOccurrences(of: "+", with: " "))
  }

  enum SearchField { case holds, other, unreadable }
  nonisolated static func searchField(_ query: String, _ pid: pid_t) -> SearchField {
    guard let window = Target.focusedWindow(pid) else { return .unreadable }
    return textField(in: window) { searchField($0, $1, holds: query) }
  }

  /// The browser's own address field already names the requested site: the
  /// visit is under way. Never proof that it arrived.
  nonisolated static func heading(to url: URL, in window: AXNode) -> Bool {
    textField(in: window, pages: false) { _, value in namesSite(url, value) } == .holds
  }
  nonisolated static func namesSite(_ url: URL, _ value: String?) -> Bool {
    guard let value, !value.isEmpty, value.utf8.count <= 2048 else { return false }
    return reachedSite(url, (value.contains("://") ? value : "https://" + value) as CFString)
  }

  nonisolated private static func textField(in window: AXNode, pages: Bool = true,
                                            holds: (String, String?) -> Bool) -> SearchField {
    var found = SearchField.unreadable
    let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXHiddenAttribute, kAXChildrenAttribute] as CFArray
    let deadline = ContinuousClock.now + .milliseconds(200)
    var pending = [window], index = 0
    while index < pending.count, index < 2000 {
      guard !Task.isCancelled, ContinuousClock.now < deadline else { return found }
      let node = Target.bounded(pending[index])
      index += 1
      guard let (role, values) = Target.roleAndValues(node.element, attributes), values[2] as? Bool != true,
        values[1] as? String != "AXSecureTextField" else { continue }
      if AXNode.textRoles.contains(role) || role == "AXSearchField" || role == "AXComboBox" {
        if holds(role, node.value) { return .holds }
        found = .other
      } else if pages || role != "AXWebArea", let children = values[3] as? [AXUIElement] {
        pending.append(contentsOf: children.map(AXNode.init))
      }
    }
    return found
  }

  /// The front browser shows a new tab: no web page, and its own empty
  /// address field has the focus. Anything less certain opens a tab as usual.
  private func blankTab(_ id: String, _ run: Run) async throws -> Bool {
    guard AXIsProcessTrusted(), let target = try? await front(run), target.id == id else { return false }
    return try await Self.background {
      guard let field = target.focus, Self.searchRole(.web, field), field.value?.isEmpty == true,
        field.isSettable(kAXValueAttribute) else { return false }
      return Self.pageAddress(in: target.window) == nil
        && LiveControlQuery.webURL(target.window.attr(kAXDocumentAttribute)) == nil
    }
  }

  func openFolder(_ path: String, _ run: Run) async throws {
    try run.require(Self.finderID)
    guard let finder = await apps.application("Finder"),
      let url = try await Self.background({ Self.folder(path) }) else {
      throw Failure.unsupported("I couldn’t locate that folder")
    }
    try await launch(finder, run, resource: url)
  }

  nonisolated static func folder(_ name: String) -> URL? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard case .folder(let path) = OpenTarget.resolve(name, home: home, isFolder: { path in
      let url = URL(fileURLWithPath: path)
      guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
      return v.isDirectory == true && v.isPackage == false
    }, list: { _ in [] }) else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
  }

  func openSettings(_ pane: String, _ run: Run) async throws {
    guard let app = await apps.application("System Settings"), let target = LiveSettingsPane(rawValue: pane),
      let url = URL(string: "x-apple.systempreferences:com.apple." + Self.settingsIdentifier(target))
    else { throw Failure.unsupported("I couldn’t resolve that settings pane") }
    try await launch(app, run, resource: url, pane: pane)
  }

  static func settingsIdentifier(_ pane: LiveSettingsPane) -> String {
    switch pane {
    case .general: "systempreferences.GeneralSettings"
    case .wifi: "wifi-settings-extension"
    case .bluetooth: "BluetoothSettings"
    case .network: "Network-Settings.extension"
    case .notifications: "Notifications-Settings.extension"
    case .sound: "Sound-Settings.extension"
    case .focus: "Focus-Settings.extension"
    case .screenTime: "Screen-Time-Settings.extension"
    case .appearance: "Appearance-Settings.extension"
    case .accessibility: "Accessibility-Settings.extension"
    case .privacy: "settings.PrivacySecurity.extension"
    case .displays: "Displays-Settings.extension"
    case .wallpaper: "Wallpaper-Settings.extension"
    case .battery: "Battery-Settings.extension"
    case .keyboard: "Keyboard-Settings.extension"
    case .trackpad: "Trackpad-Settings.extension"
    case .mouse: "Mouse-Settings.extension"
    case .storage: "settings.Storage"
    case .about: "SystemProfiler.AboutExtension"
    case .softwareUpdate: "Software-Update-Settings.extension"
    case .desktop: "Desktop-Settings.extension"
    case .lockScreen: "Lock-Screen-Settings.extension"
    case .dateTime: "Date-Time-Settings.extension"
    case .printers: "Print-Scan-Settings.extension"
    case .controlCenter: "ControlCenter-Settings.extension"
    }
  }
}
