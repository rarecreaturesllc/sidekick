import AppKit
import Carbon.HIToolbox
import FreefallClient
import FreefallCore

extension LiveNative {
  typealias Shortcut = (key: String, flags: CGEventFlags)

  static func browserShortcut(_ op: LiveAction.Browser) -> Shortcut {
    switch op {
    case .address: ("l", .maskCommand)
    case .newTab: ("t", .maskCommand)
    case .closeTab: ("w", .maskCommand)
    case .reopenTab: ("t", [.maskCommand, .maskShift])
    case .nextTab: ("tab", .maskControl)
    case .previousTab: ("tab", [.maskControl, .maskShift])
    case .back: ("[", .maskCommand)
    case .forward: ("]", .maskCommand)
    case .reload: ("r", .maskCommand)
    case .find: ("f", .maskCommand)
    case .zoomIn: ("=", .maskCommand)
    case .zoomOut: ("-", .maskCommand)
    case .resetZoom: ("0", .maskCommand)
    case .top: ("up", .maskCommand)
    case .bottom: ("down", .maskCommand)
    }
  }

  static func editShortcut(_ op: LiveAction.Edit) -> Shortcut? {
    switch op {
    case .copy: ("c", .maskCommand)
    case .paste: ("v", .maskCommand)
    case .cut: ("x", .maskCommand)
    case .undo: ("z", .maskCommand)
    case .redo: ("z", [.maskShift, .maskCommand])
    case .selectAll: ("a", .maskCommand)
    case .bold: ("b", .maskCommand)
    case .italic: ("i", .maskCommand)
    case .underline: ("u", .maskCommand)
    case .beginning: ("up", .maskCommand)
    case .end: ("down", .maskCommand)
    case .save: ("s", .maskCommand)
    case .findReplace: ("f", [.maskCommand, .maskAlternate])
    case .newLine: nil // Insert a literal line break. Never simulate Return here.
    }
  }

  static func requireKeyboard() throws {
    guard CGEventPoster.canPost, !IsSecureEventInputEnabled(),
      DirectInsertion.chatInputFree else { throw Failure.denied("Check input access and release held keys") }
  }

  /// Resolve the shortcut before checking AX. Layout discovery can reenter
  /// the app. Never post one half of a stroke or use a stale layout.
  static func prepareKey(_ key: String, _ flags: CGEventFlags, app: NSRunningApplication?, _ run: Run,
                         clipboardGeneration: Int? = nil) throws -> () throws -> Void {
    try requireKeyboard()
    guard let stroke = KeyboardLayout.shared.resolveStroke(key),
      let source = CGEventSource(stateID: .privateState),
      let down = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: false)
    else { throw Failure.unsupported("Shortcut unavailable for this keyboard layout") }
    for event in [down, up] {
      event.flags = flags.union(CGEventFlags(rawValue: stroke.flags))
      event.setIntegerValueField(.eventSourceUserData, value: Freefall.eventTag)
    }
    return {
      if key.count == 1, KeyboardLayout.shared.resolveStroke(key) != stroke {
        throw Failure.denied("The keyboard layout changed")
      }
      try requireKeyboard()
      InjectedInput.shared.begin()
      defer { InjectedInput.shared.end() }
      if let clipboardGeneration, NSPasteboard.general.changeCount != clipboardGeneration {
        throw Failure.denied("The clipboard changed before the shortcut")
      }
      if let app { try run.require(app) } else { try run.require(nil) }
      try run.willDispatch()
      for event in [down, up] {
        if let app { event.postToPid(app.processIdentifier) } else { event.post(tap: .cghidEventTap) }
      }
      run.didDispatch()
    }
  }

  /// Only explicitly global, predeclared operating-system actions use HID.
  func systemShortcut(_ key: String, _ flags: CGEventFlags, _ run: Run) throws {
    try run.require(nil)
    try Self.prepareKey(key, flags, app: nil, run)()
  }

  func shortcut(_ key: String, _ flags: CGEventFlags, _ target: Target, _ run: Run,
    field: Bool = false, clipboardGeneration: Int? = nil, preflight: @escaping @Sendable () -> Bool = { true }) async throws {
    let post = try Self.prepareKey(key, flags, app: target.app, run, clipboardGeneration: clipboardGeneration)
    guard try await Self.until(350, test: {
      try run.require(target.app)
      return try await Self.background {
        guard try target.ready(field: field) else { return false }
        guard preflight() else { throw Failure.denied("The selection changed") }
        return true
      }
    }) else { throw Failure.denied("The active window didn’t become available") }
    try post()
  }

  /// Only an exposed vertical bar for the focused view at the event point
  /// supplies evidence. Do not read the document or guess among other panes.
  nonisolated static func scrollPosition(_ target: Target, at point: CGPoint) -> (AXNode, Double)? {
    guard let focus = target.focus, let area = Target.child(focus, kAXParentAttribute),
      area.role == "AXScrollArea", area.frame?.contains(point) == true,
      let bar = Target.child(area, kAXVerticalScrollBarAttribute),
      bar.role == "AXScrollBar", bar.pid == target.app.processIdentifier,
      let raw = bar.attr(kAXValueAttribute), CFGetTypeID(raw) == CFNumberGetTypeID(),
      let value = (raw as? NSNumber)?.doubleValue, (0...1).contains(value)
    else { return nil }
    return (bar, value)
  }

  /// The bar was already at that end of the page: there is nothing to move.
  nonisolated static func atEdge(_ position: Double, down: Bool) -> Bool { down ? position >= 0.999 : position <= 0.001 }

  /// The front ordinary window at the point is the one with this frame. The
  /// list is front to back; overlays (Sidekick's too) are on other layers.
  nonisolated static func onTop(at point: CGPoint, frame: CGRect, pid: pid_t, windows: [ScreenWindow]) -> Bool {
    func matches(_ window: ScreenWindow) -> Bool {
      window.pid == pid && abs(window.bounds.minX - frame.minX) <= 2 && abs(window.bounds.minY - frame.minY) <= 2
        && abs(window.bounds.width - frame.width) <= 2 && abs(window.bounds.height - frame.height) <= 2
    }
    // An app can report a frame of its own making: then only its windows count.
    let exact = windows.contains(where: matches)
    guard let top = windows.first(where: { $0.alpha > 0 && ($0.layer == 0 || matches($0)) && $0.bounds.contains(point) })
    else { return false }
    return exact ? matches(top) : top.pid == pid
  }

  /// `first`, or the nearest point of the window that nothing covers.
  nonisolated static func exposedPoint(_ first: CGPoint, in frame: CGRect, pid: pid_t, windows: [ScreenWindow],
                                       displays: [CGRect]) -> CGPoint? {
    let inner = frame.insetBy(dx: 8, dy: 48), area = inner.isEmpty ? frame : inner
    var points: [CGPoint] = []
    for row in 0..<10 {
      for column in 0..<10 {
        let x: CGFloat = area.minX + area.width * (CGFloat(column) + 0.5) / 10
        let y: CGFloat = area.minY + area.height * (CGFloat(row) + 0.5) / 10
        points.append(CGPoint(x: x, y: y))
      }
    }
    func distance(_ point: CGPoint) -> CGFloat { hypot(point.x - first.x, point.y - first.y) }
    points.sort { distance($0) < distance($1) }
    return ([first] + points).first { point in
      displays.contains { $0.contains(point) } && onTop(at: point, frame: frame, pid: pid, windows: windows)
    }
  }

  func scroll(_ lines: Int, _ run: Run, byPage: Bool = false) async throws {
    guard LiveAction.scroll(lines, byPage: byPage).isValid else { throw Failure.denied("Invalid scroll distance") }
    let target = try await front(run)
    guard let rect = try await Self.background({ target.window.frame }), !rect.isEmpty, !rect.isInfinite,
          rect.midX.isFinite, rect.midY.isFinite else { throw Failure.unsupported("No scrollable window") }
    let mouse = CGEvent(source: nil)?.location ?? .zero
    let first = rect.insetBy(dx: 8, dy: 48).contains(mouse) ? mouse : CGPoint(x: rect.midX, y: rect.midY)
    // Process-directed wheels can be ignored. Only use a page key for an
    // explicit page request in a focused TextEdit document.
    let page = byPage && target.id == "com.apple.TextEdit"
    // A wheel goes to whatever window is on top at its point.
    let pid = target.app.processIdentifier
    guard let p = page ? first : Self.exposedPoint(first, in: rect, pid: pid, windows: Self.screenWindows(), displays: Self.displays())
    else { throw Failure.denied("Another window covers the one to scroll") }
    var prior: AXNode?
    for _ in 0..<(page ? abs(lines) / 6 : 1) {
      let pageKey = page ? try Self.prepareKey(lines > 0 ? "pagedown" : "pageup", [], app: target.app, run) : nil
      let before = try await Self.background { [prior] in
        try target.check(field: page)
        let position = Self.scrollPosition(target, at: p)
        if page && target.focus?.role != kAXTextAreaRole { throw Failure.denied("Focus the document first") }
        if let prior, position.map({ CFEqual($0.0.element, prior.element) }) != true {
          throw Failure.uncertain("The scroll view changed")
        }
        guard target.window.frame == rect else { throw Failure.denied("The window moved") }
        try target.check(field: page || position != nil)
        return position
      }
      if let pageKey {
        try pageKey()
      } else {
        try Self.requireKeyboard()
        InjectedInput.shared.begin()
        defer { InjectedInput.shared.end() }
        try run.require(target.app)
        guard Self.onTop(at: p, frame: rect, pid: pid, windows: Self.screenWindows())
        else { throw Failure.denied("Another window covers the one to scroll") }
        try run.willDispatch()
        do {
          try CGEventPoster().post(OSEvent(.scroll, x: p.x, y: p.y, dy: -lines), to: .system)
        } catch { throw Failure.uncertain("The app didn’t confirm scrolling") }
        run.didDispatch()
      }
      guard let (bar, start) = before else { return }
      let moved = try await Self.until(250) {
        try run.require(target.app)
        return try await Self.background {
          try target.check(field: true)
          guard let (current, value) = Self.scrollPosition(target, at: p), CFEqual(current.element, bar.element),
            target.window.frame == rect else { throw Failure.uncertain("The scroll view changed") }
          try target.check(field: true)
          return lines > 0 ? value > start : value < start
        }
      }
      try run.require(target.app)
      guard moved else {
        if Self.atEdge(start, down: lines > 0) { run.dispatchNote = LiveRouter.edgeNote }
        return
      }
      prior = bar
    }
    run.verified = true
  }

  func browser(_ op: LiveAction.Browser, _ run: Run) async throws {
    let target = try await front(run, waitForWindow: true)
    guard Self.browsers.contains(target.id) else { throw Failure.denied("Focus your browser first") }
    let before: LiveTabStrip<Tab>?
    var single = false
    let opens = op == .newTab || op == .reopenTab
    switch op {
    case .newTab, .reopenTab, .closeTab, .nextTab, .previousTab:
      let prior = try await Self.background { Self.tabBar(target.window) }
      before = prior.strip
      // A missing bar is taken for a single tab only when a second read agrees.
      single = prior.hidden ? try await Self.background { Self.tabBar(target.window).hidden } : false
      run.dispatchNote = before == nil && !single ? prior.stage : "Tab transition not confirmed"
    case .address, .find:
      before = try await Self.background { Self.tabs(target.window) }
    default: before = nil
    }
    // Command-W may close a window when the last tab is selected.
    if op == .closeTab {
      guard !single, before?.tabs.count != 1 else {
        throw Failure.denied("I see only one tab in this window. Say “close this window” to close it")
      }
      guard let before, before.tabs.count > 1,
        run.initialBinding.map({ $0.selectedTab == before.selected }) != false
      else { throw Failure.denied("Keep another tab open and the same tab selected") }
    }
    // Back and Forward change the selected tab's document: its page before
    // the key, to compare with after it. Only a page that finished loading:
    // a loading page can still change its own address (a redirect).
    let history = op == .back || op == .forward
    let page: (tab: Tab?, area: AXNode, address: String)? = history ? try await Self.background {
      Self.pageAddress(in: target.window, loading: false).map { (Self.tabs(target.window)?.selected, $0.area, $0.address) }
    } : nil
    let combo = Self.browserShortcut(op)
    // Cmd-Up/Down moves a caret in an editor instead of scrolling the page.
    let pageJump = op == .top || op == .bottom
    try await shortcut(combo.key, combo.flags, target, run, field: pageJump) {
      if let before {
        guard let current = Self.tabs(target.window), current.selected == before.selected,
          current.tabs == before.tabs, (try? target.ready()) == true else { return false }
      }
      return !pageJump || target.focus.map { !$0.isText && !$0.role.isEmpty } == true
    }
    if op == .address || op == .find {
      let kind: Search = op == .address ? .web : .page
      guard let field = try await searchField(kind, target) else {
        throw Failure.uncertain("I couldn’t verify the browser field")
      }
      let input = Target(app: target.app, id: target.id, root: target.root, window: target.window,
                         focus: field, document: target.document)
      try await indicateSelection(field, in: input, run) { Self.searchRole(kind, field) }
      // The selection indicator is optional. Its absence or a stale hit cannot prove focus.
      guard try await Self.background({
        guard Self.searchRole(kind, field), Self.sameTab(before?.selected, in: target.window) else { return false }
        return try input.ready(field: true)
      }) else { throw Failure.uncertain("The browser field changed") }
      try run.require(target.app)
      run.verified = true
    } else if (opens && single) || before.map({ opens || $0.tabs.count > 1 }) == true {
      // Safari's tab bar updates its accessibility tree after the close or
      // open animation: 350 ms missed a closed tab (0.2.38). Bounded, and it
      // returns as soon as the transition shows.
      let wasSingle = single
      var gone = 0
      run.verified = try await Self.until(Self.tabTransitionWait) {
        let (confirmed, twice) = try await Self.background { () throws -> (Bool, Bool) in
          guard try target.ready(sameDocument: false) else { return (false, false) }
          let after = Self.tabBar(target.window)
          guard try target.ready(sameDocument: false) else { return (false, false) }
          return (LiveTabStrip.confirms(op, before: before, after: after.strip, hidden: after.hidden || wasSingle),
                  after.hidden || (op == .closeTab && (before?.crowded == true || after.strip?.crowded == true)))
        }
        // A bar that is gone must stay gone, and a crowded bar one tab
        // shorter: one reading can fall mid-animation.
        gone = confirmed && twice ? gone + 1 : 0
        return confirmed && (!twice || gone > 1)
      }
    } else if let page {
      // Proof: the same tab shows another document (a new web area) at
      // another address. No change (an empty history, a same-address entry,
      // a slow load) or an address the page rewrote itself (pushState, a
      // fragment) stays unproved.
      run.verified = try await Self.until(Self.historyWait) {
        try await Self.background {
          guard (try? target.ready(sameDocument: false)) == true, Self.sameTab(page.tab, in: target.window),
            let after = Self.pageAddress(in: target.window) else { return false }
          return Self.movedInHistory(from: page.address, to: after.address,
                                     newDocument: !CFEqual(page.area.element, after.area.element))
        }
      }
      if run.verified { try run.require(target.app) }
    }
  }

  static let tabTransitionWait = 1500
  static let historyWait = 1500

  nonisolated static func movedInHistory(from before: String, to after: String, newDocument: Bool) -> Bool {
    newDocument && after != before
  }

  enum Search { case web, page, finder }

  enum SearchRoute { case shortcut, focused, preserve }

  /// Reuse an already-bound search field. Never select a draft with a
  /// shortcut, and never inspect a value until the field's role is proven.
  nonisolated static func searchRoute(_ kind: Search, recognized: Bool,
    value: @autoclosure () -> String?, selected: @autoclosure () -> NSRange?,
    address: (String) -> Bool) -> SearchRoute {
    guard recognized else { return .shortcut }
    guard let text = value() else { return .preserve }
    if text.isEmpty { return .focused }
    guard kind == .web, selected() == NSRange(location: 0, length: text.utf16.count),
      address(text) else { return .preserve }
    return .focused
  }

  /// Match only actual search roles and known chrome, not arbitrary editable
  /// controls on web pages. Never send a Return to a page, chat or terminal.
  nonisolated static func searchRole(_ kind: Search, _ field: AXNode) -> Bool {
    let role = AXSearch.reportedRole(role: field.role, subrole: field.subrole)
    guard ["AXTextField", "AXSearchField", "AXComboBox"].contains(role),
      !field.isSecure, field.enabled, field.attr(kAXHiddenAttribute) as? Bool != true,
      let window = Target.child(field, kAXWindowAttribute) else { return false }
    let pid = field.pid
    var ancestor = Target.child(field, kAXParentAttribute)
    for _ in 0..<14 {
      guard let node = ancestor else { return false }
      let owner = node.role
      guard pid > 0, node.pid == pid, !["", "AXWebArea", "AXMenu", "AXMenuBar", "AXMenuItem"].contains(owner),
        !LiveControlQuery.dialog(owner, node.subrole, node.string("AXARIARole") ?? ""),
        node.attr(kAXModalAttribute) as? Bool != true, node.attr(kAXHiddenAttribute) as? Bool != true
      else { return false }
      if owner == "AXWindow" {
        guard CFEqual(window.element, node.element) else { return false }
        let id = field.identifier.lowercased()
        let name = [field.label, field.title, field.string("AXPlaceholderValue") ?? ""].map { $0.lowercased() }
        let address = ["web_browser_address_and_search_field", "urlbar-input"].contains(id)
          || name.contains { ["address and search bar", "smart search field", "search or enter address",
            "search or enter website name"].contains($0) }
        switch kind {
        case .web: return address
        case .finder: return role == "AXSearchField"
        case .page:
          // The same role is used to search history, bookmarks and other tabs.
          let labels = name.map { LiveControlQuery.normalized($0).trimmingCharacters(in: CharacterSet(charactersIn: ".… ")) }
          let explicit = ["find", "find in page", "find on page"]
          return !address && labels.contains(where: explicit.contains)
            && labels.allSatisfy { $0.isEmpty || $0 == "search" || explicit.contains($0) }
        }
      }
      ancestor = Target.child(node, kAXParentAttribute)
    }
    return false
  }

  private func searchField(_ kind: Search, _ target: Target) async throws -> AXNode? {
    var result: AXNode?
    _ = try await Self.until(650) {
      let found = try await Self.background { () -> AXNode? in
        guard try target.ready(sameDocument: kind != .finder) else { return nil }
        guard let field = Target.child(target.root, kAXFocusedUIElementAttribute),
          field.pid == target.app.processIdentifier, let owner = Target.child(field, kAXWindowAttribute),
          CFEqual(owner.element, target.window.element), Self.searchRole(kind, field) else { return nil }
        return field
      }
      result = found
      return found != nil
    }
    return result
  }

  nonisolated static func plainWebQuery(_ query: String) -> Bool {
    // An address bar accepts file paths and custom URL schemes, not just search terms.
    let clean = (query.removingPercentEncoding ?? query).trimmingCharacters(in: .whitespaces)
    guard !clean.isEmpty, !clean.contains("\\"), !clean.hasPrefix("/"), !clean.hasPrefix("~/"),
      clean.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
    return clean.range(of: #"^[a-z][a-z0-9+.-]*\s*:"#, options: [.regularExpression, .caseInsensitive]) == nil
  }

  /// The address holds the search: some engine's page for these words.
  nonisolated static func searched(_ query: String, address: String) -> Bool {
    func words(_ text: String) -> String { LiveControlQuery.normalized(text.replacingOccurrences(of: "+", with: " ")) }
    let wanted = words(query)
    return !wanted.isEmpty && URLComponents(string: address)?.queryItems?.contains { words($0.value ?? "") == wanted } == true
  }

  /// `visiting`: the query is this checked web address, for a blank tab.
  func search(_ kind: Search, _ query: String, _ run: Run, visiting: URL? = nil) async throws {
    guard !query.isEmpty, query.utf16.count <= (visiting == nil ? 512 : 2048),
      query.rangeOfCharacter(from: .controlCharacters) == nil,
      kind != .web || Self.plainWebQuery(query) || visiting?.absoluteString == query
    else { throw Failure.denied("Use a plain search phrase") }
    var expected = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    if kind == .finder && expected != Self.finderID {
      try await openApp("Finder", run)
      expected = Self.finderID
    }
    if kind == .web && !Self.browsers.contains(expected) {
      guard let scheme = URL(string: "https://example.invalid"), let app = await apps.defaultBrowser(for: scheme),
        Self.browsers.contains(app.id) else { throw Failure.unsupported("Open a browser first") }
      try await launch(app, run)
      expected = app.id
    }
    let target = try await front(run, waitForWindow: true)
    guard target.id == expected, kind == .finder ? target.id == Self.finderID : Self.browsers.contains(target.id)
    else { throw Failure.denied("Focus the intended search app") }
    let originalTab = try await Self.background {
      kind == .finder ? nil : Self.tabs(target.window)?.selected
    }
    let route = try await Self.background { () -> SearchRoute in
      guard let old = target.focus else { return .shortcut }
      return Self.searchRoute(kind, recognized: Self.searchRole(kind, old),
        value: old.value, selected: Self.selection(old), address: { Self.showsAddress($0, in: target.window) })
    }
    let field: AXNode
    switch route {
    case .preserve:
      throw Failure.denied("Keep the existing search or clear its field first")
    case .focused:
      guard let old = target.focus, try await Self.background({
        guard old.pid == target.app.processIdentifier, let owner = Target.child(old, kAXWindowAttribute),
          CFEqual(owner.element, target.window.element), Self.sameTab(originalTab, in: target.window)
          else { return false }
        return try target.ready(field: true)
      }) else { throw Failure.denied("The search field changed") }
      field = old
    case .shortcut:
      try await shortcut(kind == .web ? "l" : "f", .maskCommand, target, run) {
        Self.sameTab(originalTab, in: target.window) && (try? target.ready()) == true
      }
      guard let found = try await searchField(kind, target) else { throw Failure.uncertain("Search field not found") }
      field = found
    }
    let input = try await Self.background {
      Target(app: target.app, id: target.id, root: target.root, window: target.window, focus: field,
        document: kind == .finder ? nil : target.document)
    }
    try await indicateSelection(field, in: input, run) { Self.searchRole(kind, field) }
    try await perform(on: input, run, field: true) {
      guard Self.searchRole(kind, field), field.isSettable(kAXValueAttribute), let value = field.value,
        value.isEmpty || (kind == .web && Self.selection(field) == NSRange(location: 0, length: value.utf16.count)
          && Self.showsAddress(value, in: target.window)),
        Self.sameTab(originalTab, in: target.window), (try? input.ready(field: true)) == true,
        field.value == value else { return false }
      return field.set(kAXValueAttribute, query as CFString)
    }
    guard try await Self.until(450, test: {
      try await Self.background {
        try input.check(field: true, sameDocument: kind != .finder)
        guard Self.searchRole(kind, field), field.value == query,
          Self.sameTab(originalTab, in: target.window) else { return false }
        return try input.ready(field: true, sameDocument: kind != .finder)
      }
    }) else { throw Failure.uncertain("Check the search field") }
    if kind == .web {
      let prior = try await Self.background { Self.pageAddress(in: target.window) }
      try await shortcut("return", [], input, run, field: true) {
        Self.searchRole(.web, field) && Self.sameTab(originalTab, in: target.window)
          && field.value == query && (try? input.ready(field: true)) == true
      }
      // Proof: the same tab shows another page, for this address or these words.
      let shown = try await Self.untilPage(moveOn: { moreSteps || requestWaiting() }) {
        try await Self.background {
          // A new window can still be building its page: its address field already names the site.
          let headed = { visiting.map { Self.heading(to: $0, in: target.window) } ?? false }
          guard (try? target.ready(sameDocument: false)) == true, Self.sameTab(originalTab, in: target.window)
          else { return headed() ? .loading : .none }
          guard let page = Self.pageAddress(in: target.window), prior.map({ !CFEqual($0.area.element, page.area.element) }) != false,
            visiting.map({ Self.reachedSite($0, page.address as CFString) }) ?? Self.searched(query, address: page.address)
          else { return Self.pageLoading(target.window) || headed() ? .loading : .none }
          return .proved
        }
      }
      run.verified = shown == .proved
      if shown == .loading, visiting != nil { run.dispatchNote = LiveRouter.openingNote }
      if run.verified { try run.require(target.app) }
    } else { run.verified = true }
  }

  nonisolated static func selection(_ field: AXNode) -> NSRange? {
    guard let raw = field.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID()
    else { return nil }
    let value = raw as! AXValue
    var r = CFRange()
    guard AXValueGetType(value) == .cfRange, AXValueGetValue(value, .cfRange, &r),
      r.location >= 0, r.location != NSNotFound, r.length >= 0, r.length <= Int.max - r.location else { return nil }
    return NSRange(location: r.location, length: r.length)
  }

  nonisolated static func protectedLabel(_ value: String) -> Bool {
    let label = value.lowercased()
    return ["password", "passcode", "verification code", "terminal", "xterm", "shell prompt"].contains(where: label.contains)
  }

  /// Editors can embed shells in ordinary AXTextAreas. Do not inspect or
  /// retain field values when identifying a protected control.
  nonisolated static func editorRange(_ field: AXNode, copyOnly: Bool = false,
                                       in window: AXNode? = nil) -> NSRange? {
    guard !field.isSecure, field.enabled, copyOnly || field.isText else { return nil }
    var ancestor: AXNode? = field
    var reachedPage = false
    let attributes = window == nil ? nil : [kAXRoleAttribute, kAXSubroleAttribute, "AXARIARole",
      kAXHiddenAttribute, kAXEnabledAttribute, kAXModalAttribute, kAXParentAttribute] as CFArray
    for _ in 0..<32 {
      guard let node = ancestor, !Task.isCancelled else { return nil }
      if let window, let attributes {
        // One structural read per ancestor. Do not use a page or window title as an editor label.
        guard let (role, values) = Target.roleAndValues(node.element, attributes),
          LiveControlQuery.permitsEditorAncestor(role: role, subrole: values[1] as? String ?? "",
            aria: values[2] as? String ?? "", hidden: values[3] as? Bool,
            enabled: values[4] as? Bool, modal: values[5] as? Bool) else { return nil }
        if role == kAXWindowRole { return CFEqual(node.element, window.element) ? selection(field) : nil }
        if role == "AXWebArea" {
          guard !reachedPage else { return nil }
          reachedPage = true
        }
        if !reachedPage && (protectedLabel(node.identifier) || protectedLabel(node.label)) { return nil }
        let parent = values[6] as CFTypeRef
        guard CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
        ancestor = Target.bounded(AXNode(parent as! AXUIElement))
        continue
      }
      let role = node.role
      if role == kAXWindowRole || role == "AXWebArea" { return selection(field) }
      guard !role.isEmpty, !protectedLabel(node.identifier), !protectedLabel(node.label) else { return nil }
      ancestor = Target.child(node, kAXParentAttribute)
    }
    return nil
  }

  static let terminalApps = ["terminal", "iterm", "warp", "alacritty", "hyper", "kitty", "wezterm", "ghostty", "termius"]

  nonisolated static func shortcutGeneration(_ op: LiveAction.Edit, approvedPaste: Int?,
                                              current: @autoclosure () -> Int) throws -> Int? {
    switch op {
    case .paste:
      guard let approvedPaste, approvedPaste == current() else { throw Failure.denied("The clipboard changed. Say paste again.") }
      return approvedPaste
    case .copy, .cut: return current()
    default: return nil
    }
  }

  nonisolated static func navigationRange(_ op: LiveAction.Edit, count: Int?) -> NSRange? {
    guard let count, count >= 0, count < NSNotFound else { return nil }
    switch op {
    case .beginning: return NSRange(location: 0, length: 0)
    case .end: return NSRange(location: count, length: 0)
    case .selectAll: return NSRange(location: 0, length: count)
    default: return nil
    }
  }

  func edit(_ op: LiveAction.Edit, _ run: Run, pasteGeneration: Int? = nil) async throws {
    if op == .newLine { return try await insert("\n", replacing: false, run) }
    guard let combo = Self.editShortcut(op) else { throw Failure.unsupported("No shortcut available") }
    let target = try await front(run)
    guard !Self.terminalApps.contains(where: target.id.lowercased().contains),
      let field = target.focus else { throw Failure.denied("Focus the text you want to edit") }
    let (range, size) = try await Self.background { () throws -> (NSRange, Int?) in
      guard let range = Self.editorRange(field, copyOnly: op == .copy) else {
        throw Failure.denied("Focus a non-secure text editor")
      }
      let counted = [.beginning, .end, .selectAll, .paste].contains(op)
      return (range, counted ? field.attr(kAXNumberOfCharactersAttribute) as? Int : nil)
    }
    switch op {
    case .copy, .cut:
      guard range.length > 0 else { throw Failure.denied("Select the text first") }
    case .paste:
      guard range.length == 0 else { throw Failure.denied("Place the cursor without selecting text") }
    case .bold, .italic, .underline, .findReplace, .save:
      guard ["com.apple.TextEdit", "com.apple.Notes", "com.apple.iWork.Pages", "com.microsoft.Word"].contains(target.id)
      else { throw Failure.unsupported("Focus a supported document editor") }
    default: break
    }
    let prior = try Self.shortcutGeneration(op, approvedPaste: pasteGeneration, current: NSPasteboard.general.changeCount)
    let binding = run.binding
    let destination = Self.navigationRange(op, count: size)
    try await shortcut(combo.key, combo.flags, target, run, field: true, clipboardGeneration: prior) {
      switch op {
      case .copy, .cut, .paste, .bold, .italic, .underline:
        // A proof read can itself move focus or the range.
        return Self.acceptsWrite(Self.editorRange(field, copyOnly: op == .copy, in: target.window), at: range,
          unchanged: binding?.matchesSelection(field, range: range) == true &&
            (try? target.ready(field: true)) == true && Self.selection(field) == range &&
            (try? target.ready(field: true)) == true)
      case .beginning, .end, .selectAll:
        return (binding == nil || binding?.selection == range) &&
          (field.attr(kAXNumberOfCharactersAttribute) as? Int) == size &&
          (try? target.ready(field: true)) == true && Self.editorRange(field, in: target.window) == range &&
          (try? target.ready(field: true)) == true
      default:
        return Self.editorRange(field, in: target.window) == range && (try? target.ready(field: true)) == true
      }
    }
    if let destination {
      // Confirm only the range and editor size, without reading any text.
      run.verified = try await Self.until(250) {
        try run.require(target.app)
        return try await Self.background {
          // Check the owner even on an intermediate range. Once focus or
          // document identity changes, a later matching range is no proof.
          guard try target.ready(field: true) else { return false }
          let first = Self.selection(field)
          guard field.attr(kAXNumberOfCharactersAttribute) as? Int == size else {
            throw Failure.denied("The editor contents changed")
          }
          guard first == destination, Self.editorRange(field, in: target.window) == destination else { return false }
          return try target.ready(field: true)
        }
      }
    } else if op == .paste, let size {
      // Something as long as the caret moved went in at the caret. Never
      // reads the clipboard or the text.
      run.verified = try await Self.until(250) {
        try run.require(target.app)
        return try await Self.background {
          guard let now = Self.editorRange(field, in: target.window),
            Self.pasted(at: range, size: size, now: now, count: field.attr(kAXNumberOfCharactersAttribute) as? Int)
          else { return false }
          return try target.ready(field: true, sameDocument: false)
        }
      }
    } else if let prior, op != .paste {
      run.verified = try await Self.until(250) {
        try run.require(target.app)
        guard NSPasteboard.general.changeCount != prior else { return false }
        return try await Self.background {
          try target.check(field: true)
          let expected = op == .copy ? range : NSRange(location: range.location, length: 0)
          guard Self.editorRange(field, copyOnly: op == .copy, in: target.window) == expected else { return false }
          return try target.ready(field: true)
        }
      }
    }
  }

  nonisolated static func pasted(at before: NSRange, size: Int, now: NSRange, count: Int?) -> Bool {
    guard before.length == 0, now.length == 0, let count else { return false }
    return now.location > before.location && now.location - before.location == count - size
  }

  /// Match only the inserted span. Do not store the field value, replace an
  /// existing selection unless asked, or retry an ambiguous insertion.
  nonisolated static func inserted(_ text: String, in field: AXNode, at index: Int,
                                   target: Target, page: AXNode?,
                                   validateWeb: ((NSRange) throws -> Bool)? = nil) throws -> Bool {
    let length = text.utf16.count
    guard index >= 0, length <= Int.max - index else { return false }
    let end = NSRange(location: index + length, length: 0)
    func ownsSpan() throws -> Bool {
      try target.check(field: true, sameDocument: page != nil)
      if let page {
        guard let owner = webOwner(field), CFEqual(owner.element, page.element) else {
          throw Failure.uncertain("The web page changed. Check the field before retrying")
        }
        guard selection(field) == end else { return false }
        return try validateWeb?(end) ?? true
      }
      // Native editing may change the window title. Recheck the field and exact
      // window after observing the range, without comparing the edited title.
      guard editorRange(field, in: target.window) == end else { return false }
      return try target.ready(field: true, sameDocument: false)
    }
    // A synchronous AX read can change the active document or editor. Recheck
    // ownership before accepting the echo or reading a fallback value.
    guard try ownsSpan() else { return false }
    if let actual = field.textSpan(at: index, length: length) {
      return try ownsSpan() && actual.utf16.elementsEqual(text.utf16)
    }
    guard try ownsSpan(), let content = field.value as NSString?, index <= content.length,
      length <= content.length - index, try ownsSpan() else { return false }
    return content.substring(with: NSRange(location: index, length: length)).utf16.elementsEqual(text.utf16)
  }

  nonisolated static func webOwner(_ field: AXNode) -> AXNode? {
    var next: AXNode? = field
    for _ in 0..<32 {
      guard let node = next, !Task.isCancelled else { return nil }
      switch node.role {
      case "AXWebArea": return node
      case "", "AXDialog", "AXSheet", "AXWindow": return nil
      default: next = Target.child(node, kAXParentAttribute)
      }
    }
    return nil
  }

  nonisolated static func safeWebText(_ text: String) -> Bool {
    guard !text.isEmpty, text.utf16.count <= 2000 else { return false }
    if text.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil { return true }
    return text.allSatisfy(DirectInsertion.printableWebKey)
  }

  // Keep only a process-local fingerprint of a reviewed selection. A missing or
  // clipped read cannot authorize replacement, even if both reads were missing.
  nonisolated static func selectionFingerprint(_ text: String?, _ range: NSRange) -> Int? {
    guard range.length > 0, let text, text.utf16.count == range.length else { return nil }
    var hash = Hasher()
    for unit in text.utf16 { hash.combine(unit) }
    return hash.finalize()
  }

  nonisolated static func matchesWriteProof(_ range: NSRange, initiallyEmpty: Bool,
      count: @autoclosure () -> Int?, selected: Int?, current: @autoclosure () -> Int?) -> Bool {
    if range.length > 0 { return selected != nil && selected == current() }
    return !initiallyEmpty || count() == 0
  }

  nonisolated static func acceptsWrite(_ observed: NSRange?, at expected: NSRange,
                                              unchanged: @autoclosure () -> Bool) -> Bool {
    observed == expected && unchanged()
  }

  // Never infer the position of a following scalar from the number of events posted.
  // A host may still be showing the preceding caret. Only that exact prior state may wait.
  private enum WebProgress { case ready, pending, changed }

  /// Ephemeral evidence for one bound browser insertion. A window title can
  /// lag the renderer, and two tabs can expose the same title and address.
  private struct WebDraft: @unchecked Sendable {
    let page: AXNode
    let tab: Tab?
    let address: Int?
    let beganEmpty: Bool

    static func address(_ page: AXNode) -> Int? {
      (page.attr(kAXURLAttribute) as? AnyHashable)?.hashValue
    }

    // Check the selected element directly between keys. If the browser does
    // not expose a reliable parent selection, use bounded strip discovery.
    func selected(in window: AXNode, complete: Bool) -> Bool {
      guard let tab else { return true }
      if !complete {
        let node = Target.bounded(AXNode(tab.element))
        if let group = Target.child(node, kAXParentAttribute),
          let current = Target.child(group, kAXValueAttribute),
          let owner = Target.child(node, kAXWindowAttribute), CFEqual(owner.element, window.element) {
          let children = group.attr(kAXSelectedChildrenAttribute) as? [AXUIElement] ?? []
          guard children.count <= 1, children.first.map({ CFEqual($0, tab.element) }) != false,
            CFEqual(current.element, tab.element), node.attr(kAXHiddenAttribute) as? Bool != true else { return false }
          let state = LiveSafariTabs.state(selected: node.attr(kAXSelectedAttribute), value: nil,
                                           identifier: node.identifier)
          return state == .on || state == .unknown
        }
      }
      return LiveNative.sameTab(tab, in: window)
    }

    func check(_ field: AXNode, target: Target, expected: NSRange, complete: Bool) throws -> Bool {
      guard let owner = LiveNative.webOwner(field), CFEqual(owner.element, page.element),
        page.attr(kAXElementBusyAttribute) as? Bool != true, Self.address(page) == address,
        selected(in: target.window, complete: complete),
        LiveNative.editorRange(field, in: target.window) == expected
      else { throw Failure.denied("The active page, draft, or selection changed") }
      if beganEmpty {
        // The renderer can publish a new caret before updating its UTF-16 count.
        // Wait within the existing deadline. Never post while either signal lags.
        guard let count = field.attr(kAXNumberOfCharactersAttribute) as? Int,
          count >= 0, count <= expected.location else { throw Failure.denied("The web draft changed") }
        if count < expected.location { return false }
      }
      try target.check(field: true)
      return true
    }
  }
  nonisolated private static func webProgress(_ observed: NSRange?, expected: NSRange,
                                             prior: NSRange?, sameDocument: Bool) -> WebProgress {
    guard sameDocument, let observed else { return .changed }
    if observed == expected { return .ready }
    return observed == prior && observed.length == 0 ? .pending : .changed
  }

  /// CPU-only fake field. The host mutates its selection or document immediately after a post.
  static func checkWriteBoundaries() {
    enum Change: CaseIterable { case stable, caret, selection, document }
    var escaped = 0
    for length in [1, 2, 12, 13] {
      let text = "🌍" + String(repeating: "a", count: length - 1)
      let scalars = Array(text.unicodeScalars)
      for change in Change.allCases {
        for after in 1...length {
          let initial = NSRange(location: 0, length: 0)
          var actual = initial, expected = initial, posts = 0, sameDocument = true
          var prior: NSRange?
          for scalar in scalars {
            guard webProgress(actual, expected: expected, prior: prior, sameDocument: sameDocument) == .ready else { break }
            posts += 1
            prior = expected
            expected = NSRange(location: String(text.unicodeScalars.prefix(posts)).utf16.count, length: 0)
            actual = NSRange(location: actual.location + String(scalar).utf16.count, length: 0)
            if posts == after {
              switch change {
              case .stable: break
              case .caret: actual.location = 0
              case .selection: actual.length = 1
              case .document: sameDocument = false
              }
            }
          }
          if posts != (change == .stable ? length : after) { escaped += 1 }
        }
      }
    }
    let selected = NSRange(location: 1, length: 3)
    let empty = NSRange(location: 0, length: 0)
    let original = selectionFingerprint("ABC", selected)
    for sample: String? in ["ABC", "XYZ", "AB", nil] {
      let allowed = matchesWriteProof(selected, initiallyEmpty: false, count: nil,
        selected: original, current: selectionFingerprint(sample, selected))
      precondition(allowed == (sample == "ABC"))
    }
    precondition(!matchesWriteProof(selected, initiallyEmpty: false, count: nil, selected: nil, current: nil))
    let one = NSRange(location: 0, length: 1)
    precondition(selectionFingerprint("\u{212B}", one) != selectionFingerprint("\u{00C5}", one))
    for count: Int? in [nil, 0, 1, -1, NSNotFound] {
      for known in [false, true] {
        precondition(matchesWriteProof(empty, initiallyEmpty: known, count: count,
          selected: nil, current: nil) == (!known || count == 0))
      }
    }
    precondition(webProgress(empty, expected: NSRange(location: 2, length: 0),
                             prior: empty, sameDocument: true) == .pending)
    precondition(webProgress(nil, expected: empty, prior: nil, sameDocument: true) == .changed)
    let replaced = acceptsWrite(selected, at: selected, unchanged: matchesWriteProof(selected,
      initiallyEmpty: false, count: nil, selected: original, current: selectionFingerprint("XYZ", selected)))
    let populated = acceptsWrite(empty, at: empty, unchanged: matchesWriteProof(empty,
      initiallyEmpty: true, count: 1, selected: nil, current: nil))
    precondition(escaped == 0 && !replaced && !populated,
      "Live input failures: \(escaped) extra post schedules, stale replacement \(replaced), stale empty field \(populated)")
  }

  /// WebKit can acknowledge an AXSelectedText write but leave the page unchanged.
  /// Use a single, process-bound text route from the outset. Never retry an
  /// uncertain write. Recheck the page, field and caret before each event.
  private func typeInPage(_ text: String, field: AXNode, page: AXNode, selection: NSRange,
                          target: Target, run: Run) async throws {
    guard Self.safeWebText(text), let source = CGEventSource(stateID: .privateState),
          selection.location >= 0, selection.location <= Int.max - text.utf16.count else {
      throw Failure.denied("Use one line of plain text in the web field")
    }
    source.localEventsSuppressionInterval = 0
    let pid = target.app.processIdentifier
    let keys = DirectInsertion.chatKeys(text)
    var posted = ""
    let binding = run.binding
    let proof = try await Self.background {
      let tab = binding?.selectedTab ?? Self.tabs(target.window)?.selected
      let empty = selection == NSRange(location: 0, length: 0) &&
        field.attr(kAXNumberOfCharactersAttribute) as? Int == 0
      return WebDraft(page: page, tab: tab, address: WebDraft.address(page), beganEmpty: empty)
    }
    var expected = selection
    var previous: NSRange?
    for start in stride(from: 0, to: keys.count, by: 12) {
      let stop = min(start + 12, keys.count)
      let batch = keys[start..<stop]
      for key in batch {
        let prior = previous, next = expected
        try run.require(target.app)
        try Self.requireKeyboard()
        guard try await Self.until(500, test: {
          try run.require(target.app)
          return try await Self.background {
            try target.check(field: true, sameDocument: false)
            guard field.isSettable(kAXSelectedTextAttribute) else { throw Failure.denied("The web field changed") }
            let observed = Self.selection(field)
            switch Self.webProgress(observed, expected: next, prior: prior,
                                    sameDocument: Target.fingerprint(target.window) == target.document) {
            case .pending: return false
            case .changed: throw Failure.denied("The web page or text selection changed")
            case .ready:
              guard prior != nil || binding?.matchesSelection(field, range: next) != false else {
                throw Failure.denied("The approved web field changed")
              }
              return try proof.check(field, target: target, expected: next, complete: prior == nil)
            }
          }
        }) else { throw Failure.uncertain("The web cursor did not advance") }
        guard let current = Target.child(target.root, kAXFocusedUIElementAttribute),
              CFEqual(field.element, current.element), Self.selection(field) == next else {
          throw Failure.denied("The web field or cursor changed")
        }
        try run.require(target.app)
        try Self.requireKeyboard()
        try run.willDispatch()
        InjectedInput.shared.begin()
        defer { InjectedInput.shared.end() }
        guard DirectInsertion.postPrintable(key, from: source, to: pid) else {
          throw Failure.uncertain("Check the web field before typing more")
        }
        previous = next
        expected = NSRange(location: next.location + String(key).utf16.count, length: 0)
      }
      run.didDispatch()
      // Include the last batch in the same exact-echo and ownership checks.
      if stop < keys.endIndex { posted.append(contentsOf: batch) }
      let prefix = stop == keys.endIndex ? text : posted
      guard try await Self.until(stop == keys.endIndex ? 450 : 500, test: {
        try run.require(target.app)
        return try await Self.background {
          try Self.inserted(prefix, in: field, at: selection.location, target: target, page: page) { end in
            try proof.check(field, target: target, expected: end, complete: true)
          }
        }
      }) else { throw Failure.uncertain("Check the web field before typing more") }
      try run.require(target.app)
    }
    run.verified = true
  }

  nonisolated static func acceptsInsertion(_ observed: NSRange, expected: NSRange?, replacing: Bool) -> Bool {
    observed == expected && (replacing ? observed.length > 0 : observed.length == 0)
  }

  func insert(_ text: String, replacing: Bool, _ run: Run, draftOnly: Bool = false) async throws {
    if LiveIntent.cardNumber(text) { throw Failure.denied("Live does not type card numbers. Type it yourself.") }
    let target = try await front(run)
    guard !Self.terminalApps.contains(where: target.id.lowercased().contains),
      !text.isEmpty, !replacing || run.binding != nil, let field = target.focus,
      let range = try await Self.background({ text == "\n" && field.role != kAXTextAreaRole ? nil : Self.editorRange(field) }),
      Self.acceptsInsertion(range, expected: run.binding == nil ? range : run.binding?.selection,
                            replacing: replacing) else {
      throw Failure.denied(replacing ? "Select text to replace" : "Place the cursor in a non-secure field without a selection")
    }
    // A pre-bound web editor must never fall back to a generic AX write.
    let binding = run.binding
    let pinnedPage = binding?.editorPage
    let page: AXNode?
    if let pinnedPage { page = pinnedPage }
    else if Self.browsers.contains(target.id) { page = try await Self.background { Self.webOwner(field) } }
    else { page = nil }
    if draftOnly {
      guard !replacing, let original = run.initialBinding, original.initiallyEmpty,
        original.bundleID == "com.openai.chat", target.id == original.bundleID,
        page == nil, DirectInsertion.chatEditor(target.id), LiveAction.insertDraft(text).isValid else {
        throw Failure.denied("Focus an empty Message field in ChatGPT first")
      }
    }
    if let page {
      return try await typeInPage(text, field: field, page: page, selection: range, target: target, run: run)
    } else if DirectInsertion.chatEditor(target.id) {
      guard !replacing, text.rangeOfCharacter(from: .controlCharacters) == nil else {
        throw Failure.denied("Use a single line in the chat composer")
      }
      try await Self.background {
        try target.check(field: true)
        if draftOnly {
          guard Self.editorRange(field, in: target.window) == range else { throw Failure.denied("The draft changed") }
        }
        guard Self.acceptsWrite(Self.selection(field), at: range,
          unchanged: binding?.matchesSelection(field, range: range) != false)
        else { throw Failure.denied("The chat cursor moved") }
        if draftOnly { try Self.checkFocusedDraft(target) }
      }
      try run.require(target.app)
      try run.willDispatch()
      let outcome = await DirectInsertion.deliver(text, to: target.app, boundField: field.element,
        insertionCaret: draftOnly ? nil : range.location) {
        run.allowed(target.id) && !run.userActive() && !Task.isCancelled
      }
      run.didDispatch()
      guard outcome == .inserted else {
        throw Failure.uncertain(run.userActive() ? LiveGuard.partlyForUser : "Check the chat field before retrying")
      }
    } else {
      guard try await Self.background({ field.isSettable(kAXSelectedTextAttribute) }) else {
        throw Failure.denied("Focus an editable field")
      }
      try await perform(on: target, run, field: true) {
        guard Self.acceptsWrite(Self.editorRange(field), at: range,
                unchanged: binding?.matchesSelection(field, range: range) ?? !replacing),
              let current = Target.child(target.root, kAXFocusedUIElementAttribute),
              CFEqual(current.element, field.element), Self.selection(field) == range,
              Self.editorRange(field, in: target.window) == range,
              binding?.matchesSelection(field, range: range) ?? !replacing,
              try target.ready(field: true), !Task.isCancelled else { return false }
        return field.set(kAXSelectedTextAttribute, text as CFString)
      }
    }
    run.verified = try await Self.until(450) {
      try run.require(target.app)
      let matched = try await Self.background {
        if draftOnly { try target.check(field: true) }
        guard try Self.inserted(text, in: field, at: range.location, target: target, page: page) else { return false }
        if !draftOnly { return true }
        let query = try LiveControlQuery("message", focus: true)
        guard field.attr(kAXNumberOfCharactersAttribute) as? Int == text.utf16.count,
          query.matches(role: field.role, names: [field.string(kAXTitleAttribute) ?? "",
            field.string(kAXDescriptionAttribute) ?? ""], hints: [field.identifier,
            field.string("AXDOMIdentifier") ?? "", field.string(kAXHelpAttribute) ?? "",
            field.string(kAXRoleDescriptionAttribute) ?? ""], inForm: false) else { return false }
        return try target.ready(field: true)
      }
      try run.require(target.app)
      return matched
    }
    if !run.verified { throw Failure.uncertain("Check the field before retrying") }
  }
}
