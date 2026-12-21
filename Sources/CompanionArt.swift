import SwiftUI

enum CompanionTheme: String, CaseIterable {
  case ocean = "Ocean Blue"
  case mint = "Mint"
  case tangerine = "Tangerine"
  case violet = "Violet"
  var accent: Color { tones.2 }

  // Complement the character's main hue, with separate contrast for each surface.
  func modeColor(live: Bool, dark: Bool) -> Color {
    guard live else { return dark ? accent : tones.0 }
    switch self {
    case .ocean: return Color(rgb: dark ? 0xffb76b : 0xa34400)
    case .mint: return Color(rgb: dark ? 0xff91bd : 0xa61859)
    case .tangerine: return Color(rgb: dark ? 0x87beff : 0x1352ba)
    case .violet: return Color(rgb: dark ? 0xc2f579 : 0x426700)
    }
  }
  var tones: (Color, Color, Color) {
    switch self {
    case .ocean: (.init(rgb: 0x003ecc), .init(rgb: 0x159eff), .init(rgb: 0x53faff))
    case .mint: (.init(rgb: 0x008766), .init(rgb: 0x45e899), .init(rgb: 0x9fffd0))
    case .tangerine: (.init(rgb: 0xdd3800), .init(rgb: 0xff9128), .init(rgb: 0xffdf72))
    case .violet: (.init(rgb: 0x5d16cb), .init(rgb: 0x9f5eff), .init(rgb: 0xffb2ff))
    }
  }
}

extension Color {
  fileprivate init(rgb: Int) {
    self.init(
      red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
      blue: Double(rgb & 255) / 255)
  }
}

enum CompanionKind: String, CaseIterable {
  case orb = "Orb"
  case pip = "Pip"
}

struct CompanionFace: View {
  @AppStorage("sidekickCharacter") private var character = CompanionKind.orb
  @AppStorage("sidekickTheme") private var theme = CompanionTheme.ocean
  var body: some View {
    CompanionArt(kind: character, theme: theme).aspectRatio(1, contentMode: .fit)
  }
}

// A common 100-point design space keeps expressions and highlights aligned at every size.
struct CompanionArt: View {
  let kind: CompanionKind
  let theme: CompanionTheme
  var state = "Idle"
  var time: Double = 0
  var gaze = CGPoint.zero
  var reduced = true
  var flagged = false

  /// Both the renderer and the sparse idle clock use the same blink edges.
  static func blink(at time: TimeInterval) -> (closed: Bool, untilChange: TimeInterval) {
    let phase = time.truncatingRemainder(dividingBy: 4.4)
    let closed = phase >= 4.26
    return (closed, (closed ? 4.4 : 4.26) - phase)
  }

  var body: some View {
    Canvas { ctx, size in
      let scale = min(size.width, size.height) / 100
      ctx.translateBy(x: size.width / 2, y: size.height / 2)
      ctx.scaleBy(x: scale, y: scale)
      let t = reduced ? 0 : time
      let colors: CompanionTheme
      switch state {
      case "Done": colors = .mint
      case "Paused", "Error": colors = .tangerine
      case "Thinking": colors = .violet
      default: colors = theme
      }
      let (deep, mid, light) = (flagged ? CompanionTheme.tangerine : colors).tones
      let pip = kind == .pip
      let breath = 1 + 0.012 * sin(2.8 * t)
      ctx.scaleBy(x: breath, y: breath)
      if pip {
        drawPip(&ctx, deep, mid, light)
      } else {
        let ball = Path(ellipseIn: CGRect(x: -48, y: -48, width: 96, height: 96))
        ctx.fill(
          ball,
          with: .radialGradient(
            Gradient(colors: [deep, mid, light]), center: CGPoint(x: -13, y: -20), startRadius: 2,
            endRadius: 74))
        var glass = ctx
        glass.clip(to: ball)
        // Light passes through the glass and pools at the far side.
        glass.fill(
          ball,
          with: .radialGradient(
            Gradient(colors: [.white.opacity(0.62), light.opacity(0.5), light.opacity(0)]),
            center: CGPoint(x: 16, y: 45), startRadius: 0, endRadius: 46))
        glass.fill(
          ball,
          with: .radialGradient(
            Gradient(stops: [
              .init(color: .clear, location: 0), .init(color: .white.opacity(0.10), location: 0.55),
              .init(color: .white.opacity(0.70), location: 1),
            ]), center: .zero, startRadius: 34, endRadius: 49))
        // A window of sky across the top, then one crisp glint.
        glass.fill(
          Path(ellipseIn: CGRect(x: -35, y: -46, width: 70, height: 44)),
          with: .linearGradient(
            Gradient(colors: [.white.opacity(0.66), .white.opacity(0)]),
            startPoint: CGPoint(x: 0, y: -46), endPoint: CGPoint(x: 0, y: -8)))
        glass.rotate(by: .degrees(-34))
        glass.fill(
          Path(ellipseIn: CGRect(x: -14, y: -42, width: 25, height: 6)), with: .color(.white.opacity(0.92)))
        ctx.stroke(ball, with: .color(.white.opacity(0.7)), lineWidth: 0.8)
      }
      let eye = pip ? light : Color(rgb: 0x061637)
      let blink = !reduced && Self.blink(at: t).closed
      if pip { ctx.translateBy(x: 5, y: -11) }
      for sign in [-1.0, 1.0] {
        let x = 11 * sign + gaze.x * 11
        let y = gaze.y * 8
        if state == "Done" || state == "Paused" {
          var p = Path()
          p.move(to: CGPoint(x: x - 6, y: 1))
          p.addQuadCurve(
            to: CGPoint(x: x + 6, y: 1), control: CGPoint(x: x, y: state == "Done" ? -11 : 12))
          ctx.stroke(p, with: .color(eye), style: .init(lineWidth: 4, lineCap: .round))
        } else {
          let h: CGFloat = blink ? 2 : 17
          let iris = Path(
            roundedRect: CGRect(x: x - 4.5, y: y - h / 2, width: 9, height: h), cornerRadius: 4.5)
          var eyes = ctx
          if pip { eyes.addFilter(.shadow(color: mid, radius: 6 * scale)) }
          eyes.fill(
            iris,
            with: .linearGradient(
              .init(colors: [eye, pip ? .white : Color(rgb: 0x133277)]),
              startPoint: CGPoint(x: x, y: y - 8), endPoint: CGPoint(x: x, y: y + 10)))
          if !blink && !pip {
            eyes.fill(
              Path(ellipseIn: CGRect(x: x - 2.5, y: y - 6, width: 2, height: 2)),
              with: .color(.white.opacity(0.7)))
          }
        }
      }
      if state == "Thinking" {
        for i in -1...1 {
          let y = (pip ? 11.0 : 19.0) - (reduced ? 0 : 2 * sin(t * 7 + Double(i)))
          ctx.fill(
            Path(ellipseIn: CGRect(x: Double(i) * 8 - 2, y: y, width: 4, height: 4)),
            with: .color(.white))
        }
      }
    }.accessibilityHidden(true)
  }

  private func drawPip(_ ctx: inout GraphicsContext, _ deep: Color, _ mid: Color, _ light: Color) {
    func box(
      _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ colors: [Color],
      horizontal: Bool = false
    ) {
      let shape = Path(
        roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r, style: .continuous)
      ctx.fill(
        shape,
        with: .linearGradient(
          Gradient(colors: colors), startPoint: CGPoint(x: x, y: y),
          endPoint: CGPoint(x: horizontal ? x + w : x, y: horizontal ? y : y + h)))
    }
    for x: CGFloat in [-40, 14] {
      box(x, 28, 25, 21, 6, [deep, mid, light, mid], horizontal: true)
      box(x, 28, 25, 21, 6, [.black.opacity(0.6), .clear])
    }
    box(-49, -48, 98, 86, 18, [.white, light, mid, deep])
    box(-48, -44, 80, 79, 14, [mid, light, deep], horizontal: true)
    box(-39, -48, 88, 86, 16, [.white, light, mid, deep])
    box(-37, -45, 84, 79, 14, [light, mid], horizontal: true)
    box(-37, -45, 84, 79, 14, [.white.opacity(0.55), .clear, .clear])
    box(-29, -36, 68, 53, 12, [deep, light])
    box(-28, -35, 66, 50, 11, [.black, Color(rgb: 0x101c29), .black])
    box(-26, -33, 62, 46, 10, [light.opacity(0.14), .clear, mid.opacity(0.09)])
    box(8, 23, 27, 5, 2, [deep, light])
    box(8, 22, 27, 4, 2, [Color(rgb: 0x102230), .black])
  }
}
