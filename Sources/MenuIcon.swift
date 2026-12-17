import Combine
import SwiftUI

enum MenuActivity: String, CaseIterable {
  case idle = "Idle", listening = "Listening", thinking = "Thinking", working = "Working"

  init(companion: String) {
    self = Self(rawValue: companion) ?? .idle
  }

  func frame(at seconds: Double, meter: Int = 0, reduced: Bool = false) -> Int {
    if reduced { return self == .listening ? 3 : 0 }
    switch self {
    case .idle:
      let tick = Int(seconds * 16) % 64
      return tick == 61 ? 2 : (tick == 60 || tick == 62 ? 1 : 0)
    case .listening: return meter
    case .thinking, .working: return Int(seconds * 16) % 16
    }
  }
}

struct MenuIcon: View {
  let frame: Int
  var kind = CompanionKind.orb
  var activity = MenuActivity.idle
  var ink = Color.black
  static let steps = 6

  var body: some View {
    Canvas { ctx, size in
      ctx.scaleBy(x: size.width / 22, y: size.height / 22)
      let pip = kind == .pip
      let phase = Double(frame) * .pi / 8
      if activity == .working {
        for i in 0..<3 {
          let start = phase / 3 + Double(i) * 2 * .pi / 3
          var arc = Path()
          arc.addArc(center: CGPoint(x: 11, y: 11), radius: 10, startAngle: .radians(start),
                     endAngle: .radians(start + 1.33), clockwise: false)
          ctx.stroke(arc, with: .color(ink), style: .init(lineWidth: 1.65, lineCap: .round))
        }
        let scale = pip ? 0.60 : 0.71
        ctx.translateBy(x: 11 * (1-scale), y: 11 * (1-scale))
        ctx.scaleBy(x: scale, y: scale)
      }
      func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
        Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r)
      }
      if pip {
        var shell = box(1, 1.5, 20, 17, 4.5)
        shell.addPath(box(3.2, 3.6, 15.6, 11.1, 2.8))
        shell.addPath(box(12.2, 16, 5.2, 1.2, 0.6))
        ctx.fill(shell, with: .color(ink), style: .init(eoFill: true))
        for x in [4.0, 13.0] { ctx.fill(box(x, 18, 5, 2.5, 1), with: .color(ink)) }
      } else {
        ctx.stroke(Path(ellipseIn: CGRect(x: 2, y: 2, width: 18, height: 18)),
                   with: .color(ink), lineWidth: activity == .working ? 2.3 : 1.7)
      }
      let y: CGFloat = pip ? 9.2 : 11
      if activity == .thinking {
        for i in -1...1 {
          let wave = cos(phase - Double(i) * 2 * .pi / 3)
          let center = y - 1.65 * wave
          ctx.fill(box(9.7 + CGFloat(i) * 4.2, center - 1.3, 2.6, 2.6, 1.3), with: .color(ink))
        }
      } else {
        let height: CGFloat
        switch activity {
        case .idle: height = [5, 3.1, 1.5][frame]
        case .listening: height = 4.5 + CGFloat(frame) / CGFloat(Self.steps) * (pip ? 3.8 : 5.5)
        default: height = 6
        }
        for x in [6.6, 12.6] {
          ctx.fill(box(x, y - height/2, 2.8, height, 1.4), with: .color(ink))
        }
      }
    }.frame(width: 22, height: 22)
  }

  @MainActor func image() -> NSImage {
    let renderer = ImageRenderer(content: self)
    renderer.scale = 3
    let image = renderer.nsImage!
    image.isTemplate = true
    return image
  }
}

@MainActor final class MenuAnimator {
  private struct Key: Hashable {
    let kind: CompanionKind
    let activity: MenuActivity
    let frame: Int
  }
  private var cache: [Key: NSImage] = [:]
  private var displayed: Key?
  private weak var button: NSStatusBarButton?
  private var animation: Task<Void, Never>?
  private var observers = Set<AnyCancellable>()
  private var motion = MeterMotion()
  private var activity = MenuActivity.idle
  private var kind = CompanionKind.orb
  private var reduced = false
  private var tick = 0

  private let defaults: UserDefaults

  init(button: NSStatusBarButton, defaults: UserDefaults = .standard) {
    self.defaults = defaults
    self.button = button
    NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
      .receive(on: RunLoop.main).sink { [weak self] _ in self?.preferences() }.store(in: &observers)
    NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
      .receive(on: RunLoop.main).sink { [weak self] _ in self?.preferences() }.store(in: &observers)
    preferences()
  }

  private func preferences() {
    let selected = CompanionKind(rawValue: defaults.string(forKey: "sidekickCharacter") ?? "") ?? .orb
    let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    guard selected != kind || reduce != reduced || displayed == nil else { return }
    kind = selected
    button?.setAccessibilityLabel("Sidekick \(kind.rawValue), \(activity.rawValue)")
    reduced = reduce
    restart()
  }

  func set(_ state: String, recording: Bool) {
    let next = MenuActivity(companion: state)
    if next != activity {
      activity = next
      motion = MeterMotion()
      restart()
    }
    let title = recording ? " •" : ""
    if button?.title != title { button?.title = title }
    button?.setAccessibilityLabel("Sidekick \(kind.rawValue), \(recording ? "recording" : activity.rawValue)")
  }

  func listen(_ level: Double) {
    if !reduced && activity == .listening && motion.update(level: level) { draw() }
  }

  private func restart() {
    animation?.cancel()
    tick = 0
    draw()
    guard !reduced, activity != .listening else { return }
    animation = Task { [weak self] in
      while !Task.isCancelled {
        let skip = self?.activity == .idle && self?.tick == 0 ? 60 : 1
        try? await Task.sleep(for: .microseconds(skip * 62500))
        guard let self, !Task.isCancelled else { return }
        self.tick = (self.tick + skip) % 64
        self.draw()
      }
    }
  }

  private func draw() {
    let frame = activity.frame(at: Double(tick) / 16, meter: motion.frame, reduced: reduced)
    let key = Key(kind: kind, activity: activity, frame: frame)
    guard displayed != key else { return }
    displayed = key
    let image = cache[key] ?? MenuIcon(frame: frame, kind: kind, activity: activity).image()
    cache[key] = image
    button?.image = image
  }

  deinit { animation?.cancel() }
}

struct MeterMotion {
  private(set) var frame = 0
  private var last = ContinuousClock.now

  mutating func update(level: Double, at now: ContinuousClock.Instant = .now) -> Bool {
    guard now - last >= .milliseconds(60) else { return false }
    last = now
    let target = Int((max(0, min(1, (level - 0.07) * 2.8)) * Double(MenuIcon.steps)).rounded())
    let next = max(frame - 2, target)
    guard next != frame else { return false }
    frame = next
    return true
  }
}
