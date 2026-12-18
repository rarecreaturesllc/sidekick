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
        case .live:
          ScrollView {
            VStack(alignment: .leading, spacing: 16) {
              heading("Live settings")
              LiveSettings(controller: live)
            }.frame(width: 374, alignment: .leading).padding(.bottom, 26)
          }
        case .companion:
          VStack(alignment: .leading, spacing: 18) {
              heading("Companion")
              CompanionFace().frame(width: 122, height: 122).frame(maxWidth: .infinity)
              CompanionSettings()
              Spacer(minLength: 0)
            }.frame(width: 374, alignment: .leading).padding(.bottom, 26)
        case .insertion: InsertionPage(session: session)
        case .history: HistoryPage(history: history, session: session)
        case .diagnostics: DiagnosticsPage()
        case .settings:
          Preferences(session: session, updates: updates, quit: navigation.quit) { navigation.page = .history }
        }
      }.frame(width: 430, height: 590).clipped()
    }.foregroundStyle(scheme.text).background(scheme.canvas).tint(scheme.accent)
  }
}

private struct Sidebar: View {
  @InterfaceColors private var scheme
  @ObservedObject var navigation: Navigation
  let updates: SPUStandardUpdaterController?
  @State private var hovered: Page?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 5) {
        CompanionFace().frame(width: 36, height: 36)
        Text("Sidekick").font(.system(size: 24, weight: .black, design: .rounded)).tracking(-1)
      }.padding(.bottom, 18)
      ForEach(Page.allCases, id: \.self) { page in
        let selected = navigation.page == page
        Button {
          navigation.page = page
        } label: {
          HStack(spacing: 9) {
            Image(systemName: page.icon).font(.system(size: 15, weight: .medium))
              .frame(width: 20).accessibilityHidden(true)
            Text(page.rawValue).font(.system(size: 14, weight: .semibold, design: .rounded))
            Spacer()
          }
          .padding(10)
          .background(
            selected
              ? scheme.selection
              : (hovered == page ? scheme.text.opacity(0.06) : .clear),
            in: RoundedRectangle(cornerRadius: 12)
          ).contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
        .onHover { inside in
          if inside { hovered = page } else if hovered == page { hovered = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
      Spacer()
      Button(action: navigation.setup) {
        Label("Setup guide…", systemImage: "checklist")
          .font(.system(size: 12, weight: .semibold))
          .frame(height: 24).contentShape(Rectangle())
      }.buttonStyle(Pressable())
      Button {
        updates?.checkForUpdates(nil)
      } label: {
        Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
          .font(.system(size: 12, weight: .semibold))
          .frame(height: 24).contentShape(Rectangle())
      }.buttonStyle(Pressable()).disabled(updates == nil)
      if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
        Text("Version \(version)").font(.caption).foregroundStyle(scheme.detail)
      }
    }
    .padding(.horizontal, 14).padding(.top, 48).padding(.bottom, 23)
    .frame(width: 177).background(scheme.sidebar)
  }
}

func heading(_ name: String) -> some View {
  Text(name).font(.system(size: 29, weight: .bold, design: .rounded))
    .padding(.top, 46).accessibilityAddTraits(.isHeader)
}

struct Segments<Value: Hashable, Content: View>: View {
  @InterfaceColors private var scheme
  let options: [Value]
  let selected: Value
  let choose: (Value) -> Void
  let content: (Value) -> Content

  var body: some View {
    HStack(spacing: 3) {
      ForEach(options, id: \.self) { option in
        let picked = selected == option
        Button {
          if !picked { choose(option) }
        } label: {
          content(option)
            .frame(maxWidth: .infinity).frame(height: 29)
            .foregroundStyle(picked ? scheme.onAccent : scheme.text)
            .background(
              picked ? scheme.accent : .clear,
              in: RoundedRectangle(cornerRadius: 8)
            ).contentShape(Rectangle())
        }.buttonStyle(Pressable()).accessibilityAddTraits(picked ? .isSelected : [])
      }
    }
    .font(.system(size: 13, weight: .semibold))
    .padding(4).background(scheme.wash, in: RoundedRectangle(cornerRadius: 12))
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
            .frame(maxWidth: .infinity).frame(height: 31)
            .foregroundStyle(selected ? scheme.onAccent : scheme.text)
            .background(
              selected ? scheme.accent : scheme.raised, in: RoundedRectangle(cornerRadius: 9)
            )
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(scheme.hairline))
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
  @InterfaceColors private var scheme
  let title: String
  let symbol: String
  @Binding var value: Bool

  init(_ title: String, symbol: String, _ value: Binding<Bool>) {
    self.title = title
    self.symbol = symbol
    self._value = value
  }

  var body: some View {
    Button {
      value.toggle()
    } label: {
      HStack(spacing: 9) {
        Image(systemName: symbol).font(.system(size: 14, weight: .medium))
          .frame(width: 20).foregroundStyle(scheme.highlight)
        Text(title).font(.system(size: 14, weight: .medium))
        Spacer()
        Capsule().fill(value ? scheme.accent : scheme.text.opacity(0.24)).frame(
          width: 36, height: 21
        )
        .overlay(alignment: value ? .trailing : .leading) {
          Circle().fill(value ? scheme.onAccent : .white).padding(3).shadow(
            color: ink.opacity(0.12), radius: 1, y: 1)
        }
      }.frame(height: 31).contentShape(Rectangle())
    }
    .buttonStyle(Pressable())
    .accessibilityRepresentation { Toggle(title, isOn: $value) }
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
    VStack(alignment: .leading, spacing: 0) {
      heading("Settings")
      section("Appearance")
      Segments(
        options: Appearance.allCases, selected: appearance,
        choose: { option in
          appearance = option
          option.apply()
        }
      ) { option in
        Label(option.rawValue.capitalized, systemImage: option.icon)
      }
      section("Dictation shortcut")
      ShortcutPicker(session: session).padding(.bottom, 8)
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
      .foregroundStyle(session.shortcutIssue == nil ? scheme.detail : scheme.critical)
      .fixedSize(horizontal: false, vertical: true).padding(.top, 7).padding(.bottom, 6)
      Setting("Submit on Return", symbol: "paperplane", $submitOnReturn)
        .help(
          "Return can send a message or start a new line in compatible apps. Browsers and the dictation shortcut only insert."
        )
        .disabled(session.busy)
      Setting("Play sound on stop", symbol: "speaker.wave.2", $sounds)
      Setting("Hide live text", symbol: "text.bubble", $compact)
        .help("Skip live transcription and show only the timer and waveform while you speak.")
      Setting("Show overlay at top", symbol: "rectangle.tophalf.inset.filled", $top)
      section("App")
      Setting(
        "Open at login", symbol: "power",
        Binding(get: { login == .enabled || login == .requiresApproval }, set: setLogin))
      Setting("Show window on startup", symbol: "macwindow", $openWindow)
      Setting(
        "Check for updates automatically", symbol: "arrow.triangle.2.circlepath",
        Binding(
          get: { automatic },
          set: { enabled in
            updates?.updater.automaticallyChecksForUpdates = enabled
            automatic = updates?.updater.automaticallyChecksForUpdates ?? false
          }))
      .disabled(updates == nil)
      Spacer(minLength: 8)
      HStack(spacing: 8) {
        if login == .requiresApproval {
          Button("Allow Sidekick in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
        } else {
          Button(action: openHistory) {
            Label("Manage history", systemImage: "clock.arrow.circlepath")
          }
        }
        Spacer(minLength: 0)
        Button(action: quit) {
          Label("Quit Sidekick", systemImage: "power")
        }
        .fixedSize()
      }
      .buttonStyle(Pressable()).fontWeight(.semibold)
      .foregroundStyle(scheme.highlight).padding(.bottom, 18)
    }
    .padding(.horizontal, 28)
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

  private func section(_ name: String) -> some View {
    HStack {
      Text(name.uppercased()).font(.system(size: 11, weight: .bold))
        .tracking(1).foregroundStyle(scheme.detail).accessibilityAddTraits(.isHeader)
      Rectangle().fill(scheme.hairline).frame(height: 1)
    }.padding(.top, 14).padding(.bottom, 7)
  }
}

private struct InsertionPage: View {
  @InterfaceColors private var scheme
  @ObservedObject var session: Session

  var body: some View {
    VStack(alignment: .leading, spacing: 17) {
      heading("Text insertion")
      ViewThatFits(in: .vertical) {
        instructions.fixedSize(horizontal: false, vertical: true)
        ScrollView { instructions }
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 28).padding(.bottom, 18)
    .onAppear { session.refreshInput() }
  }

  private var instructions: some View {
    VStack(alignment: .leading, spacing: 19) {
      VStack(alignment: .leading, spacing: 10) {
        Label(
          session.inputReady ? "Ready to type" : "Allow typing",
          systemImage: session.inputReady ? "checkmark.circle.fill" : "keyboard"
        ).font(.system(size: 17, weight: .bold, design: .rounded))
        if session.inputReady {
          Text(session.typingDescription)
          Button {
            session.stageSample()
          } label: {
            Label("Try sample text", systemImage: "character.cursor.ibeam")
              .fontWeight(.semibold).foregroundStyle(scheme.onAccent)
              .padding(.horizontal, 15).frame(height: 32)
              .background(scheme.accent, in: Capsule()).contentShape(Capsule())
          }.buttonStyle(Pressable()).disabled(session.busy || session.phase == .retry)
            .help("Choose a text field and insert “Hello from Sidekick.”")
        } else {
          Text(session.typingDescription)
          Button {
            session.enableTyping()
          } label: {
            Text("Allow typing").fontWeight(.semibold).foregroundStyle(scheme.onAccent)
              .padding(.horizontal, 15).frame(height: 32)
              .background(scheme.accent, in: Capsule()).contentShape(Capsule())
          }.buttonStyle(Pressable()).disabled(session.busy)
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .padding(16).frame(maxWidth: .infinity, alignment: .leading)
      .background(scheme.wash, in: RoundedRectangle(cornerRadius: 16))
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
    }.lineSpacing(2)
  }

  private func detail(_ title: String, symbol: String, text: String) -> some View {
    HStack(alignment: .top, spacing: 9) {
      Image(systemName: symbol).font(.system(size: 15, weight: .medium))
        .foregroundStyle(scheme.highlight).frame(width: 20).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 5) {
        Text(title).font(.system(size: 14, weight: .semibold))
        Text(text).foregroundStyle(scheme.detail)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }
}
