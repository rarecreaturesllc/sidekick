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
    print("Verified reviewed plan checkpoints, scope, timeouts and dependencies")
  }
}
