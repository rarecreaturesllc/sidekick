import AppKit
import Darwin
import FreefallClient

extension LiveNative {
  /// Reveal proof binds an exact directory entry. Resolve directory aliases
  /// such as /tmp vs /private/tmp but never follow a leaf symlink, accept a
  /// hard link under another name, or accept a replacement at the same path.
  struct RevealIdentity: Equatable, Sendable {
    let parent: String
    let name: String
    let device: dev_t
    let inode: ino_t

    init?(_ url: URL) {
      var info = stat()
      guard url.isFileURL, lstat(url.path, &info) == 0 else { return nil }
      parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
      name = url.lastPathComponent
      device = info.st_dev
      inode = info.st_ino
    }

    func selectedChild(in directory: URL?, filename: String) -> URL? {
      guard let directory, directory.isFileURL, directory.resolvingSymlinksInPath().path == parent,
        filename == name, !filename.isEmpty, !filename.contains("/"), filename != ".", filename != ".."
      else { return nil }
      return directory.appendingPathComponent(filename)
    }
  }

  /// An IconView can expose selection only on an AXImage beneath a disabled
  /// grouping section. This read-only evidence is deliberately separate from
  /// selectedFile: a displayed name never grants authority to act on a file.
  struct IconSelection {
    private var matching = 0
    private var selected = 0
    private var requestedSelected = false

    mutating func observe(matches: Bool, isSelected: Bool) {
      if matches { matching += 1 }
      if isSelected {
        selected += 1
        requestedSelected = matches
      }
    }

    var confirmed: Bool { matching == 1 && selected == 1 && requestedSelected }
  }

  nonisolated static func revealDirectory(_ window: AXNode) -> URL? {
    func path(_ node: AXNode) -> URL? {
      for key in [kAXDocumentAttribute, kAXURLAttribute, kAXFilenameAttribute] {
        guard let raw = node.attr(key) else { continue }
        if let url = fileURL(raw) ?? selectedURL(nil, filename: raw as? String) { return url }
      }
      return nil
    }
    if let url = path(window) { return url }
    guard let proxy = Target.child(window, kAXProxyAttribute), proxy.pid == window.pid else { return nil }
    return path(proxy)
  }

  private nonisolated static func revealedIcon(_ expected: RevealIdentity, in target: Target) throws -> AXNode? {
    guard target.id == LiveAppCatalog.finderID,
      let directory = revealDirectory(target.window),
      let requested = expected.selectedChild(in: directory, filename: expected.name) else { return nil }
    let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXHiddenAttribute, kAXChildrenAttribute,
      kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXSelectedAttribute,
      kAXFilenameAttribute, kAXRoleDescriptionAttribute, kAXModalAttribute] as CFArray
    let deadline = ContinuousClock.now + .milliseconds(130)
    var pending = [(target.window, 0, false)]
    var visited = 0, collections = 0
    var selection = IconSelection()
    var icon: AXNode?
    while let (node, depth, inside) = pending.popLast() {
      try Task.checkCancellation()
      guard depth < 32, visited < 1200, ContinuousClock.now < deadline,
        node.pid == target.app.processIdentifier else { return nil }
      visited += 1
      _ = Target.bounded(node)
      guard let (role, values) = Target.roleAndValues(node.element, attributes) else { return nil }
      guard values[10] as? Bool != true, !["AXSheet", "AXDialog"].contains(role) else { return nil }
      if values[2] as? Bool == true || ["AXToolbar", "AXMenu", "AXScrollBar", "AXWebArea"].contains(role) { continue }
      let subrole = values[1] as? String ?? ""
      let names = [4, 5, 6].compactMap { values[$0] as? String }
      let collection = ["AXCollection", "AXCollectionView", "AXIconView"].contains(role) ||
        ["AXCollection", "AXCollectionView", "AXIconView"].contains(subrole) ||
        (values[9] as? String)?.lowercased() == "collection" ||
        (["AXList", "AXGroup", "AXLayoutArea", "AXScrollArea"].contains(role) && names.contains("IconView"))
      if collection && !inside {
        collections += 1
        guard collections == 1 else { return nil }
        if let selected = node.attr(kAXSelectedChildrenAttribute) as? [AXUIElement], selected.count > 1 { return nil }
      }
      if inside && role == kAXImageRole {
        let selected = values[7] as? Bool == true
        let filename = values[8] as? String
        var exact = [5, 6, 8].contains { (values[$0] as? String) == expected.name }
        if !exact && names.isEmpty { exact = node.value == expected.name }
        if selected {
          icon = node
          let url = node.attr(kAXURLAttribute)
          if url != nil || filename?.hasPrefix("/") == true {
            guard let selected = selectedURL(url, filename: filename), RevealIdentity(selected) == expected else { return nil }
            exact = true
          } else if let filename, !filename.isEmpty, filename != expected.name { return nil }
        }
        selection.observe(matches: exact, isSelected: selected)
        continue
      }
      if AXNode.textRoles.contains(role) || ["AXImage", "AXStaticText", "AXButton"].contains(role) { continue }
      if let children = values[3] as? [AXUIElement] {
        guard children.count + pending.count + visited <= 1200 else { return nil }
        pending.append(contentsOf: children.map { (AXNode($0), depth + 1, inside || collection) })
      }
    }
    return collections == 1 && selection.confirmed && RevealIdentity(requested) == expected ? icon : nil
  }

  nonisolated static func fileURL(_ raw: CFTypeRef?) -> URL? {
    guard let path = (raw as? URL) ?? (raw as? String).flatMap({ URL(string: $0) }),
      path.isFileURL, path.host == nil || path.host == "" || path.host == "localhost",
      path.user == nil, path.password == nil, path.port == nil, path.query == nil, path.fragment == nil,
      path.path.hasPrefix("/"), !path.pathComponents.contains(where: { $0 == ".." || $0.utf8.contains(0) }) else {
      return nil
    }
    return path.standardizedFileURL
  }

  /// The folder a Finder window shows. macOS 27 Finder windows can leave
  /// AXDocument empty, so read every path the window or its title-bar proxy
  /// exposes; with none, the single selected item's own file URL names its
  /// folder, taken only when the window's title names that folder too.
  nonisolated static func folderOfWindow(_ window: AXNode, selected: URL? = nil) -> URL? {
    guard let url = windowFolder(path: revealDirectory(window), title: window.title, selected: selected,
                                 displayName: { FileManager.default.displayName(atPath: $0.path) }) else { return nil }
    return folder(url.path)
  }

  /// The evidence for a window's folder, in order: a path the window
  /// exposes, else the selected item's parent when the title names it.
  /// Never a path built from the title alone.
  nonisolated static func windowFolder(path: URL?, title: String, selected: URL?,
                                       displayName: (URL) -> String) -> URL? {
    if let path { return path }
    guard let selected, selected.isFileURL, !title.isEmpty else { return nil }
    let parent = selected.deletingLastPathComponent()
    guard parent.path != selected.path, title == displayName(parent) || title == parent.lastPathComponent
    else { return nil }
    return parent
  }

  /// Finder exposes either an exact file URL or an absolute AXFilename,
  /// depending on the view. Never construct a path from a display label.
  nonisolated static func selectedURL(_ raw: CFTypeRef?, filename: String?) -> URL? {
    let identified = fileURL(raw)
    if raw != nil && identified == nil { return nil }
    guard let filename, filename.hasPrefix("/") else { return identified }
    guard !filename.hasPrefix("//"), !filename.utf8.contains(0),
      !filename.split(separator: "/").contains("..") else { return nil }
    let actual = URL(fileURLWithPath: filename).standardizedFileURL
    guard identified == nil || identified?.path == actual.path else { return nil }
    return identified ?? actual
  }

  /// Only follow one selection in the focused Finder view. In icon, list and
  /// column views the focused node may be the enclosing scroll area.
  nonisolated static func selectedFile(_ target: Target, reveal: RevealIdentity? = nil) -> URL? {
    selectedItem(target, reveal: reveal)?.url
  }

  private nonisolated static func selectedItem(_ target: Target, reveal: RevealIdentity?) -> (url: URL, row: AXNode)? {
    guard target.id == LiveAppCatalog.finderID, let focus = target.focus, !focus.isText,
      target.ownsFocus(focus, requireWindow: true) else { return nil }
    var views = [AXNode]()
    if focus.role == "AXScrollArea" || focus.role == "AXGroup" {
      let children = focus.children
      if children.count <= 8 {
        let containers = children.filter { ["AXList", "AXTable", "AXOutline", "AXGrid", "AXBrowser"].contains($0.role) }
        if containers.count == 1, let content = containers.first { views.append(Target.bounded(content)) }
      }
    }
    var current: AXNode? = focus
    for _ in 0..<8 {
      guard let element = current, element.role != kAXWindowRole else { break }
      views.append(element)
      current = Target.child(element, kAXParentAttribute)
    }
    for view in views {
      for attribute in [kAXSelectedRowsAttribute, kAXSelectedChildrenAttribute, kAXSelectedCellsAttribute] {
        guard let rows = view.attr(attribute) as? [AXUIElement], !rows.isEmpty else { continue }
        guard rows.count == 1, let first = rows.first else { return nil }
        let directory = reveal == nil ? nil : revealDirectory(target.window)
        let row = Target.bounded(AXNode(first))
        guard let url = selectedRow(row, pid: target.app.processIdentifier,
          reveal: reveal, directory: directory) else { return nil }
        return (url, row)
      }
    }
    return nil
  }

  private nonisolated static func revealedItem(_ expected: RevealIdentity, in target: Target) throws -> AXNode? {
    if let selected = selectedItem(target, reveal: expected) {
      return RevealIdentity(selected.url) == expected ? selected.row : nil
    }
    return try revealedIcon(expected, in: target)
  }

  private nonisolated static func selectedRow(_ row: AXNode, pid: pid_t,
    reveal: RevealIdentity?, directory: URL?) -> URL? {
    var candidates = Set<URL>()
    var queue = [(row, 0)]
    var index = 0
    while index < queue.count {
      let (node, depth) = queue[index]
      index += 1
      guard !Task.isCancelled, node.pid == pid else { return nil }
      let raw = node.attr(kAXURLAttribute)
      let filename = node.string(kAXFilenameAttribute)
      // Only the read-only reveal verifier may combine AXFilename with a
      // confirmed parent. Never infer a selection for rename, preview or open.
      if let reveal, raw == nil, let filename, !filename.hasPrefix("/") {
        guard let selected = reveal.selectedChild(in: directory, filename: filename) else { return nil }
        candidates.insert(selected)
        guard candidates.count == 1 else { return nil }
        continue
      }
      if raw != nil || filename?.hasPrefix("/") == true {
        guard let url = selectedURL(raw, filename: filename) else { return nil }
        candidates.insert(url)
        guard candidates.count == 1 else { return nil }
        continue
      }
      let children = node.children
      guard children.count + queue.count <= 48, depth < 4 || children.isEmpty else { return nil }
      queue.append(contentsOf: children.map { (Target.bounded($0), depth + 1) })
    }
    return candidates.first
  }

  func project(_ path: String, _ editor: String?, _ run: Run) async throws {
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    let xcode = ["xcworkspace", "xcodeproj"].contains(url.pathExtension.lowercased())
    guard let name = editor ?? (xcode ? "Xcode" : nil) else { return try await openFolder(path, run) }
    guard let app = await apps.application(name) else { throw Failure.unsupported("Editor not installed") }
    try run.require(app.id)
    let valid = try await Self.background {
      let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
      return v?.isDirectory == true && v?.isSymbolicLink == false && (v?.isPackage == false || (xcode && name == "Xcode"))
    }
    guard valid else { throw Failure.denied("Select an existing project folder") }
    try await launch(app, run, resource: url)
  }

  func revealFile(_ path: String, _ run: Run) async throws {
    try run.require(Self.finderID)
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    guard let expected = try await Self.background({
      FileManager.default.fileExists(atPath: url.path) ? RevealIdentity(url) : nil
    }) else {
      throw Failure.unsupported("File not found")
    }
    try run.require(Self.finderID)
    try run.willDispatch()
    NSWorkspace.shared.activateFileViewerSelecting([url])
    run.didDispatch()
    guard try await Self.until(750, test: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.finderID })
    else { throw Failure.uncertain("Finder didn’t take focus") }
    guard let finder = NSWorkspace.shared.frontmostApplication, finder.bundleIdentifier == Self.finderID
    else { throw Failure.uncertain("Finder lost focus") }
    // Finder may first activate its old window, then select the requested
    // item. Resample only the authorized Finder PID, never repeat the reveal.
    run.verified = try await Self.until(850) {
      try run.require(finder)
      let target = try await front(run, waitForWindow: true)
      guard target.app == finder else { throw Failure.uncertain("Finder changed during the selection") }
      guard let item = try await Self.background({ () throws -> AXNode? in
        guard let row = try Self.revealedItem(expected, in: target), try target.ready() else { return nil }
        return row
      }) else { return false }
      if target.focus != nil {
        try await indicateSelection(item, in: target, run) {
          guard let current = try? Self.revealedItem(expected, in: target) else { return false }
          return CFEqual(current.element, item.element)
        }
      }
      return true
    }
  }

  /// An empty folder gives Finder no path to read. Going up selects the
  /// folder it left, in a window with another title.
  nonisolated static func wentUp(title before: String, to folder: URL?, title now: String, selected: URL?) -> Bool {
    guard let folder, let selected, !before.isEmpty, before != now else { return false }
    return selected.lastPathComponent == before && selected.deletingLastPathComponent().path == folder.path
  }

  nonisolated static func wentUp(from before: URL, to now: URL?) -> Bool {
    let old = before.resolvingSymlinksInPath().path
    guard let now, old != "/" else { return false }
    return now.resolvingSymlinksInPath().path == (old as NSString).deletingLastPathComponent
  }

  func finder(_ op: LiveAction.Finder, _ run: Run) async throws {
    let target = try await front(run)
    guard target.id == Self.finderID, let focus = target.focus,
      try await Self.background({ !focus.isText }) else { throw Failure.denied("Focus a Finder window first") }
    switch op {
    case .enclosingFolder:
      let (before, title) = try await Self.background {
        (Self.folderOfWindow(target.window, selected: Self.selectedFile(target)), target.window.title)
      }
      try await shortcut("up", .maskCommand, target, run, field: true)
      run.verified = try await Self.until(850) {
        try run.require(target.app)
        return try await Self.background {
          guard let window = Target.focusedWindow(of: target.root),
            Target.normal(window, pid: target.app.processIdentifier) else { return false }
          let now = Target(app: target.app, id: target.id, root: target.root, window: window,
                           focus: Target.child(target.root, kAXFocusedUIElementAttribute))
          let selected = Self.selectedFile(now), folder = Self.folderOfWindow(window, selected: selected)
          guard let before else { return Self.wentUp(title: title, to: folder, title: window.title, selected: selected) }
          return Self.wentUp(from: before, to: folder)
        }
      }
    case .newFolder:
      guard try await Self.background({
        Self.folderOfWindow(target.window, selected: Self.selectedFile(target)) != nil
      }) else {
        throw Failure.denied("Open a folder in Finder, or select an item in it")
      }
      try await shortcut("n", [.maskCommand, .maskShift], target, run, field: true)
    case .info, .preview, .rename, .openSelected:
      guard let selected = try await Self.background({ Self.selectedFile(target) }) else {
        throw Failure.denied("Select one item in Finder")
      }
      if op == .openSelected {
        // Never hand an arbitrary selected file to an unapproved app.
        guard let dir = try await Self.background({ Self.folder(selected.path) }),
          try await Self.background({ Self.selectedFile(target) == selected }) else {
          throw Failure.denied("Select a folder, or open the intended document explicitly")
        }
        try run.require(target.app)
        return try await openFolder(dir.path, run)
      }
      let combo: Shortcut = op == .info ? ("i", .maskCommand) : op == .preview ? ("space", []) : ("return", [])
      try await shortcut(combo.key, combo.flags, target, run, field: true) {
        Self.selectedFile(target) == selected
      }
    case .sortName, .sortKind, .sortDate, .sortSize:
      let title = op == .sortName ? "Name" : op == .sortKind ? "Kind" : op == .sortSize ? "Size" : "Date Modified"
      let item = try await Self.background { () -> AXNode? in
        let view = Self.menu(target.app.processIdentifier, names: ["View"])
        guard let sort = view.first(where: { $0.title == "Sort By" }),
          let list = sort.children.first(where: { $0.role == kAXMenuRole }) else { return nil }
        return list.children.first { $0.title == title && $0.enabled }
      }
      guard let item else { throw Failure.unsupported("Sorting isn’t available in this view") }
      try await perform(on: target, run) { item.title == title && item.perform(kAXPressAction) }
    }
  }

  /// Both operations are atomic and exclusive. Never overwrite an existing
  /// item, move it across folders, follow a symlink or change its extension.
  func changeFile(_ name: String, rename: Bool, _ run: Run) async throws {
    let target = try await front(run)
    guard target.id == Self.finderID, let focus = target.focus, !focus.isText else {
      throw Failure.denied("Focus a Finder folder first")
    }
    let selected = try await Self.background({ Self.selectedFile(target) })
    guard let directory = try await Self.background({ Self.folderOfWindow(target.window, selected: selected) }) else {
      throw Failure.denied(rename ? "Focus a Finder folder first" : "Open a folder in Finder, or select an item in it")
    }
    let original = rename ? selected : nil
    guard !rename || original != nil else { throw Failure.denied("Select exactly one file") }
    let dest = directory.appendingPathComponent(name)
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
      !name.utf8.contains(0), name.utf8.count <= 255,
      directory.path == home || directory.path.hasPrefix(home + "/"),
      !directory.pathComponents.contains(where: { $0.hasPrefix(".") || $0 == "Library" })
    else { throw Failure.denied("Check the name and folder") }
    if let original {
      guard original.deletingLastPathComponent().path == directory.path,
        original.pathExtension == dest.pathExtension, !original.lastPathComponent.hasPrefix("."),
        try await Self.background({
          let values = try? original.resourceValues(forKeys: [.isSymbolicLinkKey, .isPackageKey])
          return values?.isSymbolicLink == false && values?.isPackage == false
        }) else { throw Failure.denied("Keep the same extension and folder") }
    }
    try await perform(on: target, run, field: true) {
      guard Self.folderOfWindow(target.window, selected: Self.selectedFile(target))?.path == directory.path,
        !rename || Self.selectedFile(target) == original else { return false }
      let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { Darwin.close(fd) }
      try Task.checkCancellation()
      if let original {
        return renameatx_np(fd, original.lastPathComponent, fd, name, UInt32(RENAME_EXCL)) == 0
      }
      return mkdirat(fd, name, 0o755) == 0
    }
    run.verified = try await Self.background {
      FileManager.default.fileExists(atPath: dest.path) && (original.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true)
    }
    if !run.verified { throw Failure.uncertain("Check the item in Finder") }
  }
}
