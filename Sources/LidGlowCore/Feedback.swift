import Darwin
import Foundation

/// The only facts a problem report carries. Nothing is read from settings, logs or agents.
public struct FeedbackDetails: Equatable, Sendable {
  public var appVersion: String
  public var build: String
  public var macOSVersion: String
  public var macModel: String

  public init(appVersion: String, build: String, macOSVersion: String, macModel: String) {
    self.appVersion = appVersion
    self.build = build
    self.macOSVersion = macOSVersion
    self.macModel = macModel
  }

  public static func current(bundle: Bundle = .main) -> FeedbackDetails {
    let info = bundle.infoDictionary ?? [:]
    let system = ProcessInfo.processInfo.operatingSystemVersion
    return FeedbackDetails(
      appVersion: info["CFBundleShortVersionString"] as? String ?? "unknown",
      build: info["CFBundleVersion"] as? String ?? "unknown",
      macOSVersion: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
      macModel: FeedbackDetails.hardwareModel())
  }

  /// The model identifier from sysctl `hw.model`, for example Mac17,13.
  public static func hardwareModel() -> String {
    var size = 0
    guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1, size < 256 else {
      return "unknown"
    }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "unknown" }
    return String(cString: buffer)
  }
}

/// Builds the pages the feedback sheet opens. LidGlow sends nothing itself: the person reviews
/// and submits the report in their own browser.
public enum FeedbackLinks {
  public static let issuesURL = "https://github.com/hetptl1433/LidGlow/issues/new"
  public static let contactURL = URL(string: "https://folio-pearl-delta.vercel.app/contact")!
  public static let downloadPageURL = URL(string: "https://folio-pearl-delta.vercel.app/apps/lidglow")!

  public static func problemReport(_ details: FeedbackDetails) -> URL {
    issue(
      title: "Problem: ",
      body: """
        ### What happened


        ### What did you expect


        \(detailsSection(details))
        """)
  }

  public static func idea(_ details: FeedbackDetails) -> URL {
    issue(
      title: "Idea: ",
      body: """
        ### What would you like LidGlow to do?


        ### Why would it help?


        \(detailsSection(details))
        """)
  }

  private static func detailsSection(_ details: FeedbackDetails) -> String {
    """
    ### Details
    - LidGlow: \(details.appVersion) (\(details.build))
    - macOS: \(details.macOSVersion)
    - Mac: \(details.macModel)
    """
  }

  private static func issue(title: String, body: String) -> URL {
    URL(string: "\(issuesURL)?title=\(encode(title))&body=\(encode(body))")!
  }

  /// Strict percent-encoding: only unreserved characters pass through.
  public static func encode(_ text: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
  }
}
