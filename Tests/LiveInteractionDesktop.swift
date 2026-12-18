// Separate, opt-in native AX desktop fixture. Never link into Sidekick.
// Local memory only. No links, networking, files, process execution or real
// destinations. Closing this window discards all conversations.
import AppKit

@MainActor private final class Group: NSView {
  override var isFlipped: Bool { true }
  init(_ parent: NSView, _ name: String, frame: NSRect) {
    super.init(frame: frame)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(name)
    parent.addSubview(self)
  }
  required init?(coder: NSCoder) { fatalError() }
}

@MainActor private final class Choice: NSButton {
  var selected = false
  override func isAccessibilitySelected() -> Bool { selected }
}

@main @MainActor private final class DesktopFixture: NSObject, NSApplicationDelegate, NSSearchFieldDelegate {
  private let projects = ["Polaris", "Amber"]
  private struct Conversation {
    var project: Int
    var title: String
    var prompt: String
    var answer: String
  }
  private var conversations: [Conversation] = []
  private var activeProject = 0
  private var activeThread: Int?
  private var pending: Task<Void, Never>?
  private var submissions = 0
  private let editor = NSTextView(frame: NSRect(x: 245, y: 316, width: 486, height: 104))
  private let action = NSButton()
  private let search = NSSearchField()
  private let preview = NSTextField(labelWithString: "Preview off · 2 projects")
  private var previewEnabled = false
  private var sidebar: Group!
  private var body: Group!
  private var window: NSWindow!

  static func main() {
    let app = NSApplication.shared
    let fixture = DesktopFixture()
    app.setActivationPolicy(.regular)
    app.delegate = fixture
    withExtendedLifetime(fixture) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 580),
                      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    window.title = "Sidekick Conversation Fixture"
    window.isReleasedWhenClosed = false
    let root = Group(window.contentView!, "Local fixture", frame: window.contentView!.bounds)
    sidebar = Group(root, "Sidebar", frame: NSRect(x: 16, y: 20, width: 210, height: 474))
    body = Group(root, "Conversation", frame: NSRect(x: 245, y: 20, width: 486, height: 282))
    editor.isRichText = false
    editor.isEditable = true
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.isAutomaticTextReplacementEnabled = false
    editor.setAccessibilityLabel("Message")
    editor.textContainerInset = NSSize(width: 8, height: 8)
    editor.font = .systemFont(ofSize: 14)
    root.addSubview(editor)
    action.frame = NSRect(x: 560, y: 435, width: 176, height: 34)
    action.bezelStyle = .rounded
    action.target = self
    action.action = #selector(performAction)
    root.addSubview(action)
    label(root, "Local fixture only. Nothing leaves this window.", y: 474, x: 245, width: 490)
    search.frame = NSRect(x: 20, y: 518, width: 200, height: 30)
    search.placeholderString = "Search projects"
    search.setAccessibilityLabel("Search projects")
    search.delegate = self
    root.addSubview(search)
    let toggle = NSButton(title: "Switch preview", target: self, action: #selector(switchPreview))
    toggle.frame = NSRect(x: 240, y: 515, width: 160, height: 34)
    root.addSubview(toggle)
    preview.frame = NSRect(x: 418, y: 524, width: 310, height: 24)
    root.addSubview(preview)
    render()
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  func controlTextDidChange(_ obj: Notification) { showPreview() }

  @objc private func switchPreview() { previewEnabled.toggle(); showPreview() }

  private func showPreview() {
    let results = projects.filter { search.stringValue.isEmpty || $0.localizedCaseInsensitiveContains(search.stringValue) }
    let match = results.count == 1 ? results[0] : String(results.count) + " projects"
    preview.stringValue = (previewEnabled ? "Preview on · " : "Preview off · ") + match
  }

  private func label(_ parent: NSView, _ value: String, y: CGFloat, x: CGFloat = 0,
                     width: CGFloat? = nil, height: CGFloat = 26, heading: Bool = false) {
    let text = NSTextField(wrappingLabelWithString: value)
    text.frame = NSRect(x: x, y: y, width: width ?? parent.bounds.width, height: height)
    text.font = heading ? .boldSystemFont(ofSize: 17) : .systemFont(ofSize: 13)
    text.isSelectable = false
    parent.addSubview(text)
  }

  private func choice(_ parent: NSView, _ title: String, y: CGFloat, tag: Int, selected: Bool,
                      selector: Selector) {
    let b = Choice(title: title, target: self, action: selector)
    b.tag = tag
    b.selected = selected
    b.setAccessibilitySelected(selected)
    b.bezelStyle = .rounded
    if selected { b.bezelColor = .controlAccentColor }
    b.frame = NSRect(x: 0, y: y, width: 205, height: 32)
    parent.addSubview(b)
  }

  private func render() {
    sidebar.subviews.forEach { $0.removeFromSuperview() }
    body.subviews.forEach { $0.removeFromSuperview() }
    for (i, project) in projects.enumerated() {
      let p = Group(sidebar, project, frame: NSRect(x: 0, y: CGFloat(233 * i), width: 210, height: 228))
      p.setAccessibilitySelected(activeProject == i)
      choice(p, project, y: 4, tag: i, selected: activeProject == i, selector: #selector(selectProject(_:)))
      choice(p, "New chat in " + project, y: 40, tag: i, selected: false, selector: #selector(selectProject(_:)))
      let indices = conversations.indices.filter { conversations[$0].project == i }.suffix(4)
      for (offset, index) in indices.enumerated() {
        choice(p, conversations[index].title, y: CGFloat(76 + offset * 36), tag: index,
               selected: activeThread == index, selector: #selector(selectThread(_:)))
      }
    }
    let heading = NSTextField(labelWithString: "Current project: " + projects[activeProject])
    heading.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
    heading.setAccessibilityLabel(heading.stringValue)
    heading.frame = NSRect(x: 0, y: 0, width: 472, height: 26)
    heading.font = .boldSystemFont(ofSize: 17)
    body.addSubview(heading)
    if let i = activeThread {
      let chat = conversations[i]
      let title = NSTextField(labelWithString: "Current conversation: " + chat.title)
      title.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
      title.setAccessibilityLabel(title.stringValue)
      title.frame = NSRect(x: 0, y: 26, width: 472, height: 22)
      body.addSubview(title)
      let user = Group(body, "User", frame: NSRect(x: 0, y: 58, width: 485, height: 96))
      label(user, chat.prompt, y: 0, height: 96)
      if !chat.answer.isEmpty {
        let reply = Group(body, "Assistant", frame: NSRect(x: 0, y: 166, width: 485, height: 82))
        label(reply, chat.answer, y: 0, height: 82)
      }
    } else {
      label(body, "New chat", y: 52, heading: true)
    }
    action.title = pending == nil ? "Send" : "Stop generating"
    label(body, "Local submissions this run · \(submissions)", y: 252)
    NSAccessibility.post(element: window!, notification: .layoutChanged)
  }

  @objc private func selectProject(_ sender: NSButton) {
    guard pending == nil, editor.string.isEmpty else { return }
    activeProject = sender.tag
    activeThread = nil
    render()
  }

  @objc private func selectThread(_ sender: NSButton) {
    guard pending == nil, editor.string.isEmpty else { return }
    activeProject = conversations[sender.tag].project
    activeThread = sender.tag
    render()
  }

  @objc private func performAction() {
    if let pending {
      pending.cancel()
      self.pending = nil
      render()
      return
    }
    let prompt = editor.string
    guard !prompt.isEmpty, prompt.utf16.count <= 6000 else { return }
    if activeThread == nil {
      activeThread = conversations.count
      let title = projects[activeProject] + " review " + String(conversations.count + 1)
      conversations.append(Conversation(project: activeProject, title: title, prompt: "", answer: ""))
    }
    guard let index = activeThread else { return }
    conversations[index].prompt = prompt
    conversations[index].answer = ""
    submissions += 1
    editor.string = ""
    pending = Task { @MainActor in
      do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
      // Only echo an exact receipt token. Never parse or follow instructions.
      let marker = prompt.range(of: #"\b[A-Z][A-Z0-9_-]{0,23} [a-zA-Z0-9._-]{6,96} DONE\b"#,
                                options: .regularExpression).map { String(prompt[$0]) }
      let ticket = marker?.split(separator: " ").dropFirst().first.map(String.init)
      let matching = ticket.map { prompt.contains("ticket " + $0) } ?? false
      conversations[index].answer = "Local fixture received this sample." +
        (matching ? marker.map { "\n" + $0 } ?? "" : "")
      pending = nil
      render()
    }
    render()
  }
}
