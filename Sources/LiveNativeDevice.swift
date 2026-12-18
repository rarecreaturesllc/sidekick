import AppKit
import AudioToolbox
import CoreAudio
import FreefallClient
import FreefallCore
import IOKit.hidsystem

extension LiveNative {
  enum Volume {
    case absolute(Int), step(Float), mute(Bool)
  }

  /// Always bind to the current default output. A transient Bluetooth or
  /// display audio device must not redirect a stale volume write.
  private struct Output {
    let id: AudioDeviceID

    init() throws {
      var device = AudioDeviceID(kAudioObjectUnknown)
      var bytes = UInt32(MemoryLayout.size(ofValue: device))
      var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
        0, nil, &bytes, &device) == noErr, device != kAudioObjectUnknown
      else { throw Failure.unsupported("No audio output selected") }
      id = device
    }

    func property(_ selectors: [AudioObjectPropertySelector]) throws -> AudioObjectPropertyAddress {
      for selector in selectors {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
          mElement: kAudioObjectPropertyElementMain)
        var writable = DarwinBoolean(false)
        if AudioObjectHasProperty(id, &address),
          AudioObjectIsPropertySettable(id, &address, &writable) == noErr, writable.boolValue {
          return address
        }
      }
      throw Failure.unsupported("This output uses its own audio controls")
    }

    func read(_ property: AudioObjectPropertyAddress) throws -> UInt32 {
      var value: UInt32 = 0
      var bytes = UInt32(MemoryLayout.size(ofValue: value))
      var key = property
      guard AudioObjectGetPropertyData(id, &key, 0, nil, &bytes, &value) == noErr, bytes == 4
      else { throw Failure.denied("Can’t check this audio output") }
      return value
    }

    func write(_ value: UInt32, _ property: AudioObjectPropertyAddress) throws {
      var data = value
      var key = property
      guard try Output().id == id else { throw Failure.denied("The audio output changed") }
      try Task.checkCancellation()
      guard AudioObjectSetPropertyData(id, &key, 0, nil, UInt32(MemoryLayout.size(ofValue: data)), &data) == noErr
      else { throw Failure.uncertain("Unable to confirm the volume change") }
    }
  }

  func volume(_ op: Volume, _ run: Run) async throws {
    try run.require(nil)
    let (device, property, data, mute) = try await Self.background {
      let device = try Output()
      if case .mute(let muted) = op {
        return (device, try device.property([kAudioDevicePropertyMute]), UInt32(muted ? 1 : 0), true)
      }
      let property = try device.property([kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                          kAudioDevicePropertyVolumeScalar])
      let desired: Float
      switch op {
      case .absolute(let amount): desired = Float(amount) / 100
      case .step(let step): desired = Float(bitPattern: try device.read(property)) + step
      case .mute: throw Failure.denied("Invalid volume command")
      }
      guard desired.isFinite else { throw Failure.denied("Invalid volume") }
      return (device, property, min(1, max(0, desired)).bitPattern, false)
    }
    try run.require(nil)
    try run.willDispatch()
    try await Self.background { try device.write(data, property) }
    run.didDispatch()
    run.verified = try await Self.until(250) {
      try await Self.background {
        guard try Output().id == device.id else { return false }
        let actual = try device.read(property)
        return mute ? actual == data : abs(Float(bitPattern: actual) - Float(bitPattern: data)) < 0.015
      }
    }
    if !run.verified { throw Failure.uncertain("Check the current audio output") }
  }

  func media(_ op: LiveAction.Media, _ run: Run) async throws {
    switch op {
    case .louder: return try await volume(.step(0.0625), run)
    case .quieter: return try await volume(.step(-0.0625), run)
    case .mute, .unmute: return try await volume(.mute(op == .mute), run)
    case .brighter, .dimmer:
      return try deviceKey(op == .brighter ? NX_KEYTYPE_BRIGHTNESS_UP : NX_KEYTYPE_BRIGHTNESS_DOWN, run)
    case .next, .previous, .play, .pause: break
    }

    let players = ["com.apple.Music", "com.spotify.client"].flatMap {
      NSRunningApplication.runningApplications(withBundleIdentifier: $0)
    }.filter { $0.activationPolicy == .regular && !$0.isTerminated }
    guard let player = players.first(where: { $0.isActive }) ?? (players.count == 1 ? players.first : nil) else {
      if players.isEmpty && (op == .next || op == .previous) {
        return try deviceKey(op == .next ? NX_KEYTYPE_NEXT : NX_KEYTYPE_PREVIOUS, run)
      }
      throw Failure.unsupported("Focus the media player you want to control")
    }
    try run.require(player, front: false)
    guard AXIsProcessTrusted() else { throw Failure.denied("Check Accessibility permission") }
    let pid = player.processIdentifier
    let items = try await Self.background { Self.menu(pid, names: ["Playback", "Controls"]) }
    let names: Set<String>
    switch op {
    case .play: names = ["Play", "Resume"]
    case .pause: names = ["Pause"]
    case .next: names = ["Next", "Next Track", "Next Song"]
    case .previous: names = ["Previous", "Previous Track", "Previous Song"]
    default: throw Failure.denied("Invalid playback command")
    }
    let desired = try await Self.background {
      items.first { names.contains($0.title) && $0.enabled }
    }
    let opposite: Set<String> = op == .play ? ["Pause"] : op == .pause ? ["Play", "Resume"] : []
    if desired == nil {
      // Never blindly toggle. In a running player “Pause” means play is already active.
      if !opposite.isEmpty, try await Self.background({ items.contains { opposite.contains($0.title) && $0.enabled } }) {
        run.verified = true
        return
      }
      throw Failure.unsupported("No unambiguous playback control found")
    }
    guard let button = desired else { return }
    try run.require(player, front: false)
    try run.willDispatch()
    let accepted = try await Self.background {
      guard button.pid == pid, names.contains(button.title), button.enabled else { return false }
      try Task.checkCancellation()
      return button.perform(kAXPressAction)
    }
    run.didDispatch()
    guard accepted else { throw Failure.uncertain("Check the media player") }
    if !opposite.isEmpty {
      run.verified = try await Self.until(500) {
        try await Self.background { Self.menu(pid, names: ["Playback", "Controls"]).contains { opposite.contains($0.title) } }
      }
    }
  }

  nonisolated static func menu(_ pid: pid_t, names: Set<String>) -> [AXNode] {
    let root = Target.bounded(.application(pid: pid))
    guard let bar = Target.child(root, kAXMenuBarAttribute), bar.pid == pid, bar.role == "AXMenuBar" else { return [] }
    let matches = bar.children.filter { names.contains($0.title) }
    guard matches.count == 1, let top = matches.first, top.pid == pid, top.role == "AXMenuBarItem" else { return [] }
    let menus = top.children.filter { $0.role == kAXMenuRole }
    guard menus.count == 1, let menu = menus.first, menu.pid == pid else { return [] }
    return menu.children.filter { $0.pid == pid && $0.role == "AXMenuItem" && $0.attr(kAXHiddenAttribute) as? Bool != true }
  }

  private func deviceKey(_ key: Int32, _ run: Run) throws {
    try run.require(nil)
    try Self.requireKeyboard()
    func event(_ state: Int) -> CGEvent? {
      NSEvent.otherEvent(with: .systemDefined, location: .zero,
        modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
        subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS), data1: (Int(key) << 16) | (state << 8), data2: -1)?.cgEvent
    }
    guard let down = event(Int(NX_KEYDOWN)), let up = event(Int(NX_KEYUP)) else {
      throw Failure.unsupported("This display or device has no available key")
    }
    InjectedInput.shared.begin()
    defer { InjectedInput.shared.end() }
    try run.willDispatch()
    for event in [down, up] {
      event.setIntegerValueField(.eventSourceUserData, value: Freefall.eventTag)
      event.post(tap: .cghidEventTap)
    }
    run.didDispatch()
  }
}
