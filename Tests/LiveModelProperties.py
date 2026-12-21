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
with tempfile.TemporaryDirectory() as tmp:
    script = Path(tmp) / "Model.swift"
    script.write_text(fixture)
    subprocess.run(["xcrun", "swift", str(script)], check=True)
