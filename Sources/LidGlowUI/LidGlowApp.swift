import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  weak var model: AppModel?
  var reopenMain: (() -> Void)?
  var dismissWindows: (() -> Void)?
  private var terminating = false
  private var quitRequested = false
  private var systemPoweringOff = false
  private var openWindows: Set<String> = []
  private var signalSources: [DispatchSourceSignal] = []

  /// Called from the App body at launch, so a quit restores lighting even if no window ever opened.
  func adopt(_ model: AppModel) {
    if self.model == nil { self.model = model }
    model.requestQuit = { [weak self] in self?.quitCompletely() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // With no windows open LidGlow is still driving the light; never let macOS reclaim it.
    ProcessInfo.processInfo.disableAutomaticTermination("LidGlow runs from the menu bar")
    // kill, killall or Control-C: hand the logo back exactly like Quit LidGlow. Force Quit
    // (SIGKILL) cannot be caught; the recovery record and Reset lighting cover that case.
    for number in [SIGTERM, SIGHUP, SIGINT] {
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
      source.setEventHandler { [weak self] in
        MainActor.assumeIsolated { self?.quitCompletely() }
      }
      source.resume()
      signalSources.append(source)
    }
    // AppKit posts this before a logout/restart/shutdown quit reaches applicationShouldTerminate.
    // Sticky on purpose: if a logout is cancelled, the next Command-Q simply exits fully.
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.systemPoweringOff = true }
    }
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  /// The only user path that exits LidGlow and returns the logo to Mac lighting.
  func quitCompletely() {
    quitRequested = true
    NSApp.terminate(nil)
  }

  /// Closes LidGlow's windows and keeps it running from the menu bar, out of the Dock.
  func moveToBackground() {
    dismissWindows?()
    NSApp.setActivationPolicy(.accessory)
  }

  /// LidGlow appears in the Dock and App Switcher only while one of its windows is open.
  func windowChanged(_ id: String, isOpen: Bool) {
    let hadWindows = !openWindows.isEmpty
    if isOpen { openWindows.insert(id) } else { openWindows.remove(id) }
    let hasWindows = !openWindows.isEmpty
    guard hasWindows != hadWindows, !terminating else { return }
    if !hasWindows {
      NSApp.setActivationPolicy(.accessory)
    } else if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
      NSApp.activate(ignoringOtherApps: true)
    }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    if !hasVisibleWindows {
      reopenMain?()
      sender.activate(ignoringOtherApps: true)
    }
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if !terminating,
      QuitPolicy.decide(
        explicitQuit: quitRequested, systemPoweringOff: systemPoweringOff,
        quitReason: QuitPolicy.currentQuitReason()) == .keepRunning
    {
      moveToBackground()
      return .terminateCancel
    }
    guard !terminating, let model else { return .terminateNow }
    terminating = true
    model.shutdown()
    guard model.hasPendingShutdownWork else { return .terminateNow }
    Task { @MainActor in
      let deadline = Date().addingTimeInterval(1.5)
      while model.hasPendingShutdownWork && Date() < deadline {
        try? await Task.sleep(nanoseconds: 30_000_000)
      }
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
  func applicationWillTerminate(_ notification: Notification) { model?.shutdown() }
}

@MainActor
public struct LidGlowApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @StateObject private var model = AppModel()
  @Environment(\.openWindow) private var openWindow

  public init() {}

  public var body: some Scene {
    let _ = delegate.adopt(model)
    Window("LidGlow", id: "main") {
      MainWindowHost(model: model, delegate: delegate)
    }
    .defaultSize(width: 1040, height: 760)
    .windowResizability(.contentMinSize)
    .commands {
      CommandGroup(replacing: .appInfo) {
        Button("About LidGlow") { openWindow(id: "about") }
        Button("Check for Updates…") {
          openWindow(id: "main")
          model.checkForUpdates()
        }
        .disabled(!model.canCheckForUpdates || model.isCheckingForUpdates)
      }
      CommandGroup(replacing: .help) {
        Button("Send Feedback…") { openWindow(id: "feedback") }
      }
      CommandGroup(replacing: .appTermination) {
        Button("Close to Menu Bar") { delegate.moveToBackground() }
          .keyboardShortcut("q")
        Button("Quit LidGlow") { delegate.quitCompletely() }
          .keyboardShortcut("q", modifiers: [.command, .option])
      }
      CommandGroup(replacing: .newItem) {}
      CommandMenu("Light") {
        Toggle("LidGlow", isOn: Binding(get: { model.isLidGlowEnabled }, set: { model.setLidGlowEnabled($0) }))
          .keyboardShortcut("l", modifiers: [.command, .shift])
        ForEach(LightMode.allCases) { mode in
          Button(mode.title) { model.mode = mode }
        }
        Divider()
        Button("Use Mac’s automatic lighting") { model.useSystemLighting() }
      }
    }
    .defaultLaunchBehavior(.presented)
    Window("About LidGlow", id: "about") {
      AboutView(model: model).preferredColorScheme(.dark)
        .onAppear { delegate.windowChanged("about", isOpen: true) }
        .onDisappear { delegate.windowChanged("about", isOpen: false) }
    }
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    Window("Send Feedback", id: "feedback") {
      FeedbackView(model: model).preferredColorScheme(.dark)
        .onAppear { delegate.windowChanged("feedback", isOpen: true) }
        .onDisappear { delegate.windowChanged("feedback", isOpen: false) }
    }
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    MenuBarExtra {
      MenuBarView(model: model, quit: delegate.quitCompletely)
        .preferredColorScheme(.dark)
    } label: {
      Image(systemName: model.isControlling && model.enabled ? "lightbulb.fill" : "lightbulb")
        .accessibilityLabel("LidGlow")
    }
    .menuBarExtraStyle(.window)
  }
}

private struct MainWindowHost: View {
  @ObservedObject var model: AppModel
  let delegate: AppDelegate
  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow
  var body: some View {
    ContentView(model: model)
      .preferredColorScheme(.dark)
      .onAppear {
        delegate.model = model
        delegate.reopenMain = { openWindow(id: "main") }
        delegate.dismissWindows = {
          dismissWindow(id: "about")
          dismissWindow(id: "feedback")
          dismissWindow(id: "main")
        }
        delegate.windowChanged("main", isOpen: true)
        model.activateSavedLightingIfNeeded()
      }
      .onDisappear { delegate.windowChanged("main", isOpen: false) }
      .onOpenURL { model.handleURL($0) }
  }
}
