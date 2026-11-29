import AppKit
import CryptoKit
import LidGlowCore
import os

private let updateLog = Logger(subsystem: "local.lidglow.mac", category: "updates")

/// What the update banner shows. `Later` and `Skip` return to `.idle`.
enum UpdateStatus: Equatable {
  case idle
  case available(UpdateManifest)
  case downloading(UpdateManifest, Double)
  case verifying(UpdateManifest)
  case preparing(UpdateManifest)
  case installing(UpdateManifest)
  /// The app folder is not writable (or LidGlow is not in a bundle): offer the download page.
  case manualInstall(UpdateManifest, String)
  case failed(UpdateManifest, String)

  var manifest: UpdateManifest? {
    switch self {
    case .idle: return nil
    case .available(let m), .downloading(let m, _), .verifying(let m), .preparing(let m),
      .installing(let m), .manualInstall(let m, _), .failed(let m, _):
      return m
    }
  }
  var isWorking: Bool {
    switch self {
    case .downloading, .verifying, .preparing, .installing: return true
    default: return false
    }
  }
}

/// Everything the model needs to update itself. Absent when updates are disabled (preview and
/// headless runs, a missing or invalid embedded key, or a build without feed information).
struct UpdateEnvironment {
  var service: UpdateService
  /// Starts the detached installer for a staged bundle. Replaced in tests.
  var launchInstaller: (StagedUpdate) throws -> Void

  /// Reads the feed and key from this bundle's Info.plist. Returns nil, and logs why, when
  /// updates must stay off. `LIDGLOW_UPDATE_FEED` only applies when set (local testing).
  static func production(
    bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> UpdateEnvironment? {
    guard
      let key = UpdateVerifier.loadPublicKey(
        base64: bundle.object(forInfoDictionaryKey: "LGUpdatePublicKey") as? String)
    else {
      updateLog.notice("Updates disabled: no valid embedded update key")
      return nil
    }
    var feedText = bundle.object(forInfoDictionaryKey: "LGUpdateFeedURL") as? String
    var overridden = false
    if let override = environment["LIDGLOW_UPDATE_FEED"], !override.isEmpty {
      feedText = override
      overridden = true
    }
    guard let feedText, let feed = URL(string: feedText),
      UpdateManifest.isSecure(feed, allowLoopbackHTTP: overridden)
    else {
      updateLog.notice("Updates disabled: no valid feed URL")
      return nil
    }
    let info = bundle.infoDictionary ?? [:]
    guard let version = info["CFBundleShortVersionString"] as? String,
      let build = (info["CFBundleVersion"] as? String).flatMap(Int.init),
      UpdateVersion.components(version) != nil
    else {
      updateLog.notice("Updates disabled: no version information")
      return nil
    }
    let configuration = UpdateConfiguration(
      feedURL: feed, publicKey: key, currentVersion: version, currentBuild: build,
      dataDirectory: AppPaths.dataDirectory, bundleURL: bundle.bundleURL,
      allowLoopbackHTTP: overridden)
    let service = UpdateService(
      configuration: configuration,
      transport: URLSessionUpdateTransport(appVersion: version, allowLoopbackHTTP: overridden))
    let script = bundle.url(forResource: "lidglow-install-update", withExtension: "sh")
    return UpdateEnvironment(service: service) { staged in
      guard let script else { throw UpdateError.stagingFailed("the installer is missing") }
      try UpdateInstaller.launch(
        script: script, pid: ProcessInfo.processInfo.processIdentifier,
        current: configuration.bundleURL, staged: staged.stagedBundle,
        updatesDirectory: configuration.updatesDirectory)
    }
  }
}

enum FeedbackKind { case problem, idea, contact }

func updateFailureText(_ error: Error) -> String {
  if error is CancellationError { return "the request was cancelled." }
  return (error as? UpdateError)?.errorDescription ?? "an unexpected error occurred."
}
