import ServiceManagement
import Sparkle
import SwiftUI

enum Page: String, CaseIterable {
  case home = "Dictation"
  case live = "Live"
  case companion = "Companion"
  case insertion = "Insertion"
  case history = "History"
  case diagnostics = "Diagnostics"
  case settings = "Settings"
  var icon: String {
    switch self {
    case .home: "waveform"
    case .live: "rectangle.inset.filled.and.person.filled"
    case .companion: "face.smiling"
    case .insertion: "character.cursor.ibeam"
    case .history: "clock.arrow.circlepath"
    case .diagnostics: "waveform.path.ecg"
    case .settings: "slider.horizontal.3"
    }
  }
}

@MainActor final class Navigation: ObservableObject {
  @Published var page = Page.home
  var setup: () -> Void = {}
  var quit: () -> Void = {}
}

struct Dashboard: View {
  @InterfaceColors private var scheme
  let session: Session
  let history: History
  @ObservedObject var navigation: Navigation
  let updates: SPUStandardUpdaterController?
  let live: LiveController

  var body: some View {
    HStack(spacing: 0) {
      Sidebar(navigation: navigation, updates: updates)
      Group {
        switch navigation.page {
        case .home: Home(session: session)
        case .live: LiveSettings(controller: live)
        case .companion: CompanionPage()
        case .insertion: InsertionPage(session: session)
        case .history: HistoryPage(history: history, session: session)
        case .diagnostics: DiagnosticsPage()
        case .settings:
          Preferences(session: session, updates: updates, quit: navigation.quit) { navigation.page = .history }
        }
      }
      .frame(width: Metrics.dashboard.width - Metrics.sidebar, height: Metrics.dashboard.height).clipped()
    }.foregroundStyle(scheme.text).background(scheme.canvas).tint(scheme.accent)
  }
}

private struct Sidebar: View {
  @InterfaceColors private var scheme
  @ObservedObject var navigation: Navigation
  let updates: SPUStandardUpdaterController?
  @State private var hovered: Page?

  private static let groups: [[Page]] = [[.home, .live], [.companion, .insertion, .history], [.diagnostics, .settings]]

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 9) {
        CompanionFace().frame(width: 34, height: 34)
        Text("Sidekick").font(.system(size: 21, weight: .heavy, design: .rounded)).tracking(-0.6)
      }.padding(.leading, 8).padding(.bottom, 20)
      ForEach(Self.groups, id: \.self) { group in
        ForEach(group, id: \.self, content: row)
        if group != Self.groups.last { Spacer().frame(height: 14) }
      }
      Spacer()
      footer("Setup guide…", "checklist", action: navigation.setup)
      footer("Check for Updates…", "arrow.triangle.2.circlepath") { updates?.checkForUpdates(nil) }
        .disabled(updates == nil)
      if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
        Text("Version \(version)").font(.system(size: 11)).foregroundStyle(scheme.detail)
          .padding(.leading, 10).padding(.top, 6)
      }
    }
    .padding(.horizontal, 12).padding(.top, 50).padding(.bottom, 20)
    .frame(width: Metrics.sidebar).background(scheme.sidebar)
    .overlay(alignment: .trailing) { Rectangle().fill(scheme.hairline).frame(width: 1) }
  }

  private func row(_ page: Page) -> some View {
    let selected = navigation.page == page
    let number = (Page.allCases.firstIndex(of: page) ?? 0) + 1
    return Button { navigation.page = page } label: {
      HStack(spacing: 10) {
        Image(systemName: page.icon).font(.system(size: 14, weight: .semibold))
          .foregroundStyle(selected ? scheme.onAccent : scheme.highlight)
          .frame(width: 22).accessibilityHidden(true)
        Text(page.rawValue).font(.system(size: 14, weight: .semibold, design: .rounded))
          .foregroundStyle(selected ? scheme.onAccent : scheme.text)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 9).frame(height: 36)
      .background {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(selected ? AnyShapeStyle(scheme.fill)
                : AnyShapeStyle(scheme.text.opacity(hovered == page ? 0.06 : 0)))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(Pressable())
    .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
    .help("\(page.rawValue) (⌘\(number))")
    .onHover { inside in
      if inside { hovered = page } else if hovered == page { hovered = nil }
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func footer(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: symbol).frame(width: 18)
        Text(title)
      }
      .font(.system(size: 12, weight: .medium)).foregroundStyle(scheme.detail)
      .padding(.leading, 10).frame(height: 26).contentShape(Rectangle())
    }.buttonStyle(Pressable())
  }
}

func heading(_ name: String) -> some View {
  Text(name).font(.system(size: 28, weight: .bold, design: .rounded)).tracking(-0.4)
    .accessibilityAddTraits(.isHeader)
}

struct Segments<Value: Hashable, Content: View>: View {
  @InterfaceColors private var scheme
  let options: [Value]
  let selected: Value
  let choose: (Value) -> Void
  let content: (Value) -> Content
  @Namespace private var choice
  @Environment(\.accessibilityReduceMotion) private var reduced

  var body: some View {
    HStack(spacing: 3) {
      ForEach(options, id: \.self) { option in
        let picked = selected == option
        Button {
          if !picked { choose(option) }
        } label: {
          content(option)
            .frame(maxWidth: .infinity).frame(height: 30)
            .foregroundStyle(picked ? scheme.onAccent : scheme.text)
            .background {
              if picked {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(scheme.fill)
                  .matchedGeometryEffect(id: "choice", in: choice)
              }
            }.contentShape(Rectangle())
        }.buttonStyle(Pressable()).accessibilityAddTraits(picked ? .isSelected : [])
      }
    }
    .font(.system(size: 13, weight: .semibold))
    .padding(3).background(scheme.wash, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .animation(reduced ? nil : .spring(duration: 0.24, bounce: 0.12), value: selected)
  }
}

struct ShortcutPicker: View {
  @InterfaceColors private var scheme
  @ObservedObject var session: Session

  var body: some View {
    HStack(spacing: 7) {
      ForEach(DictationShortcut.allCases, id: \.self) { shortcut in
        let selected = session.shortcut && shortcut == session.binding
        Button {
          session.chooseShortcut(shortcut)
        } label: {
          Text(shortcut.label).font(.system(size: 13, weight: .semibold, design: .rounded))
            .frame(maxWidth: .infinity).frame(height: 34)
            .foregroundStyle(selected ? scheme.highlight : scheme.text)
            .background(
              selected ? scheme.selection : scheme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(selected ? scheme.highlight : scheme.hairline, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable()).help(shortcut.spokenName)
        .accessibilityLabel(shortcut.spokenName)
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .disabled(session.busy)
    .accessibilityElement(children: .contain).accessibilityLabel("Dictation shortcut")
  }
}

private struct Setting: View {
  let title: String
  let symbol: String
  @Binding var value: Bool

  init(_ title: String, symbol: String, _ value: Binding<Bool>) {
    self.title = title
    self.symbol = symbol
    self._value = value
  }

  var body: some View {
    Toggle(isOn: $value) { Text(title).font(.system(size: 14, weight: .medium)) }
      .toggleStyle(SwitchStyle(symbol: symbol)).frame(minHeight: 42)
  }
}

extension GestureState.Mode {
  fileprivate var title: String {
    switch self {
    case .toggle: "Toggle"
    case .hold: "Hold"
    case .auto: "Auto"
    }
  }

  fileprivate var hint: String {
    switch self {
    case .toggle: "Press once to start. Press again or use Return to insert."
    case .hold: "Hold while you speak. Release to insert."
    case .auto: "Press once to toggle or hold and release to insert."
    }
  }
}

private struct Preferences: View {
  @InterfaceColors private var scheme
  @ObservedObject var session: Session
  let updates: SPUStandardUpdaterController?
  let quit: () -> Void
  let openHistory: () -> Void
  @AppStorage("appearance") private var appearance = Appearance.system
  @AppStorage("hold") private var hold = false
  @AppStorage("adaptiveHold") private var auto = false
  @AppStorage(ReturnKey.setting) private var submitOnReturn = false
  @AppStorage("sounds") private var sounds = false
  @AppStorage("compact") private var compact = false
  @AppStorage("top") private var top = true
  @AppStorage("openWindow") private var openWindow = false
  @State private var login = SMAppService.mainApp.status
  @State private var loginError = ""
  @State private var automatic = false

  private var mode: GestureState.Mode { auto ? .auto : (hold ? .hold : .toggle) }

  var body: some View {
    PageScroll(title: "Settings") {
      Button(action: quit) { Label("Quit Sidekick", systemImage: "power") }
        .buttonStyle(QuietButton())
    } content: {
      Segments(
        options: Appearance.allCases, selected: appearance,
        choose: { option in
          appearance = option
          option.apply()
        }
      ) { option in
        Label(option.rawValue.capitalized, systemImage: option.icon)
      }.accessibilityElement(children: .contain).accessibilityLabel("Appearance")
      SectionTitle("Dictation shortcut")
      Panel {
        ShortcutPicker(session: session).padding(.bottom, 10)
        Segments(
          options: [.toggle, .hold, .auto], selected: mode,
          choose: { option in
            hold = option == .hold
            auto = option == .auto
          }
        ) { option in
          Text(option.title).help(option.hint)
        }
        .disabled(session.busy)
        .accessibilityElement(children: .contain).accessibilityLabel("Shortcut behavior")
        Text(
          session.shortcutIssue
            ?? (submitOnReturn
              ? "Return can send when the paper plane fills in."
              : mode.hint)
        )
        .font(.system(size: 13))
        .foregroundStyle(session.shortcutIssue == nil ? scheme.detail : scheme.critical)
        .fixedSize(horizontal: false, vertical: true).padding(.top, 10).padding(.leading, 2)
      }
      SectionTitle("Recording")
      Panel(padding: 0) {
        VStack(spacing: 0) {
          Setting("Submit on Return", symbol: "paperplane", $submitOnReturn)
            .help(
              "Return can send a message or start a new line in compatible apps. Browsers and the dictation shortcut only insert."
            )
            .disabled(session.busy)
          RowDivider(inset: 32)
          Setting("Play sound on stop", symbol: "speaker.wave.2", $sounds)
          RowDivider(inset: 32)
          Setting("Hide live text", symbol: "text.bubble", $compact)
            .help("Skip live transcription and show only the timer and waveform while you speak.")
          RowDivider(inset: 32)
          Setting("Show overlay at top", symbol: "rectangle.tophalf.inset.filled", $top)
        }.padding(.horizontal, 16).padding(.vertical, 3)
      }
      SectionTitle("App")
      Panel(padding: 0) {
        VStack(alignment: .leading, spacing: 0) {
          Setting(
            "Open at login", symbol: "power",
            Binding(get: { login == .enabled || login == .requiresApproval }, set: setLogin))
          if login == .requiresApproval {
            Button("Allow Sidekick in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
              .buttonStyle(QuietButton()).padding(.leading, 32).padding(.bottom, 10)
          }
          RowDivider(inset: 32)
          Setting("Show window on startup", symbol: "macwindow", $openWindow)
          RowDivider(inset: 32)
          Setting(
            "Check for updates automatically", symbol: "arrow.triangle.2.circlepath",
            Binding(
              get: { automatic },
              set: { enabled in
                updates?.updater.automaticallyChecksForUpdates = enabled
                automatic = updates?.updater.automaticallyChecksForUpdates ?? false
              }))
          .disabled(updates == nil)
        }.padding(.horizontal, 16).padding(.vertical, 3)
      }
      Button(action: openHistory) { Label("Manage history", systemImage: "clock.arrow.circlepath") }
        .buttonStyle(QuietButton()).padding(.top, 16)
    }
    .onAppear { refresh() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in refresh() }
    .alert(
      "Couldn’t change Open at Login",
      isPresented: Binding(
        get: { !loginError.isEmpty }, set: { if !$0 { loginError = "" } }
      )
    ) {
      Button("OK") { loginError = "" }
    } message: {
      Text(loginError)
    }
  }

  private func refresh() {
    login = SMAppService.mainApp.status
    automatic = updates?.updater.automaticallyChecksForUpdates ?? false
  }

  private func setLogin(_ enabled: Bool) {
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
    } catch { loginError = error.localizedDescription }
    login = SMAppService.mainApp.status
  }
}

private struct InsertionPage: View {
  @InterfaceColors private var scheme
  @ObservedObject var session: Session

  var body: some View {
    PageScroll(title: "Text insertion") {
      StatusChip(text: session.inputReady ? "Ready to type" : "Needs permission",
                 symbol: session.inputReady ? "checkmark" : "keyboard",
                 tint: session.inputReady ? scheme.good : scheme.critical)
    } content: {
      Panel {
        Text(session.typingDescription).font(.system(size: 14)).lineSpacing(2)
          .fixedSize(horizontal: false, vertical: true).padding(.bottom, 14)
        if session.inputReady {
          Button { session.stageSample() } label: {
            Label("Try sample text", systemImage: "character.cursor.ibeam")
          }.buttonStyle(PrimaryButton()).disabled(session.busy || session.phase == .retry)
            .help("Choose a text field and insert “Hello from Sidekick.”")
        } else {
          Button("Allow typing") { session.enableTyping() }
            .buttonStyle(PrimaryButton()).disabled(session.busy)
        }
      }
      VStack(alignment: .leading, spacing: 20) {
        detail(
          "Direct to your cursor", symbol: "character.cursor.ibeam",
          text:
            "Sidekick inserts your words into a focused text field and leaves your clipboard alone. Password fields are off limits."
        )
        detail(
          "If your text doesn’t appear", symbol: "arrow.clockwise",
          text:
            "Sidekick tries to reconnect. If the field stays empty, click it and choose Retry, or drag your words into the field using the six dots."
        )
      }.padding(.top, 24).padding(.horizontal, 4)
    }
    .onAppear { session.refreshInput() }
  }

  private func detail(_ title: String, symbol: String, text: String) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbol).font(.system(size: 15, weight: .medium))
        .foregroundStyle(scheme.highlight).frame(width: 22).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.system(size: 14, weight: .semibold))
        Text(text).font(.system(size: 13)).foregroundStyle(scheme.detail).lineSpacing(2)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }
}
