import Foundation
import Security

/// Sparkle replaces the input method in place, which changes its cdhash. The
/// installer and uninstaller pin the cdhash in `installed.cdhash`, so a stale
/// receipt makes every later uninstall and DMG install refuse the updated copy.
/// At launch, an installed copy that is validly signed by the same Developer ID
/// team as the receipt's writer rewrites its own receipt. It never creates one.
enum InstallReceipt {
  static func refresh(plan: UninstallPlan = .current, bundle: URL = Bundle.main.bundleURL) {
    guard bundle.standardizedFileURL.resolvingSymlinksInPath().path
            == plan.app.standardizedFileURL.resolvingSymlinksInPath().path else { return }
    let receipt = plan.support.appending(path: "installed.cdhash")
    var info = stat()
    guard lstat(receipt.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
          let old = try? String(contentsOf: receipt, encoding: .ascii), old.count == 40,
          let hash = cdhash(of: bundle), hash != old else { return }
    try? Data(hash.utf8).write(to: receipt, options: .atomic)
  }

  /// The bundle's cdhash, only when it is strictly valid and Developer ID signed
  /// by the running process's own team. Ad-hoc and development builds return nil.
  static func cdhash(of bundle: URL) -> String? {
    var selfCode: SecCode?
    var selfStatic: SecStaticCode?
    var selfInfo: CFDictionary?
    guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
          SecCodeCopyStaticCode(selfCode, [], &selfStatic) == errSecSuccess, let selfStatic,
          SecCodeCopySigningInformation(selfStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &selfInfo)
            == errSecSuccess,
          let team = (selfInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
          team.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
    let text = "identifier \"\(UninstallPlan.inputID)\" and anchor apple generic and " +
      "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
    var requirement: SecRequirement?
    var code: SecStaticCode?
    var info: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
    guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
          SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
          SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
          SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
          let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
          unique.count == 20 else { return nil }
    return unique.map { String(format: "%02x", $0) }.joined()
  }
}
