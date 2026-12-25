import AppKit
import FreefallCore

extension LiveNative {
  static func checkSearchRouting() {
    for kind in [Search.web, .page, .finder] {
      func privateRead() -> String? { preconditionFailure("Read an unrelated field") }
      func selectionRead() -> NSRange? { preconditionFailure("Read an unrelated selection") }
      func addressRead(_ text: String) -> Bool { preconditionFailure("Read an unrelated page") }
      precondition(searchRoute(kind, recognized: false, value: privateRead(), selected: selectionRead(),
                               address: addressRead) == .shortcut)
      precondition(searchRoute(kind, recognized: true, value: nil, selected: selectionRead(),
                               address: addressRead) == .preserve)
      precondition(searchRoute(kind, recognized: true, value: "", selected: selectionRead(),
                               address: addressRead) == .focused)
      let text = "example.org/😀"
      for length in 0...text.utf16.count {
        for matches in [false, true] {
          let route = searchRoute(kind, recognized: true, value: text,
            selected: NSRange(location: 0, length: length), address: { _ in
              precondition(kind == .web && length == text.utf16.count)
              return matches
            })
          precondition(route == (kind == .web && matches && length == text.utf16.count ? .focused : .preserve))
        }
      }
    }
  }

  /// CPU-only checks. No opening apps, reading fields, posting keys or changing devices.
  static func runOfflineChecks() {
    // A cold launch gets longer to take focus than an app already running.
    precondition(focusWait(cold: true, finishedLaunching: true) > 5000 && focusWait(cold: false, finishedLaunching: false) > 5000)
    precondition(focusWait(cold: false, finishedLaunching: true) == 1500)
    checkSearchRouting()
    checkWriteBoundaries()
    checkEditorOwnership()
    checkWindowFolder()
    checkVisibleResults()
    for current in [0, 1, 23, Int.max] {
      for approval: Int? in [nil, 0, 1, 23, Int.max] {
        for op in LiveAction.Edit.allCases {
          var reads = 0
          func generation() -> Int { reads += 1; return current }
          do {
            let snapshot = try shortcutGeneration(op, approvedPaste: approval, current: generation())
            let touchesClipboard = [.cut, .copy, .paste].contains(op)
            precondition(op != .paste || approval == current)
            precondition(snapshot == (touchesClipboard ? current : nil))
            precondition(reads == (touchesClipboard ? 1 : 0))
          } catch {
            precondition(op == .paste && approval != current && reads == (approval == nil ? 0 : 1))
          }
        }
      }
    }
    // Same range with new text, an unavailable read, or a focus change
    // during the proof must all stop a selection-dependent shortcut.
    for (original, changed) in [("ABC", "XYZ"), ("😀", "👍"), ("\u{212B}", "\u{00C5}")] {
      let range = NSRange(location: 2, length: original.utf16.count)
      let pin = selectionFingerprint(original, range)
      for observed: NSRange? in [nil, range, NSRange(location: 3, length: range.length)] {
        for current: String? in [original, changed, nil] {
          for stable in [false, true] {
            var reads = 0
            func proof() -> Bool {
              reads += 1
              return matchesWriteProof(range, initiallyEmpty: false, count: nil, selected: pin,
                current: selectionFingerprint(current, range))
            }
            let allowed = acceptsWrite(observed, at: range, unchanged: proof() && stable)
            precondition(allowed == (observed == range && current?.utf16.elementsEqual(original.utf16) == true && stable))
            precondition(reads == (observed == range ? 1 : 0))
          }
        }
      }
    }
    checkHistoricalProperties()
    for characters: Int? in [nil, -1, 0, 1, 2, 5, 40, 1024, NSNotFound - 1, NSNotFound] {
      for op in LiveAction.Edit.allCases {
        let goal = navigationRange(op, count: characters)
        guard let characters, (0..<NSNotFound).contains(characters) else { precondition(goal == nil); continue }
        switch op {
        case .selectAll: precondition(goal == NSRange(location: 0, length: characters))
        case .beginning: precondition(goal == NSRange(location: 0, length: 0))
        case .end: precondition(goal == NSRange(location: characters, length: 0))
        default: precondition(goal == nil)
        }
      }
    }
    let foregrounds: [pid_t?] = [nil, 11, 22, 33]
    for front in foregrounds {
      precondition(LiveController.canRestore(front: front, previous: 11, sidekick: 22) == (front == 11 || front == 22))
    }
    let ranges: [NSRange] = [0, 1, 2, 16, 1024].flatMap { index in
      [NSRange(location: index, length: 0), NSRange(location: index, length: 2)]
    }
    let expectations: [NSRange?] = [nil] + ranges.map(Optional.some)
    for expected in expectations {
      for observed in ranges {
        for replace in [false, true] {
          let allowed = expected == observed && replace == (observed.length != 0)
          precondition(acceptsInsertion(observed, expected: expected, replacing: replace) == allowed)
        }
      }
    }
    for app in ["com.apple.Safari", "com.apple.TextEdit"] {
      var granted = true
      let run = Run(allowed: { $0 == app && granted })
      precondition(run.allowed(app))
      granted = false
      do { try run.beginLaunch(app); preconditionFailure("Stale permission dispatched") } catch {}
      precondition(run.result(.denied, "").status == .denied)
    }
    let primary = CGRect(x: 0, y: 24, width: 1441, height: 820)
    let left = CGRect(x: -1919, y: -155, width: 1919, height: 1040)
    let above = CGRect(x: 0, y: -1248, width: 1920, height: 1200)
    let screens = [primary, left, above]
    let small = CGRect(x: 200, y: 230, width: 450, height: 308)
    let editor = CGRect(x: 112, y: 270, width: 590, height: 32)
    let probes = fieldProbes(editor, in: small)
    precondition(probes == [CGPoint(x: 232, y: 286), CGPoint(x: 618, y: 286)])
    precondition(probes.allSatisfy { small.contains($0) && editor.contains($0) })
    precondition(fieldProbes(CGRect(x: 210, y: 240, width: 50, height: 16), in: small).isEmpty)
    precondition(fieldProbes(editor, in: left).isEmpty && fieldProbes(.infinite, in: primary).isEmpty)
    precondition(fieldProbes(.zero, in: primary).isEmpty)
    for x in [-1512.5, 0, 1512.5] {
      for width in stride(from: 80, through: 1400, by: 17) {
        let screen = CGRect(x: x, y: -500.5, width: 1441, height: 920)
        let frame = CGRect(x: x + 10, y: -460, width: CGFloat(width), height: CGFloat(width / 2))
        let smaller = placement(.smaller, frame: frame, screens: [screen])!
        precondition(smaller.width <= frame.width && smaller.height <= frame.height)
        for op in [LiveAction.Window.center, .larger, .smaller] {
          let placed = placement(op, frame: frame, screens: [screen])!
          precondition(screen.contains(placed) && abs(placed.midX - screen.midX) < 1 && abs(placed.midY - screen.midY) < 1)
        }
      }
    }
    let half = placement(.left, frame: small, screens: screens)!
    let rest = placement(.right, frame: small, screens: screens)!
    precondition(half.union(rest) == primary && half.maxX == rest.minX)
    precondition(placement(.tile, frame: small, screens: screens) == half)
    precondition(placement(.maximize, frame: small, screens: screens) == primary)
    precondition(placement(.otherDisplay, frame: small, screens: [primary]) == nil)
    precondition(placement(.center, frame: .zero, screens: screens) == nil)
    precondition(placement(.larger, frame: small, screens: screens)!.width > small.width)
    precondition(placement(.smaller, frame: small, screens: screens)!.width < small.width)
    for (index, screen) in screens.enumerated() {
      let moved = placement(.otherDisplay, frame: screen, screens: screens)!
      let next = screens[(index + 1) % screens.count]
      precondition(next.contains(moved))
      let center = placement(.center, frame: screen.insetBy(dx: 100, dy: 70), screens: screens)!
      precondition(abs(center.midX - screen.midX) <= 1 && abs(center.midY - screen.midY) <= 1)
    }
    precondition(editShortcut(.newLine) == nil)
    precondition(browserShortcut(.address) == ("l", .maskCommand))
    for shortcut in LiveAction.Browser.allCases.map(browserShortcut) + LiveAction.Edit.allCases.compactMap(editShortcut) {
      precondition(Keys.codes[shortcut.key] != nil && shortcut.key != "return")
      precondition(!shortcut.flags.isEmpty && shortcut.key != "q")
    }
    precondition(Self.protectedApps.contains("com.apple.SecurityAgent"))
    precondition(Self.fileURL("https://example.invalid" as CFString) == nil)
    precondition(Self.fileURL("file://otherhost/path" as CFString) == nil)
    precondition(Self.fileURL("file:///Users/test/../secret" as CFString) == nil)
    precondition(Self.fileURL("file:///Users/test/file%00.png" as CFString) == nil)
    precondition(Self.fileURL("file:///Users/test/Some%20File" as CFString)?.path == "/Users/test/Some File")
    let origin = URL(string: "https://example.org")!
    precondition(Self.sameWebDocument(origin, "https://EXAMPLE.org/" as CFString))
    for link in ["http://example.org", "https://example.org.evil", "https://a@example.org", "https://example.org:123/",
                 "https://example.org/path", "https://example.org/?query", "https://example.org#section"] {
      precondition(!Self.sameWebDocument(origin, link as CFString))
    }
    // A visit: the requested site, wherever its front page redirects on that host.
    let site = URL(string: "https://cnbc.com")!
    for landed in ["https://cnbc.com/", "https://www.cnbc.com/", "https://www.cnbc.com/world/?region=world",
                   "https://CNBC.com/markets"] {
      precondition(Self.reachedSite(site, landed as CFString), landed)
    }
    precondition(Self.reachedSite(URL(string: "http://ign.com")!, "https://www.ign.com/" as CFString))
    precondition(Self.reachedSite(URL(string: "https://www.hgtv.com/")!, "https://hgtv.com" as CFString))
    for elsewhere in ["http://cnbc.com/", "https://cnbc.com.evil.org/", "https://evilcnbc.com/", "https://wwwcnbc.com/",
                      "https://news.cnbc.com/", "https://a@cnbc.com/", "https://cnbc.com:8443/", "about:blank", ""] {
      precondition(!Self.reachedSite(site, elsewhere as CFString), elsewhere)
    }
    let page = URL(string: "https://example.org/docs/intro?x=1")!
    precondition(Self.reachedSite(page, "https://www.example.org/docs/intro/?x=1" as CFString))
    for other in ["https://example.org/", "https://example.org/docs/other?x=1", "https://example.org/docs/intro",
                  "https://example.org/docs/intro?x=2"] {
      precondition(!Self.reachedSite(page, other as CFString), other)
    }
    precondition(!Self.reachedSite(URL(string: "https://www.")!, "https://www./" as CFString))
    precondition(Self.reachedSite(site, URL(string: "https://www.cnbc.com/")! as CFURL))
    for elsewhere in ["https://www.cnbc.com:443/", "https://www.www.cnbc.com/", "ftp://cnbc.com/", "https://cnbc.co/"] {
      precondition(!Self.reachedSite(site, elsewhere as CFString), elsewhere)
    }
    // A cold launch has no look before it: a restored page elsewhere on the site is not proof.
    for landed in ["https://cnbc.com", "https://www.cnbc.com/"] {
      precondition(Self.reachedSite(site, landed as CFString, anyPage: false), landed)
    }
    for restored in ["https://www.cnbc.com/markets", "https://www.cnbc.com/world/?region=world", "https://www.cnbc.com/?x=1"] {
      precondition(!Self.reachedSite(site, restored as CFString, anyPage: false), restored)
    }
    precondition(Self.reachedSite(page, "https://www.example.org/docs/intro/?x=1" as CFString, anyPage: false))
    // Finder on macOS 27: a window newly titled with the folder's name.
    precondition(Self.openedFolder(name: "Desktop", title: "Desktop", before: nil))
    precondition(Self.openedFolder(name: "Desktop", title: "Desktop", before: "Downloads"))
    for (name, title, before) in [("Desktop", "Desktop", "Desktop"), ("Desktop", "Documents", nil),
                                  ("Desktop", "desktop", nil), ("Desktop", "Desktop — Local", nil), ("", "", nil)] {
      precondition(!Self.openedFolder(name: name, title: title, before: before), title)
    }
    // Back and Forward: the same tab shows another document at another address.
    precondition(Self.movedInHistory(from: "https://example.org/b", to: "https://example.org/a", newDocument: true))
    precondition(Self.movedInHistory(from: "https://example.org/a#x", to: "https://example.org/a", newDocument: true))
    precondition(!Self.movedInHistory(from: "https://example.org/a", to: "https://example.org/a", newDocument: true))
    // A planned "open a new tab" step just before a visit step is dropped: the visit opens its own tab.
    typealias Step = LivePlanBuilder.Proposal
    func texts(_ steps: [Step]) -> [String] { LivePlanBuilder.oneTabPerVisit(steps).map(\.text) }
    let chrome = "Google Chrome"
    let planned = LivePlanBuilder.oneTabPerVisit([Step(kind: .action, text: "Open Chrome", app: chrome),
      Step(kind: .action, text: "Open a new tab", app: chrome), Step(kind: .action, text: "Go to hgtv.com")])
    precondition(planned.map(\.text) == ["Open Chrome", "Go to hgtv.com"] && planned.map(\.app) == [chrome, chrome])
    precondition(texts([Step(kind: .action, text: "Go to hgtv.com"), Step(kind: .action, text: "Open a new tab")])
      == ["Go to hgtv.com", "Open a new tab"])
    precondition(texts([Step(kind: .action, text: "Open a new tab"), Step(kind: .action, text: "Scroll down")])
      == ["Open a new tab", "Scroll down"])
    precondition(texts([Step(kind: .action, text: "Open a new tab"), Step(kind: .wait, text: "Wait", seconds: 2),
      Step(kind: .action, text: "Go to hgtv.com")]).count == 3)
    precondition(texts([Step(kind: .action, text: "Open a new tab", app: "Safari"),
      Step(kind: .action, text: "Go to hgtv.com", app: chrome)]).count == 2)
    // The page rewrote its own address (pushState, a fragment): same document, no proof.
    precondition(!Self.movedInHistory(from: "https://example.org/a", to: "https://example.org/a?page=2", newDocument: false))
    precondition(!Self.movedInHistory(from: "https://example.org/a", to: "https://example.org/a#top", newDocument: false))
    precondition(Self.safeWebText("blue 💙 42"))
    for prefix in ["", "A", "💻", "👩🏽‍💻"] {
      for scalar in ["\u{200B}", "\u{200C}", "\u{200D}", "\u{202E}", "\u{2069}", "\u{FEFF}"] {
        precondition(!Self.safeWebText(prefix + scalar + "A"))
      }
    }
    precondition(!Self.safeWebText(String(repeating: "🧑‍", count: 16) + "🚀"))
    for input in ["", "line\n", "tab\t", "\r", "\u{2028}", "\u{0000}", String(repeating: "x", count: 2001)] {
      precondition(!Self.safeWebText(input))
    }
    precondition(Self.plainWebQuery("Recipes for 100% rye bread"))
    for query in ["javascript:alert(1)", "FiLe:///path", " data%3Atext/plain,abc", "a%0ab", "/Users/test", "~/Documents"] {
      precondition(!Self.plainWebQuery(query))
    }
    precondition(Self.protectedLabel("xterm-helper-textarea") && Self.protectedLabel("Password"))
    precondition(!Self.protectedLabel("Message"))
    // No same-window, duplicated, missing or replaced inventory can
    // certify a creation. Order changes alone are valid when switching.
    for count in 1...10 {
      let ids = Array(1...count), next = count + 1
      for order in [ids, Array(ids.reversed())] {
        for destination in 1...next {
          for created in [false, true] {
            let after = created ? order + [next] : order
            let expected = created ? destination == next : ids.contains(destination) && destination != 1
            precondition(windowChange(1, destination, before: ids, after: after, creating: created) == expected)
            precondition(!windowChange(1, destination, before: ids, after: after + [destination], creating: created))
            precondition(!windowChange(1, destination, before: ids + [1], after: after, creating: created))
          }
        }
      }
    }
    for invalid in [[1, 2, 2], [1, 3, 3], [1, 3, 4], [2, 3, 4]] {
      precondition(!windowChange(1, 3, before: [1, 2], after: invalid, creating: true))
      precondition(!windowChange(1, 3, before: [1, 2, 3], after: invalid, creating: false))
    }
    precondition(!windowChange(1, 3, before: [1, 1], after: [1, 2, 3], creating: true))
    precondition(!windowChange(1, 2, before: [], after: [2], creating: true))
    precondition(!windowChange(1, 2, before: [1, 2], after: [2, 1, 3], creating: true))
    let tabs = LiveTabStrip([1, 2, 3], selected: 3)!
    precondition(tabs.confirms(.newTab, after: LiveTabStrip([1, 2, 3, 4], selected: 4)!))
    precondition(tabs.confirms(.closeTab, after: LiveTabStrip([1, 2], selected: 1)!))
    precondition(tabs.confirms(.nextTab, after: LiveTabStrip([1, 2, 3], selected: 1)!))
    precondition(tabs.confirms(.previousTab, after: LiveTabStrip([1, 2, 3], selected: 2)!))
    precondition(!tabs.confirms(.closeTab, after: LiveTabStrip([1, 3], selected: 1)!))
    precondition(!tabs.confirms(.nextTab, after: tabs))
    // A crowded Safari bar renames tabs as it scrolls: count and position prove it.
    let crowd = LiveTabStrip([1, 2, 3], selected: 3, crowded: true)!
    precondition(crowd.confirms(.newTab, after: LiveTabStrip([7, 2, 3, 4], selected: 4, crowded: true)!))
    precondition(!crowd.confirms(.newTab, after: LiveTabStrip([7, 2, 3], selected: 3, crowded: true)!))
    precondition(crowd.confirms(.closeTab, after: LiveTabStrip([7, 2], selected: 2, crowded: true)!))
    precondition(crowd.confirms(.closeTab, after: LiveTabStrip([1, 3], selected: 3, crowded: true)!))  // A recycled element.
    precondition(!crowd.confirms(.closeTab, after: LiveTabStrip([7, 2, 9], selected: 9, crowded: true)!))
    precondition(crowd.confirms(.previousTab, after: LiveTabStrip([1, 8, 9], selected: 8, crowded: true)!))
    precondition(!crowd.confirms(.nextTab, after: LiveTabStrip([1, 8, 9], selected: 8, crowded: true)!))
    precondition(LiveTabStrip([1, 1], selected: 1) == nil)
    for n in [1, 2, 3, 8, 64, 127, 128, 129] {
      let ids = Array(0..<n)
      precondition((LiveTabStrip(ids, selected: n - 1) != nil) == (n <= 128))
      precondition(LiveTabStrip(ids, selected: n) == nil)
      for index in ids.indices {
        var repeated = ids
        repeated.insert(ids[index], at: n / 2)
        precondition(LiveTabStrip(repeated, selected: 0) == nil)
      }
    }
    runSafariTabChecks()
    runControlChecks()
    LiveProof.check()
    precondition(Set(LiveSettingsPane.allCases.map(settingsIdentifier)).count == LiveSettingsPane.allCases.count)
    let run = Run(allowed: { _ in false })
    do { try run.require(nil); preconditionFailure("Unauthorised system operation") } catch {}
    precondition(run.result(.unsupported, "").status == .unsupported)
    try? run.willDispatch()
    precondition(run.result(.unsupported, "").status == .uncertain)
    precondition(run.result(.denied, "").status == .uncertain)
    // The user's input stops an action before its next event. Before the
    // first one nothing happened; after it, it may have partly happened.
    var active = false
    let interrupted = Run(allowed: { _ in true }, userActive: { active })
    do {
      try interrupted.willDispatch()
      interrupted.didDispatch()
      active = true
      try interrupted.willDispatch()
      preconditionFailure("A second event posted while the user was active")
    } catch let failure as Failure {
      let partly = interrupted.result(failure.status, failure.message)
      precondition(partly.status == .uncertain && partly.message == LiveGuard.partlyForUser)
    } catch { preconditionFailure("\(error)") }
    let unrun = Run(allowed: { _ in true }, userActive: { true })
    do { try unrun.willDispatch(); preconditionFailure("Dispatched while the user was active") } catch let failure as Failure {
      let result = unrun.result(failure.status, failure.message)
      precondition(result.status == .denied && result.message == LiveGuard.stoppedForUser)
    } catch { preconditionFailure("\(error)") }
    print("Native Live targeting, geometry, keyboard, settings, scope and no-replay checks passed")
  }

  /// What counts as proof that a window closed, a tab opened, the desktop
  /// showed, a search ran or playback changed.
  private static func checkVisibleResults() {
    // A window the app no longer lists is closed, whatever the press replied.
    // No answer from the app is never proof.
    precondition(closed(listed: false, minimized: nil) && closed(listed: false, minimized: false))
    precondition(!closed(listed: true, minimized: false) && !closed(listed: nil, minimized: nil))
    precondition(!closed(listed: false, minimized: true))
    // An app that quit with its last window has closed it. One that doesn't
    // answer (listed nil), or shows a save question (listed), has not quit.
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try! child.run()
    precondition(!exited(child.processIdentifier) && !exited(1) && !exited(0) && !exited(-1))
    child.terminate()
    child.waitUntilExit()
    precondition(exited(child.processIdentifier))
    precondition(closed(exited: true, listed: nil, minimized: nil) && !closed(exited: false, listed: nil, minimized: nil))
    precondition(!closed(exited: false, listed: true, minimized: false))
    precondition(Set([noControl(readable: false, listed: false), noControl(readable: true, listed: true),
                      noControl(readable: true, listed: false)]).count == 3)

    // Safari's tab bar comes with the second tab and goes with the second to last.
    typealias Strip = LiveTabStrip<Int>
    let two = Strip([1, 2], selected: 2)!, three = Strip([1, 2, 3], selected: 3)!
    precondition(Strip.confirms(.newTab, before: nil, after: two, hidden: true))
    precondition(!Strip.confirms(.newTab, before: nil, after: two, hidden: false))
    precondition(!Strip.confirms(.newTab, before: nil, after: Strip([1, 2], selected: 1)!, hidden: true))
    precondition(!Strip.confirms(.newTab, before: nil, after: three, hidden: true))
    precondition(!Strip.confirms(.newTab, before: nil, after: nil, hidden: true))
    precondition(Strip.confirms(.closeTab, before: two, after: nil, hidden: true))
    precondition(!Strip.confirms(.closeTab, before: two, after: nil, hidden: false))
    precondition(!Strip.confirms(.closeTab, before: three, after: nil, hidden: true))
    precondition(Strip.confirms(.closeTab, before: three, after: Strip([1, 2], selected: 1)!, hidden: false))
    precondition(!Strip.confirms(.nextTab, before: two, after: nil, hidden: true))

    // A reopened tab returns to its old place, so only a new selected tab counts.
    precondition(three.confirms(.reopenTab, after: Strip([1, 9, 2, 3], selected: 9)!))
    precondition(!three.confirms(.reopenTab, after: three) && !three.confirms(.reopenTab, after: Strip([1, 2, 3, 9], selected: 3)!))
    precondition(Strip.confirms(.reopenTab, before: nil, after: Strip([1, 2], selected: 1)!, hidden: true))
    precondition(!Strip.confirms(.reopenTab, before: three, after: nil, hidden: false))
    let crowded = Strip([1, 2, 3], selected: 3, crowded: true)!
    precondition(crowded.confirms(.reopenTab, after: Strip([7, 2, 3, 4], selected: 2, crowded: true)!))
    precondition(!crowded.confirms(.reopenTab, after: Strip([7, 2, 3], selected: 2, crowded: true)!))

    // A paste: the caret moved by as much as the text grew.
    let caret = NSRange(location: 4, length: 0)
    precondition(pasted(at: caret, size: 10, now: NSRange(location: 9, length: 0), count: 15))
    for (now, count) in [(caret, 10), (NSRange(location: 9, length: 0), 10), (NSRange(location: 9, length: 0), nil),
                         (NSRange(location: 4, length: 5), 15), (NSRange(location: 2, length: 0), 8)] as [(NSRange, Int?)] {
      precondition(!pasted(at: caret, size: 10, now: now, count: count))
    }

    let folder = URL(fileURLWithPath: "/nowhere/projects/app")
    precondition(wentUp(from: folder, to: URL(fileURLWithPath: "/nowhere/projects")))
    for now in [folder, URL(fileURLWithPath: "/nowhere"), nil] { precondition(!wentUp(from: folder, to: now)) }
    precondition(!wentUp(from: URL(fileURLWithPath: "/"), to: URL(fileURLWithPath: "/")))
    let up = URL(fileURLWithPath: "/nowhere/projects")
    precondition(wentUp(title: "app", to: up, title: "projects", selected: folder))
    precondition(!wentUp(title: "app", to: up, title: "app", selected: folder))
    precondition(!wentUp(title: "app", to: up, title: "projects", selected: up.appending(path: "other")))
    precondition(!wentUp(title: "app", to: nil, title: "projects", selected: folder))
    precondition(!wentUp(title: "app", to: up, title: "projects", selected: nil) && !wentUp(title: "", to: up, title: "projects", selected: folder))

    let display = CGRect(x: 0, y: 0, width: 1512, height: 982), beside = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    func window(_ frame: CGRect, pid: pid_t = 7, layer: Int = 0, alpha: Double = 1) -> ScreenWindow {
      ScreenWindow(pid: pid, layer: layer, alpha: alpha, bounds: frame)
    }
    let page = CGRect(x: 100, y: 60, width: 900, height: 700)
    precondition(covering([window(page)], displays: [display], me: 1) == 1)
    precondition(covering([window(page.offsetBy(dx: -1200, dy: 0))], displays: [display, beside], me: 1) == 1)
    for hidden in [window(page, pid: 1), window(page, layer: 25), window(page, alpha: 0),
                   window(page.offsetBy(dx: 1405, dy: 0)), window(page.offsetBy(dx: 0, dy: -752)), window(.zero)] {
      precondition(covering([hidden], displays: [display], me: 1) == 0)
    }
    precondition(covering([window(page), window(page, pid: 8)], displays: [display], only: 8, me: 1) == 1)
    precondition(covering([window(page)], displays: [display], only: 8, me: 1) == 0)
    precondition(uncovered(before: 1, after: 0) && uncovered(before: 6, after: 1))
    precondition(!uncovered(before: 1, after: 1) && !uncovered(before: 6, after: 5))

    precondition(searched("Daft Punk", address: "https://www.google.com/search?client=safari&q=daft+punk&ie=UTF-8"))
    precondition(searched("a+b café", address: "https://duckduckgo.com/?q=a%2Bb%20caf%C3%A9"))
    for other in ["https://www.google.com/", "https://www.google.com/search?q=daft", "https://example.org/daft+punk", ""] {
      precondition(!searched("Daft Punk", address: other), other)
    }

    precondition(playbackChanged(.pause, before: true, now: false) && playbackChanged(.play, before: false, now: true))
    for (op, before, now) in [(LiveAction.Media.pause, true, true), (.pause, false, false), (.pause, false, true),
                              (.pause, nil, false), (.pause, true, nil), (.play, true, false), (.next, false, true)]
      as [(LiveAction.Media, Bool?, Bool?)] {
      precondition(!playbackChanged(op, before: before, now: now))
    }
    precondition(playsAudio("", 0) == nil)
    precondition(!protectedApps.contains("com.apple.systempreferences"))

    precondition(searchField("AXTextField", " Daft  punk", holds: "Daft Punk") && searchField("AXSearchField", "Daft+Punk", holds: "Daft Punk")
      && searchField("AXComboBox", "Radiohead", holds: "radiohead"))
    for (role, value) in [("AXStaticText", "Radiohead"), ("AXWindow", "Radiohead"), ("AXTextField", nil), ("AXTextField", ""),
                          ("AXTextField", "Radiohead Creep"), ("AXTextArea", "Radiohead")] as [(String, String?)] {
      precondition(!searchField(role, value, holds: "Radiohead"))
    }
    // The wheel's point: over the target window only, never one on top of it.
    let desk = CGRect(x: 0, y: 0, width: 1000, height: 800), whole = CGRect(x: 100, y: 100, width: 600, height: 600)
    func box(_ rect: CGRect, _ pid: pid_t, layer: Int = 0) -> ScreenWindow { ScreenWindow(pid: pid, layer: layer, alpha: 1, bounds: rect) }
    let middle = CGPoint(x: 400, y: 400), over = CGRect(x: 300, y: 300, width: 200, height: 200)
    func point(_ windows: [ScreenWindow]) -> CGPoint? { exposedPoint(middle, in: whole, pid: 7, windows: windows, displays: [desk]) }
    precondition(point([box(whole, 7), box(desk, 8)]) == middle)
    precondition(point([box(desk, 1, layer: 25), box(whole, 7)]) == middle)
    for pid in [8, 7] as [pid_t] {
      guard let other = point([box(over, pid), box(whole, 7)]) else { preconditionFailure("A free point exists") }
      precondition(whole.contains(other) && !over.contains(other))
    }
    precondition(point([box(desk, 8), box(whole, 7)]) == nil && point([]) == nil)
    precondition(point([box(whole.insetBy(dx: -20, dy: -20), 7)]) == middle)
    precondition(exposedPoint(middle, in: whole, pid: 7, windows: [box(whole, 7)], displays: [CGRect(x: 0, y: 0, width: 300, height: 800)])!.x < 300)
    precondition(atEdge(1, down: true) && atEdge(0, down: false) && !atEdge(0, down: true) && !atEdge(0.5, down: true) && !atEdge(1, down: false))
    precondition(reachedSite(URL(string: "https://nasa.gov")!, "https://www.nasa.gov/" as CFString))
    let site = URL(string: "https://cnbc.com")!
    for shown in ["cnbc.com", "www.cnbc.com/world/", "https://www.cnbc.com/"] { precondition(namesSite(site, shown), shown) }
    for shown in [nil, "", "cnbc", "cnbc.com.example.org", "search cnbc.com", "hgtv.com"] { precondition(!namesSite(site, shown)) }
    let search = LiveAction.url(LiveRouter.spotifyURL("Radiohead")!)
    precondition(inSpotify(.openApp("Spotify"), before: false) && inSpotify(search, before: false))
    precondition(inSpotify(.media(.pause), before: true) && !inSpotify(.media(.pause), before: false))
    precondition(!inSpotify(.openApp("Safari"), before: true) && !inSpotify(.browser(.newTab), before: true))
    precondition(!inSpotify(.url(URL(string: "https://cnbc.com")!), before: true) && !inSpotify(.quitApp("Spotify"), before: true))
    precondition(!handles("spotify", URL(fileURLWithPath: "/System/Applications/Mission Control.app")))
  }

  private static func checkHistoricalProperties() {
    // 905197d. A dialog veto must dominate an otherwise routine Return,
    // including search fields and the no-focus media exceptions.
    let browsers = ["com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox",
                    "com.microsoft.edgemac", "com.brave.Browser"]
    let media = ["com.spotify.client", "com.apple.Music"]
    let others = ["com.apple.Terminal", "com.openai.chat", "com.example.fixture"]
    let toolbar = ["AXToolbar", "AXWindow"]
    for app in browsers + media + others + ["com.apple.finder", "com.apple.Notes"] {
      precondition(!LiveController.routineReturn(bundle: app, focus: nil))
      for status: AXError in [.noValue, .success, .cannotComplete, .apiDisabled, .attributeUnsupported, .invalidUIElement] {
        precondition(LiveController.routineReturn(bundle: app, focus: nil, absence: status)
          == (media.contains(app) && status == .noValue))
      }
      for parent in ["AXWebArea", "AXSheet", "AXDialog", "AXWindow", "AXMenu", "AXPopover", "AXForm", ""] {
        for role in ["AXSearchField", "AXTextField", "AXComboBox", "AXRow"] {
          for name in ["Search", "Smart Search Field", "Track"] {
            precondition(!LiveController.routineReturn(bundle: app, focus: (role, name, ""),
              parents: [parent, "AXTable"] + toolbar))
          }
        }
      }
      for title in ["Delete", "Buy", "Send message", "Confirm", "Post"] {
        for role in ["AXRow", "AXCell", "AXGroup", "AXWebArea", "AXSearchField"] {
          precondition(!LiveController.routineReturn(bundle: app, focus: (role, title, ""),
            parents: ["AXTable"] + toolbar))
        }
      }
      precondition(LiveController.routineReturn(bundle: app, focus: ("AXSearchField", "Search", ""),
        parents: toolbar) == (media.contains(app) || ["com.apple.finder", "com.apple.Notes"].contains(app)))
      for role in ["AXButton", "AXSecureTextField", "AXTextArea", "AXSearchField", "AXTextField", "AXRow"] {
        for title in ["Search", "Smart Search Field", "Delete", ""] {
          for veto in ["Confirmation", " ", "⚠️"] {
            precondition(!LiveController.routineReturn(bundle: app, focus: (role, title, veto), parents: ["AXTable"] + toolbar))
          }
          if ["AXButton", "AXSecureTextField", "AXTextArea"].contains(role) {
            precondition(!LiveController.routineReturn(bundle: app, focus: (role, title, ""), parents: toolbar))
          }
        }
      }
      for role in ["AXTextField", "AXComboBox"] {
        for title in ["Address and Search Bar", "SEARCH OR ENTER ADDRESS", "Smart Search Field"] {
          precondition(LiveController.routineReturn(bundle: app, focus: (role, title, ""), parents: toolbar)
            == browsers.contains(app))
          precondition(!LiveController.routineReturn(bundle: app, focus: (role, title, ""), parents: ["AXWindow"]))
          precondition(!LiveController.routineReturn(bundle: app, focus: (role, title + " preview", ""), parents: toolbar))
        }
      }
    }

    // 92555d8 and 656cebf. Sweep fractional resize steps across the whole
    // supported range and check both horizontal and vertical monotonicity.
    for small in [false, true] {
      var previous = CGSize.zero
      for quarter in 128...528 {
        let size = BubbleLayout(edge: CGFloat(quarter) / 4, small: small).size
        precondition(size.width >= previous.width && size.height >= previous.height)
        precondition(size.width.rounded() == size.width && size.height.rounded() == size.height)
        precondition(small ? size.height <= 38 && size.width <= 258 : size.height <= 220 && size.width <= 522)
        previous = size
      }
    }
    for hover in [false, true] {
      for live in [false, true] {
        precondition(!CompanionController.showsControls(state: "Listening", hovering: hover, live: live))
        for state in ["Working", "Thinking", "Done"] {
          precondition(CompanionController.showsControls(state: state, hovering: hover, live: live) == (!live || hover))
        }
      }
    }

    // 8edf7b8. Action text and raw planner traces must stay out of UI labels.
    for marker in ["PrivateMarker", "/tmp/Example", "https://example.invalid/test", "🧪試験"] {
      for action: LiveAction in [.insert(marker), .openApp(marker), .rename(marker), .webSearch(marker), .conversation(marker)] {
        precondition(!action.feedback.contains(marker))
      }
      for prefix in ["instant:", "  INSTANT:", "\nInstant:"] {
        precondition(LiveController.completionReply(answer: "", note: prefix + marker, acted: false).isEmpty)
      }
      precondition(LiveController.completionReply(answer: "", note: marker, acted: true).isEmpty)
      precondition(LiveController.completionReply(answer: marker, note: "instant:", acted: true) == marker)
    }
    print("Return vetoes, recorder sizing, companion visibility and action privacy passed")
  }

  private static func runSafariTabChecks() {
    typealias Bar = LiveSafariTabs
    precondition(Bar.marker("TabBar?isSeparate=false", "TabBar"))
    precondition(!Bar.marker("TabBarTab?isActive=true", "TabBar"))
    let id = "TabBarTab?isNarrow=false&isActive=true"
    precondition(Bar.isTab("AXRadioButton", identifier: id))
    precondition(Bar.isTab("AXTabButton", identifier: id))
    precondition(Bar.state(selected: nil, value: nil, identifier: id) == .on)
    precondition(Bar.state(selected: false, value: nil, identifier: id) == .invalid)
    precondition(Bar.state(selected: true, value: true, identifier: id + "&isActive=false") == .invalid)
    precondition(Bar.state(selected: nil, value: nil, identifier: "TabBarTab?notisActive=true") == .unknown)
    precondition(Bar.isTab("AXTab", identifier: "TabBarTab?isActive=false"))
    precondition(!Bar.isTab("AXWebArea", identifier: id))
    precondition(!Bar.isTab("AXButton", identifier: "TabBarTabCloseButton"))
    precondition(Bar.state(selected: nil, value: "On") == .on)
    precondition(Bar.state(selected: nil, value: NSNumber(value: 0)) == .off)
    precondition(Bar.state(selected: true, value: nil) == .on)
    precondition(Bar.state(selected: false, value: "off") == .off)
    precondition(Bar.state(selected: false, value: 1) == .invalid)
    precondition(Bar.state(selected: nil, value: "mixed") == .invalid)

    let before = Bar.resolve([(1, .on), (2, .off), (3, .off)], declared: nil)!
    let after = Bar.resolve([(1, .off), (2, .off), (3, .on)], declared: 3)!
    precondition(before.confirms(.previousTab, after: after))
    precondition(!before.confirms(.nextTab, after: after))
    precondition(!before.confirms(.previousTab, after: before))
    precondition(Bar.resolve([(1, .on), (2, .on)], declared: nil) == nil)
    precondition(Bar.resolve([(1, .on), (2, .unknown)], declared: nil) == nil)
    precondition(Bar.resolve([(1, .on), (1, .off)], declared: nil) == nil)
    precondition(Bar.resolve([(1, .off), (2, .off)], declared: nil) == nil)
    precondition(Bar.resolve([(1, .off), (2, .on)], declared: 1) == nil)
  }

  /// Missing optional AX attributes are common in WebKit and NSText. A contradictory one vetoes the path.
  private static func checkEditorOwnership() {
    let states: [Bool?] = [nil, true, false]
    for (role, subrole, aria, valid) in [
      ("AXTextArea", "", "", true), ("AXScrollArea", "", "", true), ("AXWebArea", "", "", true),
      ("AXWindow", "AXStandardWindow", "", true), ("AXGroup", "", "form", true),
      ("AXMenu", "", "", false), ("AXSheet", "", "", false), ("AXGroup", "", "dialog", false),
      ("AXGroup", "AXApplicationDialog", "", false), ("AXTextField", "AXSecureTextField", "", false)
    ] {
      for hidden in states {
        for enabled in states {
          for modal in states {
            let allowed = LiveControlQuery.permitsEditorAncestor(role: role, subrole: subrole, aria: aria,
              hidden: hidden, enabled: enabled, modal: modal)
            precondition(allowed == (valid && !(hidden ?? false) && (enabled ?? true) && !(modal ?? false)))
          }
        }
      }
    }
    for app in ["com.apple.TextEdit", "com.apple.Safari", "com.google.Chrome"] {
      for same in [false, true] {
        for pid: pid_t in [0, 10, 11, 12] {
          for renderer: pid_t? in [nil, 11] {
            let valid = pid == 10 || (app != "com.apple.TextEdit" && pid == 11 && renderer == 11)
            precondition(Target.owns(appID: app, appPID: 10, controlPID: pid, webPID: renderer,
              sameWindow: same) == (same && valid))
          }
        }
      }
    }
  }

  /// A Finder window's folder comes from a path it exposes, or from the
  /// selected item's own URL when the window's title names its folder.
  private static func checkWindowFolder() {
    let name: (URL) -> String = { $0.path == "/Users/a/Documents" ? "Documents" : $0.lastPathComponent }
    let docs = URL(fileURLWithPath: "/Users/a/Documents", isDirectory: true)
    let file = URL(fileURLWithPath: "/Users/a/Documents/plan.txt")
    // A path the window exposes wins, whatever is selected or titled.
    precondition(windowFolder(path: docs, title: "", selected: nil, displayName: name) == docs)
    // No path: the selection names the folder only when the title agrees.
    precondition(windowFolder(path: nil, title: "Documents", selected: file, displayName: name)?.path == docs.path)
    precondition(windowFolder(path: nil, title: "Downloads", selected: file, displayName: name) == nil)
    precondition(windowFolder(path: nil, title: "", selected: file, displayName: name) == nil)
    // Never from the title alone, and not from a non-file URL.
    precondition(windowFolder(path: nil, title: "Documents", selected: nil, displayName: name) == nil)
    precondition(windowFolder(path: nil, title: "Documents", selected: URL(string: "https://example.com/Documents/x"),
                              displayName: name) == nil)
    // A localized display name counts, as Finder titles the window with it.
    let local: (URL) -> String = { $0.path == "/Users/a/Documents" ? "Dokumente" : $0.lastPathComponent }
    precondition(windowFolder(path: nil, title: "Dokumente", selected: file, displayName: local)?.path == docs.path)
    // A search or Recents window shows items from many folders: its title names none of them.
    precondition(windowFolder(path: nil, title: "Recents", selected: file, displayName: name) == nil)
  }

  private static func checkMessageButtons() {
    let phrase = "Down by the message box, choose Browse."
    precondition(LiveRouter.route(phrase) == .planner)
    precondition(LiveRouter.messageControl(phrase) == .actions([.messageButton("browse")]))
    for verb in ["choose", "pick", "press", "tap", "click"] {
      for tool in ["browse", "explore", "library", "history"] {
        let text = "Below the Message field, \(verb) the \(tool) button."
        precondition(LiveRouter.messageControl(text) == .actions([.messageButton(tool)]))
        for wrong in ["Don't " + text, text + " Then send", "Write " + text, text + " twice"] {
          precondition(LiveRouter.messageControl(wrong) == nil)
        }
      }
      for tool in ["send", "submit", "approve", "attach", "upload", "delete", "share", "pay", "next"] {
        precondition(!LiveAction.messageButton(tool).isValid)
        guard case .clarify = LiveRouter.messageControl("By Message box \(verb) \(tool)") else {
          preconditionFailure("Not a message tool")
        }
      }
    }
    // Screen points in a display above or left of the primary are negative.
    for x in [-2048, 0, 1440] {
      for y in [-1200, 0, 900] {
        let window = CGRect(x: x, y: y, width: 880, height: 650)
        let field = CGRect(x: x + 200, y: y + 470, width: 480, height: 50)
        for gap in [-45, -1, 0, 7, 24, 25, 45] {
          for dx in [-1, 0, 225, 400, 401] {
            let tool = CGRect(x: x + 200 + dx, y: y + 520 + gap, width: 80, height: 32)
            let valid = (0...24).contains(gap) && (0...400).contains(dx)
            precondition(LiveControlQuery.besideMessage(button: tool, message: field, in: window) == valid)
          }
        }
      }
    }
  }

  private static func runControlChecks() {
    checkMessageButtons()
    let safari = "com.apple.Safari", finder = "com.apple.finder"
    precondition(Target.owns(appID: safari, appPID: 10, controlPID: 11, webPID: 11, sameWindow: true))
    precondition(!Target.owns(appID: safari, appPID: 10, controlPID: 11, webPID: 11, sameWindow: false))
    precondition(!Target.owns(appID: safari, appPID: 10, controlPID: 11, webPID: 12, sameWindow: true))
    precondition(!Target.owns(appID: safari, appPID: 10, controlPID: 11, webPID: nil, sameWindow: true))
    precondition(!Target.owns(appID: finder, appPID: 10, controlPID: 11, webPID: 11, sameWindow: true))
    precondition(Target.owns(appID: finder, appPID: 10, controlPID: 10, webPID: nil, sameWindow: true))
    precondition(!Target.owns(appID: safari, appPID: 10, controlPID: 0, webPID: 0, sameWindow: true))
    precondition(Failure.waiting("Window unavailable").pendingWindow && !Failure.denied("Focus changed").pendingWindow)
    let name = "/tmp/Blue Notebook.txt", file = "file:///tmp/Blue%20Notebook.txt" as CFString
    precondition(Self.selectedURL(nil, filename: name)?.path == name)
    precondition(Self.selectedURL(file, filename: name)?.path == name)
    precondition(Self.selectedURL(file, filename: "/tmp/Other.txt") == nil)
    precondition(Self.selectedURL(nil, filename: "Blue Notebook.txt") == nil)
    precondition(Self.selectedURL(nil, filename: "/tmp/../Other.txt") == nil)
    precondition(Self.selectedURL("file://remote/path" as CFString, filename: name) == nil)
    precondition(LiveRouter.route("Show /tmp/Blue Notebook.txt in Finder") == .actions([.revealFile(name)]))
    precondition(LiveRouter.route("Open Safari and focus the Search field") ==
      .actions([.openApp("Safari"), .focusField("search")]))
    precondition(LiveRouter.route("Open Safari and go to the URL bar") ==
      .actions([.openApp("Safari"), .browser(.address)]))
    let phrases: [(String, LiveAction)] = [
      ("Focus the Search field", .focusField("search")),
      ("Click on the search box", .focusField("search")),
      ("Click Next page", .click("next page")),
      ("Click Show details", .click("show details")),
      ("Click on the “Show details” button", .click("show details")),
      ("Click the Message box once.", .focusField("message")),
      ("Tap the Winter plans thread once", .conversation("winter plans")),
      ("Click on the Blue notebook project once", .project("blue notebook")),
      ("Click Go back", .click("go back")),
      ("Click on the URL", .browser(.address)),
    ]
    for (request, action) in phrases {
      precondition(LiveRouter.route(request) == .actions([action]), "Incorrect navigation route: \(request)")
    }
    for verb in ["Click", "Click on", "Press", "Tap"] {
      for label in ["Browse", "Show details", "Go back", "Help"] {
        precondition(LiveRouter.route("\(verb) the \(label) button once.") == .actions([.click(label.lowercased())]))
      }
      // Never a direct press. Unlisted labels go to the approval-gated
      // planner; permission prompts and irreversible alternatives stay inert.
      for label in ["Delete", "Send", "Allow", "Approve", "Browse twice", "Browse once", "Browse or submit"] {
        let route = LiveRouter.route("\(verb) \(label) once.")
        if case .actions = route { preconditionFailure(label) }
        if ["Allow", "Approve", "Browse or submit"].contains(label), case .planner = route { preconditionFailure(label) }
      }
    }
    for name in ["my", "fourth", "seventh", "twentieth", "most recent", "active", "archive", "erase"] {
      for kind in ["project", "thread", "chat", "conversation"] {
        guard case .clarify = LiveRouter.route("Click the \(name) \(kind) once") else {
          preconditionFailure("Ambiguous direct target: \(name) \(kind)")
        }
      }
    }
    for request in ["Click delete", "Click the submit button", "Focus the password field", "Click send",
                    "Click the Send project once", "Click the last conversation", "Click the new chat once",
                    "Click Message once", "Click the Message button once", "Click Browse once, never mind",
                    "Click Allow once", "Click next if available", "Click the next page or submit", "Don't click next",
                    "Click details then delete my account", "Click Show details, but ask first"] {
      // None of these may become a direct AXPress. A plain named click on an
      // unlisted label goes to the screen planner, whose safety gate asks
      // before Send, Delete, Submit or Pay; refusals stay refusals for
      // negations, withdrawals, permission prompts, sidebar items and
      // irreversible conditions.
      let route = LiveRouter.route(request)
      if case .actions = route { preconditionFailure("Unsafe direct navigation: \(request)") }
      let planned = ["Click delete", "Click the submit button", "Click send", "Click next if available"]
      guard planned.contains(request) ? route == .planner : { if case .clarify = route { return true }; return false }()
      else { preconditionFailure("Unexpected route for \(request): \(route)") }
    }
    precondition(!LiveAction.click("Approve").isValid && !LiveAction.focusField("Security code").isValid)
    let click = try! LiveControlQuery("Show details", focus: false)
    let focus = try! LiveControlQuery("search", focus: true)
    let empty = try! LiveControlQuery("empty editor", focus: true)
    let message = try! LiveControlQuery("message", focus: true)
    precondition(message.emptyEditor && message.permitsEditor(in: "com.apple.Safari"))
    precondition(message.permitsEditor(in: "com.openai.chat") && !empty.permitsEditor(in: "com.openai.chat"))
    precondition(!message.permitsEditor(in: "com.apple.TextEdit") && !message.permitsEditor(in: "com.example.chat"))
    for role in ["AXTextArea", "AXButton", "AXTextField", "AXSearchField"] {
      for names in [[], ["Message"], ["Search"], ["Message", "Send"]] {
        let match = message.matches(role: role, names: names, hints: [], inForm: true)
        precondition(match == (role == "AXTextArea" && names == ["Message"]))
        precondition(!message.matches(role: role, names: names, hints: ["submit"], inForm: true))
      }
    }
    // No pointer or key events. Exercise missing, duplicate and independently
    // verified edges, with selection, count and focus changing independently.
    let center = CGPoint(x: 40, y: 12), a = CGPoint(x: 4, y: 12), b = CGPoint(x: 76, y: 12)
    var statesChecked = 0
    for query in [click, focus, empty] {
      for same in [true, false] {
        for count: Int? in [nil, 0, 1] {
          for selection: NSRange? in [nil, .init(location: 0, length: 0), .init(location: 1, length: 0), .init(location: 0, length: 1)] {
            for edges in [[], [a], [a, a], [a, b]] {
              for mask in 0..<8 {
                let exposed = [center, a, b].enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)
                let verified = query.canConfirmFocus(sameField: same, count: count, selection: selection,
                  center: center, edges: edges, visible: exposed.contains)
                let ready = query.emptyEditor && same && count == 0 && selection == NSRange(location: 0, length: 0)
                precondition(verified == (ready && (mask & 1 == 1 || (edges == [a, b] && mask == 6))))
                statesChecked += 1
              }
            }
          }
        }
      }
    }
    print("\(statesChecked) read-only focus decisions passed")
    for role in ["AXButton", "AXTextArea", "AXLink", "AXTextField", "AXSearchField"] {
      for label in ["", "Chat with ChatGPT", "Search", "Password", "Submit", "Delete"] {
        for form in [true, false] {
          let expected = role == "AXTextArea" && ["", "Chat with ChatGPT", "Search"].contains(label)
          precondition(empty.matches(role: role, names: [label], hints: [], inForm: form) == expected)
          precondition(!empty.matches(role: role, names: [label], hints: ["Payment"], inForm: form))
        }
      }
    }
    let states: [Bool?] = [nil, false, true]
    for initial in states {
      for current in states {
        precondition(click.permitsDispatch(expanded: initial, current: current) == (initial == current))
        precondition(focus.permitsDispatch(expanded: initial, current: current))
      }
    }
    // Count expensive follow-up probes on a synthetic 1,024-control window.
    var probes = 0
    for index in 0..<1024 {
      let names = [index == 733 ? " Show  DETAILS " : "Item \(index)"]
      if click.candidate(role: "AXButton", names: names, inForm: false) { probes += 1 }
      precondition(click.matches(role: "AXButton", names: names, hints: [], inForm: false) == (index == 733))
    }
    precondition(probes == 1)
    print("AX candidate probes on 1024 labeled buttons: \(probes)")
    for form in [true, false] {
      for role in ["AXButton", "AXLink", "AXComboBox", "AXTextField", "AXSearchField", "AXMenu"] {
        let canClick = !form && ["AXButton", "AXLink"].contains(role)
        let canFocus = ["AXComboBox", "AXTextField", "AXSearchField"].contains(role)
        precondition(click.candidate(role: role, names: [], inForm: form) == canClick)
        precondition(focus.candidate(role: role, names: [], inForm: form) == canFocus)
        precondition(!click.matches(role: role, names: [], hints: [], inForm: form))
        precondition(!focus.matches(role: role, names: ["Search"], hints: ["Password"], inForm: form))
      }
    }
    precondition(click.matches(role: "AXButton", names: ["Show details"], hints: [], inForm: false))
    precondition(click.matches(role: "AXLink", names: ["Show  Details"], hints: [], inForm: false))
    precondition(!click.matches(role: "AXButton", names: ["Show details"], hints: [], inForm: true))
    precondition(!click.matches(role: "AXButton", names: ["Show details"], hints: ["Submit"], inForm: false))
    precondition(!click.matches(role: "AXLink", names: ["Show details and send"], hints: [], inForm: false))
    precondition(!click.matches(role: "AXButton", names: ["Show details", "Delete"], hints: [], inForm: false))
    precondition(!click.matches(role: "AXMenuItem", names: ["Show details"], hints: [], inForm: false))
    precondition(focus.matches(role: "AXTextField", names: ["Search"], hints: [], inForm: true))
    precondition(!focus.matches(role: "AXButton", names: ["Search"], hints: [], inForm: true))
    let page = URL(string: "http://127.0.0.1:9401/fixture")!
    precondition(LiveControlQuery.webURL("/next" as CFString, relativeTo: page)?.path == "/next")
    for destination in ["file:///private/tmp", "javascript:example", "/remove", "//example.org",
                        "http://127.0.0.1:1234/next", "/%73ubmit", "/next?execute=1", "/app.dmg"] {
      precondition(LiveControlQuery.webURL(destination as CFString, relativeTo: page) == nil)
    }
  }
}
