import AppKit
import FreefallClient

/// Commands that affect tabs can reuse the same window, title, URL and even
/// focused control. Require an actual tab identity transition for verification.
struct LiveTabStrip<ID: Hashable & Sendable>: Sendable {
  let tabs: [ID]
  let selected: ID
  /// Safari is recycling the elements of tabs scrolled out of view, so only
  /// the count and the selected position are the same tab from read to read.
  let crowded: Bool

  init?(_ tabs: [ID], selected: ID, crowded: Bool = false) {
    guard !tabs.isEmpty, tabs.count <= 128, tabs.contains(selected), Set(tabs).count == tabs.count else { return nil }
    self.tabs = tabs
    self.selected = selected
    self.crowded = crowded
  }

  func confirms(_ op: LiveAction.Browser, after: Self) -> Bool {
    if crowded || after.crowded {
      guard let from = tabs.firstIndex(of: selected), let to = after.tabs.firstIndex(of: after.selected) else { return false }
      let n = tabs.count
      switch op {
      case .newTab: return after.tabs.count == n + 1 && (to == from + 1 || to == n)
      case .reopenTab: return after.tabs.count == n + 1  // it returns to its old place
      // The next tab can take over the closed one's element: `browser` reads this twice.
      case .closeTab: return after.tabs.count == n - 1
      case .nextTab: return n > 1 && after.tabs.count == n && to == (from + 1) % n
      case .previousTab: return n > 1 && after.tabs.count == n && to == (from + n - 1) % n
      default: return false
      }
    }
    switch op {
    case .newTab, .reopenTab:
      return !tabs.contains(after.selected) && after.tabs.filter { $0 != after.selected } == tabs
    case .closeTab:
      return tabs.filter { $0 != selected } == after.tabs
    case .nextTab, .previousTab:
      guard tabs.count > 1, tabs == after.tabs, let index = tabs.firstIndex(of: selected) else { return false }
      return after.selected == tabs[(index + (op == .nextTab ? 1 : tabs.count - 1)) % tabs.count]
    default: return false
    }
  }

  /// Safari hides its tab bar while a window has a single tab. The bar
  /// appears with the second tab and goes with the second to last.
  static func confirms(_ op: LiveAction.Browser, before: Self?, after: Self?, hidden: Bool) -> Bool {
    if let before, let after { return before.confirms(op, after: after) }
    guard hidden else { return false }
    switch op {
    case .newTab: return before == nil && after?.tabs.count == 2 && after?.selected == after?.tabs.last
    case .reopenTab: return before == nil && after?.tabs.count == 2
    case .closeTab: return after == nil && before?.tabs.count == 2
    default: return false
    }
  }
}

/// Safari's identifiers include transient layout and selection flags. Use
/// just the component name to recognize the control, never as tab identity.
enum LiveSafariTabs {
  /// The window was read completely and shows no tab bar: it has one tab.
  static let hidden = "Safari shows no tab bar"

  enum State { case on, off, unknown, invalid }

  static func marker(_ identifier: String, _ name: String) -> Bool {
    identifier == name || identifier.hasPrefix(name + "?")
  }

  static func isTab(_ role: String, identifier: String) -> Bool {
    ["AXRadioButton", "AXTab", "AXTabButton", "AXButton"].contains(role) && marker(identifier, "TabBarTab")
  }

  private static func signal(_ raw: Any?) -> State {
    guard let raw else { return .unknown }
    if let number = raw as? NSNumber {
      if number == 1 { return .on }
      if number == 0 { return .off }
      return .invalid
    }
    if let text = raw as? String {
      switch text.lowercased() {
      case "on", "true", "1": return .on
      case "off", "false", "0": return .off
      default: return .invalid
      }
    }
    // Batched AX reads report unsupported attributes as individual AX errors.
    if CFGetTypeID(raw as CFTypeRef) == AXValueGetTypeID() {
      let value = raw as! AXValue
      var error = AXError.failure
      if AXValueGetType(value) == .axError, AXValueGetValue(value, .axError, &error),
        error == .attributeUnsupported || error == .noValue { return .unknown }
    }
    return .invalid
  }

  static func state(selected: Any?, value: Any?) -> State {
    let a = signal(selected), b = signal(value)
    if a == .unknown { return b }
    if b == .unknown || a == b { return a }
    return .invalid
  }

  static func state(selected: Any?, value: Any?, identifier: String) -> State {
    let exposed = state(selected: selected, value: value)
    guard marker(identifier, "TabBarTab"), let query = identifier.split(separator: "?", maxSplits: 1).last
    else { return exposed }
    let flags = query.split(separator: "&").filter { $0.hasPrefix("isActive=") }
    guard flags.count == 1, let flag = flags.first else { return flags.isEmpty ? exposed : .invalid }
    let hinted: State
    switch flag {
    case "isActive=true": hinted = .on
    case "isActive=false": hinted = .off
    default: return .invalid
    }
    return exposed == .unknown || exposed == hinted ? hinted : .invalid
  }

  static func resolve<ID>(_ controls: [(ID, State)], declared: ID?, crowded: Bool = false) -> LiveTabStrip<ID>? {
    guard controls.allSatisfy({ $0.1 == .on || $0.1 == .off }) else { return nil }
    let active = controls.filter { $0.1 == .on }
    guard active.count == 1, let selected = active.first?.0, declared == nil || declared == selected else { return nil }
    return LiveTabStrip(controls.map { $0.0 }, selected: selected, crowded: crowded)
  }
}

extension LiveNative {
  typealias Tab = ElementID
  struct ElementID: @unchecked Sendable, Hashable {
    let element: AXUIElement
    static func == (l: Self, r: Self) -> Bool { CFEqual(l.element, r.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
  }

  private struct TabGroup {
    let node: AXNode
    let native: [AXUIElement]?
    let safariBar: Bool
  }

  /// Inspect browser chrome only. In particular, never traverse an AXWebArea
  /// or a generic tab group wrapped around the visible page.
  private nonisolated static func tabGroup(in window: AXNode, deadline: ContinuousClock.Instant,
                                            stage: (String) -> Void) -> TabGroup? {
    let pid = window.pid
    guard pid > 0 else { return nil }
    let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    let safari = bundle == "com.apple.Safari" || bundle == "com.apple.SafariTechnologyPreview"
    if safari {
      // Safari exposes its tab bar as a direct peer of the toolbar. Avoid
      // walking unrelated (occasionally stale) extension and toolbar views.
      stage("Safari window controls unavailable")
      for attribute in [kAXChildrenAttribute, "AXChildrenInNavigationOrder"] {
        guard let peers = window.attr(attribute) as? [AXUIElement], !peers.isEmpty, peers.count <= 120 else { continue }
        var match: AXNode?
        for peer in peers {
          guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
          let node = Target.bounded(AXNode(peer))
          guard node.pid == pid, LiveSafariTabs.marker(node.identifier, "TabBar") else { continue }
          stage("Safari tab bar ambiguous")
          guard match == nil, node.role != "AXWebArea" else { return nil }
          if node.attr(kAXHiddenAttribute) as? Bool == true { stage(LiveSafariTabs.hidden); return nil }
          match = node
        }
        if let match {
          let native = match.attr(kAXTabsAttribute) as? [AXUIElement]
          return TabGroup(node: match, native: native?.isEmpty == false ? native : nil, safariBar: true)
        }
      }
      stage("No direct Safari tab bar")
    }
    let attributes = [kAXRoleAttribute, kAXHiddenAttribute] as CFArray
    var pending = [window], index = 0
    var found: TabGroup?
    while index < pending.count {
      guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
      let node = Target.bounded(pending[index])
      index += 1
      if node.pid != pid { continue }
      guard let (kind, values) = Target.roleAndValues(node.element, attributes) else { return nil }
      if values[1] as? Bool == true { continue }
      let bar = safari && [kAXTabGroupRole, "AXGroup"].contains(kind)
        && LiveSafariTabs.marker(node.identifier, "TabBar")
      if kind == kAXTabGroupRole || bar {
        let controls = node.attr(kAXTabsAttribute) as? [AXUIElement]
        // Safari also uses an unmarked tab group for its document. Its
        // descendants are page content, not the native tab selection.
        if safari && !bar { continue }
        guard controls?.isEmpty == false || bar else { continue }
        guard found == nil else { return nil }
        found = TabGroup(node: node, native: controls?.isEmpty == false ? controls : nil, safariBar: bar)
      } else if ["AXWindow", "AXGroup", "AXToolbar", "AXSplitGroup", "AXScrollArea", "AXLayoutArea"].contains(kind),
        let children = node.attr(kAXChildrenAttribute) as? [AXUIElement] {
        guard children.count + pending.count <= 120 else { return nil }
        pending.append(contentsOf: children.map(AXNode.init))
      }
    }
    if safari && found == nil && index > 1 { stage(LiveSafariTabs.hidden) }
    return found
  }

  nonisolated static func tabs(_ window: AXNode, stage: (String) -> Void = { _ in }) -> LiveTabStrip<Tab>? {
    let deadline = ContinuousClock.now + .milliseconds(80)
    stage("Tab bar unavailable")
    guard let group = tabGroup(in: window, deadline: deadline, stage: stage) else { return nil }
    stage("Inconsistent tab selection")
    let selected = Target.child(group.node, kAXValueAttribute).map { Tab(element: $0.element) }
    let children = group.node.attr(kAXSelectedChildrenAttribute) as? [AXUIElement] ?? []
    guard children.count <= 1 else { return nil }
    let child = children.first.map { Tab(element: $0) }
    guard selected == nil || child == nil || selected == child else { return nil }
    let declared = selected ?? child
    if !group.safariBar, let controls = group.native, let declared {
      stage("Unrecognized selected tab")
      return LiveTabStrip(controls.map { Tab(element: $0) }, selected: declared)
    }

    // Some Safari versions expose neither AXTabs nor an AX element as the
    // group value. Only accept immediate, marked tabs of Safari's own TabBar.
    stage("Tab controls unavailable")
    guard group.safariBar, let items = group.native ?? (group.node.attr(kAXChildrenAttribute) as? [AXUIElement]),
      !items.isEmpty, items.count <= 144 else { return nil }
    var controls = [(Tab, LiveSafariTabs.State)]()
    let identity = [kAXRoleAttribute, kAXIdentifierAttribute, kAXHiddenAttribute] as CFArray
    let selection = [kAXSelectedAttribute, kAXValueAttribute] as CFArray
    let pid = window.pid
    var crowded = false
    for item in items {
      stage("Tab metadata unavailable")
      guard !Task.isCancelled, ContinuousClock.now < deadline,
        Target.bounded(AXNode(item)).pid == pid else { return nil }
      guard let (role, metadata) = Target.roleAndValues(item, identity) else { return nil }
      let identifier = metadata[1] as? String ?? ""
      let nativeTab = group.native != nil && declared != nil && identifier.isEmpty
        && ["AXRadioButton", "AXTab", "AXTabButton"].contains(role)
      // Tabs scrolled out of a crowded Safari bar lose their identifier. The
      // bar itself is marked, so its radio buttons are still its tabs.
      let bareTab = group.native == nil && identifier.isEmpty && role == "AXRadioButton"
      guard nativeTab || bareTab || LiveSafariTabs.isTab(role, identifier: identifier) else {
        stage("Unrecognized tab control")
        // Ignore decoration such as an Add button. Never drop an unrecognized
        // tab, since doing so would make the inferred order unreliable.
        guard group.native == nil, !["AXTab", "AXTabButton", "AXRadioButton", "AXWebArea"].contains(role),
          !LiveSafariTabs.marker(identifier, "TabBarTab") else { return nil }
        continue
      }
      crowded = crowded || bareTab
      stage("Hidden or unavailable tab")
      var raw: CFArray?
      guard metadata[2] as? Bool != true,
        AXUIElementCopyMultipleAttributeValues(item, selection, [], &raw) == .success,
        let values = raw as? [Any], values.count == 2 else { return nil }
      let tab = Tab(element: item)
      let state = LiveSafariTabs.state(selected: values[0], value: values[1], identifier: identifier)
      // A native strip may provide only the group selection. Never override a contradictory signal.
      if state == .unknown, bareTab {
        // Safari keeps the selected tab in view. One tab must still say it is
        // selected (`resolve`), so this cannot invent a selection.
        controls.append((tab, .off))
      } else if state == .unknown, group.native != nil, let declared {
        controls.append((tab, tab == declared ? .on : .off))
      } else {
        controls.append((tab, state))
      }
    }
    stage(controls.isEmpty ? "Empty tab bar" : "Ambiguous active tab")
    return LiveSafariTabs.resolve(controls, declared: declared, crowded: crowded)
  }

  /// The tab strip, and whether Safari shows none because of a single tab.
  nonisolated static func tabBar(_ window: AXNode) -> (strip: LiveTabStrip<Tab>?, hidden: Bool, stage: String) {
    var stage = "Tab bar unavailable"
    let strip = tabs(window) { stage = $0 }
    return (strip, strip == nil && stage == LiveSafariTabs.hidden, stage)
  }

  /// If we saw a selected tab, a missing or different selection cannot replace it.
  nonisolated static func sameTab(_ observed: Tab?, in window: AXNode) -> Bool {
    guard let observed else { return true }
    return tabs(window)?.selected == observed
  }

  /// A selected omnibox may omit the scheme. Never infer a different path,
  /// query, fragment, port or host, or assume that selected text is a URL.
  nonisolated static func showsAddress(_ text: String, in window: AXNode) -> Bool {
    if let url = LiveControlQuery.webURL(text as CFString) { return shows(url, in: window) }
    guard text.utf8.count <= 4096, !text.contains(where: { $0.isWhitespace }),
      let native = window.attr(kAXDocumentAttribute) ?? window.attr(kAXURLAttribute),
      let page = LiveControlQuery.webURL(native), let scheme = page.scheme,
      let displayed = LiveControlQuery.webURL((scheme + "://" + text) as CFString)
    else { return false }
    return sameWebDocument(displayed, native)
  }

  nonisolated static func shows(_ url: URL, in window: AXNode) -> Bool {
    if let native = window.attr(kAXDocumentAttribute) ?? window.attr(kAXURLAttribute),
      LiveControlQuery.webURL(native) != nil {
      return sameWebDocument(url, native)
    }
    // WebKit may expose only AXWebArea.AXURL. Re-read on the active window,
    // since a page navigation may have destroyed the previous area.
    return showsLoadedPage(url, in: window)
  }
}
