import Foundation

/// The only network surface in LidGlow. Tests substitute a fake; production uses URLSession.
public protocol UpdateTransport: Sendable {
  /// Fetches the manifest bytes (at most `UpdateManifest.maximumManifestBytes`).
  func fetchManifest(from url: URL) async throws -> Data
  /// Streams the payload to `destination`, never accepting more than `limit` bytes.
  func download(
    from url: URL, to destination: URL, limit: Int,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws
}

/// Ephemeral URLSession: no cookies, no cache, no credentials, HTTPS-only redirects, and a
/// User-Agent that carries only the app name and version.
public final class URLSessionUpdateTransport: UpdateTransport, @unchecked Sendable {
  public static let manifestTimeout: TimeInterval = 15
  public static let downloadTimeout: TimeInterval = 300

  private let userAgent: String
  private let allowLoopbackHTTP: Bool

  public init(appVersion: String, allowLoopbackHTTP: Bool = false) {
    userAgent = "LidGlow/\(appVersion)"
    self.allowLoopbackHTTP = allowLoopbackHTTP
  }

  public func makeConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.urlCredentialStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
    configuration.timeoutIntervalForRequest = timeout
    configuration.timeoutIntervalForResource = timeout
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    return configuration
  }

  public func makeRequest(_ url: URL, timeout: TimeInterval) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
    request.timeoutInterval = timeout
    request.httpShouldHandleCookies = false
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    return request
  }

  fileprivate static func isAcceptable(_ url: URL?, allowLoopbackHTTP: Bool) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased() else { return false }
    if scheme == "https" { return true }
    let host = url.host?.lowercased() ?? ""
    return allowLoopbackHTTP && scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)
  }

  public func fetchManifest(from url: URL) async throws -> Data {
    guard Self.isAcceptable(url, allowLoopbackHTTP: allowLoopbackHTTP) else {
      throw UpdateError.insecureURL
    }
    let session = URLSession(configuration: makeConfiguration(timeout: Self.manifestTimeout))
    defer { session.finishTasksAndInvalidate() }
    let guardRedirects = RedirectGuard(allowLoopbackHTTP: allowLoopbackHTTP)
    do {
      let (bytes, response) = try await session.bytes(
        for: makeRequest(url, timeout: Self.manifestTimeout), delegate: guardRedirects)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        throw UpdateError.networkFailed("the update server is not responding as expected.")
      }
      var data = Data()
      for try await byte in bytes {
        data.append(byte)
        if data.count > UpdateManifest.maximumManifestBytes {
          throw UpdateError.invalidManifest("too large")
        }
      }
      return data
    } catch let error as UpdateError {
      throw error
    } catch {
      throw UpdateError.networkFailed(Self.describe(error))
    }
  }

  public func download(
    from url: URL, to destination: URL, limit: Int,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    guard Self.isAcceptable(url, allowLoopbackHTTP: allowLoopbackHTTP) else {
      throw UpdateError.insecureURL
    }
    let job = DownloadJob(
      destination: destination, limit: Int64(limit), progress: progress,
      allowLoopbackHTTP: allowLoopbackHTTP)
    let session = URLSession(
      configuration: makeConfiguration(timeout: Self.downloadTimeout), delegate: job,
      delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.downloadTask(with: makeRequest(url, timeout: Self.downloadTimeout))
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        job.start(task, continuation)
      }
    } onCancel: {
      task.cancel()
    }
  }

  static func describe(_ error: Error) -> String {
    if let urlError = error as? URLError {
      switch urlError.code {
      case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
        return "this Mac appears to be offline."
      case .timedOut: return "the update server took too long to respond."
      case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
        return "the update server could not be reached."
      case .cancelled: return "the request was cancelled."
      default: return "a network error occurred (\(urlError.code.rawValue))."
      }
    }
    return "a network error occurred."
  }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let allowLoopbackHTTP: Bool
  init(allowLoopbackHTTP: Bool) { self.allowLoopbackHTTP = allowLoopbackHTTP }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let allowed = URLSessionUpdateTransport.isAcceptable(
      request.url, allowLoopbackHTTP: allowLoopbackHTTP)
    completionHandler(allowed ? request : nil)
  }
}

private final class DownloadJob: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let destination: URL
  private let limit: Int64
  private let progress: @Sendable (Double) -> Void
  private let allowLoopbackHTTP: Bool
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Error>?
  private var failure: UpdateError?
  private var stored = false
  private var lastReported = -1.0

  init(
    destination: URL, limit: Int64, progress: @escaping @Sendable (Double) -> Void,
    allowLoopbackHTTP: Bool
  ) {
    self.destination = destination
    self.limit = limit
    self.progress = progress
    self.allowLoopbackHTTP = allowLoopbackHTTP
  }

  func start(_ task: URLSessionTask, _ continuation: CheckedContinuation<Void, Error>) {
    lock.lock()
    self.continuation = continuation
    lock.unlock()
    task.resume()
  }

  private func fail(_ error: UpdateError) {
    lock.lock()
    if failure == nil { failure = error }
    lock.unlock()
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let allowed = URLSessionUpdateTransport.isAcceptable(
      request.url, allowLoopbackHTTP: allowLoopbackHTTP)
    if !allowed { fail(.insecureURL) }
    completionHandler(allowed ? request : nil)
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    if totalBytesWritten > limit {
      fail(.sizeMismatch)
      downloadTask.cancel()
      return
    }
    // Report whole percentage points only, so a fast download does not flood the UI.
    let fraction = (min(1, Double(totalBytesWritten) / Double(max(1, limit))) * 100).rounded(.down) / 100
    lock.lock()
    let changed = fraction != lastReported
    lastReported = fraction
    lock.unlock()
    if changed { progress(fraction) }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
  ) {
    if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      fail(.downloadFailed("the server replied \(http.statusCode)"))
      return
    }
    do {
      try? FileManager.default.removeItem(at: destination)
      try FileManager.default.moveItem(at: location, to: destination)
      lock.lock()
      stored = true
      lock.unlock()
    } catch {
      fail(.downloadFailed("the file could not be saved"))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    let continuation = self.continuation
    self.continuation = nil
    let recorded = failure
    let didStore = stored
    lock.unlock()
    if let recorded {
      continuation?.resume(throwing: recorded)
    } else if let error {
      continuation?.resume(
        throwing: UpdateError.networkFailed(URLSessionUpdateTransport.describe(error)))
    } else if !didStore {
      continuation?.resume(throwing: UpdateError.downloadFailed("no data was received"))
    } else {
      continuation?.resume()
    }
  }
}
