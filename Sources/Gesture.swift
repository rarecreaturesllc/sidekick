import Foundation

// Swift adaptation of Handy v0.10.3's transcription_coordinator.rs.
// Copyright (c) 2025 CJ Pais, MIT. See ThirdParty/Handy-LICENSE.txt.
// Carbon gives us both edges of this specific shortcut, so no event tap
// or X11 synthetic-release grace period is needed.
struct GestureState {
  enum Action { case start, finish, none }
  enum Mode { case toggle, hold, auto }
  private struct Press {
    var mode: Mode
    let time: TimeInterval
    // A tap locks Auto on. A held key finishes on release.
    func finishes(onRelease time: TimeInterval) -> Bool {
      mode == .hold || (mode == .auto && time >= (self.time + 0.300).nextDown)
    }
  }

  private var down = false
  private var active: Press?
  private var queued: Press?
  private var lastDown: TimeInterval?
  var pending: Bool { queued != nil }

  mutating func reset(releaseKey: Bool = false) {
    active = nil
    queued = nil
    if releaseKey {
      down = false
      lastDown = nil
    }
  }

  mutating func handle(down pressed: Bool, phase: Phase, mode: Mode, at now: TimeInterval) -> Action
  {
    guard down != pressed else { return .none }
    down = pressed
    if !pressed {
      if let held = queued {
        if held.finishes(onRelease: now) { queued = nil } else { queued?.mode = .toggle }
      }
      defer { active = nil }
      guard let held = active, phase == .listening || phase == .preparing else { return .none }
      return held.finishes(onRelease: now) ? .finish : .none
    }
    if let lastDown, now >= lastDown, now - lastDown < 0.030 { return .none }
    lastDown = now
    let press = Press(mode: mode, time: now)
    switch phase {
    case .listening, .preparing:
      active = nil
      return .finish
    case .ready, .retry, .error:
      active = press
      return .start
    case .finishing:
      // A quick second dictation can arrive during decode. Two presses
      // cancel each other, and a released hold never starts a late mic.
      queued = queued == nil ? press : nil
      return .none
    case .loading: return .none
    }
  }

  mutating func resume(at now: TimeInterval) -> Bool {
    defer { queued = nil }
    guard let press = queued, now >= press.time, now - press.time <= 1.5 else { return false }
    active = press
    return true
  }
}
