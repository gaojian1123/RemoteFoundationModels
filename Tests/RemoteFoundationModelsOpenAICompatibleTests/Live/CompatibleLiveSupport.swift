import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

extension Tag {
  @Tag static var liveNetwork: Self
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

  static func httpURL(_ key: String) -> URL? {
    guard let raw = trimmed(key),
      let url = URL(string: raw),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host, !host.isEmpty
    else {
      return nil
    }
    return url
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
