import AppKit

/// Passive metadata only. Never reads field contents, activates an app or posts input.
@MainActor struct LiveBenchContext: Encodable {
  let firstIdentity: UInt64
  let firstResolution: UInt64
  let identity: [UInt64]
  let resolution: [UInt64]
  let resolved: Int
  let identified: Int

  init(n: Int = 500) {
    var identity: [UInt64] = []
    var resolve: [UInt64] = []
    var resolved = 0
    var identified = 0
    let ids = ["com.apple.Safari", "com.apple.finder", "com.spotify.client", "com.apple.TextEdit"]
    for index in 0...n {
      autoreleasepool {
        let id = ids[index % ids.count]
        let a = DispatchTime.now().uptimeNanoseconds
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let b = DispatchTime.now().uptimeNanoseconds
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        let c = DispatchTime.now().uptimeNanoseconds
        if front != nil { identified += 1 }
        if url != nil { resolved += 1 }
        identity.append(b - a)
        resolve.append(c - b)
      }
    }
    self.firstIdentity = identity.removeFirst()
    self.firstResolution = resolve.removeFirst()
    self.resolution = resolve
    self.identity = identity
    self.identified = identified
    self.resolved = resolved
  }
}

#if PASSIVE_CONTEXT
@main struct MeasureMetadata {
  @MainActor static func main() throws {
    let result = LiveBenchContext()
    let encoded = try JSONEncoder().encode(result)
    try encoded.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    print("Identified: \(result.identified), resolved: \(result.resolved)")
  }
}
#endif

extension LiveBenchContext {
  static var hasFrontmost: Bool {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier != nil
  }

  static func resolveFixture(_ name: String) -> Bool {
    let bundle: String
    switch name.lowercased() {
    case "safari": bundle = "com.apple.Safari"
    case "spotify": bundle = "com.spotify.client"
    default: return false
    }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) != nil
  }
}
