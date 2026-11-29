import AppKit

/// LidGlow is a status light, so an ordinary quit (Command-Q, the Dock, a script) closes its
/// windows and keeps it running in the menu bar. It only exits, restoring Mac lighting, when the
/// user chooses Quit LidGlow or the Mac is logging out, restarting or shutting down: refusing
/// those would make LidGlow block the session from ending.
enum QuitPolicy {
  enum Decision: Equatable { case exit, keepRunning }

  /// `kAEQuitReason` values sent with a quit when the session itself is ending.
  static let sessionEndingReasons: Set<OSType> = [
    OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAERestart), OSType(kAEShutDown),
    OSType(kAEShowRestartDialog), OSType(kAEShowShutdownDialog),
  ]

  static func decide(explicitQuit: Bool, systemPoweringOff: Bool, quitReason: OSType?)
    -> Decision
  {
    if explicitQuit || systemPoweringOff { return .exit }
    if let quitReason, sessionEndingReasons.contains(quitReason) { return .exit }
    return .keepRunning
  }

  /// The reason attached to the quit Apple event being handled right now, if any.
  @MainActor static func currentQuitReason() -> OSType? {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      event.eventClass == AEEventClass(kCoreEventClass),
      event.eventID == AEEventID(kAEQuitApplication)
    else { return nil }
    let keyword = AEKeyword(kAEQuitReason)
    // The header documents a parameter; long-standing practice reads an attribute. Accept both.
    let reason = event.attributeDescriptor(forKeyword: keyword)
      ?? event.paramDescriptor(forKeyword: keyword)
    return reason.map(\.typeCodeValue)
  }
}
