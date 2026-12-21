@main enum EditorTreeChecks {
  static func main() {
    var request = EditorTreeRequest(), restored = 0
    func end() { if request.end() { restored += 1 } }
    end()
    precondition(restored == 0 && !request.held)
    // Listening starts, the user changes apps, insertion fails: still held for Retry.
    request.begin()
    request.begin()
    precondition(request.held)
    end()
    end()
    precondition(restored == 1 && !request.held)

    // Every web composer that is typed key by key takes the direct route first.
    for id in ["com.openai.chat", "com.openai.codex", "com.anthropic.claudefordesktop"] {
      precondition(Routes.typedEditor(id) && Routes.typedEditor(id.uppercased()))
    }
    for id in ["com.apple.TextEdit", "com.anthropic.claudefordesktop.helper", ""] {
      precondition(!Routes.typedEditor(id))
    }
    precondition(!Routes.chatEditor("com.anthropic.claudefordesktop"))
    print("Editor tree lifetime and typed editor routing passed")
  }
}
