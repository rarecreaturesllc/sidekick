// Isolated, read-only AX snapshots. No app launch, window or actual sends.
// swiftc -parse-as-library Sources/LiveInteraction{,Scene}.swift Tests/LiveReceiptChecks.swift -o .build/live-operator/receipt-check
import AppKit

@main struct LiveReceiptChecks {
  typealias Scene = LiveConversationScene
  static func main() {
    let ticket = "0CE63D72-FD37-422A-8086-59A4AA99B7DE", marker = "SM"
    let project = "Synthetic project", title = "Synthetic conversation"
    let prompt = LiveDeliveryCheck.prompt(ticket: ticket, marker: marker)
    let done = "\(marker) \(ticket) DONE"
    var nodes: [Scene.Node] = []
    @discardableResult func add(_ parent: Int?, _ role: String, _ name: String = "") -> Int {
      nodes.append(.init(ref: .init(raw: NSObject()), parent: parent, role: role, name: name))
      return nodes.count - 1
    }
    let window = add(nil, "AXWindow"), root = add(window, "AXWebArea")
    let nav = add(root, "AXGroup", "Sidebar"), group = add(nav, "AXGroup")
    let projectRow = add(group, "AXButton", project)
    nodes[projectRow].expanded = true
    let row = add(group, "AXButton", title)
    nodes[row].selected = true
    let body = add(root, "AXGroup", "Conversation")
    let header = add(body, "AXHeading", "Current conversation: " + title)
    let chat = add(body, "AXGroup", "Messages")
    let user = add(chat, "AXGroup", "User")
    let question = add(user, "AXStaticText", prompt)
    let edit = add(user, "AXButton", "Edit message")
    let reply = add(chat, "AXGroup", "Assistant")
    let answer = add(reply, "AXStaticText", done)
    let copy = add(reply, "AXButton", "Copy response")
    let field = add(body, "AXTextArea", "Other editor")
    nodes[field].value = ""
    func scene(_ modify: (inout [Scene.Node]) -> Void) -> Scene {
      var candidate = nodes
      modify(&candidate)
      return Scene(pid: 7, window: nodes[window].ref, nodes: candidate, focused: nil)
    }
    // A nested label belongs to the outer row if *any* matched ancestor
    // is reachable, even when the original row is more than 64 hops away.
    for distance in [1, 2, 32, 63, 64, 65] {
      for duplicate in [false, true] {
        let page = scene { tree in
          var parent = projectRow
          for level in 1...(distance * 3) {
            tree.append(.init(ref: .init(raw: NSObject()), parent: parent, role: "AXGroup",
                              name: level % distance == 0 ? project : ""))
            parent = tree.count - 1
          }
          if duplicate {
            tree.append(.init(ref: .init(raw: NSObject()), parent: nav, role: "AXHeading", name: project))
          }
        }
        let ambiguous = duplicate || distance > 64
        do {
          let index = try page.project(project)
          precondition(!ambiguous && index == projectRow)
        } catch LiveInteractionFailure.ambiguous {
          precondition(ambiguous)
        } catch { preconditionFailure("Unexpected project lookup failure") }
      }
    }
    // Text fragments in one accessibility group are separate lines. A marker
    // in an earlier assistant turn can neither complete nor spoil this turn.
    for separator in ["\n", "\r\n", "\u{2028}"] {
      for tail in [done, "\(marker) \(ticket) BLOCKED"] {
        for (prior, duplicate) in [("Working", false), (done, true)] {
          let page = scene { copy in
            copy[question].name = "User note" + separator + ticket + "."
            copy[answer].name = prior
            copy.append(.init(ref: .init(raw: NSObject()), parent: reply, role: "AXStaticText",
                              name: "Update" + separator + tail))
          }
          precondition(page.hasTicket(ticket) && !page.hasTicket(String(ticket.dropLast())))
          switch page.result(ticket: ticket, marker: marker, reviewingDraft: true) {
          case .blocked where duplicate: break
          case .completed(let blocked, _) where !duplicate && blocked == (tail != done): break
          default: preconditionFailure("Wrong result for fragmented assistant turn")
          }
        }
      }
    }
    func check(_ accepted: Bool, _ edit: (inout [Scene.Node]) -> Void, line: Int = #line) {
      let snapshot = scene(edit)
      let result = snapshot.checkObservation(project: project, ticket: ticket, marker: marker)
      precondition(result.matchedReply == accepted && result.thread == (accepted ? title : nil),
                   "Incorrect receipt at \(line): \(result.detail)")
      for forbidden in [ticket, project, title, prompt, done, "Other editor"] {
        precondition(!result.detail.contains(forbidden))
      }
    }
    check(true) { _ in }
    check(true) { $0[question].name += "\n" }
    check(true) { $0[row].selected = false }
    check(true) { $0[user].name = ""; $0[reply].name = "" }
    check(true) {
      $0[field].richChat = true
      $0[field].value = "\n"
      $0[field].presentationMarker = true
      $0[field].emptyLineMarker = "\n"
      $0[field].markerCount = .matched
      $0[field].markerCaret = .start
    }
    check(false) { $0[row].selected = false; $0[header].name = title }
    check(false) {
      $0[row].selected = false
      $0.append(.init(ref: .init(raw: NSObject()), parent: nav, role: "AXButton", name: title))
    }
    check(false) {
      $0[row].selected = false
      $0[header].name = project
      $0.append(.init(ref: .init(raw: NSObject()), parent: body, role: "AXGroup", name: project, expanded: true))
    }
    check(false) {
      $0[field] = .init(ref: .init(raw: NSObject()), parent: root, role: "AXTextArea", value: "")
    }
    check(false) {
      $0.append(.init(ref: .init(raw: NSObject()), parent: body, role: "AXGroup", name: "User"))
    }
    check(false) { $0[header].name = "Current conversation: Another" }
    check(false) { $0[user].name = ""; $0[reply].name = ""; $0[edit].name = "Edit" }
    check(false) { $0[user].name = ""; $0[reply].name = ""; $0[copy].name = "Copy" }
    check(false) { $0[user].name = "Assistant" }
    check(false) { $0[reply].name = "User" }
    check(false) { $0[question].name += "\n\n" }
    check(false) { $0[answer].name = "Received " + done }
    check(false) { $0[answer].visible = false }
    check(false) { $0[chat].name = "Preview" }
    check(false) { $0[reply].subrole = "AXDocumentBlockQuote" }
    check(false) { $0[reply].visible = false }
    check(false) { $0[field].value = "My draft" }
    check(false) { $0[root].busy = true }
    check(false) { $0.append($0[answer]) }
    check(false) { $0.append($0[question]) }
    check(false) { $0.append(.init(ref: .init(raw: NSObject()), parent: chat, role: "AXStaticText", name: "more")) }
    check(false) { $0.append(.init(ref: .init(raw: NSObject()), parent: body, role: "AXButton", name: "Allow once")) }
    check(false) { $0.append(.init(ref: .init(raw: NSObject()), parent: window, role: "AXWebArea")) }
    for role in ["AXTextArea", "AXToolbar", "AXTextField", "AXCode", "AXBlockQuote"] {
      let changed = scene { $0[user] = .init(ref: .init(raw: NSObject()), parent: chat, role: role) }
      precondition(changed.visibleCheckTicket(marker: marker) == nil)
    }
    precondition(scene { $0[user].name = "Sidebar" }.visibleCheckTicket(marker: marker) == nil)
    precondition(scene { $0[question].name += " " }.visibleCheckTicket(marker: marker) == nil)
    precondition(scene { $0[question].name += "\n" }.visibleCheckTicket(marker: marker) == ticket)
    precondition(scene { _ in }.visibleCheckTicket(marker: "other") == nil)
    print("Verified read-only delivery check evidence, attribution, scope, privacy and decoys")
  }
}
