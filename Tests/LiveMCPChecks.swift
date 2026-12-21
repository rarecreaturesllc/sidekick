import Foundation

/// Launch the packaged bridge against a synthetic local stdio server only.
@main struct LiveMCPChecks {
  static func main() async throws {
    let resources = URL(fileURLWithPath: CommandLine.arguments[1])
    let server = URL(fileURLWithPath: "scripts/test-sidekick-mcp.py").standardizedFileURL.path
    let python = resources.appending(path: "brain/python/bin/python3").path
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let config = dir.appending(path: "mcp.json")
    let marker = dir.appending(path: "called")
    func configure(_ mode: String) throws {
      let entry: [String: Any] = ["command": python, "args": ["-IB", server, "serve", mode, marker.path],
                                  "tool": "forecast", "queryKey": "city"]
      try JSONSerialization.data(withJSONObject: ["weather": entry]).write(to: config)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    }
    try configure("ok")
    let request = LiveMCP("/mcp weather São Paulo; $PATH")!
    let inspected = try await request.invoke(resources: resources, config: config)
    precondition(inspected.tool == "forecast" && inspected.configID != nil)
    precondition(!FileManager.default.fileExists(atPath: marker.path))
    let answer = try await request.invoke(configID: inspected.configID, resources: resources, config: config)
    precondition(answer.text == "Clear skies")
    try configure("hang")
    let waiting = try await request.invoke(resources: resources, config: config)
    let task = Task { try await request.invoke(configID: waiting.configID, resources: resources, config: config) }
    try await Task.sleep(for: .milliseconds(350))
    let start = ContinuousClock.now
    task.cancel()
    if case .success = await task.result { preconditionFailure("Cancelled tool returned a result") }
    precondition(start.duration(to: .now) < .seconds(3))
    print("Packaged MCP inspection, literal query, result and cancellation passed")
  }
}
