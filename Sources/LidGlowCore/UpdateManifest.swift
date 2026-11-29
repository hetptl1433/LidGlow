import Foundation

/// Everything that can go wrong while checking for, downloading or verifying an update.
/// Messages are plain language; they are shown to the user as-is.
public enum UpdateError: Error, Equatable, LocalizedError {
  case disabled(String)
  case notAFeed
  case invalidManifest(String)
  case insecureURL
  case badLength
  case networkFailed(String)
  case downloadFailed(String)
  case sizeMismatch
  case checksumMismatch
  case badSignature
  case diskImage(String)
  case wrongApp(String)
  case codeSignature(String)
  case stagingFailed(String)
  case cannotInstallHere(String)

  public var errorDescription: String? {
    switch self {
    case .disabled(let reason): return reason
    case .notAFeed: return "the update server did not return an update list."
    case .invalidManifest(let detail): return "the update list is not valid (\(detail))."
    case .insecureURL: return "the update is not offered over a secure connection."
    case .badLength: return "the update has an unreasonable size."
    case .networkFailed(let detail): return detail
    case .downloadFailed(let detail): return "the download failed (\(detail))."
    case .sizeMismatch: return "the downloaded update is not the expected size."
    case .checksumMismatch: return "the downloaded update failed its integrity check."
    case .badSignature: return "the downloaded update is not signed by LidGlow's update key."
    case .diskImage(let detail): return "the update disk image could not be opened (\(detail))."
    case .wrongApp(let detail): return "the update does not contain the expected app (\(detail))."
    case .codeSignature: return "the update's code signature is not valid."
    case .stagingFailed(let detail): return "the update could not be prepared (\(detail))."
    case .cannotInstallHere(let detail): return detail
    }
  }
}

/// The signed description of one release, published as JSON next to the download.
public struct UpdateManifest: Equatable, Sendable {
  public static let maximumPayloadBytes = 200 * 1024 * 1024
  public static let maximumManifestBytes = 256 * 1024

  public var version: String
  public var build: Int
  public var minimumSystemVersion: String
  public var url: URL
  public var length: Int
  public var sha256: String
  public var signature: String
  public var notes: [String]
  public var published: String?

  public init(
    version: String, build: Int, minimumSystemVersion: String = "15.0", url: URL, length: Int,
    sha256: String, signature: String, notes: [String] = [], published: String? = nil
  ) {
    self.version = version
    self.build = build
    self.minimumSystemVersion = minimumSystemVersion
    self.url = url
    self.length = length
    self.sha256 = sha256
    self.signature = signature
    self.notes = notes
    self.published = published
  }

  /// Parses and validates feed bytes. A single-page app can answer a missing file with an HTML
  /// page and status 200, so anything that is not a well-formed manifest fails cleanly.
  /// `allowLoopbackHTTP` is only for local testing with an explicit feed override.
  public static func parse(_ data: Data, allowLoopbackHTTP: Bool = false) throws -> UpdateManifest {
    guard data.count <= maximumManifestBytes else { throw UpdateError.invalidManifest("too large") }
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw UpdateError.notAFeed
    }
    func text(_ key: String) throws -> String {
      guard let value = object[key] as? String, !value.isEmpty, value.count <= 2048 else {
        throw UpdateError.invalidManifest("missing \(key)")
      }
      return value
    }
    func integer(_ key: String) throws -> Int {
      guard let number = object[key] as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID()
      else { throw UpdateError.invalidManifest("missing \(key)") }
      let value = number.int64Value
      guard Double(value) == number.doubleValue, value >= 0, value <= Int64(Int32.max) * 1024
      else {
        throw key == "length" ? UpdateError.badLength : UpdateError.invalidManifest("bad \(key)")
      }
      return Int(value)
    }
    let version = try text("version")
    guard UpdateVersion.components(version) != nil else {
      throw UpdateError.invalidManifest("bad version")
    }
    let build = try integer("build")
    guard build > 0 else { throw UpdateError.invalidManifest("bad build") }
    var minimum = "15.0"
    if let value = object["minimumSystemVersion"] {
      guard let string = value as? String, UpdateVersion.components(string) != nil else {
        throw UpdateError.invalidManifest("bad minimumSystemVersion")
      }
      minimum = string
    }
    guard let url = URL(string: try text("url")), let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil
    else { throw UpdateError.invalidManifest("bad url") }
    let scheme = url.scheme?.lowercased()
    let loopback = ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
    guard scheme == "https" || (allowLoopbackHTTP && scheme == "http" && loopback) else {
      throw UpdateError.insecureURL
    }
    let length = try integer("length")
    guard length > 0, length <= maximumPayloadBytes else { throw UpdateError.badLength }
    let sha = try text("sha256").lowercased()
    guard sha.count == 64, sha.allSatisfy({ $0.isHexDigit }) else {
      throw UpdateError.invalidManifest("bad sha256")
    }
    let signature = try text("signature")
    guard let raw = Data(base64Encoded: signature), raw.count == 64 else {
      throw UpdateError.invalidManifest("bad signature")
    }
    let notes = ((object["notes"] as? [Any]) ?? []).compactMap { $0 as? String }
      .map { String($0.prefix(500)) }.filter { !$0.isEmpty }.prefix(20)
    let published = (object["published"] as? String).map { String($0.prefix(32)) }
    return UpdateManifest(
      version: version, build: build, minimumSystemVersion: minimum, url: url, length: length,
      sha256: sha, signature: signature, notes: Array(notes), published: published)
  }
}

/// Numeric dotted-version comparison; "0.10.0" is newer than "0.9.0".
public enum UpdateVersion {
  public static func components(_ text: String) -> [Int]? {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...4).contains(parts.count) else { return nil }
    var result: [Int] = []
    for part in parts {
      guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }),
        let value = Int(part)
      else { return nil }
      result.append(value)
    }
    return result
  }

  public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
    guard let left = components(lhs), let right = components(rhs) else { return .orderedSame }
    for index in 0..<max(left.count, right.count) {
      let a = index < left.count ? left[index] : 0
      let b = index < right.count ? right[index] : 0
      if a != b { return a < b ? .orderedAscending : .orderedDescending }
    }
    return .orderedSame
  }

  public static func satisfies(minimum: String, system: OperatingSystemVersion) -> Bool {
    guard let required = components(minimum) else { return false }
    let actual = [system.majorVersion, system.minorVersion, system.patchVersion]
    for index in 0..<max(required.count, actual.count) {
      let need = index < required.count ? required[index] : 0
      let have = index < actual.count ? actual[index] : 0
      if have != need { return have > need }
    }
    return true
  }
}

public enum UpdateCheckOutcome: Equatable, Sendable {
  case upToDate
  case available(UpdateManifest)
  /// The user chose Skip This Version for exactly this build.
  case skipped(UpdateManifest)
  case needsNewerSystem(UpdateManifest)

  /// Decides what a verified-well-formed manifest means for the running app.
  public static func decide(
    _ manifest: UpdateManifest, runningBuild: Int, system: OperatingSystemVersion,
    skippedBuild: Int?, honorSkip: Bool
  ) -> UpdateCheckOutcome {
    guard manifest.build > runningBuild else { return .upToDate }
    guard UpdateVersion.satisfies(minimum: manifest.minimumSystemVersion, system: system) else {
      return .needsNewerSystem(manifest)
    }
    if honorSkip, skippedBuild == manifest.build { return .skipped(manifest) }
    return .available(manifest)
  }
}

/// When checks happen: once shortly after launch, then daily while LidGlow keeps running.
public enum UpdateSchedule {
  public static let launchDelay: TimeInterval = 30
  public static let interval: TimeInterval = 24 * 60 * 60
}
