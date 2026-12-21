import AppKit
import SwiftUI
import FreefallClient

extension LiveController {
  fileprivate var canEndSavedTask: Bool {
    builtIn && recoveryAvailable && !active && !listening && !sharing &&
      objective == nil && execution == nil && !driveInProgress
  }

  /// This is a local history operation, never a Live command. Stop, a new turn
  /// or a change of ownership invalidates the confirmation.
  fileprivate func confirmEnd(_ task: LiveObjectiveEngine.SavedTask) {
    func trusted() -> Bool {
      canEndSavedTask && NSApp.isActive && guardrail.desktopAvailable &&
        !InjectedInput.shared.posting && !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent)
    }
    guard trusted(), approval == nil, NSApp.modalWindow == nil else { return }
    let operation = operationID
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "End this saved task?"
    alert.informativeText = "\(task.title) · Saved \(task.updated.formatted())\n\n" +
      "You won’t be able to resume this task. Its report and history will stay on this Mac.\n\n" +
      task.warning
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
    let end = alert.addButton(withTitle: "End saved task")
    end.keyEquivalent = ""
    end.hasDestructiveAction = true
    approval = alert
    let response = alert.runModal()
    guard approval === alert else { return }
    approval = nil
    guard response == .alertSecondButtonReturn, operation == operationID, trusted() else { return }
    do {
      let result = try LiveObjectiveEngine.endSavedTask(task)
      reportURL = result.historyUpdated ? result.report : LiveObjectiveEngine.lastReport()
      recoveryAvailable = false
      status = result.historyUpdated ? "Saved task ended. Report and history kept." :
        "Saved task ended. The checkpoint was kept, but the report or timeline update failed."
    } catch {
      (reportURL, recoveryAvailable) = LiveObjectiveEngine.recoveryInfo()
      status = LiveObjectiveEngine.explain(error)
    }
  }

  /// Consent is process-local. The default button is always Cancel. Holding the
  /// operation generation across the modal closes the race with emergency Stop.
  func review(title: String, detail: String, accept: String, id: UUID) async -> Bool {
    guard validDrive(id), approval == nil, NSApp.modalWindow == nil, !InjectedInput.shared.posting,
          !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) else { return false }
    let prior = NSWorkspace.shared.frontmostApplication
    let alert = NSAlert()
    alert.messageText = title
    if detail.count < 280 {
      alert.informativeText = detail
    } else {
      alert.informativeText = "Review the scope, exact destinations and limits before allowing control."
      let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 310))
      scroll.hasVerticalScroller = true
      scroll.hasHorizontalScroller = false
      scroll.borderType = .bezelBorder
      let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
      text.isEditable = false
      text.isSelectable = true
      text.isRichText = false
      text.isVerticallyResizable = true
      text.isHorizontallyResizable = false
      text.autoresizingMask = [.width]
      text.textContainer?.widthTracksTextView = true
      text.textContainerInset = NSSize(width: 10, height: 10)
      text.font = .systemFont(ofSize: 13)
      text.textColor = .labelColor
      text.string = detail
      scroll.documentView = text
      alert.accessoryView = scroll
    }
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: accept)
    alert.buttons[0].keyEquivalent = "\r"
    alert.buttons[1].keyEquivalent = ""
    approval = alert
    NSApp.activate(ignoringOtherApps: true)
    let result = alert.runModal()
    guard approval === alert else { return false }
    approval = nil
    let approved = result == .alertSecondButtonReturn && validDrive(id) && !InjectedInput.shared.posting &&
      !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent)
    if let prior, prior != .current {
      guard !prior.isTerminated, NSApp.isActive else { return false }
      prior.activate(options: [])
      if approved {
        let restored = try? await LiveNative.until(750) {
          prior.isActive && NSWorkspace.shared.frontmostApplication == prior
        }
        guard restored == true else { return false }
      }
    }
    return approved && validDrive(id)
  }

  func runRecipe(_ label: String, id: UUID) async {
    guard let operation = LiveRecipe.Action(rawValue: label), validDrive(id), NSApp.modalWindow == nil else {
      completeTurn(id, outcome: "No approved recipe", message: "Choose an approved Swift build or test.")
      return
    }
    let picker = NSOpenPanel()
    picker.title = "Choose a trusted Swift package"
    picker.prompt = "Review"
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.allowsMultipleSelection = false
    picker.resolvesAliases = false
    NSApp.activate(ignoringOtherApps: true)
    guard picker.runModal() == .OK, let folder = picker.url, validDrive(id),
      !InjectedInput.shared.posting && !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) else {
      completeTurn(id, outcome: "Cancelled", message: "Cancelled", suspected: false)
      return
    }
    do {
      let task = try LiveRecipe(directory: folder, action: operation)
      let notice = "Run /usr/bin/swift \(operation.rawValue) in \(task.directory.path) for up to 15 minutes. This runs trusted package, plugin and test code as your account. It can modify files or access the network. Output is saved privately on this Mac."
      guard await review(title: "Run trusted project code?", detail: notice, accept: "Run once", id: id) else {
        completeTurn(id, outcome: "Cancelled", message: "Cancelled", suspected: false)
        return
      }
      status = operation == .build ? "Building" : "Testing"
      let result = try await task.run()
      guard operationID == id else { return }
      reportURL = result.log
      let message = result.timedOut ? "The task timed out." : result.success ? "Task passed." : "Task failed."
      completeTurn(id, outcome: message, message: message + " See the local log.", success: result.success)
    } catch {
      completeTurn(id, outcome: "Task unavailable", message: LiveObjectiveEngine.explain(error))
    }
  }
}

struct LiveObjectiveControls: View {
  @InterfaceColors private var scheme
  @ObservedObject var controller: LiveController
  @State private var names = [String]()
  @State private var expanded = false
  @State private var savedTask: LiveObjectiveEngine.SavedTask?

  private func refreshSavedTask() {
    savedTask = controller.recoveryAvailable && !controller.working
      ? try? LiveObjectiveEngine.savedTask() : nil
  }

  private func refresh() {
    let files = (try? FileManager.default.contentsOfDirectory(at: LiveFiles.plans,
      includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    names = files.filter { $0.pathExtension == "json" }.compactMap { url in
      let name = url.deletingPathExtension().lastPathComponent
      return (try? LiveObjective.named(name)) != nil ? name : nil
    }.sorted()
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.system(size: 13)).foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
  }

  private func request(_ text: String) {
    controller.draft = text
    if controller.consent && controller.mode == .drive { controller.sendFromSettings(text) }
  }

  var body: some View {
    if controller.builtIn {
      VStack(alignment: .leading, spacing: 9) {
        if !controller.objectiveProgress.isEmpty {
          Label(controller.objectiveProgress, systemImage: "clock")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          if controller.objective != nil {
            Button("Pause") { controller.pause() }
          } else if controller.recoveryAvailable && !controller.working {
            Button("Review & resume…") { request("Resume objective") }
            if let savedTask {
              Button("End saved task…", role: .destructive) {
                controller.confirmEnd(savedTask)
                refreshSavedTask()
              }
              .disabled(!controller.canEndSavedTask)
              .help(controller.canEndSavedTask ? "Keep the report and end recovery" : "End the Live session first")
            }
          }
          if let report = controller.reportURL {
            Button("Show report") { NSWorkspace.shared.activateFileViewerSelecting([report]) }
          }
        }.buttonStyle(QuietButton())
        .onChange(of: controller.recoveryAvailable && !controller.working, initial: true) {
          refreshSavedTask()
        }
        if !controller.working {
          DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
              note("Describe a goal and a time limit, or paste a list of steps into Live. You’ll review the apps, actions and time before anything runs.")
              if !names.isEmpty {
                note("When idle, Check and Test delivery work without a model or microphone. Sending a test message needs your approval.")
              }
              ForEach(names, id: \.self) { name in
                Text(name).font(.system(size: 14, weight: .semibold))
                HStack {
                  Button("Check") { request("Check objective " + name) }
                  Button("Test delivery…") { request("Test objective " + name) }
                  Button("Review…") { request("Run objective " + name) }
                }.buttonStyle(QuietButton(height: 28))
              }
              if !controller.consent || controller.mode != .drive {
                note("Select Drive and approve Live, then press Send.")
              }
            }.padding(.top, 8).padding(.leading, 4)
          } label: {
            Text("Extended tasks").font(.system(size: 13, weight: .semibold, design: .rounded))
              .foregroundStyle(scheme.detail)
          }
          .onAppear { refresh() }
          .onChange(of: expanded) { _, open in if open { refresh() } }
        }
      }
    }
  }
}
