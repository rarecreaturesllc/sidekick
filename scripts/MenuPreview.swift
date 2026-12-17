import SwiftUI

struct MenuPreview: View {
  var frame: Int
  var dark: Bool
  let meter: Int
  private var fg: Color { dark ? .white : Color(red: 0.075, green: 0.085, blue: 0.14) }

  func strip(_ kind: CompanionKind, _ state: MenuActivity) -> some View {
    let index = state.frame(at: Double(frame) / 16, meter: meter)
    return HStack(spacing: 11) {
      HStack(spacing: 2) {
        MenuIcon(frame: index, kind: kind, activity: state, ink: fg)
        if state == .listening { Circle().frame(width: 3.5, height: 3.5) }
      }.frame(width: 30, alignment: .leading)
      Image(systemName: "battery.75percent").font(.system(size: 15))
      Image(systemName: "wifi").font(.system(size: 13, weight: .semibold))
      Image(systemName: "switch.2").font(.system(size: 13, weight: .semibold))
      Text("9:41").font(.system(size: 14, weight: .medium)).monospacedDigit()
    }
    .foregroundStyle(fg).frame(width: 192, height: 36)
    .background(dark ? Color.white.opacity(0.105) : Color.white.opacity(0.9), in: .rect(cornerRadius: 10))
    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(fg.opacity(0.08)))
  }

  var body: some View {
    VStack(spacing: 13) {
      HStack(spacing: 14) {
        Text("Sidekick").font(.system(size: 17, weight: .bold, design: .rounded)).frame(width: 86, alignment: .leading)
        ForEach(CompanionKind.allCases, id: \.self) { kind in
          HStack(spacing: 9) {
            CompanionArt(kind: kind, theme: .ocean).frame(width: 31, height: 31)
            Text(kind.rawValue).font(.system(size: 18, weight: .bold, design: .rounded))
          }.frame(width: 192)
        }
      }.padding(.bottom, 3)
      ForEach(MenuActivity.allCases, id: \.self) { state in
        HStack(spacing: 14) {
          Text(state.rawValue).font(.system(size: 14, weight: .medium)).frame(width: 86, alignment: .leading)
          strip(.orb, state)
          strip(.pip, state)
        }
      }
    }.foregroundStyle(fg).padding(24)
      .background(LinearGradient(colors: dark
        ? [Color(red: 0.09, green: 0.10, blue: 0.18), Color(red: 0.12, green: 0.16, blue: 0.26)]
        : [Color(red: 0.93, green: 0.93, blue: 1), Color(red: 0.83, green: 0.93, blue: 1)],
        startPoint: .topLeading, endPoint: .bottomTrailing))
  }
}

@main struct RenderMenus {
  @MainActor static func main() throws {
    _ = NSApplication.shared
    var meter = MeterMotion()
    let start = ContinuousClock.now
    for i in 0..<64 {
      let a = Double(i) * .pi / 32
      let level = abs(sin(a * 5) * cos(a * 2)) * 0.48 + 0.05
      _ = meter.update(level: level, at: start + .microseconds((i + 1) * 62500))
      for dark in [true, false] {
        let renderer = ImageRenderer(content: MenuPreview(frame: i, dark: dark, meter: meter.frame))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
        let path = String(format: "%@/%@-%02d.png", CommandLine.arguments[1], dark ? "dark" : "light", i)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
      }
    }
  }
}
