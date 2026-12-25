import FreefallClient
import SwiftUI

let diagnosticCategories = ["Wrong result", "Did nothing", "Too slow", "Other"]

/// A panel that tells Live while it lets clicks through, so a step under it
/// is judged by the window that gets the click.
class ReportedPanel: NSPanel {
  override var ignoresMouseEvents: Bool { didSet { report(ignoresMouseEvents) } }
  override func orderFrontRegardless() {
    super.orderFrontRegardless()
    report(ignoresMouseEvents)
  }
  override func close() {
    report(false)  // the number may go to another window of ours
    super.close()
  }
  private func report(_ through: Bool) { OwnWindows.set(windowNumber, ignoresMouseEvents: through) }
}

private final class CompanionPanel: ReportedPanel {
  init() {
    super.init(
      contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered,
      defer: false)
    level = .floating
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    isMovable = false
    animationBehavior = .none
  }
  override var canBecomeKey: Bool { false }
}

@MainActor final class CompanionController: NSObject, ObservableObject {
  var onSettings: (() -> Void)?

  func characterMenu() -> NSMenu {
    let menu = NSMenu()
    menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "").target = self
    menu.addItem(.separator())
    let current = defaults.string(forKey: "sidekickCharacter") ?? CompanionKind.orb.rawValue
    for kind in CompanionKind.allCases {
      let item = menu.addItem(withTitle: kind.rawValue, action: #selector(chooseCharacter(_:)), keyEquivalent: "")
      item.target = self
      item.state = current == kind.rawValue ? .on : .off
    }
    return menu
  }

  @objc private func openSettings() { onSettings?() }

  @objc private func chooseCharacter(_ item: NSMenuItem) {
    guard let kind = CompanionKind(rawValue: item.title) else { return }
    defaults.set(kind.rawValue, forKey: "sidekickCharacter")
  }

  var onMove: (() -> Void)?
  var onToggleMode: (() -> Void)?
  var onRecord: (() -> Void)?
  var onPause: (() -> Void)?
  var onStop: (() -> Void)?
  @Published fileprivate var state = "Idle"
  @Published fileprivate var detail = ""
  @Published fileprivate var live = false
  @Published fileprivate var target: CGPoint?
  @Published fileprivate var avatarVisible = false
  private(set) var frame = CGRect.zero
  private let avatar = CompanionPanel()
  private let controls = CompanionPanel()
  private let response = CompanionPanel()
  private let issuePanel = CompanionPanel()
  var inlineLiveControls = false
  private var hoveringAvatar = false
  private var hoveringBar = false
  private var hideBar: Task<Void, Never>?
  private var issueTimer: Task<Void, Never>?
  @Published fileprivate var flagged = false
  private var replyExpanded = false
  private var replyRevision = UUID()
  private var replyText = ""
  private var replyTimer: Task<Void, Never>?
  private let defaults = UserDefaults.standard
  private let sizeKey = "sidekickCompanionSize"
  private let positionKey = "sidekickCompanionOrigin"

  func show() {
    if avatar.contentView is NSHostingView<CompanionAvatar> { return }
    let face = NSHostingView(rootView: CompanionAvatar(model: self))
    face.sizingOptions = []
    avatar.contentView = face
    let bar = NSHostingView(rootView: CompanionControls(model: self))
    bar.sizingOptions = []
    controls.contentView = bar
    restore()
    NotificationCenter.default.addObserver(
      self, selector: #selector(visibilityChanged),
      name: NSWindow.didChangeOcclusionStateNotification, object: avatar)
    avatar.orderFrontRegardless()
    visibilityChanged()
    refreshControls()
    NotificationCenter.default.addObserver(
      self, selector: #selector(restore), name: NSApplication.didChangeScreenParametersNotification,
      object: nil)
  }

  @objc private func visibilityChanged() {
    let visible = avatar.occlusionState.contains(.visible)
    if avatarVisible != visible { avatarVisible = visible }
  }

  func update(live: Bool, state: String, detail: String) {
    if !live && (state == "Listening" || self.live) { hideReply() }
    if live != self.live { self.live = live }
    if self.state != state { self.state = state }
    if self.detail != detail { self.detail = detail }
    if target != nil && (!live || state != "Working") { target = nil }
    if avatar.isVisible { refreshControls() }
  }

  static func showsControls(state: String, hovering: Bool, live: Bool = false) -> Bool {
    if live && ["Working", "Thinking", "Done"].contains(state) { return hovering }
    if state == "Listening" { return false }
    return hovering || (state != "Idle" && state != "Paused")
  }

  fileprivate func hover(_ inside: Bool, bar: Bool) {
    if bar { hoveringBar = inside } else { hoveringAvatar = inside }
    refreshControls()
  }

  private func refreshControls() {
    // The recorder owns the buttons throughout capture, including planner turns.
    // Remove the old panel immediately so switching modes never stacks two pills.
    if inlineLiveControls {
      hideBar?.cancel()
      hideBar = nil
      hoveringBar = false
      if controls.isVisible { controls.orderOut(nil) }
      return
    }
    let visible = Self.showsControls(state: state, hovering: hoveringBar || hoveringAvatar, live: live)
    if visible {
      hideBar?.cancel()
      hideBar = nil
      controls.ignoresMouseEvents = false
      controls.alphaValue = 1
      if !controls.isVisible { controls.orderFrontRegardless() }
      return
    }
    guard controls.isVisible else { return }
    let listening = state == "Listening" && !live
    if listening {
      hoveringBar = false
      if controls.ignoresMouseEvents && hideBar != nil { return }
      controls.ignoresMouseEvents = true
      hideBar?.cancel()
    } else if hideBar != nil { return }

    hideBar = Task { [weak self] in
      // Bridge the gap between the two panels before starting the fade.
      if !listening {
        do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
      }
      guard let self, !Task.isCancelled else { return }
      if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        let start = ContinuousClock.now
        let alpha = self.controls.alphaValue
        for step in 1...14 {
          do { try await Task.sleep(until: start + .milliseconds(step * 15), clock: .continuous) }
          catch { return }
          guard !Task.isCancelled else { return }
          self.controls.alphaValue = alpha * Self.fadeOpacity(CGFloat(step) / 14)
        }
      }
      self.controls.orderOut(nil)
      self.hideBar = nil
    }
  }

  static func fadeOpacity(_ progress: CGFloat) -> CGFloat {
    1 - progress * progress * (3 - 2 * progress)
  }

  @objc private func restore() {
    let saved = defaults.array(forKey: positionKey) as? [Double]
    let point = saved.flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
    let size = defaults.double(forKey: sizeKey)
    guard
      let screen = NSScreen.screens.first(where: { point.map($0.frame.contains) ?? false })
        ?? NSScreen.main
    else { return }
    let bounds = screen.visibleFrame
    let edge = min(132, max(32, size > 0 ? size : 56))
    let origin = point ?? CGPoint(x: bounds.midX - edge / 2, y: bounds.maxY - edge - 24)
    place(origin, edge, bounds)
  }

  private func place(_ origin: CGPoint, _ edge: CGFloat, _ bounds: CGRect) {
    let inset = edge * 0.2 + 4
    let x = min(max(origin.x, bounds.minX + inset), bounds.maxX - edge - inset)
    let y = min(max(origin.y, bounds.minY + 56), bounds.maxY - edge - inset)
    frame = CGRect(x: x, y: y, width: edge, height: edge)
    avatar.setFrame(frame.insetBy(dx: -inset, dy: -inset), display: true)
    let width: CGFloat = 242
    let left = min(max(frame.midX - width / 2, bounds.minX), bounds.maxX - width)
    controls.setFrame(CGRect(x: left, y: y - 54, width: width, height: 32), display: true)
    if avatar.isVisible { refreshControls() }
    onMove?()
    if response.isVisible {
      presentReply(expanded: replyExpanded)
      if !replyExpanded { scheduleDismissal() }
    }
    if issuePanel.isVisible { placeIssue() }
  }

  fileprivate func reset() {
    defaults.removeObject(forKey: positionKey)
    restore()
  }

  func flagIssue() {
    let diagnostics = Diagnostics.shared
    let id = diagnostics.enabled ? diagnostics.flag() : nil
    if let id {
      let character = defaults.string(forKey: "sidekickCharacter") ?? CompanionKind.orb.rawValue
      let mode = live ? "Live" : "Dictation"
      diagnostics.event("Companion at report", "\(character) · \(mode) · \(state) · \(Int(frame.width)) pt", id: id)
    }
    let message: String
    if !diagnostics.enabled { message = "Diagnostics are off" }
    else if diagnostics.lastError != nil { message = "Couldn't save issue" }
    else { message = "Issue captured" }
    flagged = id != nil && diagnostics.lastError == nil
    let bubble = IssueBubble(
      message: message, captured: flagged,
      select: { [weak self] category in
        guard let id else { return }
        let note = diagnostics.records.first(where: { $0.id == id })?.note ?? ""
        diagnostics.feedback(id, category: category, note: note)
        self?.dismissIssue()
      },
      dismiss: { [weak self] in self?.dismissIssue() })
    let host = NSHostingView(rootView: bubble)
    let size = host.fittingSize
    host.sizingOptions = []
    issuePanel.contentView = host
    issuePanel.level = .statusBar
    issuePanel.setContentSize(size)
    placeIssue()
    issuePanel.orderFrontRegardless()
    issueTimer?.cancel()
    issueTimer = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: .milliseconds(850))
        self?.flagged = false
        try await Task.sleep(for: .seconds(8))
        self?.dismissIssue()
      } catch { return }
    }
  }

  private func dismissIssue() {
    issueTimer?.cancel()
    issueTimer = nil
    flagged = false
    issuePanel.orderOut(nil)
    issuePanel.contentView = nil
  }

  private func placeIssue() {
    guard let bounds = (avatar.screen ?? NSScreen.main)?.visibleFrame else { return }
    let size = issuePanel.frame.size
    let center = avatar.isVisible ? frame.midX : bounds.midX
    let x = min(max(bounds.minX, center - size.width / 2), bounds.maxX - size.width)
    var below = avatar.isVisible ? controls.frame.minY - 8 : bounds.maxY - 18
    var above = avatar.frame.maxY + 8
    // Leave the user's transcript and Live reply readable while reporting.
    for panel in NSApp.windows where panel.isVisible && (panel is RecorderPanel || panel === response) {
      guard panel.frame.intersects(bounds), panel.frame.minX < x + size.width,
        panel.frame.maxX > x else { continue }
      if panel.frame.midY < frame.midY { below = min(below, panel.frame.minY - 8) }
      else { above = max(above, panel.frame.maxY + 8) }
    }
    let y = below - size.height >= bounds.minY ? below - size.height : above
    issuePanel.setFrameOrigin(CGPoint(x: x, y: min(y, bounds.maxY - size.height)))
  }

  fileprivate func commit() {
    defaults.set(frame.width, forKey: sizeKey)
    defaults.set([frame.minX, frame.minY], forKey: positionKey)
  }

  static func hitsResizeGrip(_ point: CGPoint, in frame: CGRect) -> Bool {
    hypot(point.x - frame.maxX, point.y - frame.maxY) <= 10
  }

  fileprivate func drag(_ start: CGRect, _ delta: CGSize, resizing: Bool) {
    if resizing {
      guard let bounds = avatar.screen?.visibleFrame else { return }
      let proposal = start.width + (delta.width + delta.height) / 2
      // Keep the lower-left corner fixed until the grip reaches the display edge.
      place(start.origin, min(132, max(32, proposal)), bounds)
    } else if let screen = NSScreen.screens.first(where: {
      $0.frame.contains(NSEvent.mouseLocation)
    }) ?? avatar.screen {
      place(
        CGPoint(x: start.minX + delta.width, y: start.minY + delta.height), start.width,
        screen.visibleFrame)
    }
  }

  func reply(_ text: String) {
    let cleaned = Self.plain(text)
    guard !cleaned.isEmpty,
      !["Idle", "Listening", "Thinking", "Working", "Done", "Paused", "Error"].contains(cleaned)
    else { return }
    guard cleaned != replyText else { return }
    // Don't leave the previous answer onscreen if its replacement cannot be presented.
    guard avatar.screen != nil else { hideReply(); return }
    replyText = cleaned
    presentReply(expanded: false)
    scheduleDismissal()
  }

  /// The bubble shows plain text: models still send some Markdown, which
  /// would show as stray stars and pounds and waste its few lines.
  static func plain(_ text: String) -> String {
    text.components(separatedBy: .newlines).compactMap { line -> String? in
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else { return nil }
      return trimmed
        .replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: #"^[*+-]\s+"#, with: "• ", options: .regularExpression)
        .replacingOccurrences(of: #"\*\*(\S(?:.*?\S)?)\*\*"#, with: "$1", options: .regularExpression)
    }.joined(separator: "\n")
  }

  func hideReply() {
    guard !replyText.isEmpty || response.isVisible else { return }
    replyTimer?.cancel()
    replyTimer = nil
    replyRevision = UUID()
    replyText = ""
    if response.isVisible { response.orderOut(nil) }
    response.contentView = nil
  }

  private func scheduleDismissal() {
    replyTimer?.cancel()
    let revision = replyRevision
    replyTimer = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(22)) } catch { return }
      guard !Task.isCancelled, self?.replyRevision == revision else { return }
      self?.hideReply()
    }
  }

  private func presentReply(expanded: Bool) {
    guard let bounds = avatar.screen?.visibleFrame, !replyText.isEmpty else { return }
    replyTimer?.cancel()
    replyExpanded = expanded
    // A replaced view may still deliver hover, toggle or dismissal callbacks.
    let revision = UUID()
    replyRevision = revision
    let owner = { [weak self] in self?.replyRevision == revision ? self : nil }
    let view = CompanionReply(
      scale: BubbleLayout(edge: frame.width, small: false).scale,
      text: replyText, expanded: expanded,
      toggle: { owner()?.presentReply(expanded: !expanded) },
      close: { owner()?.hideReply() },
      hover: { entered in
        guard let current = owner() else { return }
        if entered {
          current.replyTimer?.cancel()
        } else if !expanded, !current.replyText.isEmpty {
          current.scheduleDismissal()
        }
      })
    let host = NSHostingView(rootView: view)
    let size = host.fittingSize
    host.sizingOptions = []
    response.contentView = host
    response.setContentSize(size)
    placeReply(bounds)
    response.orderFrontRegardless()
  }

  func alignReply() {
    if response.isVisible, let bounds = avatar.screen?.visibleFrame { placeReply(bounds) }
  }

  private func placeReply(_ bounds: CGRect) {
    let size = response.frame.size
    let x = min(max(bounds.minX, frame.midX - size.width / 2), bounds.maxX - size.width)
    var below = min(controls.frame.minY, frame.minY - 45) - size.height - 6
    var above = avatar.frame.maxY + 6
    for panel in NSApp.windows where panel.isVisible && panel is RecorderPanel {
      guard panel.frame.intersects(bounds), panel.frame.minX < x + size.width,
        panel.frame.maxX > x else { continue }
      if panel.frame.midY < frame.midY { below = min(below, panel.frame.minY - size.height - 6) }
      else { above = max(above, panel.frame.maxY + 6) }
    }
    let y = below >= bounds.minY ? below : above
    let top = bounds.maxY - size.height
    response.setFrameOrigin(CGPoint(x: x, y: max(bounds.minY, min(y, top))))
  }

  static func pingFrame(at point: CGPoint) -> CGRect {
    // The Live driver already supplies global AppKit points. Center even
    // at a display edge or on a screen with a negative origin.
    CGRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48)
  }

  func ping(_ point: CGPoint) {
    guard point.x.isFinite, point.y.isFinite,
          NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -0.5, dy: -0.5).contains(point) }) else { return }
    if live && state == "Working" { target = point }
    let panel = CompanionPanel()
    panel.level = .statusBar
    panel.ignoresMouseEvents = true
    let host = NSHostingView(rootView: CompanionPulse())
    host.sizingOptions = []
    panel.contentView = host
    panel.setFrame(Self.pingFrame(at: point), display: true)
    panel.orderFrontRegardless()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.44) { panel.close() }
  }
}

private struct CompanionPulse: View {
  @Environment(\.accessibilityReduceMotion) var reduced
  @InterfaceColors private var scheme
  @State private var expand = false
  var body: some View {
    let tint = scheme.theme.modeColor(live: true, dark: scheme.dark)
    let diameter: CGFloat = reduced ? 20 : (expand ? 40 : 10)
    ZStack {
      Circle().stroke(.black.opacity(0.4), lineWidth: 4)
      Circle().stroke(.white.opacity(0.9), lineWidth: 3)
      Circle().stroke(tint, lineWidth: 2)
    }
    .frame(width: diameter, height: diameter)
    .opacity(expand && !reduced ? 0 : 1)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityHidden(true)
    .onAppear {
      if !reduced { withAnimation(.easeOut(duration: 0.42)) { expand = true } }
    }
  }
}

private struct CompanionControls: View {
  @AppStorage("sidekickTheme") private var theme = CompanionTheme.ocean
  @ObservedObject var model: CompanionController
  var body: some View {
    let busy = ["Listening", "Working", "Thinking"].contains(model.state)
    let sharing = model.live && model.detail.hasPrefix("Screen on")
    let label = ["Idle", "Listening"].contains(model.state) ? "" : model.state
    let accent = theme.modeColor(live: model.live, dark: true)
    HStack(spacing: 6) {
      Button {
        model.onToggleMode?()
      } label: {
        HStack(spacing: 4) {
          Circle().fill(accent).frame(width: 6, height: 6)
          Text(model.live ? "Live" : "Dictation").foregroundStyle(accent)
          Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold))
        }.frame(height: 26).contentShape(Rectangle())
      }.help(model.live ? "Switch to Dictation" : "Switch to Live")
      if sharing {
        Image(systemName: "display").foregroundStyle(accent).accessibilityLabel("Screen on")
          .help("Screen on")
      }
      if !label.isEmpty {
        Text(label).font(.system(size: 10, weight: .medium)).lineLimit(1).foregroundStyle(
          model.state == "Error" ? Color.orange : .white)
      }
      Capsule().fill(.white.opacity(0.23)).frame(width: 1, height: 13)
      if !busy {
        Button {
          model.onRecord?()
        } label: {
          Image(systemName: "mic.fill").frame(width: 20, height: 26).contentShape(Rectangle())
        }.accessibilityLabel("Record").help("Record")
      }
      if sharing && model.state != "Paused" {
        Button { model.onPause?() } label: {
          Image(systemName: "pause.fill").frame(width: 20, height: 26).contentShape(Rectangle())
        }.accessibilityLabel("Pause").help("Stop actions and sharing until the next request")
      }
      if busy || model.live {
        Button {
          model.onStop?()
        } label: {
          Image(systemName: "stop.fill").frame(width: 20, height: 26).contentShape(Rectangle())
        }.accessibilityLabel("Stop").help("Stop")
      }
    }.font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
      .buttonStyle(.plain).padding(.leading, 11).padding(.trailing, 7).padding(.vertical, 2)
      .background(Color(red: 0.065, green: 0.075, blue: 0.13).mix(with: theme.tones.0, by: 0.10).opacity(0.95), in: Capsule())
      .overlay(Capsule().strokeBorder(
        LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0.10)], startPoint: .top, endPoint: .bottom)))
      .onHover { model.hover($0, bar: true) }
      .help(model.detail)
  }
}

private struct CompanionAvatar: View {
  @ObservedObject var model: CompanionController
  @AppStorage("sidekickCharacter") var kind = CompanionKind.orb
  @AppStorage("sidekickTheme") var theme = CompanionTheme.ocean
  @State private var hover = false

  var body: some View {
    GeometryReader { proxy in
      let edge = max(0, (proxy.size.width - 8) / 1.4)
      ZStack {
        AnimatedCompanion(model: model, kind: kind, theme: theme, edge: edge, hover: hover)
        if model.live && model.state == "Idle" && model.detail.hasPrefix("Screen on") {
          Image(systemName: "display")
            .font(.system(size: max(9, edge * 0.18), weight: .bold))
            .foregroundStyle(theme.modeColor(live: true, dark: true)).padding(4)
            .background(.black.opacity(0.85), in: Circle())
            .offset(x: edge * 0.38, y: edge * 0.38)
            .accessibilityLabel("Screen sharing active")
        }
        if hover {
          Circle().fill(.white).frame(width: 7, height: 7)
            .overlay(Circle().stroke(.black.opacity(0.22), lineWidth: 0.75))
            .shadow(radius: 1).offset(x: edge / 2, y: -edge / 2)
            .allowsHitTesting(false)
        }
        CompanionHandle(model: model)
      }.frame(width: proxy.size.width, height: proxy.size.height)
        .onHover { hover = $0; model.hover($0, bar: false) }
    }
  }
}

/// Keep clock updates local to the drawing. The hit target, settings and other
/// panels never subscribe to this clock. No display link runs in the background.
private struct AnimatedCompanion: View {
  @ObservedObject var model: CompanionController
  let kind: CompanionKind
  let theme: CompanionTheme
  let edge: CGFloat
  let hover: Bool
  @Environment(\.accessibilityReduceMotion) private var reduced

  private struct Sample {
    var time: TimeInterval
    var pointer: CGPoint?
  }
  @State private var sample = Sample(time: Date.timeIntervalSinceReferenceDate)

  private enum Cadence { case stopped, resting, watchingPointer, active }
  private var cadence: Cadence {
    if reduced || !model.avatarVisible { return .stopped }
    if hover || model.state == "Working" || model.state == "Thinking" { return .active }
    return model.state == "Idle" ? .watchingPointer : .resting
  }

  var body: some View {
    let rate = cadence
    ZStack {
      if model.state == "Working" {
        ForEach(0..<3) { i in
          Circle().trim(from: 0, to: 0.19)
            .stroke(theme.accent, style: .init(lineWidth: max(1.5, edge / 32), lineCap: .round))
            .rotationEffect(.degrees(120 * Double(i) +
              (reduced ? 0 : (sample.time * 125).truncatingRemainder(dividingBy: 360))))
        }
      }
      CompanionArt(kind: kind, theme: theme, state: model.state, time: sample.time,
                   gaze: gaze(), reduced: reduced, flagged: model.flagged)
        .frame(width: edge, height: edge).shadow(
          color: model.flagged ? .orange : theme.accent.opacity(0.25), radius: edge * 0.06)
    }.frame(width: edge * 1.36, height: edge * 1.36)
      .task(id: rate) { await animate(rate) }
  }

  private func animate(_ rate: Cadence) async {
    guard rate != .stopped else { return }
    var lastPointer: CGPoint?
    var lastMovement: TimeInterval = 0
    var nextDraw: TimeInterval = 0
    while !Task.isCancelled {
      let now = Date.timeIntervalSinceReferenceDate
      let pointer = model.state == "Idle" ? NSEvent.mouseLocation : nil
      if lastPointer != nil && pointer != lastPointer { lastMovement = now }
      lastPointer = pointer
      let active = rate == .active || abs(now - lastMovement) < 0.2
      // Check for gaze changes twice per idle breath frame. Only the local
      // variables change on a stationary check, so the canvas stays untouched.
      if active || now >= nextDraw || nextDraw - now > 0.25 {
        sample = Sample(time: now, pointer: pointer)
        nextDraw = now + min(0.25, CompanionArt.blink(at: now).untilChange)
      }
      let interval = rate == .watchingPointer ? 0.125 : 0.25
      let delay = active ? 1 / 30.0 : min(interval, max(0.005, nextDraw - now))
      do {
        try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(active ? 1 : 8))
      } catch { return }
    }
  }

  private func gaze() -> CGPoint {
    if model.state == "Thinking" { return CGPoint(x: 0.35, y: -0.75) }
    guard !reduced, model.state == "Idle" || model.state == "Working" else { return .zero }
    let aim = model.state == "Idle" ? sample.pointer : model.target
    guard let aim else { return .zero }
    let x = aim.x - model.frame.midX
    let y = model.frame.midY - aim.y
    let r = hypot(x, y) + 60
    return CGPoint(x: x / r, y: y / r)
  }
}

private struct CompanionHandle: NSViewRepresentable {
  let model: CompanionController
  func makeNSView(context: Context) -> Handle {
    let view = Handle()
    view.model = model
    view.toolTip = "Drag to move, drag the upper-right dot to resize, or double-click to flag an issue. Option-double-click to recenter."
    return view
  }
  func updateNSView(_ view: Handle, context: Context) {}

  final class Handle: NSView {
    weak var model: CompanionController?
    var grip: (CGPoint, CGRect, Bool)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { model?.characterMenu() }
    override func mouseDown(with event: NSEvent) {
      if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
      guard let model else { return }
      if event.clickCount == 2 {
        if event.modifierFlags.contains(.option) { model.reset() }
        else { model.flagIssue() }
        return
      }
      let p = NSEvent.mouseLocation
      let rect = model.frame
      grip = (p, rect, CompanionController.hitsResizeGrip(p, in: rect))
    }
    override func mouseDragged(with event: NSEvent) {
      guard let (origin, start, resizing) = grip else { return }
      let p = NSEvent.mouseLocation
      model?.drag(start, CGSize(width: p.x - origin.x, height: p.y - origin.y), resizing: resizing)
    }
    override func mouseUp(with event: NSEvent) {
      if grip != nil { model?.commit() }
      grip = nil
    }
  }
}

private struct IssueBubble: View {
  let message: String
  let captured: Bool
  let select: (String) -> Void
  let dismiss: () -> Void
  @InterfaceColors private var scheme

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Image(systemName: captured ? "flag.fill" : "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
        Text(message).font(.system(size: 13, weight: .semibold))
        Spacer()
        Button(action: dismiss) {
          Image(systemName: "xmark").frame(width: 20, height: 20)
        }.buttonStyle(.plain).accessibilityLabel("Dismiss")
      }
      if captured {
        Text("What went wrong? (Optional)").foregroundStyle(.secondary)
        HStack(spacing: 6) {
          ForEach(diagnosticCategories, id: \.self) { category in
            Button(category) { select(category) }.buttonStyle(QuietButton(height: 26))
          }
        }
      }
    }
    .font(.system(size: 12)).padding(14).frame(minWidth: 224)
    .fixedSize().foregroundStyle(scheme.text)
    .background(scheme.floating.opacity(0.97), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.orange.opacity(0.5)))
    .padding(1)
  }
}

private struct CompanionReply: View {
  let scale: CGFloat
  let text: String
  let expanded: Bool
  let toggle: () -> Void
  let close: () -> Void
  let hover: (Bool) -> Void
  @State private var copied = false
  @InterfaceColors private var scheme

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 12) {
        HStack(spacing: 6) {
          CompanionFace().frame(width: 16, height: 16)
          Text("Sidekick").font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(scheme.detail)
        }
        Spacer()
        Button {
          NSPasteboard.general.clearContents()
          copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
          Image(systemName: copied ? "checkmark" : "doc.on.doc")
        }
        .help("Copy reply").accessibilityLabel("Copy reply")
        Button(action: toggle) {
          Image(
            systemName: expanded
              ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        }.help(expanded ? "Collapse" : "Expand").accessibilityLabel(
          expanded ? "Collapse" : "Expand")
        Button(action: close) { Image(systemName: "xmark") }
          .help("Dismiss").accessibilityLabel("Dismiss")
      }.font(.system(size: 12, weight: .medium)).buttonStyle(.plain)
      if expanded {
        ScrollView { message }.frame(height: 210)
      } else {
        message.lineLimit(7).fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(12 * scale).frame(width: (expanded ? 414 : 255) * scale)
    .foregroundStyle(scheme.text)
    .background(scheme.floating.opacity(0.97), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(scheme.hairline))
    .padding(1).onHover(perform: hover)
  }

  private var message: some View {
    Text(verbatim: text).font(.system(size: 14 * scale)).lineSpacing(3)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

#if SIDEKICK_SHOTS
extension CompanionController {
  /// The floating pieces, in fixed states, for design review.
  func shotViews() -> [(String, AnyView, CGSize)] {
    func control(_ live: Bool, _ state: String, _ detail: String) -> AnyView {
      let model = CompanionController()
      model.live = live
      model.state = state
      model.detail = detail
      return AnyView(CompanionControls(model: model).frame(width: 260, height: 44))
    }
    let bar = CGSize(width: 260, height: 44)
    return [
      ("controls-dictation", control(false, "Idle", ""), bar),
      ("controls-live", control(true, "Working", "Screen on"), bar),
      ("reply", AnyView(CompanionReply(scale: 1, text: "This page compares three hiking packs. The middle one is the lightest at 1.1 kg.",
                                       expanded: false, toggle: {}, close: {}, hover: { _ in })),
       CGSize(width: 257, height: 134)),
      ("issue", AnyView(IssueBubble(message: "Issue captured", captured: true, select: { _ in }, dismiss: {})),
       CGSize(width: 420, height: 110)),
    ]
  }
}
#endif
