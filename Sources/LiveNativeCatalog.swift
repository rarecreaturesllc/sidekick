/// Canonical identifiers shared by authorization and dispatch. Never use a
/// partially matched app name or an arbitrary bundle as a permission grant.
enum LiveAppCatalog {
  static let protectedApps: Set<String> = [
    "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent",
    "com.apple.systempreferences", "com.apple.Passwords", "com.apple.keychainaccess",
    "com.apple.CoreServicesUIAgent", "com.apple.installer", "com.apple.UserNotificationCenter",
  ]
  /// Native and planned actions share the same protected app boundary.
  static let plannerRefused = protectedApps
  static let browsers: Set<String> = [
    "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "org.mozilla.firefox",
    "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
    "com.operasoftware.Opera", "org.chromium.Chromium", "app.zen-browser.zen",
  ]
  static let finderID = "com.apple.finder"

  static let identifiers: [String: [String]] = [
    "safari": ["com.apple.Safari"], "finder": ["com.apple.finder"], "spotify": ["com.spotify.client"],
    "chatgpt": ["com.openai.chat", "com.openai.codex"], "codex": ["com.openai.codex"],
    "music": ["com.apple.Music"], "system settings": ["com.apple.systempreferences"],
    "terminal": ["com.apple.Terminal"], "iterm": ["com.googlecode.iterm2"],
    "xcode": ["com.apple.dt.Xcode"], "visual studio code": ["com.microsoft.VSCode"],
    "firefox": ["org.mozilla.firefox"], "google chrome": ["com.google.Chrome"],
    "microsoft edge": ["com.microsoft.edgemac"], "brave browser": ["com.brave.Browser"],
    "messages": ["com.apple.MobileSMS"], "textedit": ["com.apple.TextEdit"],
    "notes": ["com.apple.Notes"], "calendar": ["com.apple.iCal"], "mail": ["com.apple.mail"],
    "reminders": ["com.apple.reminders"], "preview": ["com.apple.Preview"],
    "photos": ["com.apple.Photos"], "app store": ["com.apple.AppStore"],
  ]
}
