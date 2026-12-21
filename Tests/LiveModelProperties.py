"""Exercise the actual model selection method with synthetic install states."""
from pathlib import Path
import subprocess
import tempfile

source = Path("Sources/LocalModels.swift").read_text()
start = source.index("  func planningModel()")
method = source[start:source.index("\n  }", start) + 4]
fixture = """
enum LiveModel: Int, CaseIterable {
  case moe, medium, small
  var files: Self { self }
  func isInstalled(at installed: Set<Self>) -> Bool { installed.contains(self) }
}
final class Models {
  var specializePlans = false
  var selection: LiveModel = .small
  var available = LiveModel.allCases
  var installed = Set<LiveModel>()
  var reads: [LiveModel] = []
  func location(_ model: LiveModel) -> Set<LiveModel> {
    reads.append(model)
    return installed
  }
""" + method + """
}
var cases = 0
for best in LiveModel.allCases {
  let models = Models()
  models.available = LiveModel.allCases.filter { $0.rawValue >= best.rawValue }
  for current in models.available {
    models.selection = current
    for mask in 0..<8 {
      models.installed = Set(LiveModel.allCases.filter { mask & (1 << $0.rawValue) != 0 })
      for enabled in [false, true] {
        models.specializePlans = enabled
        models.reads = []
        let result = models.planningModel()
        let choices = models.installed.intersection(models.available).union([current])
        precondition(result == (enabled ? choices.min { $0.rawValue < $1.rawValue }! : current))
        precondition(enabled || models.reads.isEmpty)
        precondition(models.reads.allSatisfy { models.available.contains($0) && $0.rawValue < current.rawValue })
        cases += 1
      }
    }
  }
}
print("Verified local planning model choices", cases)
"""
# The actual inference method, over a fake worker: a larger planning model
# leaves memory after its plan, and the chosen model plans when it cannot load.
control = Path("Sources/LiveObjectiveControl.swift").read_text()
start = control.index("  func localGenerate(")
generate = control[start:control.index("\n  }\n", start) + 5]
inference = """
import Foundation
enum LiveModel { case big, small; var title: String { "\\(self)" } }
struct LiveFailure: Error { let message: String; init(_ message: String) { self.message = message } }
struct LivePerformance {
  var inferenceCalls = 0
  static func now() -> Double { 0 }
  static func ms(_ start: Double) -> Double { 0 }
  func measure(_ name: String, _ value: Double) {}
}
@MainActor final class LiveReason {
  enum Failure: Error { case busy, invalid, unavailable, timeout, inference, truncated }
  struct Sample { var firstMS: Int?, inputTokens: Int?, outputTokens: Int?, peakMiB: Int?, queueMS: Int?; var totalMS = 0 }
  var lastSample: Sample?
  var answeredByBrain = false
  var asked: [LiveModel] = [], loaded: LiveModel?, failure: Error?
  func generate(directory: LiveModel, system: String, prompt: String, image: Data?, maxTokens: Int,
                keepWarm: Bool, onPartial: (@MainActor (String) -> Void)?) async throws -> String {
    asked.append(directory)
    if directory == .big, let failure { loaded = nil; throw failure }
    loaded = directory
    return "ok"
  }
  func stop() { loaded = nil }
}
@MainActor final class Models {
  var selection = LiveModel.small, plan = LiveModel.big, isReady = true, installed = true
  func refresh() { isReady = installed }
  func planningModel() -> LiveModel { plan }
  func location(_ model: LiveModel) -> LiveModel { model }
}
@MainActor final class Live {
  let id = UUID()
  lazy var operationID = id
  var builtIn = true, consent = true, listening = true
  var performance = LivePerformance()
  let models = Models(), reason = LiveReason()
  func trace(_ name: String, _ detail: String, suspected: Bool = false) {}
""" + generate + """
}
@main struct Check {
  @MainActor static func main() async throws {
    func ask(_ planning: Bool, _ change: (Live) -> Void = { _ in }) async -> (Result<String, Error>, Live) {
      let live = Live()
      change(live)
      do { return (.success(try await live.localGenerate(system: "", prompt: "", maxTokens: 1, id: live.id, planning: planning)), live) }
      catch { return (.failure(error), live) }
    }
    let (_, planned) = await ask(true)
    precondition(planned.reason.asked == [.big] && planned.reason.loaded == nil, "Larger model kept in memory")
    let (_, answered) = await ask(false)
    precondition(answered.reason.asked == [.small] && answered.reason.loaded == .small)
    let (_, same) = await ask(true) { $0.models.plan = .small }
    precondition(same.reason.asked == [.small] && same.reason.loaded == .small)
    for (failure, retried) in [(LiveReason.Failure.inference as Error, true), (LiveReason.Failure.unavailable, true),
                               (LiveReason.Failure.timeout, false), (CancellationError(), false)] {
      let (result, live) = await ask(true) { $0.reason.failure = failure }
      precondition(live.reason.asked == (retried ? [.big, .small] : [.big]))
      precondition(((try? result.get()) != nil) == retried)
    }
    let (missing, live) = await ask(false) { $0.models.installed = false }
    guard case .failure(let error) = missing, let notice = error as? LiveFailure else { preconditionFailure("Unclear missing model") }
    precondition(live.reason.asked.isEmpty && notice.message.contains("Download"))
    print("Verified planning fallback, release and missing model")
  }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    for name, text in (("Model.swift", fixture), ("Inference.swift", inference)):
        script = Path(tmp) / name
        script.write_text(text)
        if name == "Model.swift":
            subprocess.run(["xcrun", "swift", str(script)], check=True)
        else:
            binary = Path(tmp) / "inference"
            subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", str(script), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
