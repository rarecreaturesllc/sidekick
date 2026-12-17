import AppKit
import Carbon.HIToolbox

// All choices are explicit system hot keys. No event tap or keyboard monitor.
enum DictationShortcut: String, CaseIterable {
  case optionSpace, shiftOptionSpace, controlOptionSpace

  static let defaultsKey = "dictationShortcut"

  static func saved(in defaults: UserDefaults) -> Self {
    defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .optionSpace
  }

  var modifiersLabel: String {
    switch self {
    case .optionSpace: "⌥"
    case .shiftOptionSpace: "⇧⌥"
    case .controlOptionSpace: "⌃⌥"
    }
  }
  var label: String { "\(modifiersLabel) Space" }
  var spokenName: String {
    switch self {
    case .optionSpace: "Option–Space"
    case .shiftOptionSpace: "Shift–Option–Space"
    case .controlOptionSpace: "Control–Option–Space"
    }
  }
  var carbonModifiers: UInt32 {
    switch self {
    case .optionSpace: UInt32(optionKey)
    case .shiftOptionSpace: UInt32(shiftKey | optionKey)
    case .controlOptionSpace: UInt32(controlKey | optionKey)
    }
  }
  // Reserve 2...4 for Return, keypad Enter and Escape. A delayed key-up
  // from the old shortcut must never end a new recording after a change.
  var eventID: UInt32 {
    switch self {
    case .optionSpace: 1
    case .shiftOptionSpace: 5
    case .controlOptionSpace: 6
    }
  }
}
