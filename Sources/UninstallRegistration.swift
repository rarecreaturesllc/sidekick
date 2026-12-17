import Carbon.HIToolbox
import Foundation
import ServiceManagement

/// Call in Sidekick itself, after consent and before removing the app.
@MainActor enum UninstallRegistration {
  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  static func prepare() throws {
    let identifier = "com.rarecreaturesllc.inputmethod.sidekick"
    guard Bundle.main.bundleIdentifier == identifier,
          Bundle.main.object(forInfoDictionaryKey: "TISInputSourceID") as? String == identifier
    else { throw Failure("Open the installed copy of Sidekick to uninstall it.") }

    // Restore the user's previous keyboard if an insertion was in progress.
    ReturnKey.shared.stop()
    Insertion.shared.reset()
    if Insertion.selected {
      // TISDeselectInputSource applies to palettes. Keyboard input methods
      // must be replaced with another enabled source before disabling.
      guard let layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
            TISSelectInputSource(layout) == noErr, !Insertion.selected
      else { throw Failure("Switch to your regular keyboard, then try uninstalling again.") }
    }

    let login = SMAppService.mainApp
    if login.status == .enabled || login.status == .requiresApproval {
      do { try login.unregister() }
      catch {
        throw Failure("Couldn’t remove Sidekick from Login Items. \(error.localizedDescription)")
      }
    }

    // Insertion.source() filters enabled sources by both bundle and input ID.
    // Text Input Services has no public unregister call for a removed bundle.
    if let source = Insertion.source(), TISDisableInputSource(source) != noErr {
      throw Failure("Remove Sidekick from Keyboard → Text Input → Edit, then try uninstalling again.")
    }
  }
}
