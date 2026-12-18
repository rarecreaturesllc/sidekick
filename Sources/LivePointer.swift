import AppKit
import Carbon.HIToolbox

/// Coordinates are Quartz global points throughout. This moves only the
/// pointer. The caller owns the original action and must revalidate it.
enum LivePointer {
  struct Path {
    let start: CGPoint
    let end: CGPoint
    let screens: [CGRect]
    let duration: TimeInterval

    init?(from start: CGPoint, to end: CGPoint, screens: [CGRect], reduceMotion: Bool) {
      let valid = screens.filter { !$0.isEmpty && !$0.isInfinite }
      guard start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite,
            valid.contains(where: { $0.contains(start) }), valid.contains(where: { $0.contains(end) })
        else { return nil }
      self.start = start
      self.end = end
      self.screens = valid
      let distance = hypot(end.x - start.x, end.y - start.y)
      duration = reduceMotion || distance < 5 ? 0 : min(0.20, 0.10 + Double(distance) * 0.000065)
    }

    func point(at elapsed: TimeInterval) -> CGPoint? {
      guard duration > 0, elapsed < duration else { return end }
      let t = CGFloat(max(0, elapsed) / duration)
      let progress = t * t * (3 - 2 * t)
      let p = CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
      // Skip gaps between displays instead of pinning the cursor to a corner.
      return screens.contains(where: { $0.contains(p) }) ? p : nil
    }
  }

  static func matches(_ actual: CGPoint?, _ expected: CGPoint) -> Bool {
    guard let actual else { return false }
    // WindowServer can round a fractional AX center to the nearest pixel.
    return hypot(actual.x - expected.x, actual.y - expected.y) <= 1.5
  }

  static func isAt(_ point: CGPoint) -> Bool {
    matches(CGEvent(source: nil)?.location, point)
  }

  @MainActor private static var moving = false

  @MainActor static func approach(_ point: CGPoint, authorized: () -> Bool) async throws {
    guard !moving, !Task.isCancelled, authorized(), CGPreflightPostEventAccess(),
          let start = CGEvent(source: nil)?.location else { throw CancellationError() }
    moving = true
    defer { moving = false }
    let screens = NSScreen.screens.compactMap { screen -> CGRect? in
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
      return CGDisplayBounds(id.uint32Value)
    }
    guard let path = Path(from: start, to: point, screens: screens,
                          reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
      else { throw CancellationError() }
    let began = ProcessInfo.processInfo.systemUptime
    var expected = start
    while true {
      try Task.checkCancellation()
      guard authorized(), !IsSecureEventInputEnabled(), NSEvent.pressedMouseButtons == 0,
            NSEvent.modifierFlags.intersection([.command, .option, .control, .shift, .function]).isEmpty,
            isAt(expected) else { throw CancellationError() }
      let elapsed = ProcessInfo.processInfo.systemUptime - began
      if let next = path.point(at: elapsed), next != expected {
        // Warp does not synthesize button events or suppress local input.
        guard CGWarpMouseCursorPosition(next) == .success else { throw CancellationError() }
        expected = next
      }
      if elapsed >= path.duration {
        guard isAt(point), authorized(), !Task.isCancelled else { throw CancellationError() }
        return
      }
      try await Task.sleep(for: .milliseconds(8))
    }
  }
}
