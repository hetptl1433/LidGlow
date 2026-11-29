import CryptoKit
import Darwin
import Foundation
import LidGlowCore

// MARK: - Fixtures shared by the update checks

private final class ResultBox<T>: @unchecked Sendable {
  var value: Result<T, Error>?
}

/// Runs async work to completion from a synchronous check.
private func blocking<T>(_ operation: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
  let box = ResultBox<T>()
  let done = DispatchSemaphore(value: 0)
  Task.detached {
    do { box.value = .success(try await operation()) } catch { box.value = .failure(error) }
    done.signal()
  }
  done.wait()
  return box.value!
}

private final class FakeTransport: UpdateTransport, @unchecked Sendable {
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
    guard payload.count <= limit else { throw UpdateError.sizeMismatch }
    progress(0.5)
    try payload.write(to: destination)
    progress(1)
  }
}

/// Stands in for hdiutil: "mounts" a prepared folder.
private final class FakeMounter: DiskImageMounting, @unchecked Sendable {
  var volume: URL
  var attached = 0
  var detached = 0
  init(volume: URL) { self.volume = volume }
  func attach(_ image: URL, mountParent: URL) throws -> URL {
    attached += 1
    return volume
  }
  func detach(_ mountPoint: URL) { detached += 1 }
}

private struct FakeSignatures: CodeSignatureVerifying {
  var passes = true
  func verify(_ app: URL) throws {
    if !passes { throw UpdateError.codeSignature("fake") }
  }
}

private enum Fixtures {
  static func temporaryDirectory(_ name: String) -> URL {
    let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent("lidglow-check-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
  }

  static var repositoryRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
  }
  static var installerScript: URL {
    repositoryRoot.appendingPathComponent("Resources/lidglow-install-update.sh")
  }

  static let system = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)

  static func baseManifest() -> [String: Any] {
    [
      "version": "0.2.0", "build": 6, "minimumSystemVersion": "15.0",
      "url": "https://example.com/downloads/LidGlow-0.2.0-macOS-arm64.dmg", "length": 1_234_567,
      "sha256": String(repeating: "ab", count: 32),
      "signature": Data(repeating: 1, count: 64).base64EncodedString(),
      "notes": ["Faster wake", "Updates"], "published": "2026-11-28",
    ]
  }

  static func json(_ object: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
  }

  static func manifest(
    for payload: Data, key: Curve25519.Signing.PrivateKey, version: String = "0.2.0", build: Int = 7,
    minimumSystem: String = "15.0"
  ) -> UpdateManifest {
    let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    return UpdateManifest(
      version: version, build: build, minimumSystemVersion: minimumSystem,
      url: URL(string: "https://example.com/LidGlow.dmg")!, length: payload.count, sha256: digest,
      signature: try! key.signature(for: payload).base64EncodedString(), notes: ["Notes"])
  }

  /// A minimal app whose executable is a shell script; fine for ad-hoc signing and for staging.
  @discardableResult
  static func writeApp(
    in directory: URL, name: String = "LidGlow.app", identifier: String = "local.lidglow.mac",
    build: String = "7", executable: Bool = true, marker: String = "app"
  ) -> URL {
    let app = directory.appendingPathComponent(name, isDirectory: true)
    let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
    try! FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    let info: [String: Any] = [
      "CFBundleExecutable": "LidGlow", "CFBundleIdentifier": identifier,
      "CFBundleVersion": build, "CFBundleShortVersionString": "0.2.0", "CFBundlePackageType": "APPL",
    ]
    try! (PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0))
      .write(to: app.appendingPathComponent("Contents/Info.plist"))
    let script = macOS.appendingPathComponent("LidGlow")
    try! Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
    if executable { chmod(script.path, 0o755) }
    let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
    try! FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try! Data(marker.utf8).write(to: resources.appendingPathComponent("marker.txt"))
    return app
  }

  static func marker(of app: URL) -> String? {
    (try? String(contentsOf: app.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8))
  }

  static func configuration(
    key: Curve25519.Signing.PublicKey, build: Int = 6, bundle: URL, data: URL
  ) -> UpdateConfiguration {
    UpdateConfiguration(
      feedURL: URL(string: "https://example.com/updates/lidglow.json")!, publicKey: key,
      currentVersion: "0.2.0", currentBuild: build, system: system, dataDirectory: data,
      bundleURL: bundle)
  }

  static func names(in directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
  }
}

// MARK: - Checks

final class UpdateChecks {
  static func runAll() {
    let suite = UpdateChecks()
    Check.run("Update manifest accepts a complete HTTPS manifest", suite.manifestValid)
    Check.run("Update manifest rejects HTML, junk and missing fields cleanly", suite.manifestRejectsBadInput)
    Check.run("Update manifest rejects http URLs and absurd lengths", suite.manifestRejectsUnsafeValues)
    Check.run("Update versions compare numerically; builds, skips and minimum OS decide", suite.decisions)
    Check.run("Update verification rejects length, checksum, signature and wrong-key mismatches", suite.verification)
    Check.run("Update check reports fetch failures and HTML pages without crashing", suite.checkFailures)
    Check.run("Update preparation stages a verified app and cleans up", suite.preparationHappyPath)
    Check.run("Update preparation rejects wrong apps and bad code signatures", suite.stagingRejections)
    Check.run("Update preparation verifies a real disk image end to end", suite.realDiskImage)
    Check.run("Update installer swaps the app and keeps the previous one", suite.installerSwap)
    Check.run("Update installer rolls back on failure and on timeout", suite.installerRollback)
    Check.run("Update installer launches detached and cleanup removes leftovers", suite.launchAndCleanup)
    Check.run("Update network sessions carry no cookies, cache or extra identity", suite.sessionConfiguration)
    Check.run("Feedback links carry only version, macOS and model", suite.feedbackLinks)
  }

  // MARK: Manifest

  func manifestValid() throws {
    let manifest = try UpdateManifest.parse(Fixtures.json(Fixtures.baseManifest()))
    Check.equal(manifest.version, "0.2.0")
    Check.equal(manifest.build, 6)
    Check.equal(manifest.length, 1_234_567)
    Check.equal(manifest.notes, ["Faster wake", "Updates"])
    Check.equal(manifest.minimumSystemVersion, "15.0")
    Check.equal(manifest.published, "2026-11-28")
    // Optional fields may be absent.
    var minimal = Fixtures.baseManifest()
    minimal.removeValue(forKey: "notes")
    minimal.removeValue(forKey: "published")
    minimal.removeValue(forKey: "minimumSystemVersion")
    let parsed = try UpdateManifest.parse(Fixtures.json(minimal))
    Check.equal(parsed.notes, [])
    Check.equal(parsed.minimumSystemVersion, "15.0")
  }

  func manifestRejectsBadInput() throws {
    let html = Data("<!doctype html><html><body><div id=root></div></body></html>".utf8)
    Check.throwsError(try UpdateManifest.parse(html), "HTML served for a missing file")
    Check.throwsError(try UpdateManifest.parse(Data()), "empty body")
    Check.throwsError(try UpdateManifest.parse(Data("[1,2,3]".utf8)), "wrong JSON shape")
    Check.throwsError(try UpdateManifest.parse(Data("{\"version\":".utf8)), "truncated JSON")
    Check.throwsError(try UpdateManifest.parse(Data(count: UpdateManifest.maximumManifestBytes + 1)))
    for key in ["version", "build", "url", "length", "sha256", "signature"] {
      var broken = Fixtures.baseManifest()
      broken.removeValue(forKey: key)
      Check.throwsError(try UpdateManifest.parse(Fixtures.json(broken)), "missing \(key)")
    }
    let mutations: [(String, Any)] = [
      ("version", "latest"), ("version", "1..2"), ("build", 0), ("build", -3), ("build", "6"),
      ("build", true), ("build", 6.5), ("sha256", "xyz"), ("sha256", String(repeating: "g", count: 64)),
      ("signature", "not base64!"), ("signature", Data(count: 10).base64EncodedString()),
      ("minimumSystemVersion", "soon"), ("url", "https:///nohost"), ("url", 5),
    ]
    for (key, value) in mutations {
      var broken = Fixtures.baseManifest()
      broken[key] = value
      Check.throwsError(try UpdateManifest.parse(Fixtures.json(broken)), "bad \(key)=\(value)")
    }
  }

  func manifestRejectsUnsafeValues() throws {
    for url in [
      "http://example.com/a.dmg", "ftp://example.com/a.dmg", "file:///tmp/a.dmg",
      "https://user:pw@example.com/a.dmg",
    ] {
      var manifest = Fixtures.baseManifest()
      manifest["url"] = url
      Check.throwsError(try UpdateManifest.parse(Fixtures.json(manifest)), url)
    }
    // Plain http to localhost is only for an explicit local-testing feed override.
    var local = Fixtures.baseManifest()
    local["url"] = "http://127.0.0.1:8080/a.dmg"
    Check.throwsError(try UpdateManifest.parse(Fixtures.json(local)))
    Check.isTrue((try? UpdateManifest.parse(Fixtures.json(local), allowLoopbackHTTP: true)) != nil)
    local["url"] = "http://example.com/a.dmg"
    Check.throwsError(try UpdateManifest.parse(Fixtures.json(local), allowLoopbackHTTP: true))
    for length in [0, -1, UpdateManifest.maximumPayloadBytes + 1, 1_099_511_627_776, 12.5] as [Any] {
      var manifest = Fixtures.baseManifest()
      manifest["length"] = length
      Check.throwsError(try UpdateManifest.parse(Fixtures.json(manifest)), "length \(length)")
    }
    var largest = Fixtures.baseManifest()
    largest["length"] = UpdateManifest.maximumPayloadBytes
    Check.isTrue((try? UpdateManifest.parse(Fixtures.json(largest))) != nil)
  }

  // MARK: Decisions

  func decisions() throws {
    Check.equal(UpdateVersion.compare("0.10.0", "0.9.0"), .orderedDescending)
    Check.equal(UpdateVersion.compare("0.2", "0.2.0"), .orderedSame)
    Check.equal(UpdateVersion.compare("1.0.0", "0.99.99"), .orderedDescending)
    Check.equal(UpdateVersion.compare("0.1.2", "0.2.0"), .orderedAscending)
    Check.isTrue(UpdateVersion.components("1.2.3.4.5") == nil)
    Check.isTrue(UpdateVersion.components("1.-2") == nil)
    let manifest = try UpdateManifest.parse(Fixtures.json(Fixtures.baseManifest()))
    func decide(build: Int, skipped: Int? = nil, honorSkip: Bool = true, minimum: String = "15.0")
      -> UpdateCheckOutcome
    {
      var value = manifest
      value.minimumSystemVersion = minimum
      return UpdateCheckOutcome.decide(
        value, runningBuild: build, system: Fixtures.system, skippedBuild: skipped,
        honorSkip: honorSkip)
    }
    var current = manifest
    current.minimumSystemVersion = "15.0"
    Check.equal(decide(build: 5), .available(current))
    Check.equal(decide(build: 6), .upToDate, "same build")
    Check.equal(decide(build: 9), .upToDate, "older manifest")
    Check.equal(decide(build: 5, skipped: 6), .skipped(current), "skipped build")
    Check.equal(decide(build: 5, skipped: 6, honorSkip: false), .available(current), "manual ignores skip")
    Check.equal(decide(build: 5, skipped: 4), .available(current), "an older skip does not hide a newer build")
    current.minimumSystemVersion = "15.5"
    Check.equal(decide(build: 5, minimum: "15.5"), .needsNewerSystem(current))
    current.minimumSystemVersion = "15.4"
    Check.equal(decide(build: 5, minimum: "15.4"), .available(current), "equal OS version is enough")
    Check.isTrue(UpdateVersion.satisfies(minimum: "15", system: Fixtures.system))
    Check.isTrue(!UpdateVersion.satisfies(minimum: "26.0", system: Fixtures.system))
    Check.isTrue(!UpdateVersion.satisfies(minimum: "garbage", system: Fixtures.system))
    Check.equal(UpdateSchedule.launchDelay, 30)
    Check.equal(UpdateSchedule.interval, 86_400)
  }

  // MARK: Verification

  func verification() throws {
    let directory = Fixtures.temporaryDirectory("verify")
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = Curve25519.Signing.PrivateKey()
    let payload = Data((0..<4096).map { UInt8($0 % 251) })
    let file = directory.appendingPathComponent("payload.dmg")
    try payload.write(to: file)
    let manifest = Fixtures.manifest(for: payload, key: key)
    try UpdateVerifier.verify(file: file, manifest: manifest, publicKey: key.publicKey)

    var short = manifest
    short.length += 1
    Check.throwsError(try UpdateVerifier.verify(file: file, manifest: short, publicKey: key.publicKey), "length")
    var huge = manifest
    huge.length = UpdateManifest.maximumPayloadBytes + 1
    Check.throwsError(try UpdateVerifier.verify(file: file, manifest: huge, publicKey: key.publicKey), "cap")
    var badDigest = manifest
    badDigest.sha256 = String(repeating: "0", count: 64)
    do {
      try UpdateVerifier.verify(file: file, manifest: badDigest, publicKey: key.publicKey)
      Check.isTrue(false, "wrong digest accepted")
    } catch { Check.equal(error as? UpdateError, .checksumMismatch) }
    // Valid digest, signature made by a different key.
    let other = Curve25519.Signing.PrivateKey()
    let forged = Fixtures.manifest(for: payload, key: other)
    do {
      try UpdateVerifier.verify(file: file, manifest: forged, publicKey: key.publicKey)
      Check.isTrue(false, "wrong key accepted")
    } catch { Check.equal(error as? UpdateError, .badSignature) }
    // Signature over different bytes.
    var swapped = manifest
    swapped.signature = try other.signature(for: payload).base64EncodedString()
    Check.throwsError(try UpdateVerifier.verify(file: file, manifest: swapped, publicKey: key.publicKey))
    // Tampered bytes with the original (now stale) digest.
    var tampered = payload
    tampered[10] ^= 0xFF
    try tampered.write(to: file)
    do {
      try UpdateVerifier.verify(file: file, manifest: manifest, publicKey: key.publicKey)
      Check.isTrue(false, "tampered bytes accepted")
    } catch { Check.equal(error as? UpdateError, .checksumMismatch) }
    // Tampered bytes with a recomputed digest still fail the signature.
    var recomputed = manifest
    recomputed.sha256 = SHA256.hash(data: tampered).map { String(format: "%02x", $0) }.joined()
    do {
      try UpdateVerifier.verify(file: file, manifest: recomputed, publicKey: key.publicKey)
      Check.isTrue(false, "unsigned bytes accepted")
    } catch { Check.equal(error as? UpdateError, .badSignature) }

    Check.isTrue(UpdateVerifier.loadPublicKey(base64: nil) == nil)
    Check.isTrue(UpdateVerifier.loadPublicKey(base64: "") == nil)
    Check.isTrue(UpdateVerifier.loadPublicKey(base64: "AAAA") == nil)
    Check.isTrue(UpdateVerifier.loadPublicKey(base64: "%%%") == nil)
    Check.isTrue(
      UpdateVerifier.loadPublicKey(base64: key.publicKey.rawRepresentation.base64EncodedString()) != nil)
  }

  func checkFailures() throws {
    let key = Curve25519.Signing.PrivateKey()
    let directory = Fixtures.temporaryDirectory("check")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transport = FakeTransport()
    let service = UpdateService(
      configuration: Fixtures.configuration(key: key.publicKey, bundle: directory.appendingPathComponent("LidGlow.app"), data: directory),
      transport: transport)
    transport.manifest = .success(Data("<!doctype html><title>Folio</title>".utf8))
    switch blocking({ try await service.check(skippedBuild: nil, honorSkip: true) }) {
    case .success: Check.isTrue(false, "HTML page accepted")
    case .failure(let error): Check.equal(error as? UpdateError, .notAFeed)
    }
    transport.manifest = .failure(UpdateError.networkFailed("this Mac appears to be offline."))
    switch blocking({ try await service.check(skippedBuild: nil, honorSkip: true) }) {
    case .success: Check.isTrue(false, "offline accepted")
    case .failure(let error):
      Check.equal(error.localizedDescription, "this Mac appears to be offline.")
    }
    transport.manifest = .success(Fixtures.json(Fixtures.baseManifest()))
    switch blocking({ try await service.check(skippedBuild: nil, honorSkip: true) }) {
    case .success(let outcome):
      Check.equal(outcome, .upToDate, "build 6 equals the running build 6")
    case .failure(let error): Check.isTrue(false, "\(error)")
    }
    var newer = Fixtures.baseManifest()
    newer["build"] = 9
    transport.manifest = .success(Fixtures.json(newer))
    switch blocking({ try await service.check(skippedBuild: 9, honorSkip: true) }) {
    case .success(let outcome):
      if case .skipped = outcome {} else { Check.isTrue(false, "expected skipped, got \(outcome)") }
    case .failure(let error): Check.isTrue(false, "\(error)")
    }
  }

  // MARK: Staging

  private struct Rig {
    let root: URL
    let applications: URL
    let data: URL
    let volume: URL
    let bundle: URL
    let key: Curve25519.Signing.PrivateKey
    let transport = FakeTransport()
    let mounter: FakeMounter

    init(volumeBuild: String = "7", identifier: String = "local.lidglow.mac", extraApp: Bool = false) {
      root = Fixtures.temporaryDirectory("stage")
      applications = root.appendingPathComponent("Applications", isDirectory: true)
      data = root.appendingPathComponent("data", isDirectory: true)
      volume = root.appendingPathComponent("volume", isDirectory: true)
      for directory in [applications, data, volume] {
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      bundle = Fixtures.writeApp(in: applications, build: "6", marker: "old")
      Fixtures.writeApp(in: volume, identifier: identifier, build: volumeBuild, marker: "new")
      if extraApp { Fixtures.writeApp(in: volume, name: "Other.app", marker: "other") }
      try! FileManager.default.createSymbolicLink(
        atPath: volume.appendingPathComponent("Applications").path, withDestinationPath: "/Applications")
      key = Curve25519.Signing.PrivateKey()
      mounter = FakeMounter(volume: volume)
    }

    func service(signaturesPass: Bool = true) -> UpdateService {
      UpdateService(
        configuration: Fixtures.configuration(key: key.publicKey, bundle: bundle, data: data),
        transport: transport,
        stager: UpdateStager(mounter: mounter, signatures: FakeSignatures(passes: signaturesPass)))
    }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }
  }

  func preparationHappyPath() throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.transport.payload = Data("fake disk image bytes".utf8)
    let manifest = Fixtures.manifest(for: rig.transport.payload, key: rig.key)
    let service = rig.service()
    let phases = PhaseLog()
    let result = blocking { try await service.prepare(manifest) { phases.add($0) } }
    guard case .success(let staged) = result else {
      Check.isTrue(false, "prepare failed: \(result)")
      return
    }
    Check.equal(staged.stagedBundle.deletingLastPathComponent().path, rig.applications.path, "sibling of the running bundle")
    Check.isTrue(staged.stagedBundle.lastPathComponent.hasPrefix(".LidGlow-update-"))
    Check.isTrue(staged.stagedBundle.pathExtension == "app")
    Check.equal(Fixtures.marker(of: staged.stagedBundle), "new")
    Check.equal(Fixtures.marker(of: rig.bundle), "old", "the running app is untouched")
    Check.equal(rig.mounter.attached, 1)
    Check.equal(rig.mounter.detached, 1, "always detached")
    Check.isTrue(Fixtures.names(in: rig.data.appendingPathComponent("updates")).isEmpty, "temporary download and mount folders removed")
    let seen = phases.values
    Check.isTrue(seen.contains(.verifying) && seen.contains(.preparing))
    Check.isTrue(seen.contains(.downloading(0.5)))

    // An update that is not newer than the running build is never downloaded.
    var staleValue = manifest
    staleValue.build = 6
    let stale = staleValue
    let before = rig.transport.downloads
    let refused = blocking { try await service.prepare(stale) { _ in } }
    if case .success = refused { Check.isTrue(false, "same build prepared") }
    Check.equal(rig.transport.downloads, before)

    // A folder that cannot be written offers the download page instead of failing obscurely.
    chmod(rig.applications.path, 0o555)
    defer { chmod(rig.applications.path, 0o755) }
    Check.isTrue(service.installBlocker() != nil)
    let blocked = blocking { try await service.prepare(manifest) { _ in } }
    if case .failure(let error) = blocked {
      if case .cannotInstallHere = error as? UpdateError {} else { Check.isTrue(false, "\(error)") }
    } else { Check.isTrue(false, "prepared into a read-only folder") }
    chmod(rig.applications.path, 0o755)
    Check.isTrue(service.installBlocker() == nil)
  }

  private final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UpdatePhase] = []
    func add(_ phase: UpdatePhase) { lock.lock(); storage.append(phase); lock.unlock() }
    var values: [UpdatePhase] { lock.lock(); defer { lock.unlock() }; return storage }
  }

  func stagingRejections() throws {
    func attempt(_ rig: Rig, signaturesPass: Bool = true, tamperLength: Bool = false) -> Result<StagedUpdate, Error> {
      rig.transport.payload = Data("bytes".utf8)
      var draft = Fixtures.manifest(for: rig.transport.payload, key: rig.key)
      if tamperLength { draft.length += 1 }
      let manifest = draft
      let service = rig.service(signaturesPass: signaturesPass)
      return blocking { try await service.prepare(manifest) { _ in } }
    }
    func assertRejected(_ name: String, _ rig: Rig, signaturesPass: Bool = true) {
      defer { rig.cleanUp() }
      if case .success = attempt(rig, signaturesPass: signaturesPass) {
        Check.isTrue(false, "\(name) was accepted")
      }
      Check.equal(rig.mounter.detached, rig.mounter.attached, "\(name): detached")
      Check.equal(Fixtures.names(in: rig.applications), ["LidGlow.app"], "\(name): nothing left beside the app")
      Check.isTrue(Fixtures.names(in: rig.data.appendingPathComponent("updates")).isEmpty, "\(name): temp files removed")
    }
    assertRejected("wrong identifier", Rig(identifier: "com.example.other"))
    assertRejected("wrong build", Rig(volumeBuild: "99"))
    assertRejected("second app", Rig(extraApp: true))
    assertRejected("bad code signature", Rig(), signaturesPass: false)
    let sized = Rig()
    defer { sized.cleanUp() }
    if case .success = attempt(sized, tamperLength: true) { Check.isTrue(false, "wrong length accepted") }
    Check.equal(sized.mounter.attached, 0, "a size mismatch never opens the image")
  }

  func realDiskImage() throws {
    let root = Fixtures.temporaryDirectory("dmg")
    defer { try? FileManager.default.removeItem(at: root) }
    let applications = root.appendingPathComponent("Applications", isDirectory: true)
    let data = root.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    let bundle = Fixtures.writeApp(in: applications, build: "6", marker: "old")
    let key = Curve25519.Signing.PrivateKey()

    func makeImage(build: String) throws -> URL {
      let source = root.appendingPathComponent("source-\(build)", isDirectory: true)
      try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
      let app = Fixtures.writeApp(in: source, build: build, marker: "new-\(build)")
      let sign = ProcessRunner.run(
        executable: URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--force", "--sign", "-", app.path])
      Check.equal(sign.status, 0, "ad-hoc signing the fake app")
      try FileManager.default.createSymbolicLink(
        atPath: source.appendingPathComponent("Applications").path, withDestinationPath: "/Applications")
      let image = root.appendingPathComponent("LidGlow-\(build).dmg")
      let create = ProcessRunner.run(
        executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
        arguments: ["create", "-volname", "LidGlow", "-srcfolder", source.path, "-format", "UDZO", "-ov", image.path],
        timeout: 120)
      Check.equal(create.status, 0, "hdiutil create: \(String(decoding: create.output, as: UTF8.self))")
      return image
    }

    let image = try makeImage(build: "7")
    let bytes = try Data(contentsOf: image)
    let transport = FakeTransport()
    transport.payload = bytes
    let service = UpdateService(
      configuration: Fixtures.configuration(key: key.publicKey, bundle: bundle, data: data),
      transport: transport)
    let manifest = Fixtures.manifest(for: bytes, key: key, build: 7)
    switch blocking({ try await service.prepare(manifest) { _ in } }) {
    case .success(let staged):
      Check.equal(Fixtures.marker(of: staged.stagedBundle), "new-7")
      let verify = ProcessRunner.run(
        executable: URL(fileURLWithPath: "/usr/bin/codesign"),
        arguments: ["--verify", "--deep", "--strict", staged.stagedBundle.path])
      Check.equal(verify.status, 0, "staged copy keeps a valid signature")
      Check.equal(Fixtures.names(in: applications).count, 2)
      Check.isTrue(Fixtures.names(in: data.appendingPathComponent("updates")).isEmpty, "mount and download removed")
      let info = ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["info"])
      Check.isTrue(!(String(data: info.output, encoding: .utf8) ?? "").contains("lidglow-check-dmg"), "image was detached")
      try? FileManager.default.removeItem(at: staged.stagedBundle)
    case .failure(let error): Check.isTrue(false, "real image failed: \(error)")
    }

    // The same image with a manifest claiming another build is refused after mounting, and detached.
    let wrongBuild = Fixtures.manifest(for: bytes, key: key, build: 8)
    if case .success = blocking({ try await service.prepare(wrongBuild) { _ in } }) {
      Check.isTrue(false, "an image whose app build differs from the manifest was accepted")
    }
    // A signature from another key is refused before the image is ever mounted.
    let forged = Fixtures.manifest(for: bytes, key: Curve25519.Signing.PrivateKey(), build: 7)
    if case .success = blocking({ try await service.prepare(forged) { _ in } }) {
      Check.isTrue(false, "forged update accepted")
    }
    Check.equal(Fixtures.names(in: applications), ["LidGlow.app"], "no staged bundles remain")
    let info = ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["info"])
    Check.isTrue(!(String(data: info.output, encoding: .utf8) ?? "").contains("lidglow-check-dmg"), "nothing left attached")
  }

  // MARK: Installer script

  private func installerEnvironment(wait: String? = nil) -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    environment["LIDGLOW_UPDATE_NO_RELAUNCH"] = "1"
    if let wait { environment["LIDGLOW_UPDATE_WAIT_SECONDS"] = wait }
    return environment
  }

  private func runInstaller(
    pid: Int32, current: URL, staged: URL, previousDirectory: URL, wait: String? = nil
  ) -> Int32 {
    ProcessRunner.run(
      executable: URL(fileURLWithPath: "/bin/sh"),
      arguments: [Fixtures.installerScript.path, String(pid), current.path, staged.path, previousDirectory.path],
      environment: installerEnvironment(wait: wait), timeout: 30).status
  }

  /// A pid that is certainly not running.
  private let deadPID: Int32 = 2_147_483_000

  func installerSwap() throws {
    let root = Fixtures.temporaryDirectory("install")
    defer { try? FileManager.default.removeItem(at: root) }
    let applications = root.appendingPathComponent("Applications", isDirectory: true)
    let updates = root.appendingPathComponent("data/updates", isDirectory: true)
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    let current = Fixtures.writeApp(in: applications, marker: "old")
    let staged = Fixtures.writeApp(in: applications, name: ".LidGlow-update-ABC.app", marker: "new")
    // A stale previous.app from an earlier run is replaced.
    try FileManager.default.createDirectory(at: updates.appendingPathComponent("previous.app"), withIntermediateDirectories: true)
    let status = runInstaller(pid: deadPID, current: current, staged: staged, previousDirectory: updates)
    Check.equal(status, 0)
    Check.equal(Fixtures.marker(of: current), "new", "new bundle in place")
    Check.equal(Fixtures.marker(of: updates.appendingPathComponent("previous.app")), "old", "old bundle kept")
    Check.isTrue(!FileManager.default.fileExists(atPath: staged.path), "staged bundle consumed")
    Check.equal(Fixtures.names(in: applications), ["LidGlow.app"])
    Check.equal(runInstaller(pid: deadPID, current: current, staged: staged, previousDirectory: updates), 1, "nothing staged is a failure")
    Check.equal(Fixtures.marker(of: current), "new", "still intact after a failed second run")
  }

  func installerRollback() throws {
    let root = Fixtures.temporaryDirectory("rollback")
    defer { try? FileManager.default.removeItem(at: root) }
    let applications = root.appendingPathComponent("Applications", isDirectory: true)
    let updates = root.appendingPathComponent("data/updates", isDirectory: true)
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    let current = Fixtures.writeApp(in: applications, marker: "old")

    // The swap itself succeeds but the new bundle is unusable: the old one comes back.
    let broken = Fixtures.writeApp(in: applications, name: ".LidGlow-update-BAD.app", executable: false, marker: "broken")
    Check.equal(runInstaller(pid: deadPID, current: current, staged: broken, previousDirectory: updates), 1)
    Check.equal(Fixtures.marker(of: current), "old", "old bundle restored after a failed swap")
    Check.equal(Fixtures.names(in: applications), ["LidGlow.app"], "broken staged bundle removed")
    Check.isTrue(!FileManager.default.fileExists(atPath: updates.appendingPathComponent("previous.app").path))

    // A staged bundle that vanished before the swap leaves the old bundle untouched.
    let missing = applications.appendingPathComponent(".LidGlow-update-GONE.app")
    Check.equal(runInstaller(pid: deadPID, current: current, staged: missing, previousDirectory: updates), 1)
    Check.equal(Fixtures.marker(of: current), "old")

    // LidGlow never exits: give up after the wait without touching anything.
    let waiting = Fixtures.writeApp(in: applications, name: ".LidGlow-update-WAIT.app", marker: "new")
    let started = Date()
    let status = runInstaller(
      pid: getpid(), current: current, staged: waiting, previousDirectory: updates, wait: "1")
    Check.equal(status, 2)
    Check.isTrue(Date().timeIntervalSince(started) < 10, "timeout honoured")
    Check.equal(Fixtures.marker(of: current), "old")
    Check.isTrue(!FileManager.default.fileExists(atPath: waiting.path), "staged copy discarded on timeout")

    // Bad arguments do nothing.
    let bad = ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [Fixtures.installerScript.path, "abc", current.path, "x", updates.path], environment: installerEnvironment())
    Check.equal(bad.status, 64)
    Check.equal(Fixtures.marker(of: current), "old")
  }

  func launchAndCleanup() throws {
    let root = Fixtures.temporaryDirectory("launch")
    defer { try? FileManager.default.removeItem(at: root) }
    let applications = root.appendingPathComponent("Applications", isDirectory: true)
    let data = root.appendingPathComponent("data", isDirectory: true)
    let updates = data.appendingPathComponent("updates", isDirectory: true)
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    let current = Fixtures.writeApp(in: applications, marker: "old")
    let staged = Fixtures.writeApp(in: applications, name: ".LidGlow-update-LAUNCH.app", marker: "new")
    try UpdateInstaller.launch(
      script: Fixtures.installerScript, pid: deadPID, current: current, staged: staged,
      updatesDirectory: updates, extraEnvironment: ["LIDGLOW_UPDATE_NO_RELAUNCH": "1"])
    var swapped = false
    for _ in 0..<100 {
      if Fixtures.marker(of: current) == "new" { swapped = true; break }
      usleep(50_000)
    }
    Check.isTrue(swapped, "the detached installer swapped the bundle")
    Check.equal(Fixtures.marker(of: updates.appendingPathComponent("previous.app")), "old")

    // Next launch: leftovers go, the running bundle and unrelated files stay.
    try FileManager.default.createDirectory(at: applications.appendingPathComponent(".LidGlow-update-STALE.app"), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: updates.appendingPathComponent("download-1.dmg"))
    try FileManager.default.createDirectory(at: updates.appendingPathComponent("mount-1"), withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: applications.appendingPathComponent("Other.txt"))
    try Data("keep".utf8).write(to: data.appendingPathComponent("hardware-recovery.json"))
    Check.isTrue(Fixtures.names(in: updates).contains { $0.hasPrefix("install-") })
    let removed = UpdateCleanup.run(dataDirectory: data, bundleURL: current)
    Check.greaterThan(removed, 4)
    Check.equal(Fixtures.names(in: updates), [])
    Check.equal(Fixtures.names(in: applications), ["LidGlow.app", "Other.txt"])
    Check.equal(Fixtures.marker(of: current), "new")
    Check.equal(Fixtures.names(in: data), ["hardware-recovery.json", "updates"])
  }

  // MARK: Networking configuration and feedback

  func sessionConfiguration() throws {
    let transport = URLSessionUpdateTransport(appVersion: "0.2.0")
    let configuration = transport.makeConfiguration(timeout: 15)
    Check.equal(configuration.httpCookieAcceptPolicy, .never)
    Check.isTrue(!configuration.httpShouldSetCookies)
    Check.isTrue(configuration.urlCache == nil)
    Check.isTrue(configuration.urlCredentialStorage == nil)
    Check.equal(configuration.timeoutIntervalForRequest, 15)
    Check.equal(configuration.httpAdditionalHeaders as? [String: String], ["User-Agent": "LidGlow/0.2.0"])
    let request = transport.makeRequest(URL(string: "https://example.com/x")!, timeout: 300)
    Check.equal(request.value(forHTTPHeaderField: "User-Agent"), "LidGlow/0.2.0")
    Check.equal(request.allHTTPHeaderFields?.count, 1, "no other identifying headers")
    Check.isTrue(!request.httpShouldHandleCookies)
    Check.equal(request.timeoutInterval, 300)
    Check.equal(URLSessionUpdateTransport.manifestTimeout, 15)
    Check.equal(URLSessionUpdateTransport.downloadTimeout, 300)
    // Plain http is refused before any request is made.
    switch blocking({ try await transport.fetchManifest(from: URL(string: "http://example.com/x.json")!) }) {
    case .success: Check.isTrue(false, "http feed fetched")
    case .failure(let error): Check.equal(error as? UpdateError, .insecureURL)
    }
  }

  func feedbackLinks() throws {
    let details = FeedbackDetails(appVersion: "0.2.0", build: "6", macOSVersion: "15.4.1", macModel: "Mac17,13")
    for (url, titlePrefix) in [(FeedbackLinks.problemReport(details), "Problem:"), (FeedbackLinks.idea(details), "Idea:")] {
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
      Check.equal(components.scheme, "https")
      Check.equal(components.host, "github.com")
      Check.equal(components.path, "/hetptl1433/LidGlow/issues/new")
      Check.equal(components.queryItems?.map(\.name).sorted(), ["body", "title"], "only a title and a body")
      let title = components.queryItems?.first { $0.name == "title" }?.value ?? ""
      let body = components.queryItems?.first { $0.name == "body" }?.value ?? ""
      Check.isTrue(title.hasPrefix(titlePrefix))
      Check.isTrue(body.contains("- LidGlow: 0.2.0 (6)\n- macOS: 15.4.1\n- Mac: Mac17,13"))
      Check.isTrue(body.contains("### Details"))
      Check.isTrue(!url.absoluteString.contains(" ") && !url.absoluteString.contains("\n"), "fully percent-encoded")
      Check.equal(body.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }.count, 3, "exactly three detail lines")
      Check.isTrue(!body.contains(NSHomeDirectory()) && !body.contains(NSUserName()) && !body.contains(ProcessInfo.processInfo.hostName))
    }
    let problem = URLComponents(url: FeedbackLinks.problemReport(details), resolvingAgainstBaseURL: false)!
      .queryItems!.first { $0.name == "body" }!.value!
    Check.isTrue(problem.contains("### What happened") && problem.contains("### What did you expect"))
    let idea = URLComponents(url: FeedbackLinks.idea(details), resolvingAgainstBaseURL: false)!
      .queryItems!.first { $0.name == "body" }!.value!
    Check.isTrue(!idea.contains("### What happened"))
    Check.equal(FeedbackLinks.contactURL.absoluteString, "https://folio-pearl-delta.vercel.app/contact")
    Check.equal(FeedbackLinks.encode("a b&c=d+e/é"), "a%20b%26c%3Dd%2Be%2F%C3%A9")
    let live = FeedbackDetails.current(bundle: Bundle(for: UpdateChecks.self))
    Check.isTrue(!live.macModel.isEmpty && live.macModel != "unknown", "hw.model is readable")
    Check.isTrue(live.macOSVersion.split(separator: ".").count == 3)
  }
}
