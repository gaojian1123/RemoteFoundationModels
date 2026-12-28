import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Testing

/// Check stateless request bodies before forwarding them, without retaining credentials.
struct StatelessLiveTransport: HTTPTransport {
  var expectsGeminiImage = false

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let payload = request.body
    let body = try TestJSON.parse(try #require(payload))
    try #require(body["store"] == .bool(false))
    try #require(body["previous_response_id"] == nil)
    try #require(body["conversation"] == nil)
    try #require(body["previous_interaction_id"] == nil)
    if expectsGeminiImage {
      let blocks = try #require(body["input"]?[0]?["content"]?.arrayValue)
      try #require(blocks.contains { $0["type"] == .string("image") })
    }
    return try await HTTPTransports.shared.send(request)
  }
}
