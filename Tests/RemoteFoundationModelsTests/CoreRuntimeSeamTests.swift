import Foundation
import FoundationModels
import RemoteFoundationModelsCore
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

private struct CustomProtocolFamily: Sendable {
  let infer: InferenceRoute
}

extension RemoteEndpoint where API == CustomProtocolFamily {
  static func customProtocol(
    baseURL: URL,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport,
  ) throws -> Self {
    let prefix = try EndpointURLResolver.requestPrefix(baseURL)
    return Self(
      baseURL: baseURL,
      customPayload: CustomProtocolFamily(infer: try InferenceRoute(prefix: prefix, path: "custom/infer")),
      authentication: authentication,
      authStyle: .bearer,
      extraHeaders: extraHeaders,
      transport: transport,
      catalog: Catalog(url: prefix.appending(path: "custom/models", directoryHint: .notDirectory)),
    )
  }
}

private struct CustomProtocolModel: LanguageModel, Sendable {
  struct Executor: LanguageModelExecutor, Sendable {
    struct Configuration: Sendable, Hashable {
      let executorURL: URL
      let id: String
      let support: ModelSupport
      let execution: ExecutionPolicy
    }

    typealias Model = CustomProtocolModel

    let configuration: Configuration

    init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(modelID: configuration.id)
      self.configuration = configuration
    }

    nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: CustomProtocolModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try Task.checkCancellation()
      let resolved = try EndpointURLResolver.resolveInference(
        executorURL: configuration.executorURL,
        runtimeURL: model.endpointURL,
        protocolID: "custom-protocol",
        modelID: configuration.id,
      )
      let bridged = try BridgedGenerationRequest(
        request,
        support: configuration.support,
        reasoningScope: .currentTurn,
      )
      let preparedSchemas = try PreparedTurnSchemas(
        schema: bridged.schema,
        tools: bridged.options.effectiveTools,
        outputEncoding: .jsonSchema(strict: false, constraintEncoding: .keywords),
        toolEncoding: .jsonSchema(strict: false, constraintEncoding: .keywords),
        wrapsNonObjectRoots: false,
      )
      let body = encodeRequestBody(bridged: bridged, preparedSchemas: preparedSchemas)
      let headers = try await model.endpoint.prepareHeaders(for: .inference)
      let httpRequest = headers.makeRequest(
        method: "POST",
        url: resolved.url,
        body: body.encodedData(),
        timeout: configuration.execution.requestTimeout,
      )
      let httpClient = RemoteHTTPClient(
        transport: model.endpoint.transport,
        retryPolicy: configuration.execution.retryPolicy,
      )
      let sink = GenerationChannelSink(channel: channel)
      let responseEntryID = "\(request.id.uuidString)_custom_resp"
      let toolCallsEntryID = "\(request.id.uuidString)_custom_tools"

      do {
        try await httpClient.stream(
          httpRequest,
          mode: .sseWithJSONFallback,
          sseIdleTimeout: configuration.execution.sseIdleTimeout,
        ) { delivery, attempt in
          sink.bind(to: attempt)
          var usage = RemoteTokenUsage.zero
          var pendingToolCalls: [(id: String, name: String, arguments: String)] = []
          var accumulatedText = ""
          let holdStructuredText = preparedSchemas.output != nil

          switch delivery {
          case .sse(let events):
            var sawDone = false
            for try await event in events {
              if let errorPayload = event.explicitErrorPayload {
                throw attempt.decodeEmbeddedError(from: errorPayload)
              }
              let payload = try JSONObject.parse(event.data)
              switch event.event {
              case "text":
                if let delta = payload["delta"]?.stringValue {
                  accumulatedText += delta
                  if !holdStructuredText {
                    try await sink.appendResponseText(delta, entryID: responseEntryID)
                  }
                }
              case "tool_call":
                if let id = payload["id"]?.stringValue,
                  let name = payload["name"]?.stringValue,
                  let arguments = payload["arguments"]?.stringValue
                {
                  pendingToolCalls.append((id: id, name: name, arguments: arguments))
                }
              case "usage":
                usage = Self.parseUsage(payload)
              case "done":
                sawDone = true
              default:
                break
              }
            }
            guard sawDone else {
              throw RemoteModelError.responseInterrupted(message: "Custom SSE stream ended without done event.")
            }
          case .buffered(let response):
            let root: JSONObject
            do {
              root = try JSONObject.parse(response.body)
            } catch {
              throw RemoteModelError.incompatibleEndpoint(
                statusCode: response.statusCode,
                message: "Expected JSON object body from custom protocol endpoint.",
              )
            }
            if WireErrorFamily.openAI.hasExplicitEmbeddedError(in: root)
              || WireErrorFamily.openAI.hasFailureStatus(in: root)
            {
              throw attempt.decodeEmbeddedError(from: root)
            }
            if let text = root["text"]?.stringValue, !text.isEmpty {
              accumulatedText = text
              if !holdStructuredText {
                try await sink.appendResponseText(text, entryID: responseEntryID)
              }
            }
            if let calls = root["tool_calls"]?.arrayValue {
              for item in calls {
                if let obj = item.objectValue,
                  let id = obj["id"]?.stringValue,
                  let name = obj["name"]?.stringValue,
                  let arguments = obj["arguments"]?.stringValue
                {
                  pendingToolCalls.append((id: id, name: name, arguments: arguments))
                }
              }
            }
            if let usageObj = root["usage"]?.objectValue {
              usage = Self.parseUsage(usageObj)
            }
          }

          sink.notifyUsageObserver(usage, observer: model.tokenUsageObserver)
          for call in pendingToolCalls {
            try preparedSchemas.validateToolArguments(call.arguments, forToolNamed: call.name)
            try await sink.emitToolCall(
              entryID: toolCallsEntryID,
              callID: call.id,
              name: call.name,
              arguments: call.arguments,
            )
          }
          if let outputSchema = preparedSchemas.output, pendingToolCalls.isEmpty {
            let validated = try outputSchema.validateOutput(accumulatedText)
            try await sink.appendResponseText(validated, entryID: responseEntryID)
          }
          try await sink.attachUsage(usage, preferToolCalls: !pendingToolCalls.isEmpty)
        }
      } catch let failure as RemoteHTTPFailure {
        throw failure.toFoundationModelsError()
      }
    }

    private func encodeRequestBody(
      bridged: BridgedGenerationRequest,
      preparedSchemas: PreparedTurnSchemas,
    ) -> JSONObject {
      var body = JSONObject([("model", .string(configuration.id))])
      if let instructions = bridged.instructions {
        body["instructions"] = .string(instructions)
      }
      var encodedTurns: [JSONValue] = []
      for turn in bridged.turns {
        switch turn {
        case .instructions:
          break
        case .prompt(let content):
          encodedTurns.append(["role": "user", "text": .string(content.plainText)])
        case .assistant(let assistant):
          var obj = JSONObject([("role", "assistant")])
          if !assistant.joinedResponseText.isEmpty {
            obj["text"] = .string(assistant.joinedResponseText)
          }
          if !assistant.toolCalls.isEmpty {
            obj["tool_calls"] = .array(
              assistant.toolCalls.map { call in
                [
                  "id": .string(call.id),
                  "name": .string(call.toolName),
                  "arguments": .string(call.arguments.jsonString),
                ]
              }
            )
          }
          encodedTurns.append(.object(obj))
        case .toolOutput(let id, let toolName, let content):
          encodedTurns.append([
            "role": "tool",
            "id": .string(id),
            "name": .string(toolName),
            "text": .string(content.plainText),
          ])
        }
      }
      body["turns"] = .array(encodedTurns)
      if let output = preparedSchemas.output {
        body["output_schema"] = .object(output.wireSchema)
      }
      if !preparedSchemas.tools.isEmpty {
        body["tools"] = .array(
          preparedSchemas.tools.map { tool in
            [
              "name": .string(tool.name),
              "description": .string(tool.description),
              "parameters": .object(tool.parameters.wireSchema),
            ]
          }
        )
      }
      return body
    }

    private static func parseUsage(_ obj: JSONObject) -> RemoteTokenUsage {
      RemoteTokenUsage(
        inputTokens: obj["input"]?.intValue ?? 0,
        outputTokens: obj["output"]?.intValue ?? 0,
        cachedInputTokens: obj["cached"]?.intValue ?? 0,
        reasoningTokens: obj["reasoning"]?.intValue ?? 0,
      )
    }
  }

  let id: String
  let endpoint: RemoteEndpoint<CustomProtocolFamily>
  let support: ModelSupport
  let execution: ExecutionPolicy
  let capabilities: LanguageModelCapabilities
  let tokenUsageObserver: TokenUsageObserver?

  var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      executorURL: endpoint.customPayload(as: CustomProtocolFamily.self).infer.executorURL,
      id: id,
      support: support,
      execution: execution,
    )
  }

  var endpointURL: URL {
    endpoint.customPayload(as: CustomProtocolFamily.self).infer.url
  }

  init(
    id: String,
    endpoint: RemoteEndpoint<CustomProtocolFamily>,
    support: ModelSupport = .default,
    execution: ExecutionPolicy = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.id = id
    self.endpoint = endpoint
    self.support = support
    self.execution = execution
    self.capabilities = support.declaredCapabilities
    self.tokenUsageObserver = tokenUsageObserver
  }
}

@Generable
private struct CustomRating {
  @Guide(description: "Item title")
  var title: String

  @Guide(description: "Score from 1 to 10", .range(1...10))
  var score: Int
}

private struct CustomWeatherTool: Tool {
  let name = "get_weather"
  let description = "Look up weather for a city."

  @Generable
  struct Arguments {
    @Guide(description: "City name")
    var city: String
  }

  func call(arguments: Arguments) async throws -> String {
    "Sunny in \(arguments.city)"
  }
}

@Suite("Core Runtime Seam (Custom Protocol Family)")
struct CoreRuntimeSeamTests {
  @Test("Streams SSE delivery, reports usage, and paginates model discovery via Core package seam")
  func streamsSSEAndDiscoversModels() async throws {
    let sseBody = [
      "event: text\ndata: {\"delta\":\"Hello \"}\n\n",
      "event: text\ndata: {\"delta\":\"seam!\"}\n\n",
      "event: usage\ndata: {\"input\":14,\"cached\":4,\"output\":9,\"reasoning\":2}\n\n",
      "event: done\ndata: {}\n\n",
    ].joined()
    let transport = StubHTTPTransport([
      .stream(chunks: Fixtures.chunk(Data(sseBody.utf8), mode: .splitUTF8AndCRLF)),
      .json(statusCode: 200, body: #"{"data":[{"id":"custom-1"}],"has_more":true,"last_id":"custom-1"}"#),
      .json(statusCode: 200, body: #"{"data":[{"id":"custom-2"}],"has_more":false}"#),
    ])

    let baseURL = try #require(URL(string: "https://custom.example.test/api"))
    let endpoint = try RemoteEndpoint.customProtocol(
      baseURL: baseURL,
      authentication: .apiKey("custom-secret-key"),
      extraHeaders: ["X-Custom-Header": "seam-test"],
      transport: transport,
    )
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let model = CustomProtocolModel(
      id: "custom-1",
      endpoint: endpoint,
      tokenUsageObserver: { usage in observedUsage.withLock { $0.append(usage) } },
    )

    let session = LanguageModelSession(model: model, instructions: "Answer briefly.")
    var snapshots: [String] = []
    for try await snapshot in session.streamResponse(to: "Say hello") {
      snapshots.append(snapshot.content)
    }

    #expect(snapshots.last == "Hello seam!")
    #expect(snapshots.count >= 2)
    #expect(session.usage.input.totalTokenCount == 14)
    #expect(session.usage.input.cachedTokenCount == 4)
    #expect(session.usage.output.totalTokenCount == 9)
    #expect(session.usage.output.reasoningTokenCount == 2)
    #expect(
      observedUsage.withLock { $0 } == [
        RemoteTokenUsage(inputTokens: 14, outputTokens: 9, cachedInputTokens: 4, reasoningTokens: 2)
      ]
    )

    let discovered = try await endpoint.listModels()
    #expect(discovered.map(\.id) == ["custom-1", "custom-2"])

    let requests = transport.recordedRequests
    #expect(requests.count == 3)
    #expect(requests[0].url.absoluteString == "https://custom.example.test/api/custom/infer")
    #expect(requests[0].headers["Authorization"] == "Bearer custom-secret-key")
    #expect(requests[0].headers["X-Custom-Header"] == "seam-test")
    #expect(requests[1].url.absoluteString == "https://custom.example.test/api/custom/models")
    #expect(requests[2].url.absoluteString == "https://custom.example.test/api/custom/models?after_id=custom-1")
  }

  @Test("Handles buffered JSON fallback delivery and preserves HTTP status on invalid unary JSON")
  func handlesBufferedJSONDelivery() async throws {
    let transport = StubHTTPTransport([
      .json(statusCode: 200, body: #"{"text":"Buffered answer","usage":{"input":7,"output":5}}"#),
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "application/json"]),
        chunks: [Data("not json".utf8)],
      ),
    ])
    let endpoint = try RemoteEndpoint.customProtocol(
      baseURL: try #require(URL(string: "https://custom.example.test/api")),
      authentication: .none,
      transport: transport,
    )
    let model = CustomProtocolModel(id: "custom-unary", endpoint: endpoint)
    let session = LanguageModelSession(model: model)

    let response = try await session.respond(to: "Ping")
    #expect(response.content == "Buffered answer")
    #expect(session.usage.input.totalTokenCount == 7)
    #expect(session.usage.output.totalTokenCount == 5)

    do {
      _ = try await session.respond(to: "Corrupted")
      Issue.record("Expected incompatibleEndpoint for non-JSON 200 unary body")
    } catch RemoteModelError.incompatibleEndpoint(let statusCode, _, _) {
      #expect(statusCode == 200)
    }
  }

  @Test("Enforces Tool Pairing across live tool rounds and prunes orphaned outputs and dangling calls")
  func enforcesToolPairingEndToEnd() async throws {
    let round1SSE = [
      "event: tool_call\ndata: {\"id\":\"call-live-1\",\"name\":\"get_weather\",\"arguments\":\"{\\\"city\\\":\\\"Tokyo\\\"}\"}\n\n",
      "event: usage\ndata: {\"input\":10,\"output\":5}\n\n",
      "event: done\ndata: {}\n\n",
    ].joined()
    let transport = StubHTTPTransport([
      .stream(chunks: Fixtures.chunk(Data(round1SSE.utf8), mode: .singleByte)),
      .json(statusCode: 200, body: #"{"text":"It is sunny in Tokyo.","usage":{"input":18,"output":6}}"#),
    ])
    let endpoint = try RemoteEndpoint.customProtocol(
      baseURL: try #require(URL(string: "https://custom.example.test/api")),
      authentication: .none,
      transport: transport,
    )
    let model = CustomProtocolModel(id: "custom-tools", endpoint: endpoint)

    let validArgs = try GeneratedContent(json: #"{"city":"Paris"}"#)
    let danglingArgs = try GeneratedContent(json: #"{"city":"Rome"}"#)
    let seededTranscript = Transcript(entries: [
      .prompt(.init(segments: [.text(.init(content: "Earlier question"))])),
      .toolCalls(
        .init([
          .init(id: "call-paired", toolName: "get_weather", arguments: validArgs),
          .init(id: "call-dangling", toolName: "get_weather", arguments: danglingArgs),
        ])),
      .toolOutput(
        .init(id: "call-paired", toolName: "get_weather", segments: [.text(.init(content: "Rainy in Paris"))])),
      .toolOutput(
        .init(id: "call-orphan", toolName: "get_weather", segments: [.text(.init(content: "Orphan output"))])),
      .response(.init(assetIDs: [], segments: [.text(.init(content: "Paris is rainy."))])),
    ])

    let session = LanguageModelSession(model: model, tools: [CustomWeatherTool()], transcript: seededTranscript)
    let reply = try await session.respond(to: "How is Tokyo?")
    #expect(reply.content == "It is sunny in Tokyo.")

    let requests = transport.recordedRequests
    #expect(requests.count == 2)

    let firstBody = try TestJSON.parse(try #require(requests[0].body))
    let firstTurns = try #require(firstBody["turns"]?.arrayValue)
    let firstTurnsText = String(decoding: try #require(requests[0].body), as: UTF8.self)
    #expect(firstTurnsText.contains("call-paired"))
    #expect(firstTurnsText.contains("Rainy in Paris"))
    #expect(!firstTurnsText.contains("call-dangling"))
    #expect(!firstTurnsText.contains("call-orphan"))
    #expect(!firstTurnsText.contains("Orphan output"))
    #expect(firstTurns.count >= 4)

    let secondBodyText = String(decoding: try #require(requests[1].body), as: UTF8.self)
    #expect(secondBodyText.contains("call-live-1"))
    #expect(secondBodyText.contains("Sunny in Tokyo"))
  }

  @Test("Enforces Committed Output Barrier: retries pre-commit 503, never retries after visible output")
  func enforcesCommittedOutputBarrier() async throws {
    let preCommitTransport = StubHTTPTransport([
      .json(statusCode: 503, headers: ["Retry-After": "0"], body: #"{"error":{"message":"Temporarily busy"}}"#),
      .json(statusCode: 200, body: #"{"text":"Recovered cleanly","usage":{"input":4,"output":3}}"#),
    ])
    let preCommitEndpoint = try RemoteEndpoint.customProtocol(
      baseURL: try #require(URL(string: "https://custom.example.test/api")),
      authentication: .none,
      transport: preCommitTransport,
    )
    let preCommitModel = CustomProtocolModel(
      id: "custom-retry",
      endpoint: preCommitEndpoint,
      execution: ExecutionPolicy(retryPolicy: RetryPolicy(maxRetries: 2)),
    )
    let recovered = try await LanguageModelSession(model: preCommitModel).respond(to: "Try")
    #expect(recovered.content == "Recovered cleanly")
    #expect(preCommitTransport.recordedRequests.count == 2)

    let postCommitTransport = StubHTTPTransport([
      .stream(
        chunks: [Data("event: text\ndata: {\"delta\":\"Partial \"}\n\n".utf8)],
        trailingError: URLError(.networkConnectionLost),
      ),
      .json(statusCode: 200, body: #"{"text":"Should never retry"}"#),
    ])
    let postCommitEndpoint = try RemoteEndpoint.customProtocol(
      baseURL: try #require(URL(string: "https://custom.example.test/api")),
      authentication: .none,
      transport: postCommitTransport,
    )
    let postCommitModel = CustomProtocolModel(
      id: "custom-retry",
      endpoint: postCommitEndpoint,
      execution: ExecutionPolicy(retryPolicy: RetryPolicy(maxRetries: 2)),
    )
    do {
      _ = try await LanguageModelSession(model: postCommitModel).respond(to: "Drop mid-stream")
      Issue.record("Expected networkUnavailable without retry after committed output")
    } catch RemoteModelError.networkUnavailable {
      // A normally retryable transport drop must NOT retry once visible output crossed the barrier.
    }
    #expect(postCommitTransport.recordedRequests.count == 1)

    let prematureEOFTransport = StubHTTPTransport([
      .stream(chunks: [Data("event: text\ndata: {\"delta\":\"Cut off\"}\n\n".utf8)])
    ])
    let prematureEOFModel = CustomProtocolModel(
      id: "custom-retry",
      endpoint: try RemoteEndpoint.customProtocol(
        baseURL: try #require(URL(string: "https://custom.example.test/api")),
        authentication: .none,
        transport: prematureEOFTransport,
      ),
      execution: ExecutionPolicy(retryPolicy: RetryPolicy(maxRetries: 2)),
    )
    do {
      _ = try await LanguageModelSession(model: prematureEOFModel).respond(to: "EOF mid-stream")
      Issue.record("Expected responseInterrupted on premature SSE EOF")
    } catch RemoteModelError.responseInterrupted {
      // Expected premature stream EOF error without retry.
    }
    #expect(prematureEOFTransport.recordedRequests.count == 1)
  }

  @Test("Validates structured outputs and tool arguments locally against GenerationSchema after notifying usage")
  func validatesSchemasLocallyAndReportsUsageBeforeFailure() async throws {
    let transport = StubHTTPTransport([
      .json(statusCode: 200, body: #"{"text":"{\"title\":\"Swift\",\"score\":9}","usage":{"input":12,"output":6}}"#),
      .json(statusCode: 200, body: #"{"text":"{\"title\":\"Bad\",\"score\":42}","usage":{"input":11,"output":5}}"#),
      .json(
        statusCode: 200,
        body:
          #"{"tool_calls":[{"id":"bad-1","name":"get_weather","arguments":"{\"city\":123}"}],"usage":{"input":8,"output":4}}"#,
      ),
      .json(
        statusCode: 200,
        body:
          #"{"tool_calls":[{"id":"bad-2","name":"unknown_tool","arguments":"{}"}],"usage":{"input":7,"output":3}}"#,
      ),
    ])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let endpoint = try RemoteEndpoint.customProtocol(
      baseURL: try #require(URL(string: "https://custom.example.test/api")),
      authentication: .none,
      transport: transport,
    )
    let model = CustomProtocolModel(
      id: "custom-schema",
      endpoint: endpoint,
      tokenUsageObserver: { usage in observedUsage.withLock { $0.append(usage) } },
    )

    let valid = try await LanguageModelSession(model: model).respond(to: "Rate Swift", generating: CustomRating.self)
    #expect(valid.content.title == "Swift")
    #expect(valid.content.score == 9)

    let firstRequestBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(firstRequestBody["output_schema"]?["properties"]?["score"]?["maximum"] == .integer(10))

    do {
      _ = try await LanguageModelSession(model: model).respond(to: "Rate badly", generating: CustomRating.self)
      Issue.record("Expected GeneratedContent.ParsingError for @Guide(.range(1...10)) violation")
    } catch is GeneratedContent.ParsingError {
      // Expected local schema validation failure.
    }

    do {
      _ = try await LanguageModelSession(model: model, tools: [CustomWeatherTool()]).respond(to: "Bad args")
      Issue.record("Expected GeneratedContent.ParsingError for invalid tool argument type")
    } catch is GeneratedContent.ParsingError {
      // Expected local tool schema validation failure.
    }

    do {
      _ = try await LanguageModelSession(model: model, tools: [CustomWeatherTool()]).respond(to: "Unknown tool")
      Issue.record("Expected GeneratedContent.ParsingError for disabled/unknown tool name")
    } catch is GeneratedContent.ParsingError {
      // Expected local tool name allowlist validation failure.
    }

    #expect(
      observedUsage.withLock { $0 } == [
        RemoteTokenUsage(inputTokens: 12, outputTokens: 6),
        RemoteTokenUsage(inputTokens: 11, outputTokens: 5),
        RemoteTokenUsage(inputTokens: 8, outputTokens: 4),
        RemoteTokenUsage(inputTokens: 7, outputTokens: 3),
      ]
    )
  }

  @Test("Maps HTTP, config, and embedded SSE failures through Core unified error classification")
  func mapsUnifiedErrorsAcrossHTTPAndSSE() async throws {
    let secretKey = "sk-custom-super-secret-999"
    let transport = StubHTTPTransport([
      .json(statusCode: 429, headers: ["Retry-After": "12"], body: #"{"error":{"message":"Slow down"}}"#),
      .json(
        statusCode: 401,
        body: "{\"error\":{\"code\":\"invalid_api_key\",\"message\":\"Bad key \(secretKey)\"}}",
      ),
      .json(
        statusCode: 400,
        body:
          #"{"error":{"code":"context_length_exceeded","message":"Maximum context length is 8192 tokens, resulted in 9001 tokens"}}"#,
      ),
      .stream(chunks: [
        Data(
          "event: error\ndata: {\"error\":{\"code\":\"content_filter\",\"message\":\"Blocked by safety policy\"}}\n\n"
            .utf8)
      ]),
    ])
    let endpoint = try RemoteEndpoint.customProtocol(
      baseURL: try #require(URL(string: "https://custom.example.test/api")),
      authentication: .apiKey(secretKey),
      transport: transport,
    )

    // Blank model ID fails locally before any HTTP call.
    let blankModel = CustomProtocolModel(id: "   ", endpoint: endpoint)
    do {
      _ = try await LanguageModelSession(model: blankModel).respond(to: "Nope")
      Issue.record("Expected invalidConfiguration for blank model ID")
    } catch RemoteModelError.invalidConfiguration {
      // Expected local validation failure.
    }
    #expect(transport.recordedRequests.isEmpty)

    let model = CustomProtocolModel(
      id: "custom-errors",
      endpoint: endpoint,
      execution: ExecutionPolicy(retryPolicy: .disabled),
    )

    // 1. HTTP 429 -> LanguageModelError.rateLimited
    do {
      _ = try await LanguageModelSession(model: model).respond(to: "Rate limit")
      Issue.record("Expected LanguageModelError.rateLimited")
    } catch LanguageModelError.rateLimited {
      // Expected semantic rate limit error.
    }

    // 2. HTTP 401 -> RemoteModelError.unauthorized with credential redaction
    do {
      _ = try await LanguageModelSession(model: model).respond(to: "Unauthorized")
      Issue.record("Expected RemoteModelError.unauthorized")
    } catch RemoteModelError.unauthorized(let statusCode, let code, let message) {
      #expect(statusCode == 401)
      #expect(code == "invalid_api_key")
      #expect(!message.contains(secretKey))
      #expect(message.contains("<redacted>"))
    }

    // 3. HTTP 400 context overflow -> LanguageModelError.contextSizeExceeded
    do {
      _ = try await LanguageModelSession(model: model).respond(to: "Too long")
      Issue.record("Expected LanguageModelError.contextSizeExceeded")
    } catch LanguageModelError.contextSizeExceeded {
      // Expected semantic context overflow error.
    }

    // 4. Mid-stream SSE error event -> LanguageModelError.guardrailViolation
    do {
      _ = try await LanguageModelSession(model: model).respond(to: "Blocked")
      Issue.record("Expected LanguageModelError.guardrailViolation")
    } catch LanguageModelError.guardrailViolation {
      // Expected semantic guardrail error.
    }

    #expect(transport.recordedRequests.count == 4)
  }
}
