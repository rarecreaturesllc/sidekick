import SwiftUI

struct CompanionPage: View {
  @InterfaceColors private var scheme
  @AppStorage("sidekickCharacter") private var character = CompanionKind.orb
  @AppStorage("sidekickTheme") private var theme = CompanionTheme.ocean
  @Environment(\.accessibilityReduceMotion) private var reduced

  var body: some View {
    VStack(spacing: 0) {
      VStack(spacing: 8) {
        CompanionPortrait(size: 156)
        Text(character.rawValue).font(.system(size: 28, weight: .heavy, design: .rounded)).tracking(-0.6)
          .accessibilityAddTraits(.isHeader)
      }
      .frame(maxWidth: .infinity).padding(.top, 38).padding(.bottom, 14)
      .background(Stage())
      VStack(alignment: .leading, spacing: 18) {
        HStack(spacing: 12) {
          ForEach(CompanionKind.allCases, id: \.self, content: choice)
        }
        HStack(spacing: 8) {
          ForEach(CompanionTheme.allCases, id: \.self, content: swatch)
        }
        VStack(alignment: .leading, spacing: 9) {
          tip("Drag", "to move it. Pull the upper-right dot to resize.", symbol: "arrow.up.and.down.and.arrow.left.and.right")
          tip("Double-click", "to flag an issue. Hold Option to recenter instead.", symbol: "flag")
          tip("Hover", "to switch modes or start talking.", symbol: "cursorarrow.rays")
        }.padding(.horizontal, 4).padding(.top, 2)
        Spacer(minLength: 0)
      }.padding(.horizontal, Metrics.margin).padding(.top, 14)
    }
    .animation(reduced ? nil : .easeOut(duration: 0.25), value: theme)
  }

  private func choice(_ kind: CompanionKind) -> some View {
    let selected = character == kind
    return Button { character = kind } label: {
      HStack(spacing: 12) {
        CompanionArt(kind: kind, theme: theme).frame(width: 46, height: 46)
        Text(kind.rawValue).font(.system(size: 15, weight: .semibold, design: .rounded))
        Spacer(minLength: 0)
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 17)).foregroundStyle(selected ? scheme.highlight : scheme.hairline)
          .accessibilityHidden(true)
      }
      .padding(.horizontal, 14).frame(maxWidth: .infinity).frame(height: 70)
      .background(selected ? scheme.selection : scheme.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(selected ? scheme.highlight : scheme.hairline, lineWidth: selected ? 1.5 : 1))
      .contentShape(Rectangle())
    }.buttonStyle(Pressable()).accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func swatch(_ tone: CompanionTheme) -> some View {
    let selected = theme == tone
    return Button { theme = tone } label: {
      VStack(spacing: 7) {
        Circle().fill(RadialGradient(colors: [tone.tones.0, tone.tones.1, tone.tones.2],
                                     center: UnitPoint(x: 0.38, y: 0.32), startRadius: 1, endRadius: 24))
          .frame(width: 34, height: 34).padding(4)
          .overlay(Circle().strokeBorder(selected ? scheme.highlight : .clear, lineWidth: 2))
        Text(tone.rawValue).font(.system(size: 12, weight: selected ? .semibold : .medium))
          .foregroundStyle(selected ? scheme.text : scheme.detail).lineLimit(1)
      }.frame(maxWidth: .infinity).contentShape(Rectangle())
    }.buttonStyle(Pressable()).accessibilityLabel(tone.rawValue)
      .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func tip(_ action: String, _ result: String, symbol: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
        .foregroundStyle(scheme.highlight).frame(width: 20).accessibilityHidden(true)
      Text("\(Text(action).fontWeight(.semibold)) \(Text(result).foregroundStyle(scheme.detail))")
        .font(.system(size: 13))
    }.accessibilityElement(children: .combine)
  }
}
