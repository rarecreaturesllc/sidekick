import SwiftUI

/// Sizes shared by the dashboard, the setup guide and their windows.
enum Metrics {
  static let dashboard = CGSize(width: 740, height: 620)
  static let setup = CGSize(width: 740, height: 600)
  static let sidebar: CGFloat = 196
  static let margin: CGFloat = 30
  static let content = dashboard.width - sidebar - 2 * margin
}

// MARK: Buttons

struct PrimaryButton: ButtonStyle {
  @InterfaceColors private var scheme
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduced
  var height: CGFloat = 34
  var wide = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: height > 40 ? 15 : 13, weight: .semibold, design: .rounded))
      .foregroundStyle(scheme.onAccent)
      .padding(.horizontal, height > 40 ? 22 : 16)
      .frame(maxWidth: wide ? .infinity : nil).frame(height: height)
      .background {
        Capsule().fill(scheme.fill)
          .overlay(Capsule().strokeBorder(.white.opacity(scheme.dark ? 0.35 : 0.18), lineWidth: 1))
          .shadow(color: scheme.deep.opacity(enabled ? 0.28 : 0), radius: height > 40 ? 10 : 5, y: height > 40 ? 5 : 2)
      }
      .contentShape(Capsule())
      .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.42)
      .scaleEffect(configuration.isPressed && !reduced ? 0.98 : 1)
      .animation(reduced ? nil : .spring(duration: 0.2), value: configuration.isPressed)
  }
}

struct QuietButton: ButtonStyle {
  @InterfaceColors private var scheme
  @Environment(\.isEnabled) private var enabled
  @State private var hovering = false
  var critical = false
  var height: CGFloat = 30

  func makeBody(configuration: Configuration) -> some View {
    let tint = critical ? scheme.critical : scheme.highlight
    configuration.label
      .font(.system(size: 13, weight: .semibold, design: .rounded))
      .foregroundStyle(tint)
      .padding(.horizontal, 13).frame(height: height)
      .background(tint.opacity(configuration.isPressed ? 0.24 : hovering ? 0.17 : 0.10), in: Capsule())
      .contentShape(Capsule()).opacity(enabled ? 1 : 0.42)
      .onHover { hovering = $0 }
  }
}

// MARK: Containers

/// One raised group of related rows. Never nest one inside another.
struct Panel<Content: View>: View {
  @InterfaceColors private var scheme
  var padding: CGFloat = 16
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) { content }
      .padding(padding)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background {
        RoundedRectangle(cornerRadius: 16, style: .continuous).fill(scheme.panel)
          .shadow(color: ink.opacity(scheme.dark ? 0 : 0.05), radius: 8, y: 3)
      }
      .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(scheme.hairline))
  }
}

struct SectionTitle: View {
  @InterfaceColors private var scheme
  let title: String
  init(_ title: String) { self.title = title }

  var body: some View {
    Text(title).font(.system(size: 13, weight: .semibold, design: .rounded))
      .foregroundStyle(scheme.detail)
      .padding(.leading, 4).padding(.top, 20).padding(.bottom, 8)
      .accessibilityAddTraits(.isHeader)
  }
}

struct RowDivider: View {
  @InterfaceColors private var scheme
  var inset: CGFloat = 0
  var body: some View {
    Rectangle().fill(scheme.hairline).frame(height: 1).padding(.leading, inset).accessibilityHidden(true)
  }
}

/// A page title above scrolling content that fades out under the title.
struct PageScroll<Trailing: View, Content: View>: View {
  let title: String
  @ViewBuilder let trailing: Trailing
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .center) {
        heading(title)
        Spacer(minLength: 8)
        trailing
      }.padding(.horizontal, Metrics.margin).padding(.top, 34).padding(.bottom, 12)
      ScrollView {
        VStack(alignment: .leading, spacing: 0) { content }
          .padding(.horizontal, Metrics.margin).padding(.top, 4).padding(.bottom, 26)
          .frame(maxWidth: .infinity, alignment: .leading)
      }.scrollBounceBehavior(.basedOnSize)
    }
  }
}

extension PageScroll where Trailing == EmptyView {
  init(title: String, @ViewBuilder content: () -> Content) {
    self.init(title: title, trailing: { EmptyView() }, content: content)
  }
}

// MARK: Controls

struct SwitchStyle: ToggleStyle {
  @InterfaceColors private var scheme
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduced
  var symbol: String?

  func makeBody(configuration: Configuration) -> some View {
    Button { configuration.isOn.toggle() } label: {
      HStack(alignment: .center, spacing: 10) {
        if let symbol {
          Image(systemName: symbol).font(.system(size: 14, weight: .medium))
            .frame(width: 22).foregroundStyle(scheme.highlight).accessibilityHidden(true)
        }
        configuration.label.multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 12)
        Capsule().fill(configuration.isOn ? AnyShapeStyle(scheme.fill) : AnyShapeStyle(scheme.text.opacity(scheme.dark ? 0.24 : 0.17)))
          .frame(width: 38, height: 22)
          .overlay(alignment: configuration.isOn ? .trailing : .leading) {
            Circle().fill(configuration.isOn && scheme.dark ? ink : .white).padding(2.5)
              .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
          }
          .animation(reduced ? nil : .spring(duration: 0.22, bounce: 0.2), value: configuration.isOn)
      }.contentShape(Rectangle())
    }
    .buttonStyle(.plain).opacity(enabled ? 1 : 0.45)
    .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
  }
}

struct FieldChrome: ViewModifier {
  @InterfaceColors private var scheme
  var focused = false
  func body(content: Content) -> some View {
    content.textFieldStyle(.plain).font(.system(size: 14))
      .padding(.horizontal, 12).padding(.vertical, 8)
      .background(scheme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(focused ? scheme.highlight : scheme.hairline, lineWidth: focused ? 2 : 1))
  }
}

extension View {
  func fieldChrome(focused: Bool = false) -> some View { modifier(FieldChrome(focused: focused)) }
}

/// A short, always-labeled state. Color never carries the meaning alone.
struct StatusChip: View {
  @InterfaceColors private var scheme
  let text: String
  var symbol: String?
  var tint: Color?

  var body: some View {
    let color = tint ?? scheme.highlight
    HStack(spacing: 6) {
      if let symbol {
        Image(systemName: symbol).font(.system(size: 11, weight: .bold)).accessibilityHidden(true)
      } else {
        Circle().frame(width: 7, height: 7).accessibilityHidden(true)
      }
      Text(text).font(.system(size: 12, weight: .semibold, design: .rounded)).lineLimit(1)
    }
    .foregroundStyle(color).padding(.horizontal, 10).frame(height: 26)
    .background(color.opacity(0.12), in: Capsule())
    .accessibilityElement(children: .combine)
  }
}

// MARK: Companion

/// The character, awake: it breathes, blinks and glances at the pointer while
/// its window is in front, and rests on a soft shadow.
struct CompanionPortrait: View {
  @AppStorage("sidekickCharacter") private var character = CompanionKind.orb
  @AppStorage("sidekickTheme") private var theme = CompanionTheme.ocean
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.appearsActive) private var active
  var size: CGFloat = 148
  var state = "Idle"
  @State private var gaze = CGPoint.zero

  var body: some View {
    VStack(spacing: -size * 0.045) {
      TimelineView(.animation(minimumInterval: 1 / 30, paused: reduced || !active)) { clock in
        CompanionArt(kind: character, theme: theme, state: state,
                     time: clock.date.timeIntervalSinceReferenceDate, gaze: gaze, reduced: reduced || !active)
      }
      .frame(width: size, height: size).zIndex(1)
      Ellipse()
        .fill(EllipticalGradient(colors: [theme.tones.0.opacity(0.42), theme.tones.0.opacity(0.14), .clear]))
        .frame(width: size * 0.86, height: size * 0.17)
        .accessibilityHidden(true)
    }
    .contentShape(Rectangle())
    .onContinuousHover { phase in
      guard !reduced else { return }
      switch phase {
      case .active(let point):
        let x = point.x - size / 2, y = point.y - size / 2, reach = hypot(x, y) + size * 0.35
        gaze = CGPoint(x: x / reach, y: y / reach)
      case .ended: withAnimation(.easeOut(duration: 0.25)) { gaze = .zero }
      }
    }
  }
}

/// The soft field of theme color behind the character.
struct Stage: View {
  @InterfaceColors private var scheme

  var body: some View {
    let base = scheme.canvas, tone = scheme.theme.tones
    let strength = scheme.dark ? 0.42 : 0.62
    func mix(_ color: Color, _ amount: Double) -> Color { base.mix(with: color, by: amount * strength) }
    return MeshGradient(
      width: 3, height: 3,
      points: [[0, 0], [0.5, 0], [1, 0], [0, 0.55], [0.55, 0.45], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
      colors: [
        mix(tone.2, 0.42), mix(tone.1, 0.40), mix(tone.0, 0.42),
        mix(tone.1, 0.22), mix(tone.2, 0.72), mix(tone.1, 0.62),
        base, base, base,
      ])
      .overlay(alignment: .bottom) {
        LinearGradient(colors: [base.opacity(0), base], startPoint: .top, endPoint: .bottom).frame(height: 70)
      }
      .accessibilityHidden(true)
  }
}
