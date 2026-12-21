import AppKit
import FreefallClient
import FreefallCore

/// The router and executor both admit a small vocabulary of explicit navigation
/// labels. A matching name alone is insufficient: also check the role, owner,
/// visibility, semantics and (for links) destination. Never read editor values.
struct LiveControlQuery: Sendable {
  let label: String
  let focus: Bool

  init(_ name: String, focus: Bool) throws {
    let action: LiveAction = focus ? .focusField(name) : .click(name)
    guard action.isValid else { throw LiveNative.Failure.denied("Use an explicit navigation or search control") }
    label = name.lowercased()
    self.focus = focus
  }

  static func dialog(_ role: String, _ subrole: String, _ aria: String) -> Bool {
    ["AXDialog", "AXSystemDialog", "AXSheet", "AXAlert"].contains(role)
      || ["AXDialog", "AXSystemDialog", "AXApplicationDialog", "AXApplicationAlert", "AXApplicationAlertDialog"].contains(subrole)
      || ["alert", "alertdialog", "dialog"].contains(aria)
  }

  static func permitsEditorAncestor(role: String, subrole: String, aria: String,
                                    hidden: Bool?, enabled: Bool?, modal: Bool?) -> Bool {
    hidden != true && enabled != false && modal != true &&
      !["", "AXMenu", "AXMenuBar", "AXMenuItem"].contains(role) &&
      !AXSearch.isSecure(role: role, subrole: subrole) && !dialog(role, subrole, aria.lowercased())
  }

  static func normalized(_ value: String) -> String {
    value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }

  private static let unsafe = [
    "accept", "allow", "approve", "auth", "buy", "cancel", "cart", "checkout", "clear", "confirm",
    "connect", "consent", "credential", "delete", "deny", "disable", "discard", "dismiss", "download",
    "enable", "erase", "execute", "grant", "install", "invite", "login", "logout", "order", "passcode",
    "password", "payment", "permission", "post", "publish", "purchase", "remove", "reset", "save", "security",
    "send", "share", "signin", "signout", "signup", "submit", "subscribe", "token", "transfer", "upload",
    "verification", "verify", "wipe",
  ]

  static func risky(_ value: String) -> Bool {
    guard value.utf8.count <= 1024 else { return true }
    let compact = value.lowercased().filter { $0.isLetter || $0.isNumber }
    return unsafe.contains(where: compact.contains)
  }

  var emptyEditor: Bool { focus && (label == "empty editor" || label == "message") }

  /// AX frames in screen points. Require a tool directly below the editor.
  static func besideMessage(button: CGRect, message: CGRect, in window: CGRect) -> Bool {
    for rect in [window, message, button] {
      guard !rect.isInfinite, rect.origin.x.isFinite, rect.origin.y.isFinite,
            rect.size.width >= 1, rect.size.height >= 1,
            rect.maxX.isFinite, rect.maxY.isFinite,
            rect.maxX > rect.origin.x, rect.maxY > rect.origin.y else { return false }
    }
    let gap = button.minY - message.maxY
    return window.contains(message) && window.contains(button)
      && button.minX >= message.minX && button.maxX <= message.maxX
      && gap >= 0 && gap <= min(24, button.height)
  }

  func permitsEditor(in bundle: String) -> Bool {
    guard emptyEditor else { return true }
    if bundle == "com.apple.Safari" { return true }
    return label == "message" ? ["com.openai.chat", "com.openai.codex"].contains(bundle) : bundle == "com.apple.TextEdit"
  }

  func candidate(role: String, names: [String], inForm: Bool) -> Bool {
    if emptyEditor { return role == "AXTextArea" }
    let allowed = focus ? ["AXTextField", "AXSearchField", "AXComboBox"].contains(role)
      : !inForm && ["AXButton", "AXLink"].contains(role)
    // WebKit and empty fields may supply the name through a child or placeholder.
    return allowed && (names.isEmpty || names.contains { Self.normalized($0) == label })
  }

  func matches(role: String, names: [String], hints: @autoclosure () -> [String], inForm: Bool) -> Bool {
    guard candidate(role: role, names: names, inForm: inForm) else { return false }
    if emptyEditor && label == "empty editor" {
      return !names.contains(where: Self.risky) && !hints().contains(where: Self.risky)
    }
    guard !names.isEmpty else { return false }
    let visible = Set(names.map(Self.normalized).filter { !$0.isEmpty })
    return visible == [label] && !names.contains(where: Self.risky) && !hints().contains(where: Self.risky)
  }

  /// Observation only. This proof can never authorize moving or pressing.
  /// An overlay may cover the middle of a wide, already focused editor.
  func canConfirmFocus(sameField: Bool, count: Int?, selection: NSRange?,
                       center: CGPoint, edges: [CGPoint], visible: (CGPoint) -> Bool) -> Bool {
    guard emptyEditor, sameField, count == 0, selection == NSRange(location: 0, length: 0) else { return false }
    return visible(center) || (edges.count == 2 && edges[0] != edges[1] && edges.allSatisfy(visible))
  }

  func permitsDispatch(expanded: Bool?, current: Bool?) -> Bool {
    focus || current == expanded
  }

  static func webURL(_ raw: CFTypeRef?, relativeTo base: URL? = nil) -> URL? {
    let text = (raw as? URL)?.relativeString ?? (raw as? String)
    guard let text, text.utf8.count <= 4096, let decoded = text.removingPercentEncoding,
      !decoded.contains("\\"), decoded.rangeOfCharacter(from: .controlCharacters) == nil,
      let url = URL(string: text, relativeTo: base)?.absoluteURL, let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil else { return nil }
    if let base {
      guard base.scheme?.lowercased() == scheme, base.host?.lowercased() == host.lowercased(),
        base.port == url.port, !decoded.contains("%"), !risky(decoded), !risky(url.path),
        ["", "htm", "html"].contains(url.pathExtension.lowercased()) else { return nil }
      if let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
        guard query.allSatisfy({ item in
          ["page", "p", "offset"].contains(item.name) && item.value?.allSatisfy(\.isNumber) == true
        }) else { return nil }
      }
    }
    return url
  }
}

extension LiveNative {
  /// A floating companion or its listening bar can cover the middle of a
  /// wide editor. Use an edge only after an exact hit test on that field.
  nonisolated static func fieldProbes(_ frame: CGRect, in window: CGRect) -> [CGPoint] {
    guard !frame.isEmpty, !frame.isInfinite, !window.isEmpty,
      window.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return [] }
    let visible = frame.intersection(window)
    guard visible.width >= 72 else { return [] }
    let inset = min(32, visible.width / 5)
    return [visible.minX + inset, visible.maxX - inset].map { CGPoint(x: $0, y: frame.midY) }
  }

  /// Require a change from the pre-press URL to the exact approved link,
  /// including scheme, host, port, path, query and fragment. A title change
  /// alone, a redirect, or an already-open destination is not evidence.
  nonisolated static func reachedLink(from source: URL, to destination: URL, observed: CFTypeRef?) -> Bool {
    guard source.user == nil, source.password == nil,
      source.scheme?.lowercased() == destination.scheme?.lowercased(),
      source.host?.lowercased() == destination.host?.lowercased(), source.port == destination.port,
      !sameWebDocument(destination, source as CFURL) else { return false }
    return sameWebDocument(destination, observed)
  }

  nonisolated static func showsLoadedPage(_ destination: URL, in window: AXNode) -> Bool {
    (try? Control.pageMatches(in: window) { sameWebDocument(destination, $0) }) == true
  }

  /// The window's page is on the requested site (`reachedSite`). It may
  /// still be loading: a visit is checked for the navigation, and a heavy
  /// front page stays busy for seconds after it shows. `stale`: the page
  /// that was already on the site before the request is not proof of it.
  /// `anyPage`: as in `reachedSite`.
  nonisolated static func showsSite(_ destination: URL, in window: AXNode, stale: AXNode? = nil,
                                    anyPage: Bool = true) -> Bool {
    (try? Control.pageMatches(in: window, loading: true, area: { area in
      stale.map { !CFEqual($0.element, area.element) } ?? true
    }) { reachedSite(destination, $0, anyPage: anyPage) }) == true
  }

  /// The web area that already shows the requested site, if any. Any match
  /// counts, even one in an incomplete scan: this only ever withholds proof.
  nonisolated static func siteArea(_ destination: URL, in window: AXNode) -> AXNode? {
    var shown: AXNode?
    _ = try? Control.pageMatches(in: window, loading: true, area: { shown = $0; return true }) {
      reachedSite(destination, $0)
    }
    return shown
  }

  /// The web address of the window's one visible page and its web area.
  /// `loading`: a page that is still loading counts.
  nonisolated static func pageAddress(in window: AXNode, loading: Bool = true) -> (area: AXNode, address: String)? {
    var area: AXNode?
    var address: String?
    guard (try? Control.pageMatches(in: window, loading: loading, area: { area = $0; return true }) { raw in
      address = LiveControlQuery.webURL(raw)?.absoluteString
      return address != nil
    }) == true, let area, let address else { return nil }
    return (area, address)
  }

  /// The window has a page that is loading, or one with no address yet.
  nonisolated static func pageLoading(_ window: AXNode) -> Bool {
    var loading = false
    _ = try? Control.pageMatches(in: window, loading: true, area: { area in
      loading = loading || area.attr(kAXElementBusyAttribute) as? Bool == true
      return true
    }) { raw in
      loading = LiveControlQuery.webURL(raw) == nil
      return true
    }
    return loading
  }

  private struct Control: @unchecked Sendable {
    let node: AXNode
    let bounds: CGRect
    var point: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
    let role: String
    let web: AXNode?
    let origin: URL?
    let destination: URL?
    let expanded: Bool?
    // Retain the direct sibling sets from the last complete scan.
    // An unchanged hit point alone would miss a newly inserted duplicate.
    private struct Message {
      let node: AXNode
      let bounds: CGRect
      let groups: [(AXNode, NSSet)]

      init?(_ field: Control, button: Control) {
        node = field.node
        bounds = field.bounds
        guard let a = field.node.parent, let b = button.node.parent else { return nil }
        let parents = CFEqual(a.element, b.element) ? [a] : [a, b]
        groups = parents.map { ($0, NSSet(array: $0.children.map(\.element))) }
        guard groups.first?.1.contains(field.node.element) == true,
          groups.last?.1.contains(button.node.element) == true else { return nil }
      }

      var current: Bool {
        groups.allSatisfy { parent, peers in
          let children = parent.children
          return children.count == peers.count && NSSet(array: children.map(\.element)).isEqual(peers)
        }
      }
    }
    private var message: Message? = nil

    static func selection(node: AXNode, bounds: CGRect) -> Control {
      Control(node: node, bounds: bounds, role: node.role, web: nil,
              origin: nil, destination: nil, expanded: nil)
    }

    func revalidated(with current: Control) throws -> Control {
      let changed = Failure.denied("The original control changed")
      guard CFEqual(current.node.element, node.element) else { throw changed }
      if message == nil && current.message == nil { return self }
      guard let a = message, let b = current.message,
        CFEqual(a.node.element, b.node.element), a.bounds == b.bounds else { throw changed }
      // Keep the original press target, location and expansion state. The
      // full rescan may have ruled out a newly arrived unrelated sibling.
      var checked = self
      checked.message = b
      return checked
    }

    static func form(_ role: String, _ subrole: String, _ aria: String) -> Bool {
      role == "AXForm" || ["AXLandmarkForm", "AXLandmarkSearch"].contains(subrole)
        || ["form", "search"].contains(aria)
    }

    /// Navigation must be confined to the same web origin, and a link must
    /// expose a destination. A button inside a form may submit it.
    static func match(_ node: AXNode, role: String, name: String, description: String,
      inForm: Bool, web: AXNode?, origin: URL?, query: LiveControlQuery, window: CGRect,
      observingFocus: Bool = false) -> Control? {
      // Reject unrelated roles and explicit names using the batched AX snapshot.
      // Only potential matches need separate security, frame and hint reads.
      var names = [name, description].filter { !$0.isEmpty }
      guard query.candidate(role: role, names: names, inForm: inForm),
        !node.isSecure, node.enabled, let rect = node.frame, !rect.isEmpty,
        window.contains(CGPoint(x: rect.midX, y: rect.midY)) else { return nil }
      if query.emptyEditor {
        guard node.attr(kAXNumberOfCharactersAttribute) as? Int == 0,
              node.isSettable(kAXSelectedTextAttribute),
              !LiveNative.protectedLabel(node.identifier), !LiveNative.protectedLabel(node.label) else { return nil }
      } else if query.focus, names.isEmpty {
        names = [node.string("AXPlaceholderValue") ?? ""]
      } else if !query.focus, names.isEmpty {
        // WebKit may expose an anchor's name on its only static text child.
        let children = node.children
        if children.count == 1, let child = children.first, child.role == kAXStaticTextRole {
          names = [child.value ?? ""]
        }
      }
      guard query.matches(role: role, names: names, hints: [node.identifier, node.string("AXDOMIdentifier") ?? "",
          node.string(kAXHelpAttribute) ?? "", node.string(kAXRoleDescriptionAttribute) ?? ""], inForm: inForm)
      else { return nil }
      let raw = node.attr(kAXURLAttribute)
      var destination: URL?
      if role == "AXLink" || raw != nil {
        guard !query.focus, let origin, let url = LiveControlQuery.webURL(raw, relativeTo: origin) else { return nil }
        destination = url
      }
      guard query.focus ? (observingFocus || node.isSettable(kAXFocusedAttribute)) : node.actions.contains(kAXPressAction)
      else { return nil }
      return Control(node: node, bounds: rect, role: role, web: web, origin: origin,
        destination: destination, expanded: node.attr(kAXExpandedAttribute) as? Bool)
    }

    static func document(_ web: AXNode, _ window: AXNode) -> URL? {
      LiveControlQuery.webURL(web.attr(kAXURLAttribute)) ?? LiveControlQuery.webURL(window.attr(kAXDocumentAttribute))
    }

    /// WebKit can replace its AXWebArea during navigation while Safari keeps
    /// the old AXDocument on the window. Reacquire the top-level page through
    /// the same wrappers as the press lookup. Never enter the page or inspect
    /// its text. An incomplete or ambiguous page search supplies no proof.
    func reachedDestination(in target: Target, windowWasAtSource: Bool) throws -> Bool {
      guard let origin, let destination else { return false }
      if windowWasAtSource,
        LiveNative.reachedLink(from: origin, to: destination, observed: target.window.attr(kAXDocumentAttribute)) {
        return true
      }
      return try Self.pageMatches(in: target.window) {
        LiveNative.reachedLink(from: origin, to: destination, observed: $0)
      }
    }

    /// Shared by same-site clicks and approved direct URL opens. Safari puts
    /// the visible document beneath a tab group distinct from the tab strip.
    /// `loading`: a page that is still loading counts (its document is already the new one).
    /// `area`: a further test of the matching web area itself.
    static func pageMatches(in window: AXNode, loading: Bool = false, area: (AXNode) -> Bool = { _ in true },
                            matches: (CFTypeRef?) -> Bool) throws -> Bool {
      guard let bounds = window.frame else { return false }
      let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXHiddenAttribute, kAXChildrenAttribute,
        kAXModalAttribute, "AXARIARole"] as CFArray
      let deadline = ContinuousClock.now + .milliseconds(120)
      var pending = [(window, 0)]
      var visited = 0
      var found = false
      while let (node, depth) = pending.popLast() {
        try Task.checkCancellation()
        guard depth < 48, visited < 1600, ContinuousClock.now < deadline else { return false }
        visited += 1
        _ = Target.bounded(node)
        guard let (role, values) = Target.roleAndValues(node.element, attributes) else { return false }
        if values[2] as? Bool == true { continue }
        guard values[4] as? Bool != true, !LiveControlQuery.dialog(role, values[1] as? String ?? "", values[5] as? String ?? "")
        else { return false }
        if role == "AXWebArea" {
          guard !found, node.frame.map({ !$0.isEmpty && bounds.intersects($0) }) != false,
            loading || node.attr(kAXElementBusyAttribute) as? Bool != true else { return false }
          let observed = node.attr(kAXURLAttribute) ?? node.attr(kAXDocumentAttribute)
          guard matches(observed), area(node) else { return false }
          found = true
          continue
        }
        if AXNode.textRoles.contains(role) || ["AXMenu", "AXMenuBar", "AXImage", "AXStaticText",
          "AXScrollBar", "AXToolbar", "AXButton", "AXLink"].contains(role) { continue }
        if let children = values[3] as? [AXUIElement] {
          guard children.count + pending.count + visited <= 1600 else { return false }
          pending.append(contentsOf: children.map { (AXNode($0), depth + 1) })
        }
      }
      return found
    }

    /// Read structural attributes in one IPC per node. If the scan is
    /// incomplete we cannot claim uniqueness, so stop without dispatching.
    static func unique(_ query: LiveControlQuery, in target: Target, browser: Bool,
                       requiresMessage: Bool = false) throws -> Control {
      let incomplete = Failure.denied("I couldn’t check this window completely")
      guard let window = target.window.frame else { throw incomplete }
      let anchor = requiresMessage ? try LiveControlQuery("message", focus: true) : nil
      let misplaced = Failure.denied("Check the button below the empty Message field.")
      var message: Control?
      let deadline = ContinuousClock.now + .milliseconds(1100)
      let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXHiddenAttribute, kAXEnabledAttribute,
        kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute, kAXModalAttribute, "AXARIARole"] as CFArray
      var pending: [(AXNode, Int, AXNode?, URL?, Bool)] = [(target.window, 0, nil, nil, false)]
      var visited = 0
      var found: Control?
      while let (node, depth, parentWeb, parentOrigin, parentForm) = pending.popLast() {
        try Task.checkCancellation()
        guard depth < 48, visited < 1600, ContinuousClock.now < deadline else { throw incomplete }
        visited += 1
        _ = Target.bounded(node)
        guard let (role, values) = Target.roleAndValues(node.element, attributes) else { throw incomplete }
        let subrole = values[1] as? String ?? ""
        if values[2] as? Bool == true { continue }
        let aria = values[8] as? String ?? ""
        if values[7] as? Bool == true || LiveControlQuery.dialog(role, subrole, aria) {
          throw Failure.denied("Close the dialog first")
        }
        if values[3] as? Bool == false || AXSearch.isSecure(role: role, subrole: subrole)
          || ["AXMenu", "AXMenuBar", "AXImage", "AXStaticText", "AXScrollBar"].contains(role)
          || (browser && role == "AXToolbar") { continue }
        var web = parentWeb, origin = parentOrigin
        if role == "AXWebArea" {
          guard parentWeb == nil else { continue }
          if query.emptyEditor || requiresMessage, node.attr(kAXElementBusyAttribute) as? Bool == true { throw incomplete }
          web = node
          origin = document(node, target.window)
          guard !browser || origin != nil else { continue }
        }
        let inForm = parentForm || form(role, subrole, aria)
        // Count named fields before the geometry test. A second, filled or
        // unsafe Message field must never make a different field look unique.
        if let anchor, ["AXTextArea", "AXButton", "AXLink"].contains(role) {
          let name = values[4] as? String ?? "", description = values[5] as? String ?? ""
          let names = [name, description].map(LiveControlQuery.normalized)
          if role == "AXTextArea", names.contains(anchor.label) {
            guard message == nil, !inForm,
                  let field = match(node, role: role, name: name, description: description,
                    inForm: false, web: web, origin: origin, query: anchor, window: window, observingFocus: true)
            else { throw misplaced }
            message = field
          } else if role != "AXTextArea" {
            if names.contains(query.label) {
              // Do not filter out an unsafe twin and then press its peer.
              guard found == nil, role == "AXButton", !inForm,
                let button = match(node, role: role, name: name, description: description,
                  inForm: false, web: web, origin: origin, query: query, window: window),
                button.destination == nil else { throw misplaced }
              found = button
            } else if name.isEmpty && description.isEmpty {
              // A lone static child can name a generic navigation link. It
              // cannot establish the explicit button identity required here.
              let children = node.children
              if children.count == 1, let child = children.first, child.role == kAXStaticTextRole,
                LiveControlQuery.normalized(child.value ?? "") == query.label { throw misplaced }
            }
          }
          continue
        }
        if (!browser || web != nil), let item = match(node, role: role, name: values[4] as? String ?? "",
          description: values[5] as? String ?? "", inForm: inForm, web: web, origin: origin, query: query, window: window) {
          guard found == nil else { throw Failure.denied("More than one matching control is visible") }
          found = item
        }
        if AXNode.textRoles.contains(role) || role == "AXButton" || role == "AXLink" { continue }
        if let children = values[6] as? [AXUIElement] {
          guard children.count + pending.count + visited <= 1600 else { throw incomplete }
          pending.append(contentsOf: children.map { (AXNode($0), depth + 1, web, origin, inForm) })
        }
      }
      guard var found else { throw Failure.denied("No unique safe control with that label is visible") }
      if requiresMessage {
        guard let message, found.role == "AXButton", found.destination == nil,
          LiveControlQuery.besideMessage(button: found.bounds, message: message.bounds, in: window) else { throw misplaced }
        switch (found.web, message.web) {
        case (nil, nil): break
        case (let a?, let b?) where CFEqual(a.element, b.element): break
        default: throw misplaced
        }
        try message.verifyVisible(at: message.point, in: target, focus: false)
        guard let context = Message(message, button: found) else { throw misplaced }
        found.message = context
      }
      return found
    }

    /// A narrow floating panel can overlap a wide editor. Only use exposed
    /// points on the original field. Neither a different field nor a single
    /// exposed edge behind another app is sufficient evidence.
    func probe(in target: Target, focus: Bool) throws -> CGPoint {
      guard focus, bounds.width >= 72, let window = target.window.frame else { return point }
      let system = AXUIElementCreateSystemWide()
      let edges = LiveNative.fieldProbes(bounds, in: window)
      for location in [point] + edges {
        try Task.checkCancellation()
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(location.x), Float(location.y), &element) == .success,
          let element else { throw Failure.denied("macOS couldn’t verify the field") }
        let pid = AXNode(element).pid
        if pid == getpid() { continue }
        guard pid == target.app.processIdentifier || pid == web?.pid else {
          if location == point, edges.count == 2, target.app.isActive,
            let owner = NSRunningApplication(processIdentifier: pid),
            !owner.isActive, owner.activationPolicy == .accessory {
            try target.check()
            for edge in edges { try verifyVisible(at: edge, in: target, focus: true) }
            return edges[0]
          }
          throw Failure.denied("Move the pointer or overlay away from the field, then check focus.")
        }
        return location
      }
      throw Failure.denied("Move Sidekick away from the field")
    }

    /// Check the exact control, ancestor chain and document again at dispatch.
    /// The action is sent only to the AX element, never to a coordinate.
    func verifyVisible(at point: CGPoint, in target: Target, focus: Bool) throws {
      // Setting a timeout on the system-wide element would change the global
      // AX timeout for every Sidekick feature. This read runs off the UI actor.
      let system = AXUIElementCreateSystemWide()
      var hit: AXUIElement?
      guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
        let hit else { throw Failure.denied("macOS couldn’t verify the visible control") }
      var candidate = Target.bounded(AXNode(hit))
      let pid = target.app.processIdentifier, renderer = web?.pid
      guard candidate.pid == pid || (renderer != nil && candidate.pid == renderer) else {
        throw Failure.denied("Another app is covering the control")
      }
      var controlFound = false, webFound = web == nil
      let attributes = [kAXRoleAttribute, kAXSubroleAttribute, "AXARIARole", kAXParentAttribute,
        kAXModalAttribute, kAXHiddenAttribute] as CFArray
      for _ in 0..<48 {
        try Task.checkCancellation()
        if CFEqual(candidate.element, target.window.element) {
          guard controlFound else { throw Failure.denied("A different control is visible at that position") }
          guard webFound, Target.owns(appID: target.id, appPID: pid, controlPID: node.pid,
            webPID: renderer, sameWindow: true) else { throw Failure.denied("The control’s page or owner changed") }
          return
        }
        if CFEqual(candidate.element, node.element) { controlFound = true }
        guard let (role, values) = Target.roleAndValues(candidate.element, attributes) else { throw Failure.denied("Couldn’t inspect the control’s parent") }
        guard values[4] as? Bool != true, values[5] as? Bool != true else {
          throw Failure.denied("The control is hidden or inside a dialog")
        }
        let subrole = values[1] as? String ?? "", aria = values[2] as? String ?? ""
        guard !["AXMenu", "AXMenuBar", "AXMenuItem"].contains(role),
          !LiveControlQuery.dialog(role, subrole, aria), focus || !Self.form(role, subrole, aria) else {
          throw Failure.denied("This control belongs to a dialog or form")
        }
        if role == kAXWindowRole { throw Failure.denied("A different window is covering the control") }
        if role == "AXWebArea" {
          guard let web, CFEqual(candidate.element, web.element) else { throw Failure.denied("The visible web page changed") }
          webFound = true
        }
        let parent = values[3] as CFTypeRef
        guard CFGetTypeID(parent) == AXUIElementGetTypeID() else {
          throw Failure.denied("The control has no verifiable window parent")
        }
        candidate = Target.bounded(AXNode(parent as! AXUIElement))
      }
      throw Failure.denied("The control’s parent chain is too deep")
    }

    /// A heavy page stays busy for seconds after its links work: only
    /// typing (`settled`) waits for it to finish.
    func checkPage(_ tab: Tab?, in target: Target, settled: Bool = true) throws {
      guard let web else { return }
      guard !settled || web.attr(kAXElementBusyAttribute) as? Bool != true,
        Self.document(web, target.window) == origin, LiveNative.sameTab(tab, in: target.window)
      else { throw Failure.denied("The active tab or page changed") }
    }

    func dispatch(_ query: LiveControlQuery, at location: CGPoint, in target: Target, tab: Tab?) throws -> Bool {
      guard try probe(in: target, focus: query.focus) == location else {
        throw Failure.denied("The visible part of the control changed")
      }
      try verifyVisible(at: location, in: target, focus: query.focus)
      guard let window = target.window.frame, node.attr(kAXHiddenAttribute) as? Bool != true,
        Target.child(node, kAXWindowAttribute).map({ CFEqual($0.element, target.window.element) }) != false,
        node.role == role else { throw Failure.denied("The control is no longer visible") }
      guard web.map({ Self.document($0, target.window) == origin }) != false else {
        throw Failure.denied("The page changed while checking the control")
      }
      if let message {
        let field = message.node, anchor = try LiveControlQuery("message", focus: true)
        guard field.role == "AXTextArea", web?.attr(kAXElementBusyAttribute) as? Bool != true, message.current,
              let current = Self.match(field, role: field.role, name: field.title, description: field.label,
                inForm: false, web: web, origin: origin, query: anchor, window: window, observingFocus: true),
              current.bounds == message.bounds,
              LiveControlQuery.besideMessage(button: bounds, message: current.bounds, in: window)
        else { throw Failure.denied("The Message field changed") }
        try current.verifyVisible(at: current.point, in: target, focus: false)
        try verifyVisible(at: location, in: target, focus: false)
      }
      guard let fresh = Self.match(node, role: role, name: node.title, description: node.label,
        inForm: false, web: web, origin: origin, query: query, window: window),
        fresh.destination == destination else { throw Failure.denied("The control’s label or destination changed") }
      // Hover or another action may have already toggled the button.
      guard query.permitsDispatch(expanded: expanded, current: fresh.expanded) else {
        throw Failure.denied("The control’s expanded state changed")
      }
      guard fresh.bounds == bounds, bounds.contains(location), window.contains(location)
      else { throw Failure.denied("The control moved") }
      try checkPage(tab, in: target, settled: query.focus)
      try target.check()
      try Task.checkCancellation()
      guard LivePointer.isAt(location) else { throw CancellationError() }
      return query.focus ? node.set(kAXFocusedAttribute, kCFBooleanTrue) : node.perform(kAXPressAction)
    }
  }

  private nonisolated static func alreadyFocused(_ control: Control, query: LiveControlQuery,
    target: Target, tab: Tab?, browser: Bool) throws -> Bool {
    // A focused search field needs no pointer movement or second focus
    // event. Check the actual hit and owner, including for web content.
    if query.focus, !query.emptyEditor, let field = target.focus,
       CFEqual(field.element, control.node.element),
       field.attr(kAXFocusedAttribute) as? Bool == true {
      let point = try control.probe(in: target, focus: true)
      try control.verifyVisible(at: point, in: target, focus: true)
      try control.checkPage(tab, in: target)
      try target.check(field: true)
      guard let window = target.window.frame, field.role == control.role,
        field.attr(kAXFocusedAttribute) as? Bool == true,
        let fresh = Control.match(field, role: control.role, name: field.title, description: field.label,
          inForm: false, web: control.web, origin: control.origin, query: query, window: window, observingFocus: true),
        fresh.bounds == control.bounds
      else { throw Failure.denied("The focused control changed") }
      try target.check(field: true)
      return true
    }
    if query.emptyEditor, let field = target.focus, let window = target.window.frame,
       CFEqual(field.element, control.node.element),
       query.canConfirmFocus(sameField: field.attr(kAXFocusedAttribute) as? Bool == true,
         count: field.attr(kAXNumberOfCharactersAttribute) as? Int, selection: Self.editorRange(field),
         center: control.point, edges: Self.fieldProbes(control.bounds, in: window),
         visible: { (try? control.verifyVisible(at: $0, in: target, focus: true)) != nil }) {
      // The requested state already holds. Validate again after the hit tests.
      try target.check(field: true)
      if query.label == "message" {
        // An editor can be relabeled or duplicated without losing focus.
        let fresh = try Control.unique(query, in: target, browser: browser)
        guard CFEqual(fresh.node.element, field.element) else { throw Failure.denied("The Message field changed") }
      }
      guard field.frame == control.bounds, field.attr(kAXNumberOfCharactersAttribute) as? Int == 0,
            Self.editorRange(field) == NSRange(location: 0, length: 0),
            field.attr(kAXFocusedAttribute) as? Bool == true
      else { throw Failure.denied("The empty editor changed") }
      try control.checkPage(tab, in: target)
      try target.check(field: true)
      return true
    }
    return false
  }

  nonisolated static func checkFocusedDraft(_ target: Target) throws {
    try target.check(field: true)
    let query = try LiveControlQuery("message", focus: true)
    let control = try Control.unique(query, in: target, browser: false)
    guard try alreadyFocused(control, query: query, target: target, tab: nil, browser: false) else {
      throw Failure.denied("Keep the empty Message field in focus")
    }
  }

  func control(named name: String, focus: Bool, _ run: Run) async throws {
    let query = try LiveControlQuery(name, focus: focus)
    let target = try await front(run, waitForWindow: true)
    let requiresMessage = run.requiresMessage
    if requiresMessage {
      guard !focus, LiveAction.messageButton(name).isValid, ["com.openai.chat", "com.openai.codex"].contains(target.id)
      else { throw Failure.denied("Keep the intended chat and its Message field in front.") }
    }
    guard !Self.terminalApps.contains(where: target.id.lowercased().contains)
    else { throw Failure.denied("Use a regular app or browser window") }
    if !query.permitsEditor(in: target.id) {
      throw Failure.denied(query.label == "message" ? "Use an empty Message field in ChatGPT, Codex or Safari."
        : "Focus an empty TextEdit document or Safari page editor.")
    }
    let browser = Self.browsers.contains(target.id)
    let tab = try await Self.background {
      browser ? Self.tabs(target.window)?.selected : nil
    }
    let (control, windowWasAtSource, location) = try await Self.background { () throws -> (Control, Bool, CGPoint?) in
      try target.check()
      let control = try Control.unique(query, in: target, browser: browser, requiresMessage: requiresMessage)
      if try Self.alreadyFocused(control, query: query, target: target, tab: tab, browser: browser) {
        return (control, false, nil)
      }
      let initial = control.destination != nil && control.origin.map {
        Self.sameWebDocument($0, target.window.attr(kAXDocumentAttribute))
      } == true
      let location = try control.probe(in: target, focus: focus)
      try control.verifyVisible(at: location, in: target, focus: focus)
      try target.check()
      return (control, initial, location)
    }
    guard let location else {
      try run.require(target.app)
      run.verified = true
      return
    }
    try await approach(location, in: target, run)
    // A full uniqueness scan may take longer than a frame. Recheck the run's
    // grant after the scan, at the original single-shot dispatch boundary.
    let checked = try await Self.background {
      try target.check()
      let current = try Control.unique(query, in: target, browser: browser, requiresMessage: requiresMessage)
      return try control.revalidated(with: current)
    }
    guard LivePointer.isAt(location) else { throw CancellationError() }
    try await perform(on: target, run) { try checked.dispatch(query, at: location, in: target, tab: tab) }
    try run.require(target.app)
    if focus {
      run.verified = try await Self.until(500) {
        try run.require(target.app)
        let confirmed = try await Self.background { () throws -> CGPoint? in
          guard try target.ready(), let field = Target.child(target.root, kAXFocusedUIElementAttribute),
            CFEqual(field.element, control.node.element), field.role == control.role,
            field.attr(kAXFocusedAttribute) as? Bool != false, let frame = target.window.frame,
            let current = Control.match(field, role: control.role, name: field.title, description: field.label,
              inForm: false, web: control.web, origin: control.origin, query: query,
              window: frame, observingFocus: true) else { return nil }
          if query.emptyEditor, Self.editorRange(field) != NSRange(location: 0, length: 0) { return nil }
          // Focus can scroll the editor. Confirm it at its current location
          // before displaying a feedback panel over that location.
          let point = try current.probe(in: target, focus: true)
          try current.verifyVisible(at: point, in: target, focus: true)
          try current.checkPage(tab, in: target)
          let focused = Target(app: target.app, id: target.id, root: target.root, window: target.window,
                               focus: field, document: target.document)
          return try focused.ready(field: true) ? point : nil
        }
        guard let confirmed else { return false }
        try run.require(target.app)
        onPing?(confirmed)
        return true
      }
      guard run.verified else { throw Failure.uncertain("Check the focused field") }
      return
    }
    onPing?(location)
    guard control.destination != nil || control.expanded != nil else { return }
    run.verified = try await Self.until(control.destination == nil ? 500 : 1200) {
      try run.require(target.app)
      return try await Self.background {
        guard try target.ready(sameDocument: false) else { return false }
        if control.destination != nil {
          guard try control.reachedDestination(in: target, windowWasAtSource: windowWasAtSource) else { return false }
          guard Self.sameTab(tab, in: target.window) else { return false }
          return try target.ready(sameDocument: false)
        }
        if let before = control.expanded {
          guard control.node.attr(kAXExpandedAttribute) as? Bool == !before,
            control.node.attr(kAXHiddenAttribute) as? Bool != true,
            Target.child(control.node, kAXWindowAttribute).map({ CFEqual($0.element, target.window.element) }) != false
          else { return false }
          guard (try? control.checkPage(tab, in: target, settled: false)) != nil else { return false }
          return try target.ready()
        }
        return false
      }
    }
  }

  private func approach(_ location: CGPoint, in target: Target, _ run: Run) async throws {
    try run.require(target.app)
    try await LivePointer.approach(location) {
      run.allowed(target.id) && !target.app.isTerminated && target.app.isActive &&
        NSWorkspace.shared.frontmostApplication == target.app
    }
    try run.require(target.app)
  }

  /// A keyboard shortcut or Finder reveal already selected this item. Show
  /// its location only when the exact native control is exposed. No press or
  /// click feedback is implied, and an offscreen result stays offscreen.
  func indicateSelection(_ node: AXNode, in target: Target, _ run: Run,
                         matches: @escaping @Sendable () -> Bool) async throws {
    let exposed = try await Self.background { () throws -> (Control, CGPoint)? in
      try target.check(field: true)
      guard matches(), node.pid == target.app.processIdentifier, !node.isSecure,
            let rect = node.frame, rect.width > 1, rect.height > 1,
            target.window.frame?.contains(CGPoint(x: rect.midX, y: rect.midY)) == true else { return nil }
      let selection = Control.selection(node: node, bounds: rect)
      guard let p = try? selection.probe(in: target, focus: true),
            (try? selection.verifyVisible(at: p, in: target, focus: true)) != nil else { return nil }
      return (selection, p)
    }
    try Task.checkCancellation()
    guard let (selection, point) = exposed else { return }
    try await approach(point, in: target, run)
    try await Self.background {
      try target.check(field: true)
      guard node.role == selection.role, node.frame == selection.bounds, matches()
        else { throw Failure.uncertain("The selected item changed") }
      try selection.verifyVisible(at: point, in: target, focus: true)
      guard LivePointer.isAt(point) else { throw CancellationError() }
    }
    try run.require(target.app)
  }
}
