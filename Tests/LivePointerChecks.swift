import AppKit

/// Pure geometry only. Never read or move the desktop cursor.
@main struct LivePointerChecks {
  @MainActor static func main() async {
    let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let left = CGRect(x: -1600, y: 0, width: 1600, height: 900)
    let above = CGRect(x: 0, y: -1300, width: 1440, height: 1140)
    let screens = [primary, left, above]
    let start = CGPoint(x: 750, y: 500)
    let end = CGPoint(x: -920, y: 230)
    let path = LivePointer.Path(from: start, to: end, screens: screens, reduceMotion: false)!
    precondition((0.10...0.20).contains(path.duration))
    precondition(path.point(at: 0) == start && path.point(at: path.duration) == end)
    let frames = (0...20).compactMap { path.point(at: Double($0) / 20 * path.duration) }
    precondition(frames.count == 21 && zip(frames, frames.dropFirst()).allSatisfy { $0.x > $1.x })
    precondition(frames[0].x - frames[1].x < frames[10].x - frames[11].x)
    precondition(LivePointer.Path(from: start, to: end, screens: screens, reduceMotion: true)?.point(at: 0) == end)
    precondition(LivePointer.Path(from: start, to: start, screens: screens, reduceMotion: false)?.duration == 0)
    let top = CGPoint(x: 750, y: -700)
    let gap = LivePointer.Path(from: start, to: top, screens: screens, reduceMotion: false)!
    precondition(gap.point(at: gap.duration / 2) == nil && gap.point(at: gap.duration) == top)
    for invalid in [CGPoint(x: 100, y: -75), CGPoint(x: CGFloat.nan, y: 0), CGPoint(x: 0, y: CGFloat.infinity)] {
      precondition(LivePointer.Path(from: start, to: invalid, screens: screens, reduceMotion: false) == nil)
    }
    precondition(LivePointer.matches(CGPoint(x: -919.5, y: 229.5), end))
    precondition(!LivePointer.matches(CGPoint(x: -916, y: 230), end) && !LivePointer.matches(nil, end))
    // Denial must short-circuit before consulting the desktop or posting events.
    do {
      try await LivePointer.approach(end, authorized: { false })
      fatalError("Unauthorized motion succeeded")
    } catch {
      precondition(error is CancellationError)
    }
    print("Pointer easing, screen bounds, display gaps, Reduce Motion, takeover thresholds and denial passed")
  }
}
