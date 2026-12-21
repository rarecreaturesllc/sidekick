// Offline fixture. No installed app lookup, model or desktop input.
// swiftc -parse-as-library Sources/Live{Grammar,Route,NativeCatalog,Queue,Objective,PlanBuilder,VisualRead}.swift Tests/LivePlanChecks.swift -o /tmp/check-plan
import Foundation

struct LiveNative {
  struct App { let id: String }
  var apps: Self { self }
  func application(_ name: String) async -> App? {
    name.lowercased() == "safari" ? App(id: "com.apple.Safari") : nil
  }
  func defaultBrowser(for url: URL) async -> App? { preconditionFailure() }
}

@main struct LivePlanChecks {
  @MainActor static func main() async throws {
    let request = "Verify Safari is running then verify within 12 seconds Safari window title contains Projects then scroll down"
    guard case .plan = LivePlanBuilder.detect(request, route: LiveRouter.route(request)),
          let parsed = LivePlanBuilder.parseList(request) else { preconditionFailure("Expected a direct plan") }
    let plan = try await LivePlanBuilder.build(request, end: Date().addingTimeInterval(120),
      proposals: parsed, native: LiveNative(), modelGenerated: false, initial: "com.apple.TextEdit")
    precondition(plan.steps.map(\.kind) == [.observeApp, .observeWindow, .action])
    precondition(plan.steps.map(\.dependsOn) == [[], [0], [1]])
    precondition(plan.steps.map(\.seconds) == [30, 12, nil])
    precondition(plan.steps[1].text == "Projects")
    precondition(plan.steps.allSatisfy { $0.app == "com.apple.Safari" })
    precondition(!plan.steps[2].allows("com.apple.TextEdit", allowSystem: true))
    let quoted = "verify Safari window title contains “Read then edit”\nverify file /tmp/Summary.pdf"
    let checks = LivePlanBuilder.parseList(quoted)
    precondition(checks?.map(\.kind) == [.observeWindow, .observeFile])
    precondition(checks?.map(\.text) == ["Read then edit", "/tmp/Summary.pdf"])
    for invalid in ["verify within 0 seconds Safari is running", "verify within 99999 seconds Safari is running",
                    "verify file relative.txt", "verify Safari window title contains \"\""] {
      precondition(LivePlanBuilder.parseList(invalid) == nil)
    }
    let literal = "Type verify Safari is running then scroll down"
    precondition(LivePlanBuilder.detect(literal, route: .planner) == nil)
    // Final speech adds punctuation and small words around the same checks.
    let spoken = LivePlanBuilder.parseList("Verify that Safari is running, then verify within 12 seconds, the Safari window title contains Projects, then scroll down.")
    precondition(spoken?.map(\.kind) == [.observeApp, .observeWindow, .action])
    precondition(spoken?.map(\.app) == ["Safari", "Safari", nil] && spoken?[1].text == "Projects")
    // Something that is not an app name stays an ordinary request.
    for ordinary in ["Verify my server is running", "Verify it is running then scroll down",
                     "Manage extensions in Safari", "Manage my bookmarks", "Plan and book a table for two",
                     "Every open window should be minimized", "Monitor brightness to 50 percent",
                     "Wait for the page to load then press the blue button", "Wait until the site loads and read it"] {
      precondition(LivePlanBuilder.detect(ordinary, route: .planner) == nil, ordinary)
    }
    for objective in ["Monitor the build folder", "Every 10 minutes check the inbox", "Every morning open my calendar",
                      "Every few minutes look for a reply", "Wait until the download finishes then open it",
                      "Work on the report for me", "Check every hour for updates", "Keep checking the queue",
                      "Run objective nightly review now"] {
      guard case .plan = LivePlanBuilder.detect(objective, route: .planner) else { preconditionFailure(objective) }
    }
    for order in ["When the download finishes, open it", "When I say go, close this window"] {
      precondition(!LivePlanBuilder.isQuestion(order), order)
    }
    for question in ["When does it finish", "Are there any errors here", "Is the build finished?", "When is the meeting, today?"] {
      precondition(LivePlanBuilder.isQuestion(question), question)
    }
    // Checks and waits the plan states itself must fit before its deadline.
    precondition(LivePlanBuilder.window(parsed) == 15 * 60 + 42)
    precondition(LivePlanBuilder.window(LivePlanBuilder.parseList("verify within 3600 seconds file /tmp/a.pdf")) == 75 * 60)
    precondition(LivePlanBuilder.window(nil) == 15 * 60)
    print("Verified reviewed plan checkpoints, scope, timeouts and dependencies")
  }
}
