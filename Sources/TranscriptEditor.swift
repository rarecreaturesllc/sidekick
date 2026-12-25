import SwiftUI

// The recorder is a nonactivating panel. Only a click in the words should
// move keyboard focus, and it should never activate Sidekick as the target app.
@MainActor final class RecorderPanel: ReportedPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  private let session: Session
  private let live: LiveController
  private var lastLayout: BubbleLayout?
  init(session: Session, live: LiveController) {
    self.session = session
    self.live = live
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 414, height: 174),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    becomesKeyOnlyIfNeeded = true
    isReleasedWhenClosed = false
    // The rounded recorder draws its own shadow inside the transparent panel.
    hasShadow = false
    isOpaque = false
    backgroundColor = .clear
    level = .statusBar
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    hidesOnDeactivate = false
    configure(edge: 56)
    session.endEditing = { [weak self] in self?.returnKeyboard() }
  }

  // Settings can run a reviewed check without starting a microphone session.
  // Reuse the recorder's pill, but never let feedback claim a transcript,
  // take focus, or intercept a click intended for the app underneath it.
  var standaloneLive: Bool {
    session.phase == .ready && !session.queued && (live.working || !live.actionHint.isEmpty)
  }

  var compactLive: Bool { session.smallLive || standaloneLive }

  func needsLayoutChange(_ edge: CGFloat) -> Bool {
    ignoresMouseEvents != standaloneLive || lastLayout != BubbleLayout(edge: edge, small: compactLive)
  }

  func configure(edge: CGFloat) {
    ignoresMouseEvents = standaloneLive
    let layout = BubbleLayout(edge: edge, small: compactLive)
    guard layout != lastLayout else { return }
    lastLayout = layout
    let root = RecorderSurface(session: session, live: live, layout: layout)
    if let host = contentView as? NSHostingView<RecorderSurface> {
      host.rootView = root
    } else {
      let host = NSHostingView(rootView: root)
      host.sizingOptions = []
      contentView = host
    }
    setContentSize(layout.size)
  }

  private func returnKeyboard() {
    guard isKeyWindow || firstResponder is DictationTextView else { return }
    if let editor = firstResponder as? DictationTextView {
      editor.commitMarkedText()
    }
    makeFirstResponder(nil)
    if isKeyWindow { orderOut(nil) }
    Insertion.shared.invalidateConnection()
  }
}

@MainActor final class DictationTextView: NSTextView {
  weak var session: Session?
  private var replacedRange: NSRange?
  private let edits = UndoManager()
  override var undoManager: UndoManager? { edits }
  override var needsPanelToBecomeKey: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    guard session?.phase == .listening else { return }
    session?.editingBegan()
    ReturnKey.shared.stop()
    window?.makeKey()
    window?.makeFirstResponder(self)
    super.mouseDown(with: event)
  }

  override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool
  {
    guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    else { return false }
    replacedRange = affectedCharRange
    return true
  }

  override func didChangeText() {
    let range = replacedRange
    replacedRange = nil
    super.didChangeText()
    if !hasMarkedText() { session?.editPreview(string, replacing: range) }
  }

  func commitMarkedText() {
    guard hasMarkedText() else { return }
    unmarkText()
    session?.editPreview(string)
  }

  override func doCommand(by selector: Selector) {
    switch selector {
    case #selector(insertNewline(_:)), #selector(insertNewlineIgnoringFieldEditor(_:)):
      session?.complete()
    case #selector(cancelOperation(_:)):
      session?.discardRecording()
    default: super.doCommand(by: selector)
    }
  }

  // A menu-bar app has no Edit menu to route the standard shortcuts.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
    let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
    if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
      edits.redo()
      return true
    }
    guard flags == .command else { return super.performKeyEquivalent(with: event) }
    switch event.charactersIgnoringModifiers {
    case "a": selectAll(nil)
    case "z": edits.undo()
    case "x": cut(nil)
    case "c": copy(nil)
    case "v": pasteAsPlainText(nil)
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }

  func show(_ value: String) {
    guard value != string, !hasMarkedText(), let storage = textStorage else { return }
    let selection = selectedRange()
    let editing = window?.isKeyWindow == true && window?.firstResponder === self
    let follow = !editing || (selection.length == 0 && selection.location == storage.length)
    // A recognition result isn't an undoable typing action. In particular it
    // must not remove the selection while somebody edits an earlier word.
    storage.setAttributedString(NSAttributedString(string: value, attributes: typingAttributes))
    let start = min(selection.location, storage.length)
    let range =
      follow
      ? NSRange(location: storage.length, length: 0)
      : NSRange(location: start, length: min(selection.length, storage.length - start))
    setSelectedRange(range)
    if follow { scrollRangeToVisible(range) }
  }
}

struct TranscriptEditor: NSViewRepresentable {
  @InterfaceColors private var scheme
  let session: Session
  let text: String

  func makeNSView(context: Context) -> NSScrollView {
    let view = DictationTextView(frame: NSRect(x: 0, y: 0, width: 354, height: 23))
    view.session = session
    view.isRichText = false
    view.importsGraphics = false
    view.isEditable = true
    view.isSelectable = true
    view.allowsUndo = true
    view.usesFindPanel = false
    view.isAutomaticTextCompletionEnabled = false
    view.isAutomaticTextReplacementEnabled = false
    view.isAutomaticSpellingCorrectionEnabled = false
    view.isContinuousSpellCheckingEnabled = false
    view.isAutomaticQuoteSubstitutionEnabled = false
    view.isAutomaticDashSubstitutionEnabled = false
    view.drawsBackground = false
    view.textContainerInset = NSSize(width: 0, height: 2)
    view.textContainer?.lineFragmentPadding = 0
    view.textContainer?.widthTracksTextView = true
    view.autoresizingMask = [.width]
    view.minSize = .zero
    view.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    view.isVerticallyResizable = true
    view.isHorizontallyResizable = false
    let font = NSFont.systemFont(ofSize: 15, weight: .medium)
    view.font = NSFont(
      descriptor: font.fontDescriptor.withDesign(.rounded) ?? font.fontDescriptor, size: 15)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 2
    view.defaultParagraphStyle = paragraph
    view.setAccessibilityLabel(session.liveMode ? "Live command" : "Live dictation")
    view.setAccessibilityHelp(session.liveMode
      ? "Editing turns off voice commands while recording continues. Return sends to Live. Escape ends Live and discards the turn."
      : "Edit these words while recording. Return finishes dictation.")
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.documentView = view
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let view = scroll.documentView as? DictationTextView else { return }
    let color = NSColor(scheme.text)
    if view.textColor != color { view.textColor = color }
    view.insertionPointColor = NSColor(scheme.highlight)
    view.show(text)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context)
    -> CGSize?
  {
    guard let width = proposal.width, width.isFinite, width > 0,
      let view = scroll.documentView as? DictationTextView,
      let manager = view.layoutManager, let container = view.textContainer
    else { return nil }
    if view.frame.width != width {
      view.setFrameSize(NSSize(width: width, height: view.frame.height))
    }
    manager.ensureLayout(for: container)
    let height = ceil(manager.usedRect(for: container).height) + 4
    return CGSize(width: width, height: min(63, max(23, height)))
  }

  static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
    guard let view = scroll.documentView as? DictationTextView else { return }
    view.session = nil
    view.undoManager?.removeAllActions()
    view.string = ""
  }
}
