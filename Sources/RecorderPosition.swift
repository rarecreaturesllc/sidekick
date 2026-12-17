import SwiftUI

// Keep the pointer's display as the destination for each new recording.
// Fractions of the available travel also work after a resolution or Dock change.
struct RecorderPosition {
  let visible: CGRect
  let size: CGSize

  private var travelX: CGFloat { max(0, visible.width - size.width) }
  private var travelY: CGFloat { max(0, visible.height - size.height) }

  func clamp(_ point: CGPoint) -> CGPoint {
    CGPoint(
      x: min(max(point.x, visible.minX), visible.minX + travelX),
      y: min(max(point.y, visible.minY), visible.minY + travelY))
  }

  func origin(defaults: UserDefaults = .standard) -> CGPoint {
    let top = defaults.bool(forKey: "top")
    if let saved = defaults.array(forKey: "recorderPosition") as? [Double],
      saved.count == 3, saved[2] == (top ? 1 : 0)
    {
      return clamp(CGPoint(
        x: visible.minX + saved[0] * travelX, y: visible.minY + saved[1] * travelY))
    }
    return clamp(CGPoint(
      x: visible.midX - size.width / 2,
      y: top ? visible.maxY - size.height - 24 : visible.minY + 24))
  }

  func save(_ point: CGPoint, defaults: UserDefaults = .standard) {
    let point = clamp(point)
    let values: [Double] = [
      (point.x - visible.minX) / max(1, travelX),
      (point.y - visible.minY) / max(1, travelY),
      defaults.bool(forKey: "top") ? 1 : 0,
    ]
    defaults.set(values, forKey: "recorderPosition")
  }
}

// Only the recorder's noninteractive chrome receives drag events. In particular,
// don't activate the panel or interfere with selecting and dragging text.
struct RecorderHandle: NSViewRepresentable {
  final class Handle: NSView {
    private var grab: CGPoint?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) { grab = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
      guard let grab, let window else { return }
      let mouse = window.convertPoint(toScreen: event.locationInWindow)
      guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
        ?? window.screen else { return }
      let position = RecorderPosition(visible: screen.visibleFrame, size: window.frame.size)
      let origin = position.clamp(CGPoint(x: mouse.x - grab.x, y: mouse.y - grab.y))
      window.setFrameOrigin(origin)
    }

    override func mouseUp(with event: NSEvent) {
      defer { grab = nil }
      guard grab != nil, let window, let screen = window.screen else { return }
      RecorderPosition(visible: screen.visibleFrame, size: window.frame.size)
        .save(window.frame.origin)
    }
  }

  func makeNSView(context: Context) -> Handle {
    let view = Handle()
    view.toolTip = "Drag to move the recorder."
    return view
  }

  func updateNSView(_ view: Handle, context: Context) {}
}
