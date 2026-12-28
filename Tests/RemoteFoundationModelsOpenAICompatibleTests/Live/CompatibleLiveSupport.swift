import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

extension Tag {
  @Tag static var liveNetwork: Self
}

enum CompatibleLiveEnvError: Error, Equatable, CustomStringConvertible {
  case invalidBaseURL(key: String)
  case invalidOpenRouterRegion(key: String)

  var description: String {
    switch self {
    case .invalidBaseURL(let key):
      "Environment variable \(key) must be a valid HTTP(S) URL with a non-empty host."
    case .invalidOpenRouterRegion(let key):
      "Environment variable \(key) must be one of: global, eu, us."
    }
  }
}

enum CompatibleLiveEnv {
  static var isLiveEnabled: Bool {
    ProcessInfo.processInfo.environment["RFM_LIVE_TESTS"] == "1"
  }

  static func trimmed(_ key: String) -> String? {
    let raw = (ProcessInfo.processInfo.environment[key] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return raw.isEmpty ? nil : raw
  }

  /// Parses an optional HTTP(S) base URL from a raw environment value.
  ///
  /// Returns `nil` when unset or blank, and throws a sanitized error (omitting the raw URL)
  /// when explicitly configured with an invalid URL so live suites never silently fall back
  /// to public endpoints or echo credentials in test logs.
  static func parseOptionalHTTPURL(_ raw: String?, key: String) throws -> URL? {
    let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host, !host.isEmpty
    else {
      throw CompatibleLiveEnvError.invalidBaseURL(key: key)
    }
    return url
  }

  static func optionalHTTPURL(_ key: String) throws -> URL? {
    try parseOptionalHTTPURL(ProcessInfo.processInfo.environment[key], key: key)
  }

  /// Parses an optional OpenRouter region from a raw environment value.
  ///
  /// Returns `.global` when unset or blank, and throws a sanitized error when explicitly set
  /// to an unrecognized value so EU/US routing tests never silently fall back to `.global`.
  static func parseOpenRouterRegion(_ raw: String?, key: String) throws -> OpenRouterRegion {
    let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return .global }
    guard let region = OpenRouterRegion(rawValue: trimmed) else {
      throw CompatibleLiveEnvError.invalidOpenRouterRegion(key: key)
    }
    return region
  }

  static func openRouterRegion(_ key: String) throws -> OpenRouterRegion {
    try parseOpenRouterRegion(ProcessInfo.processInfo.environment[key], key: key)
  }

  static func flag(_ key: String) -> Bool {
    trimmed(key) == "1"
  }
}

/// Checks stateless Responses request invariants (and optional expected headers) without retaining credentials.
struct StatelessCompatibleLiveTransport: HTTPTransport {
  var expectedHeader: (name: String, value: String)?

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    if request.method == "POST" {
      let body = try TestJSON.parse(try #require(request.body))
      try #require(body["store"] == .bool(false))
      try #require(body["previous_response_id"] == nil)
      try #require(body["conversation"] == nil)
      if let expectedHeader {
        let actual = request.headers.first {
          $0.key.caseInsensitiveCompare(expectedHeader.name) == .orderedSame
        }?.value
        try #require(actual == expectedHeader.value)
      }
    }
    return try await HTTPTransports.shared.send(request)
  }
}

/// Records live JSON request bodies without retaining headers or credentials.
final class RecordingCompatibleLiveTransport: HTTPTransport, Sendable {
  private let bodies = Mutex<[TestJSON]>([])

  var recordedBodies: [TestJSON] {
    bodies.withLock { $0 }
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    if let body = request.body, let parsed = try? TestJSON.parse(body) {
      bodies.withLock { $0.append(parsed) }
    }
    return try await HTTPTransports.shared.send(request)
  }
}

/// Minimal deterministic local tool for verifying multi-round reasoning replay across live gateways.
struct CompatibleLivePriceTool: Tool {
  let name = "lookup_item_price"
  let description = "Returns the fixed test price for a named menu item."

  @Generable
  struct Arguments {
    @Guide(description: "Item name to look up")
    var item: String
  }

  func call(arguments: Arguments) async throws -> String {
    "{\"item\":\"\(arguments.item)\",\"price_usd\":5}"
  }
}
