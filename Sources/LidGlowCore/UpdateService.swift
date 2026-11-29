import CryptoKit
import Foundation

// MARK: - Verification

public enum UpdateVerifier {
  /// The embedded 32-byte raw Ed25519 public key (base64). Nil when missing or malformed, which
  /// disables updates entirely.
  public static func loadPublicKey(base64: String?) -> Curve25519.Signing.PublicKey? {
    guard let base64, let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)),
      raw.count == 32
    else { return nil }
    return try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
  }

  /// Length, SHA-256 and Ed25519 signature of the downloaded bytes, in that order.
  public static func verify(
    file: URL, manifest: UpdateManifest, publicKey: Curve25519.Signing.PublicKey
  ) throws {
    guard manifest.length > 0, manifest.length <= UpdateManifest.maximumPayloadBytes else {
      throw UpdateError.badLength
    }
    let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
    guard let size = (attributes?[.size] as? NSNumber)?.intValue, size == manifest.length,
      let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count == manifest.length
    else { throw UpdateError.sizeMismatch }
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    guard digest == manifest.sha256.lowercased() else { throw UpdateError.checksumMismatch }
    guard let signature = Data(base64Encoded: manifest.signature),
      publicKey.isValidSignature(signature, for: data)
    else { throw UpdateError.badSignature }
  }
}

// MARK: - Disk image and bundle inspection

public protocol DiskImageMounting: Sendable {
  /// Attaches read-only without a Finder mount and returns the mount point.
  func attach(_ image: URL, mountParent: URL) throws -> URL
  func detach(_ mountPoint: URL)
}

public protocol CodeSignatureVerifying: Sendable {
  func verify(_ app: URL) throws
}

public struct HdiutilDiskImages: DiskImageMounting {
  public init() {}

  public func attach(_ image: URL, mountParent: URL) throws -> URL {
    let result = ProcessRunner.run(
      executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
      arguments: [
        "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountrandom", mountParent.path,
        "-plist", image.path,
      ], timeout: 120, maxOutputBytes: 1 << 20)
    guard result.status == 0, !result.timedOut, result.error == nil,
      let plist = try? PropertyListSerialization.propertyList(from: result.output, format: nil)
        as? [String: Any],
      let entities = plist["system-entities"] as? [[String: Any]]
    else { throw UpdateError.diskImage("hdiutil could not attach it") }
    guard let mount = entities.compactMap({ $0["mount-point"] as? String }).first else {
      throw UpdateError.diskImage("no volume was mounted")
    }
    return URL(fileURLWithPath: mount, isDirectory: true)
  }

  public func detach(_ mountPoint: URL) {
    for arguments in [["detach", mountPoint.path, "-quiet"], ["detach", mountPoint.path, "-force", "-quiet"]] {
      let result = ProcessRunner.run(
        executable: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: arguments,
        timeout: 60, maxOutputBytes: 4096)
      if result.status == 0 { return }
    }
  }
}

public struct CodesignVerifier: CodeSignatureVerifying {
  public init() {}

  public func verify(_ app: URL) throws {
    let result = ProcessRunner.run(
      executable: URL(fileURLWithPath: "/usr/bin/codesign"),
      arguments: ["--verify", "--deep", "--strict", app.path], timeout: 60, maxOutputBytes: 8192)
    guard result.status == 0, !result.timedOut else {
      throw UpdateError.codeSignature(app.lastPathComponent)
    }
  }
}

/// Opens a verified DMG, checks the app inside, and copies it next to the running bundle.
public struct UpdateStager: Sendable {
  public static let bundleIdentifier = "local.lidglow.mac"
  public static let stagePrefix = ".LidGlow-update-"

  let mounter: DiskImageMounting
  let signatures: CodeSignatureVerifying

  public init(
    mounter: DiskImageMounting = HdiutilDiskImages(),
    signatures: CodeSignatureVerifying = CodesignVerifier()
  ) {
    self.mounter = mounter
    self.signatures = signatures
  }

  /// Returns the staged bundle, a sibling `.LidGlow-update-<uuid>.app` in `stagingParent`.
  public func stage(
    image: URL, manifest: UpdateManifest, workDirectory: URL, stagingParent: URL
  ) throws -> URL {
    let fm = FileManager.default
    let mountParent = workDirectory.appendingPathComponent("mount-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(
      at: mountParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: mountParent) }

    let mountPoint = try mounter.attach(image, mountParent: mountParent)
    defer { mounter.detach(mountPoint) }

    let app = try Self.locateApp(in: mountPoint)
    try Self.inspect(app, expectedBuild: manifest.build)
    try signatures.verify(app)

    let staged = stagingParent.appendingPathComponent(
      "\(Self.stagePrefix)\(UUID().uuidString).app", isDirectory: true)
    let copy = ProcessRunner.run(
      executable: URL(fileURLWithPath: "/usr/bin/ditto"), arguments: [app.path, staged.path],
      timeout: 120, maxOutputBytes: 8192)
    guard copy.status == 0, !copy.timedOut else {
      try? fm.removeItem(at: staged)
      throw UpdateError.stagingFailed("the app could not be copied")
    }
    do {
      try Self.inspect(staged, expectedBuild: manifest.build)
      try signatures.verify(staged)
    } catch {
      try? fm.removeItem(at: staged)
      throw error
    }
    return staged
  }

  /// Exactly one top-level `.app`, named LidGlow.app, and a real directory (not a link).
  static func locateApp(in volume: URL) throws -> URL {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: volume.path)) ?? []
    let apps = entries.filter { $0.lowercased().hasSuffix(".app") }
    guard apps.count == 1, apps[0] == "LidGlow.app" else {
      throw UpdateError.wrongApp("expected exactly one LidGlow.app")
    }
    let url = volume.appendingPathComponent("LidGlow.app", isDirectory: true)
    let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
    guard values?.isSymbolicLink != true, values?.isDirectory == true else {
      throw UpdateError.wrongApp("LidGlow.app is not a folder")
    }
    return url
  }

  static func inspect(_ app: URL, expectedBuild: Int) throws {
    let plistURL = app.appendingPathComponent("Contents/Info.plist")
    guard let data = try? Data(contentsOf: plistURL),
      let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else { throw UpdateError.wrongApp("no Info.plist") }
    guard info["CFBundleIdentifier"] as? String == bundleIdentifier else {
      throw UpdateError.wrongApp("wrong bundle identifier")
    }
    guard info["CFBundleVersion"] as? String == String(expectedBuild) else {
      throw UpdateError.wrongApp("wrong build number")
    }
    guard FileManager.default.isExecutableFile(
      atPath: app.appendingPathComponent("Contents/MacOS/LidGlow").path)
    else { throw UpdateError.wrongApp("no executable") }
  }
}

// MARK: - Service

public struct UpdateConfiguration: Sendable {
  public var feedURL: URL
  public var publicKey: Curve25519.Signing.PublicKey
  public var currentVersion: String
  public var currentBuild: Int
  public var system: OperatingSystemVersion
  public var dataDirectory: URL
  public var bundleURL: URL
  public var allowLoopbackHTTP: Bool

  public init(
    feedURL: URL, publicKey: Curve25519.Signing.PublicKey, currentVersion: String,
    currentBuild: Int, system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
    dataDirectory: URL, bundleURL: URL, allowLoopbackHTTP: Bool = false
  ) {
    self.feedURL = feedURL
    self.publicKey = publicKey
    self.currentVersion = currentVersion
    self.currentBuild = currentBuild
    self.system = system
    self.dataDirectory = dataDirectory
    self.bundleURL = bundleURL
    self.allowLoopbackHTTP = allowLoopbackHTTP
  }

  public var updatesDirectory: URL {
    dataDirectory.appendingPathComponent("updates", isDirectory: true)
  }
}

public enum UpdatePhase: Equatable, Sendable {
  case downloading(Double)
  case verifying
  case preparing
}

public struct StagedUpdate: Equatable, Sendable {
  public var manifest: UpdateManifest
  public var stagedBundle: URL
}

public struct UpdateService: Sendable {
  public let configuration: UpdateConfiguration
  let transport: UpdateTransport
  let stager: UpdateStager

  public init(
    configuration: UpdateConfiguration, transport: UpdateTransport,
    stager: UpdateStager = UpdateStager()
  ) {
    self.configuration = configuration
    self.transport = transport
    self.stager = stager
  }

  public func check(skippedBuild: Int?, honorSkip: Bool) async throws -> UpdateCheckOutcome {
    let data = try await transport.fetchManifest(from: configuration.feedURL)
    let manifest = try UpdateManifest.parse(data, allowLoopbackHTTP: configuration.allowLoopbackHTTP)
    return UpdateCheckOutcome.decide(
      manifest, runningBuild: configuration.currentBuild, system: configuration.system,
      skippedBuild: skippedBuild, honorSkip: honorSkip)
  }

  /// Nil when the running bundle can be replaced in place; otherwise the reason it cannot.
  public func installBlocker() -> String? {
    let bundle = configuration.bundleURL
    guard bundle.pathExtension == "app" else {
      return "LidGlow is not running from an app bundle."
    }
    let parent = bundle.deletingLastPathComponent().path
    guard FileManager.default.isWritableFile(atPath: parent) else {
      return "LidGlow can't replace itself in \(parent)."
    }
    return nil
  }

  /// Downloads, verifies and stages an update. Every temporary file is removed on failure.
  public func prepare(
    _ manifest: UpdateManifest, phase: @escaping @Sendable (UpdatePhase) -> Void
  ) async throws -> StagedUpdate {
    guard case .available = UpdateCheckOutcome.decide(
      manifest, runningBuild: configuration.currentBuild, system: configuration.system,
      skippedBuild: nil, honorSkip: false)
    else { throw UpdateError.cannotInstallHere("This update does not apply to this Mac.") }
    guard UpdateManifest.isSecure(manifest.url, allowLoopbackHTTP: configuration.allowLoopbackHTTP)
    else { throw UpdateError.insecureURL }
    if let blocker = installBlocker() { throw UpdateError.cannotInstallHere(blocker) }

    let fm = FileManager.default
    let work = configuration.updatesDirectory
    try fm.createDirectory(
      at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let image = work.appendingPathComponent("download-\(UUID().uuidString).dmg")
    defer { try? fm.removeItem(at: image) }

    phase(.downloading(0))
    try await transport.download(
      from: manifest.url, to: image, limit: manifest.length,
      progress: { phase(.downloading($0)) })
    try Task.checkCancellation()

    phase(.verifying)
    let publicKey = configuration.publicKey
    try await Task.detached { try UpdateVerifier.verify(file: image, manifest: manifest, publicKey: publicKey) }
      .value

    phase(.preparing)
    let stager = self.stager
    let parent = configuration.bundleURL.deletingLastPathComponent()
    let staged = try await Task.detached {
      try stager.stage(image: image, manifest: manifest, workDirectory: work, stagingParent: parent)
    }.value
    return StagedUpdate(manifest: manifest, stagedBundle: staged)
  }
}

extension UpdateManifest {
  public static func isSecure(_ url: URL, allowLoopbackHTTP: Bool) -> Bool {
    if url.scheme?.lowercased() == "https" { return true }
    return allowLoopbackHTTP && url.scheme?.lowercased() == "http"
      && ["localhost", "127.0.0.1", "::1"].contains(url.host?.lowercased() ?? "")
  }
}

// MARK: - Installer hand-off and cleanup

public enum UpdateInstaller {
  /// Copies the installer script out of the running bundle (which is about to be moved) and runs
  /// it detached. It waits for `pid` to exit, so the caller then quits normally.
  public static func launch(
    script: URL, pid: Int32, current: URL, staged: URL, updatesDirectory: URL,
    extraEnvironment: [String: String] = [:]
  ) throws {
    let fm = FileManager.default
    try fm.createDirectory(
      at: updatesDirectory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let copy = updatesDirectory.appendingPathComponent("install-\(UUID().uuidString).sh")
    do { try fm.copyItem(at: script, to: copy) } catch {
      throw UpdateError.stagingFailed("the installer is missing")
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [copy.path, String(pid), current.path, staged.path, updatesDirectory.path]
    process.environment = ProcessInfo.processInfo.environment.merging(extraEnvironment) { $1 }
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch {
      try? fm.removeItem(at: copy)
      throw UpdateError.stagingFailed("the installer could not start")
    }
  }
}

public enum UpdateCleanup {
  /// Removes what an earlier update left behind: the previous bundle, stale staged bundles next to
  /// the running app, finished installer scripts, temporary downloads and mount folders.
  @discardableResult
  public static func run(dataDirectory: URL, bundleURL: URL) -> Int {
    let fm = FileManager.default
    var removed = 0
    let updates = dataDirectory.appendingPathComponent("updates", isDirectory: true)
    for name in (try? fm.contentsOfDirectory(atPath: updates.path)) ?? []
    where name == "previous.app" || name.hasPrefix("download-") || name.hasPrefix("install-")
      || name.hasPrefix("mount-")
    {
      if (try? fm.removeItem(at: updates.appendingPathComponent(name))) != nil { removed += 1 }
    }
    let parent = bundleURL.deletingLastPathComponent()
    for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? []
    where name.hasPrefix(UpdateStager.stagePrefix) && name.hasSuffix(".app") {
      let url = parent.appendingPathComponent(name)
      guard url != bundleURL else { continue }
      if (try? fm.removeItem(at: url)) != nil { removed += 1 }
    }
    return removed
  }
}
