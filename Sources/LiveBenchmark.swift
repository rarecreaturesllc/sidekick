import Foundation

/// Inert receiver for an isolated command-line measurement. No shared user
/// preferences, microphone, screen capture, desktop events or planner.
@MainActor final class LiveBenchmarkSink {
  var handoff = LivePerformance.Distribution()
  var controls = LivePerformance.Distribution()
  var total = LivePerformance.Distribution()
  var received = 0
  func accept(_ route: LiveRoute, _ request: LiveObjectiveRequest?, started: Double,
              permission: (String?) -> Bool) {
    guard case .actions(let actions) = route, request == nil,
          actions.allSatisfy(\.isValid), !permission(nil) else { preconditionFailure("Unexpected benchmark route") }
    received += 1
    handoff.add(LivePerformance.ms(started))
  }
}

extension LiveController {
  static func benchmarkCommands() async -> Never {
    let suite = "Sidekick.IsolatedBenchmark." + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    let folder = FileManager.default.temporaryDirectory.appending(path: suite)
    let log = Diagnostics(directory: folder, defaults: preferences)
    log.enabled = false
    let controller = LiveController(diagnostics: log)
    let sink = LiveBenchmarkSink()
    controller.benchmark = sink
    let commands = ["open safari", "go to the URL bar", "open Spotify", "next tab",
                    "set volume to 45 percent", "scroll down", "select all", "open finder"]
    for _ in 0..<350 {
      for command in commands {
        let start = LivePerformance.now()
        controller.send(command)
        sink.total.add(LivePerformance.ms(start))
      }
      let start = LivePerformance.now()
      controller.send("stop")
      sink.controls.add(LivePerformance.ms(start))
    }
    precondition(sink.received == 350 * commands.count && !controller.active && !controller.sharing)
    let result = ["msToInertReceiver": sink.handoff.percentiles, "msController": sink.total.percentiles,
                  "msStopIdle": sink.controls.percentiles]
    let data = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    print("Inert handoffs \(sink.received) · idle stops \(sink.controls.count) · no desktop events")
    print(String(decoding: data, as: UTF8.self))
    preferences.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: folder)
    exit(0)
  }
}
