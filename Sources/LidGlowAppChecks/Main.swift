#if DEBUG
  import CryptoKit
  import Darwin
  import Foundation
  import LidGlowCore

  @testable import LidGlowUI

  /// No UserDefaults, filesystem paths, helper processes, or AppKit application.
  private final class MemorySettings: SettingsStore {
    private(set) var values: [String: Any]
    private(set) var writes = 0

    init(_ values: [String: Any] = [:]) { self.values = values }
    func object(forKey key: String) -> Any? { values[key] }
    func string(forKey key: String) -> String? { values[key] as? String }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func bool(forKey key: String) -> Bool {
      if let number = values[key] as? NSNumber { return number.boolValue }
      return ["true", "yes", "1"].contains((values[key] as? String)?.lowercased() ?? "")
    }
    func double(forKey key: String) -> Double {
      if let number = values[key] as? NSNumber { return number.doubleValue }
      return (values[key] as? String).flatMap(Double.init) ?? 0
    }
    func set(_ value: Any?, forKey key: String) {
      writes += 1
      values[key] = value
    }
  }

  private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
  }

  @MainActor
  private final class FakeLoginItem: LoginItemManaging {
    var state: LoginItemState = .off
    var changes: [Bool] = []
    var approvalNeeded = false
    var rejectsChanges = false
    var settingsOpened = false
    func setEnabled(_ enabled: Bool) throws {
      changes.append(enabled)
      if rejectsChanges { throw CocoaError(.featureUnsupported) }
      state = enabled ? (approvalNeeded ? .needsApproval : .on) : .off
    }
    func openSettings() { settingsOpened = true }
  }

  private final class FakeUpdateTransport: UpdateTransport, @unchecked Sendable {
    var manifest: Result<Data, Error> = .success(Data())
    var payload = Data()
    var manifestFetches = 0
    var downloads = 0
    func fetchManifest(from url: URL) async throws -> Data {
      manifestFetches += 1
      return try manifest.get()
    }
    func download(
      from url: URL, to destination: URL, limit: Int, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
      downloads += 1
      progress(1)
      try payload.write(to: destination)
    }
  }

  private final class FakeVolume: DiskImageMounting, @unchecked Sendable {
    let volume: URL
    var detached = 0
    init(volume: URL) { self.volume = volume }
    func attach(_ image: URL, mountParent: URL) throws -> URL { volume }
    func detach(_ mountPoint: URL) { detached += 1 }
  }

  private struct AcceptingSignatures: CodeSignatureVerifying {
    func verify(_ app: URL) throws {}
  }

  /// A running-app folder, a fake mounted volume holding build 7, and a signed manifest for it.
  @MainActor
  private final class UpdateRig {
    let root: URL
    let applications: URL
    let bundle: URL
    let key = Curve25519.Signing.PrivateKey()
    let transport = FakeUpdateTransport()
    let volume: FakeVolume
    let settings: MemorySettings
    let box = LaunchBox()
    var quits = 0
    var opened: [URL] = []
    let model: AppModel

    init(runningBuild: Int = 6, startServices: Bool = false, settings: MemorySettings = MemorySettings()) {
      root = URL(fileURLWithPath: "/private/tmp/lidglow-appcheck-\(UUID().uuidString)", isDirectory: true)
      applications = root.appendingPathComponent("Applications", isDirectory: true)
      let mounted = root.appendingPathComponent("volume", isDirectory: true)
      let data = root.appendingPathComponent("data", isDirectory: true)
      let macOS = mounted.appendingPathComponent("LidGlow.app/Contents/MacOS", isDirectory: true)
      let running = applications.appendingPathComponent("LidGlow.app", isDirectory: true)
      for directory in [applications, data, macOS, running.appendingPathComponent("Contents")] {
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      let info: [String: Any] = ["CFBundleIdentifier": "local.lidglow.mac", "CFBundleVersion": "7"]
      try! PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: mounted.appendingPathComponent("LidGlow.app/Contents/Info.plist"))
      let executable = macOS.appendingPathComponent("LidGlow")
      try! Data("#!/bin/sh\n".utf8).write(to: executable)
      chmod(executable.path, 0o755)
      bundle = running
      volume = FakeVolume(volume: mounted)
      self.settings = settings
      let configuration = UpdateConfiguration(
        feedURL: URL(string: "https://example.com/lidglow.json")!, publicKey: key.publicKey,
        currentVersion: "0.2.0", currentBuild: runningBuild,
        system: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0),
        dataDirectory: data, bundleURL: running)
      let fakeTransport = transport
      fakeTransport.payload = Data("pretend disk image".utf8)
      let service = UpdateService(
        configuration: configuration, transport: fakeTransport,
        stager: UpdateStager(mounter: volume, signatures: AcceptingSignatures()))
      let box = self.box
      let environment = UpdateEnvironment(service: service) { staged in
        box.launched.append(staged)
        if box.failing { throw UpdateError.stagingFailed("fake failure") }
      }
      model = AppModel(
        previewOnly: true, settings: settings, startServices: startServices, updates: environment)
      model.requestQuit = { [weak self] in self?.quits += 1 }
      model.openURL = { [weak self] in self?.opened.append($0) }
    }
    final class LaunchBox { var launched: [StagedUpdate] = []; var failing = false }

    func publish(build: Int = 7, version: String = "0.2.1", minimum: String = "15.0") {
      let payload = transport.payload
      let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
      let manifest: [String: Any] = [
        "version": version, "build": build, "minimumSystemVersion": minimum,
        "url": "https://example.com/LidGlow.dmg", "length": payload.count, "sha256": digest,
        "signature": try! key.signature(for: payload).base64EncodedString(),
        "notes": ["Calmer wake", "Fewer reconnects"], "published": "2026-11-28",
      ]
      transport.manifest = .success(try! JSONSerialization.data(withJSONObject: manifest))
    }

    func cleanUp() {
      model.shutdown()
      chmod(applications.path, 0o755)
      try? FileManager.default.removeItem(at: root)
    }
  }

  @main
  @MainActor
  private enum LidGlowAppChecks {
    private static var assertions = 0
    private static var cases = 0
    private static var failures = 0

    private static func expect(
      _ condition: @autoclosure () -> Bool, _ message: String,
      file: StaticString = #fileID, line: UInt = #line
    ) throws {
      assertions += 1
      if !condition() { throw CheckFailure(description: "\(file):\(line): \(message)") }
    }

    private static func run(_ name: String, _ check: () throws -> Void) {
      cases += 1
      do {
        try check()
        print("PASS \(name)")
      } catch {
        failures += 1
        FileHandle.standardError.write(Data("FAIL \(name): \(error)\n".utf8))
      }
    }

    static func main() {
      run("Saved settings and repeated equal assignments do not recurse", savedSettingsRegression)
      run("Unicode and agent preferences normalize before persistence", boundedInputs)
      run("Corrupt saved numbers and preferences fall back safely", corruptSettings)
      run("Focus length, pause, resume and reset use the production model", focusLifecycle)
      run("Preview power persists intent without acquiring hardware", previewPower)
      run("Independent provider rules survive a model restart", settingsRoundtrip)
      run(
        "Production model selects concurrent signals and preserves ongoing work", concurrentSignals)
      run("Automation URLs bound input and never acquire preview hardware", automationURLs)
      run("Headless shutdown is idempotent and starts no helper work", repeatedShutdown)
      run("Simple LidGlow defaults and explicit Off survive relaunch", simpleDefaults)
      run("Login startup respects opt-out, approval and errors without real registration", loginDefaults)
      run("Ordinary quits keep running; explicit quit and session end exit", quitPolicy)
      run("Preview never reconnects or reports an interrupted logo", previewNeverReconnects)
      run("Off and Steady stop every animation; the preview rests while Off", offStopsAnimation)
      run("Preview and headless models never check for updates", noUpdateChecksHeadless)
      run("Manual update checks report current, available and failed states", manualUpdateChecks)
      run("Later, Skip This Version and the auto-check setting persist correctly", updatePreferences)
      run("Installing stages, hands off and quits through the real-exit hook", updateInstall)
      run("Install failures and read-only folders are explained, not fatal", updateInstallFailures)
      run("Feedback opens drafts containing only version, macOS and model", feedbackURLs)
      print("\(cases) app-model cases · \(assertions) assertions · \(failures) failures")
      exit(failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    /// Lets main-actor update tasks run while the synchronous check waits.
    private static func settle(_ condition: () -> Bool) throws {
      let deadline = Date().addingTimeInterval(15)
      while !condition() && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
      }
      try expect(condition(), "Timed out waiting for the model")
    }

    private static func noUpdateChecksHeadless() throws {
      // The default headless model has no update environment at all.
      let plain = makeModel()
      try expect(!plain.canCheckForUpdates, "A headless model can check for updates")
      plain.checkForUpdates()
      plain.checkForUpdates(manual: false)
      try expect(
        plain.updateStatus == .idle && !plain.isCheckingForUpdates && plain.updateMessage == nil,
        "A headless check did something")
      try expect(!plain.updateCheckScheduled, "A headless model scheduled an update check")
      plain.installUpdate()
      try expect(plain.updateStatus == .idle, "A headless model started installing")
      plain.shutdown()
      // Even with an injected environment, no service run means no timer and no request.
      let rig = UpdateRig()
      defer { rig.cleanUp() }
      rig.publish()
      rig.model.autoCheckUpdates = false
      rig.model.autoCheckUpdates = true
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
      try expect(!rig.model.updateCheckScheduled, "Headless runs scheduled a timer")
      try expect(rig.transport.manifestFetches == 0, "Headless runs made a request")
      // The production environment is also absent without an embedded key.
      try expect(
        UpdateEnvironment.production(bundle: Bundle(for: AppModel.self), environment: [:]) == nil,
        "Updates enabled without an embedded key")
    }

    private static func manualUpdateChecks() throws {
      let rig = UpdateRig()
      defer { rig.cleanUp() }
      let model = rig.model
      try expect(model.canCheckForUpdates, "Injected environment not usable")
      // Same build: up to date.
      rig.publish(build: 6)
      model.checkForUpdates()
      try expect(model.isCheckingForUpdates, "Checking state not published")
      try settle { !model.isCheckingForUpdates }
      try expect(model.updateMessage == "LidGlow is up to date.", "Up-to-date message missing")
      try expect(model.updateStatus == .idle, "Up-to-date check showed a banner")
      try expect(rig.settings.double(forKey: "lastUpdateCheck") > 0, "lastUpdateCheck not saved")
      // Newer build: banner with the notes.
      rig.publish(build: 7)
      model.checkForUpdates()
      try settle { !model.isCheckingForUpdates }
      guard case .available(let manifest) = model.updateStatus else {
        throw CheckFailure(description: "No update offered: \(model.updateStatus)")
      }
      try expect(manifest.version == "0.2.1" && manifest.notes.count == 2, "Wrong manifest shown")
      try expect(model.updateMessage == "LidGlow 0.2.1 is available.", "Available message wrong")
      // A single-page host answers with HTML: a clean failure, and the banner is kept.
      rig.transport.manifest = .success(Data("<!doctype html><html></html>".utf8))
      model.checkForUpdates()
      try settle { !model.isCheckingForUpdates }
      try expect(
        model.updateMessage?.hasPrefix("Couldn't check for updates: ") == true,
        "HTML feed not reported as a failed check: \(model.updateMessage ?? "nil")")
      // An automatic check that fails is silent.
      rig.transport.manifest = .failure(UpdateError.networkFailed("this Mac appears to be offline."))
      model.checkForUpdates()
      try settle { !model.isCheckingForUpdates }
      model.checkForUpdates(manual: false)
      try settle { !model.isCheckingForUpdates }
      try expect(model.updateMessage?.contains("offline") == true, "Manual failure not explained")
      model.postponeUpdate()
      let failures = rig.transport.manifestFetches
      model.checkForUpdates(manual: false)
      try settle { !model.isCheckingForUpdates }
      try expect(rig.transport.manifestFetches == failures + 1, "Automatic check did not run")
      try expect(model.updateStatus == .idle, "A failed automatic check changed the banner")
      // Needs a newer macOS.
      rig.publish(build: 7, minimum: "26.0")
      model.checkForUpdates()
      try settle { !model.isCheckingForUpdates }
      try expect(model.updateMessage?.contains("needs macOS 26.0") == true, "Minimum OS not reported")
      try expect(model.updateStatus == .idle, "Unsupported update offered")
    }

    private static func updatePreferences() throws {
      let settings = MemorySettings()
      let rig = UpdateRig(settings: settings)
      defer { rig.cleanUp() }
      let model = rig.model
      rig.publish(build: 7)
      model.checkForUpdates(manual: false)
      try settle { !model.isCheckingForUpdates }
      guard case .available = model.updateStatus else {
        throw CheckFailure(description: "Automatic check did not offer the update")
      }
      // Later hides the banner for automatic checks until a manual one.
      model.postponeUpdate()
      try expect(model.updateStatus == .idle, "Later kept the banner")
      model.checkForUpdates(manual: false)
      try settle { !model.isCheckingForUpdates }
      try expect(model.updateStatus == .idle, "Later was ignored by the next automatic check")
      model.checkForUpdates()
      try settle { !model.isCheckingForUpdates }
      guard case .available = model.updateStatus else {
        throw CheckFailure(description: "A manual check should show the update again")
      }
      // Skip persists the build and hides it from automatic checks, across a restart.
      model.skipUpdate()
      try expect(model.updateStatus == .idle, "Skip kept the banner")
      try expect(settings.double(forKey: "skippedUpdateBuild") == 7, "Skipped build not saved")
      model.checkForUpdates(manual: false)
      try settle { !model.isCheckingForUpdates }
      try expect(model.updateStatus == .idle, "A skipped build came back")
      model.autoCheckUpdates = false
      try expect(settings.bool(forKey: "autoCheckUpdates") == false, "Auto-check choice not saved")
      let reloaded = UpdateRig(settings: settings)
      defer { reloaded.cleanUp() }
      try expect(!reloaded.model.autoCheckUpdates, "Auto-check choice not restored")
      try expect(reloaded.model.skippedUpdateBuild == 7, "Skipped build not restored")
      try expect(reloaded.model.lastUpdateCheck != nil, "Last check time not restored")
      reloaded.publish(build: 8)
      reloaded.model.checkForUpdates(manual: false)
      try settle { !reloaded.model.isCheckingForUpdates }
      guard case .available = reloaded.model.updateStatus else {
        throw CheckFailure(description: "A newer build than the skipped one was hidden")
      }
      // Default is on.
      let fresh = makeModel()
      defer { fresh.shutdown() }
      try expect(fresh.autoCheckUpdates, "Automatic checks default to off")
    }

    private static func updateInstall() throws {
      let rig = UpdateRig()
      defer { rig.cleanUp() }
      let model = rig.model
      rig.publish(build: 7)
      model.checkForUpdates()
      try settle { !model.isCheckingForUpdates }
      model.installUpdate()
      guard case .downloading = model.updateStatus else {
        throw CheckFailure(description: "Install did not start: \(model.updateStatus)")
      }
      try settle { rig.quits > 0 || { if case .failed = model.updateStatus { return true } else { return false } }() }
      try expect(rig.quits == 1, "The app did not quit exactly once: \(model.updateStatus)")
      try expect(rig.box.launched.count == 1, "Installer was not launched exactly once")
      guard case .installing = model.updateStatus else {
        throw CheckFailure(description: "Not in the installing state: \(model.updateStatus)")
      }
      let staged = rig.box.launched[0].stagedBundle
      try expect(
        staged.deletingLastPathComponent() == rig.applications
          && staged.lastPathComponent.hasPrefix(".LidGlow-update-"),
        "Staged bundle is not a sibling of the running app")
      try expect(FileManager.default.fileExists(atPath: staged.path), "Staged bundle missing")
      try expect(rig.transport.downloads == 1, "Wrong download count")
      try expect(rig.volume.detached == 1, "Disk image not detached")
    }

    private static func updateInstallFailures() throws {
      // The installer cannot start: the staged copy is removed and nothing quits.
      let failing = UpdateRig()
      defer { failing.cleanUp() }
      failing.publish(build: 7)
      failing.model.checkForUpdates()
      try settle { !failing.model.isCheckingForUpdates }
      failing.box.failing = true
      failing.model.installUpdate()
      try settle {
        if case .failed = failing.model.updateStatus { return true }
        return false
      }
      try expect(failing.quits == 0, "Quit despite a failed hand-off")
      try expect(
        ((try? FileManager.default.contentsOfDirectory(atPath: failing.applications.path)) ?? []) == ["LidGlow.app"],
        "A staged bundle was left behind")
      if case .failed(_, let message) = failing.model.updateStatus {
        try expect(message.hasPrefix("Couldn't install the update: "), "Unclear error: \(message)")
      }
      // A bad signature never reaches the installer.
      failing.box.failing = false
      failing.box.launched = []
      failing.transport.payload = Data("tampered".utf8)
      failing.model.installUpdate()
      try settle {
        if case .failed(_, let message) = failing.model.updateStatus { return message.contains("signed") || message.contains("integrity") || message.contains("size") }
        return false
      }
      try expect(failing.box.launched.isEmpty, "A tampered update reached the installer")
      // Retry state allows Later.
      failing.model.postponeUpdate()
      try expect(failing.model.updateStatus == .idle, "Later did not dismiss an error")

      // A folder that cannot be written offers the download page.
      let readOnly = UpdateRig()
      defer { readOnly.cleanUp() }
      readOnly.publish(build: 7)
      readOnly.model.checkForUpdates()
      try settle { !readOnly.model.isCheckingForUpdates }
      chmod(readOnly.applications.path, 0o555)
      readOnly.model.installUpdate()
      guard case .manualInstall = readOnly.model.updateStatus else {
        throw CheckFailure(description: "Expected a manual install offer: \(readOnly.model.updateStatus)")
      }
      try expect(readOnly.transport.downloads == 0, "Downloaded into a folder it cannot use")
      readOnly.model.openDownloadPage()
      try expect(
        readOnly.opened == [URL(string: "https://folio-pearl-delta.vercel.app/apps/lidglow")!],
        "Download page not opened")
    }

    private static func feedbackURLs() throws {
      let rig = UpdateRig()
      defer { rig.cleanUp() }
      let model = rig.model
      model.openFeedback(.problem)
      model.openFeedback(.idea)
      model.openFeedback(.contact)
      try expect(rig.opened.count == 3, "Feedback did not open three pages")
      for url in rig.opened.prefix(2) {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        try expect(
          components.host == "github.com" && components.path == "/hetptl1433/LidGlow/issues/new",
          "Wrong issue page")
        try expect(
          components.queryItems?.map(\.name).sorted() == ["body", "title"], "Extra data in the URL")
        let body = components.queryItems?.first { $0.name == "body" }?.value ?? ""
        let lines = body.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        try expect(
          lines.map { String($0.prefix(while: { $0 != ":" })) } == ["- LidGlow", "- macOS", "- Mac"],
          "Unexpected detail lines: \(lines)")
        try expect(!body.contains(NSHomeDirectory()) && !body.contains(NSUserName()), "Personal data in report")
        try expect(!body.contains("/Users/") && !body.contains("local.lidglow"), "Paths or settings in report")
      }
      try expect(rig.opened[2].absoluteString == "https://folio-pearl-delta.vercel.app/contact", "Wrong contact page")
    }

    private static func makeModel(_ settings: MemorySettings = MemorySettings()) -> AppModel {
      AppModel(previewOnly: true, settings: settings, startServices: false)
    }

    private static func previewNeverReconnects() throws {
      let model = makeModel()
      try expect(!model.lightingInterrupted && !model.reconnecting, "Preview reported a lost logo")
      model.setLidGlowEnabled(true)
      model.retryLighting()
      try expect(!model.lightingInterrupted && !model.reconnecting, "Preview started reconnecting")
      try expect(!model.isControlling, "Preview acquired hardware")
      model.shutdown()
    }

    private static func offStopsAnimation() throws {
      let model = makeModel()
      defer { model.shutdown() }
      model.brightness = 0.8
      model.mode = .breathe
      model.setLidGlowEnabled(true)
      model.setSurfaceVisible("menu", true)
      try expect(model.isProducingLight, "On did not produce light")
      try expect(model.desiredFrameInterval != nil, "Breathing while On scheduled no frames")
      model.setLidGlowEnabled(false)
      try expect(!model.isProducingLight, "Off still reported light")
      try expect(model.desiredFrameInterval == nil, "Off kept the animation running")
      try expect(model.preview.level == 0, "Off left the preview lit at \(model.preview.level)")
      for mode in LightMode.allCases {
        model.mode = mode
        try expect(
          model.desiredFrameInterval == nil && model.preview.level == 0,
          "Off animated or lit the preview in \(mode)")
      }
      model.setLidGlowEnabled(true)
      model.mode = .steady
      try expect(model.desiredFrameInterval == nil, "Steady scheduled animation frames")
      try expect(model.preview.level > 0, "Steady On showed no light")
      model.handleURL(URL(string: "lidglow://off")!)
      try expect(
        model.preview.level == 0 && model.desiredFrameInterval == nil,
        "Off URL left the preview lit or animating")
      model.setSurfaceVisible("menu", false)
    }

    private static func quitPolicy() throws {
      func decide(explicit: Bool = false, poweringOff: Bool = false, reason: OSType? = nil)
        -> QuitPolicy.Decision
      {
        QuitPolicy.decide(
          explicitQuit: explicit, systemPoweringOff: poweringOff, quitReason: reason)
      }
      try expect(decide() == .keepRunning, "Command-Q or the Dock exited instead of backgrounding")
      try expect(
        decide(reason: kAEQuitAll) == .keepRunning, "A plain scripted quit-all exited LidGlow")
      try expect(decide(explicit: true) == .exit, "Quit LidGlow did not exit")
      try expect(decide(poweringOff: true) == .exit, "LidGlow would block a logout or shutdown")
      for reason in [
        kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown, kAEShowRestartDialog,
        kAEShowShutdownDialog,
      ] {
        try expect(decide(reason: reason) == .exit, "Session-ending quit reason \(reason) was refused")
      }
    }

    private static func savedSettingsRegression() throws {
      var preferences = AgentPreferences.default
      preferences.claude.working.style = .pulse
      preferences.codex.completed.style = .doubleBlink
      preferences.codex.completionSeconds = 15
      preferences.concurrent = .count
      let pattern = "100:0.2, 0:0.8"
      let store = MemorySettings([
        "morseText": "HELLO", "customPattern": pattern,
        "agentPreferences": try JSONEncoder().encode(preferences),
      ])
      // Loading these values crashed the original @Published property observers.
      let model = makeModel(store)
      defer { model.shutdown() }
      try expect(model.morseText == "HELLO", "Saved Morse text was not loaded")
      try expect(model.customPattern == pattern, "Saved custom pattern was not loaded")
      try expect(model.agentPreferences == preferences, "Saved provider rules changed on load")
      try expect(model.patternError == nil, "A valid loaded pattern was rejected")
      for _ in 0..<128 {
        let morse = model.morseText
        let custom = model.customPattern
        let rules = model.agentPreferences
        model.morseText = morse
        model.customPattern = custom
        model.agentPreferences = rules
      }
      try expect(
        store.string(forKey: "morseText") == "HELLO", "Equal assignment did not persist Morse text")
      try expect(
        store.string(forKey: "customPattern") == pattern, "Equal assignment changed the pattern")
      try expect(
        store.data(forKey: "agentPreferences") != nil, "Provider preferences were not persisted")
      let persisted = try JSONDecoder().decode(
        AgentPreferences.self, from: store.data(forKey: "agentPreferences") ?? Data())
      try expect(persisted == preferences, "Equal rule assignments changed saved preferences")
    }

    private static func boundedInputs() throws {
      let store = MemorySettings()
      let model = makeModel(store)
      defer { model.shutdown() }
      let giantGrapheme = "a" + String(repeating: "\u{301}", count: 20_000)
      model.morseText = giantGrapheme
      try expect(
        model.morseText.count <= 160 && model.morseText.utf8.count <= 1024,
        "A single giant Unicode grapheme escaped the Morse byte limit")
      try expect(
        store.string(forKey: "morseText") == model.morseText, "Unbounded Morse text was persisted")

      model.customPattern = String(repeating: "😀", count: 4096)
      try expect(model.customPattern.utf8.count <= 2048, "Custom text escaped its byte limit")
      try expect(
        model.patternError != nil, "Invalid bounded custom text has no cached validation error")
      let cachedError = model.patternError
      model.dimOnLowPower = false
      model.brightness = 1
      model.mode = .custom
      model.setSurfaceVisible("checks", true)
      try expect(model.output == 0, "An invalid custom pattern produced light")
      try expect(
        model.patternError == cachedError, "Rendering changed the cached validation result")

      var preferences = model.agentPreferences
      preferences.rotationSeconds = 999
      preferences.claude.completionSeconds = -5
      preferences.codex.completionSeconds = .nan
      preferences.claude.working = SignalRule(style: .custom, pattern: giantGrapheme)
      preferences.codex.completed = SignalRule(
        style: .custom, pattern: String(repeating: "😀", count: 4096))
      model.agentPreferences = preferences
      try expect(model.agentPreferences.rotationSeconds == 10, "Rotation was not clamped")
      try expect(
        model.agentPreferences.claude.completionSeconds == 0,
        "Negative completion duration was not clamped")
      try expect(
        model.agentPreferences.codex.completionSeconds == 8,
        "Nonfinite completion duration did not fall back")
      try expect(
        model.agentPreferences.claude.working.pattern.utf8.count <= 2048,
        "Claude custom rule escaped its byte limit")
      try expect(
        model.agentPreferences.codex.completed.pattern.utf8.count <= 2048,
        "Codex custom rule escaped its byte limit")
      try expect(
        store.data(forKey: "agentPreferences") != nil, "Normalized preferences could not be encoded"
      )
      let persisted = try JSONDecoder().decode(
        AgentPreferences.self, from: store.data(forKey: "agentPreferences") ?? Data())
      try expect(persisted == model.agentPreferences, "Normalized preferences were not persisted")
      try expect(
        store.string(forKey: "customPattern") == model.customPattern,
        "Unbounded custom text was persisted")

      model.customPattern = "25:1"
      try expect(model.patternError == nil, "Correcting a pattern did not clear its cached error")
      try expect(
        abs(model.output - 0.25) < 0.001, "Corrected custom pattern was not compiled for rendering")
      model.setSurfaceVisible("checks", false)
    }

    private static func corruptSettings() throws {
      let store = MemorySettings([
        "mode": "not-a-mode", "brightness": Double.nan, "speed": Double.infinity,
        "minimum": -10.0, "focusMinutes": Double.infinity, "enabled": false, "lidGlowEnabled": false,
        "agentPreferences": Data("{broken-json".utf8), "customPattern": "not-a-pattern",
      ])
      let model = makeModel(store)
      defer { model.shutdown() }
      try expect(model.mode == .breathe, "Unknown saved mode did not keep the default")
      try expect(
        model.brightness == 0.7 && model.speed == 1.5,
        "Nonfinite saved lighting values did not fall back")
      try expect(
        model.minimum == 0 && model.focusMinutes == 25, "Saved numeric bounds were not applied")
      try expect(model.agentPreferences == .default, "Corrupt provider JSON changed default rules")
      try expect(!model.enabled, "A valid saved Off setting was discarded")
      try expect(model.patternError != nil, "Invalid saved pattern was not validated")
      try expect(
        !model.isControlling && !model.hasPendingShutdownWork,
        "Corrupt settings started hardware or helper work")
    }

    private static func focusLifecycle() throws {
      let model = makeModel()
      defer { model.shutdown() }
      model.focusMinutes = 3
      try expect(
        model.focusRemaining == 180 && !model.focusRunning,
        "Editing idle focus length did not reset the clock")
      model.startFocus()
      try expect(
        model.mode == .focus && model.focusRunning,
        "Starting focus did not select and run the focus mode")
      try expect(
        model.focusRemaining > 179 && model.focusRemaining <= 180,
        "Focus started with the wrong duration")
      model.pauseFocus()
      let paused = model.focusRemaining
      try expect(
        !model.focusRunning && paused > 0 && paused <= 180,
        "Pausing did not preserve the remaining time")
      model.startFocus()
      try expect(
        model.focusRunning && model.focusRemaining <= paused + 0.01,
        "Resuming restarted the full duration")
      model.focusMinutes = 5
      try expect(
        model.focusRunning && model.focusRemaining <= 180,
        "Editing the next session reset a running focus clock")
      model.pauseFocus()
      model.focusMinutes = 7
      try expect(
        model.focusRemaining == 420 && !model.focusRunning,
        "Changing idle length did not configure the next session")
      model.resetFocus()
      try expect(
        model.focusRemaining == 420 && !model.focusPaused && !model.focusCompleted,
        "Reset left stale pause or completion state")
      try expect(!model.hasPendingShutdownWork, "Headless focus started helper work")
    }

    private static func previewPower() throws {
      let store = MemorySettings(["controlsWanted": true])
      let model = makeModel(store)
      defer { model.shutdown() }
      model.setLogoPower(false)
      try expect(!model.enabled && !store.bool(forKey: "enabled"), "Preview Off was not persisted")
      try expect(
        !model.isControlling && !model.hardwareAvailable && !model.canReleaseHardware,
        "Preview Off acquired or probed hardware")
      try expect(!store.bool(forKey: "controlsWanted"), "Preview power claimed hardware ownership")
      model.turnOnLight()
      try expect(model.enabled && store.bool(forKey: "enabled"), "Preview On was not persisted")
      model.completeWelcome(startLighting: false)
      try expect(
        store.bool(forKey: "hasSeenWelcome") && !model.showWelcome, "Welcome choice did not persist"
      )
      try expect(
        !store.bool(forKey: "controlsWanted"),
        "Explore preview retained a previous acquisition request")
      model.activateSavedLightingIfNeeded()
      model.activateSavedLightingIfNeeded()
      model.useSystemLighting()
      try expect(
        !model.isControlling && !model.needsLightingReset && !model.hasPendingShutdownWork,
        "Preview startup or automatic-lighting action started hardware work")
    }

    private static func settingsRoundtrip() throws {
      let store = MemorySettings()
      let first = makeModel(store)
      var preferences = AgentPreferences.default
      preferences.claude.working = SignalRule(style: .custom, pattern: "15:0.2, 65:0.3")
      preferences.claude.completed = SignalRule(style: .steady)
      preferences.claude.completionSeconds = 0
      preferences.codex.working = SignalRule(style: .heartbeat)
      preferences.codex.completed = SignalRule(style: .custom, pattern: "100:0.1, 0:0.9")
      preferences.codex.completionSeconds = 15
      preferences.concurrent = .alternate
      preferences.priority = .codex
      preferences.alertsTakePriority = false
      preferences.rotationSeconds = 3.5
      first.agentPreferences = preferences
      first.mode = .agents
      first.brightness = 0.63
      first.speed = 1.8
      first.minimum = 0.11
      first.morseText = "ROUNDTRIP"
      first.customPattern = "20:0.5, 80:0.5"
      first.focusMinutes = 19
      first.dimOnLowPower = false
      first.setLogoPower(false)
      first.completeWelcome(startLighting: false)
      first.shutdown()

      let second = makeModel(store)
      defer { second.shutdown() }
      try expect(
        second.agentPreferences == preferences,
        "Independent provider or concurrency rules changed across restart")
      try expect(second.mode == .agents && !second.enabled, "Mode or power did not survive restart")
      try expect(
        second.brightness == 0.63 && second.speed == 1.8 && second.minimum == 0.11,
        "Lighting controls did not survive restart")
      try expect(
        second.morseText == "ROUNDTRIP" && second.customPattern == "20:0.5, 80:0.5",
        "Text settings did not survive restart")
      try expect(
        second.focusMinutes == 19 && second.focusRemaining == 1140 && !second.dimOnLowPower,
        "Focus or low-power settings did not survive restart")
      try expect(store.bool(forKey: "hasSeenWelcome"), "Welcome completion was lost")
      try expect(
        !second.isControlling && !second.hasPendingShutdownWork,
        "Reloading preview settings started hardware work")
    }

    private static func automationURLs() throws {
      let model = makeModel()
      defer { model.shutdown() }
      model.handleURL(URL(string: "lidglow://mode?name=heartbeat&brightness=0.42")!)
      try expect(
        model.mode == .heartbeat && model.brightness == 0.42, "Valid mode URL was not applied")
      for url in [
        "https://mode?name=steady&brightness=1",
        "lidglow://mode?name=unknown&brightness=nan",
        "lidglow://mode?brightness=inf",
        "lidglow://mode?name=steady&padding=" + String(repeating: "x", count: 5000),
        "lidglow://mode?name=steady&" + (0..<33).map { "key\($0)=x" }.joined(separator: "&"),
      ] {
        model.handleURL(URL(string: url)!)
        try expect(
          model.mode == .heartbeat && model.brightness == 0.42,
          "Invalid or oversized automation input changed the model")
      }
      model.handleURL(URL(string: "lidglow://mode?brightness=-5")!)
      try expect(model.brightness == 0, "Negative URL brightness escaped its lower bound")
      model.handleURL(URL(string: "lidglow://mode?brightness=10")!)
      try expect(model.brightness == 1, "URL brightness escaped its upper bound")
      model.handleURL(URL(string: "lidglow://off")!)
      try expect(!model.isLidGlowEnabled, "Off URL did not return to Mac automatic")
      model.handleURL(URL(string: "lidglow://on")!)
      try expect(model.isLidGlowEnabled && model.enabled, "On URL did not enable LidGlow")
      model.focusMinutes = 3
      model.handleURL(URL(string: "lidglow://focus?minutes=nan")!)
      try expect(
        model.focusMinutes == 3 && model.focusRemaining.isFinite,
        "Nonfinite focus query changed the duration")
      model.handleURL(URL(string: "lidglow://focus?minutes=999999")!)
      try expect(
        model.mode == .focus && model.focusRunning && model.focusMinutes == 180,
        "Focus URL did not start a bounded session")
      try expect(
        !model.isControlling && !model.hasPendingShutdownWork,
        "Preview automation acquired hardware or helper work")
    }

    private static func simpleDefaults() throws {
      let store = MemorySettings()
      let model = makeModel(store)
      try expect(model.mode == .breathe && model.speed == 1.5, "Breathing defaults changed")
      try expect(model.isLidGlowEnabled && !model.showWelcome, "Default On still needs setup")
      model.setLidGlowEnabled(false)
      try expect(!model.isLidGlowEnabled && !store.bool(forKey: "lidGlowEnabled"), "Off did not persist")
      model.shutdown()
      let next = makeModel(store)
      defer { next.shutdown() }
      try expect(!next.isLidGlowEnabled, "A later launch discarded an explicit Off choice")
      next.setLidGlowEnabled(true)
      try expect(next.isLidGlowEnabled && next.enabled && !next.isControlling,
                 "Preview switch did not enable the effect without hardware")
      let migrated = makeModel(MemorySettings(["mode": "breathe", "speed": 1.0, "controlsWanted": false]))
      defer { migrated.shutdown() }
      try expect(migrated.speed == 1.5 && migrated.isLidGlowEnabled, "Old defaults were not upgraded")
      let custom = makeModel(MemorySettings(["mode": "breathe", "speed": 1.8]))
      defer { custom.shutdown() }
      try expect(custom.speed == 1.8, "Migration discarded a customized speed")
    }

    private static func loginDefaults() throws {
      let store = MemorySettings()
      let login = FakeLoginItem()
      let model = AppModel(previewOnly: true, settings: store, startServices: false, loginItem: login)
      defer { model.shutdown() }
      try expect(login.changes.isEmpty, "Construction registered a login item")
      model.configureLoginItemIfNeeded()
      model.configureLoginItemIfNeeded()
      try expect(login.changes == [true] && model.startAtLogin, "Default login registration repeated")
      login.state = .off // User disables it in System Settings.
      model.configureLoginItemIfNeeded()
      try expect(!model.startAtLogin && login.changes == [true], "Launch overrode a system opt-out")
      model.setStartAtLogin(true)
      model.setStartAtLogin(false)
      try expect(!model.startAtLogin && login.state == .off, "Login Off did not unregister")
      login.approvalNeeded = true
      model.setStartAtLogin(true)
      try expect(model.startAtLogin && model.loginItemMessage != nil, "Approval requirement was hidden")
      model.openLoginItemSettings()
      try expect(login.settingsOpened, "Login settings action was not routed")
      login.state = .off
      login.rejectsChanges = true
      model.setStartAtLogin(true)
      try expect(!model.startAtLogin && model.loginItemMessage != nil, "Registration failure claimed success")
      try expect(!model.isControlling && !model.hasPendingShutdownWork, "Login tests started real services")
    }

    private static func repeatedShutdown() throws {
      let store = MemorySettings()
      let model = makeModel(store)
      model.setSurfaceVisible("checks", true)
      model.demoAgent("codex", state: .working)
      model.startFocus()
      model.installHooks("claude")
      model.removeHooks("codex")
      try expect(
        !model.installationBusy && !model.hasPendingShutdownWork,
        "Services-disabled model started a helper")
      model.shutdown()
      let writes = store.writes
      model.shutdown()
      model.shutdown()
      try expect(store.writes == writes, "Repeated shutdown wrote preferences again")
      try expect(
        !model.hasPendingShutdownWork && !model.isControlling,
        "Shutdown left hardware or helper work pending")
    }

  private static func concurrentSignals() throws {
    let model = makeModel()
    defer { model.shutdown() }
    model.brightness = 1
    model.minimum = 0.1
    model.dimOnLowPower = false
    model.setSurfaceVisible("checks", true)
    model.demoAgent("claude", state: .working)
    model.demoAgent("codex", state: .working)
    var rules = model.agentPreferences
    rules.priority = .claude
    model.agentPreferences = rules
    try expect(
      model.agentCaption.contains("Claude") && model.aggregateAgentState == .working,
      "The preferred working provider was not selected")
    rules.concurrent = .count
    model.agentPreferences = rules
    try expect(
      model.agentCaption.contains("2 tasks working") && model.agentCaption.contains("2 blinks"),
      "Concurrent task count did not reach the production preview")
    rules.concurrent = .priority
    rules.claude.completed.style = .steady
    rules.claude.completionSeconds = 30
    model.agentPreferences = rules
    model.demoAgent("claude", state: .complete)
    try expect(
      model.aggregateAgentState == .working && model.agentCaption.contains("Codex"),
      "Completion incorrectly hid another working provider")
    model.demoAgent("codex", state: .idle)
    try expect(
      model.aggregateAgentState == .complete && model.agentCaption.contains("Claude"),
      "Configured completion did not become visible after ongoing work ended")
    try expect(
      abs(model.output - 1) < 0.0001, "The configured steady completion did not reach the preview")
    model.clearDemo()
    try expect(
      model.aggregateAgentState == .idle && model.agentCaption.contains("No active"),
      "Clearing simulated signals did not restore the real idle state")
    try expect(
      !model.isControlling && !model.hasPendingShutdownWork, "Signal previews acquired hardware")
    model.setSurfaceVisible("checks", false)
  }
  }

#else
  import Darwin
  import Foundation
  @main
  private enum ReleaseChecksNotice {
    static func main() {
      print(
        "Run LidGlowAppChecks in the default debug configuration to test internal production state."
      )
      exit(64)
    }
  }
#endif
