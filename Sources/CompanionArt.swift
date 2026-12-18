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

struct CompanionSettings: View {
  @AppStorage("sidekickCharacter") private var character = CompanionKind.orb
  @AppStorage("sidekickTheme") private var theme = CompanionTheme.ocean
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        ForEach(CompanionKind.allCases, id: \.self) { kind in
          Button {
            character = kind
          } label: {
            HStack(spacing: 10) {
              CompanionArt(kind: kind, theme: theme).frame(width: 48, height: 48)
              Text(kind.rawValue).fontWeight(.medium)
              if character == kind {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
              }
            }.frame(maxWidth: .infinity).padding(.vertical, 8)
              .background(
                .primary.opacity(character == kind ? 0.11 : 0.045), in: .rect(cornerRadius: 14))
          }.buttonStyle(.plain).accessibilityAddTraits(character == kind ? .isSelected : [])
        }
      }
      HStack(spacing: 10) {
        ForEach(CompanionTheme.allCases, id: \.self) { tone in
          Button {
            theme = tone
          } label: {
            Circle().fill(
              LinearGradient(
                colors: [tone.tones.1, tone.tones.2], startPoint: .top, endPoint: .bottom)
            )
            .frame(width: 21, height: 21).padding(3)
            .overlay(Circle().strokeBorder(theme == tone ? Color.primary : .clear, lineWidth: 1.5))
          }.buttonStyle(.plain).help(tone.rawValue).accessibilityLabel(tone.rawValue)
            .accessibilityAddTraits(theme == tone ? .isSelected : [])
        }
        Text(theme.rawValue).fontWeight(.medium)
      }
      Text("Hover to show controls. Drag to move. Drag the upper-right dot to resize. Double-click to flag an issue. Option-double-click to recenter.")
        .font(.caption).foregroundStyle(.secondary)
    }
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
            endRadius: 72))
        ctx.fill(
          ball,
          with: .radialGradient(
            Gradient(colors: [.clear, .white.opacity(0.18), .white.opacity(0.76)]), center: .zero,
            startRadius: 30, endRadius: 49))
        ctx.stroke(ball, with: .color(.white.opacity(0.75)), lineWidth: 1)
        var reflections = ctx
        reflections.rotate(by: .degrees(-34))
        for y: CGFloat in [-41, 37] {
          reflections.fill(
            Path(ellipseIn: CGRect(x: -15, y: y, width: 29, height: y < 0 ? 7 : 4)),
            with: .color(.white.opacity(0.86)))
        }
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
