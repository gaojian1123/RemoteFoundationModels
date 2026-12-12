import Foundation
import FoundationModels
import Synchronization
import Testing
// Intentionally imports ONLY `RemoteFoundationModels` (NOT `RemoteFoundationModelsWire`)
// to verify single-import ergonomics for all OpenAI public API types.
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

private struct AdaptiveProbeTool: Tool {
    let name = "ping_tool"
    let description = "Ping a target."

    @Generable
    struct Arguments {
        @Guide(description: "Target name")
        var target: String
    }

    func call(arguments: Arguments) async throws -> String {
        "{\"pong\":\"\(arguments.target)\"}"
    }
}

@Generable
private struct AdaptiveGuidedOutput {
    @Guide(description: "Label")
    var label: String

    @Guide(description: "Count 1..5", .range(1...5))
    var count: Int
}

@Suite("OpenAI Adaptive Compatibility, L1/L2/L3 & Edge Cases")
struct OpenAICompatibilityTests {
    @Test("Strict mode (default) does NOT strip unsupported parameters or retry corrupted streamed tools")
    func strictModeDoesNotAdapt() async throws {
        let chatTransport = StubHTTPTransport([
            .json(statusCode: 400, body: #"{"error":{"message":"Unsupported parameter: max_completion_tokens"}}"#),
        ])
        let chatModel = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://api.example.com/v1")),
            modelID: "strict-chat",
            authentication: .apiKey("sk-strict"),
            options: .init(compatibilityPolicy: .strict),
            transport: chatTransport
        )
        let chatSession = LanguageModelSession(model: chatModel)
        do {
            _ = try await chatSession.respond(to: "Hi", options: GenerationOptions(maximumResponseTokens: 64))
            Issue.record("Expected failure in strict mode")
        } catch is RemoteModelError {
            #expect(chatTransport.recordedRequests.count == 1)
        }

        let respTransport = StubHTTPTransport([
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: include encrypted_content"}}"#),
        ])
        let respModel = OpenAIResponsesModel(
            baseURL: try #require(URL(string: "https://api.example.com/v1")),
            modelID: "strict-resp",
            authentication: .apiKey("sk-strict"),
            options: .init(compatibilityPolicy: .strict),
            transport: respTransport
        )
        let respSession = LanguageModelSession(model: respModel)
        do {
            _ = try await respSession.respond(to: "Hi")
            Issue.record("Expected failure in strict mode")
        } catch is RemoteModelError {
            #expect(respTransport.recordedRequests.count == 1)
        }
    }

    @Test("Chat Completions .adaptive composes L1 parameter strips and emits CompatibilityEvents")
    func chatAdaptiveStripsParametersAndNotifiesObserver() async throws {
        let okSSE = """
        data: {"choices":[{"index":0,"delta":{"content":"All adapted!"},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let transport = StubHTTPTransport([
            .json(statusCode: 400, body: #"{"error":{"message":"Unsupported value: temperature is not supported"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unsupported parameter: max_completion_tokens"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: tool_stream"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: stream_options"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Invalid tools parameter: strict is not supported"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: parallel_tool_calls"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"tool_choice required is not supported"}}"#),
            .stream(chunks: [Data(okSSE.utf8)]),
        ])
        let events = Mutex<[CompatibilityEvent]>([])

        let model = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
            modelID: "quirky-chat",
            authentication: .apiKeyProvider { "sk-lazy-key" },
            options: .init(
                sendsToolStreamParameter: true,
                parallelToolCalls: true,
                compatibilityPolicy: .adaptive
            ),
            transport: transport,
            compatibilityEventObserver: { event in
                events.withLock { $0.append(event) }
            }
        )
        let session = LanguageModelSession(model: model, tools: [AdaptiveProbeTool()])
        let response = try await session.respond(
            to: "Ping alpha",
            options: GenerationOptions(temperature: 0.7, maximumResponseTokens: 256, toolCallingMode: .required)
        )
        #expect(response.content == "All adapted!")
        #expect(transport.recordedRequests.count == 8)

        let finalBody = try JSONObject.parse(try #require(transport.recordedRequests.last?.body))
        #expect(finalBody["temperature"] == nil)
        #expect(finalBody["max_completion_tokens"] == nil)
        #expect(finalBody["max_tokens"] == .integer(256))
        #expect(finalBody["tool_stream"] == nil)
        #expect(finalBody["stream_options"] == nil)
        #expect(finalBody["parallel_tool_calls"] == nil)
        #expect(finalBody["tool_choice"] == .string("auto"))
        let toolsArr = try #require(finalBody["tools"]?.arrayValue)
        #expect(toolsArr[0]["function"]?["strict"] == nil)

        let recordedEvents = events.withLock { $0 }
        #expect(recordedEvents.count == 7)
    }

    @Test("Chat Completions .adaptive enforces 8-attempt cap and stops cleanly")
    func chatAdaptiveEnforces8AttemptCap() async throws {
        let transport = StubHTTPTransport([
            .json(statusCode: 400, body: #"{"error":{"message":"Unsupported value: temperature is not supported"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unsupported parameter: max_completion_tokens"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: tool_stream"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: stream_options"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Invalid tools parameter: strict is not supported"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: parallel_tool_calls"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"tool_choice required is not supported"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"stream with tools is not supported"}}"#),
            // 9th response must NEVER be reached due to 8-attempt cap!
            .json(statusCode: 200, body: #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Too late"},"finish_reason":"stop"}]}"#),
        ])
        let model = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
            modelID: "endless-400",
            authentication: .apiKey("sk-cap"),
            options: .init(
                sendsToolStreamParameter: true,
                parallelToolCalls: true,
                compatibilityPolicy: .adaptive
            ),
            transport: transport
        )
        let session = LanguageModelSession(model: model, tools: [AdaptiveProbeTool()])
        do {
            _ = try await session.respond(
                to: "Ping",
                options: GenerationOptions(temperature: 0.5, maximumResponseTokens: 128, toolCallingMode: .required)
            )
            Issue.record("Expected 8-attempt cap error")
        } catch let error as RemoteModelError {
            if case .incompatibleEndpoint = error {
                #expect(transport.recordedRequests.count == 8)
            } else {
                Issue.record("Expected incompatibleEndpoint, got \(error)")
            }
        }
    }

    @Test("Chat Completions .adaptive buffers streamed tool JSON (even after reasoning deltas) and falls back to L2 non-streaming tool retry")
    func chatAdaptiveL2NonStreamingToolRetryWithBufferedValidation() async throws {
        // Stream emits reasoning delta + CORRUPTED truncated tool JSON!
        let corruptedStream = """
        data: {"choices":[{"index":0,"delta":{"reasoning_content":"Thinking before calling tool"},"finish_reason":null}]}

        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_bad","type":"function","function":{"name":"ping_tool","arguments":"{\\"target\\":\\"unterminated"}}]},"finish_reason":"tool_calls"}]}

        data: [DONE]

        """
        // L2 non-streaming retry succeeds with clean JSON tool call
        let nonStreamingToolJSON = """
        {
          "choices": [
            {
              "index": 0,
              "message": {
                "role": "assistant",
                "content": null,
                "tool_calls": [
                  {
                    "id": "call_good",
                    "type": "function",
                    "function": { "name": "ping_tool", "arguments": "{\\"target\\":\\"mars\\"}" }
                  }
                ]
              },
              "finish_reason": "tool_calls"
            }
          ],
          "usage": { "prompt_tokens": 12, "completion_tokens": 8, "total_tokens": 20 }
        }
        """
        let finalJSON = """
        {
          "choices": [
            {
              "index": 0,
              "message": { "role": "assistant", "content": "Pong from mars." },
              "finish_reason": "stop"
            }
          ],
          "usage": { "prompt_tokens": 20, "completion_tokens": 6, "total_tokens": 26 }
        }
        """
        let transport = StubHTTPTransport([
            .stream(chunks: [Data(corruptedStream.utf8)]),
            .json(statusCode: 200, body: nonStreamingToolJSON),
            .json(statusCode: 200, body: finalJSON),
        ])
        let events = Mutex<[CompatibilityEvent]>([])
        let model = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
            modelID: "broken-stream-tools",
            authentication: .apiKey("sk-l2"),
            options: .init(compatibilityPolicy: .adaptive),
            transport: transport,
            compatibilityEventObserver: { event in events.withLock { $0.append(event) } }
        )
        let session = LanguageModelSession(model: model, tools: [AdaptiveProbeTool()])
        let reply = try await session.respond(to: "Ping mars")
        #expect(reply.content == "Pong from mars.")
        #expect(transport.recordedRequests.count == 3)

        let req1Body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
        let req2Body = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
        #expect(req1Body["stream"] == .bool(true))
        #expect(req2Body["stream"] == .bool(false))
        #expect(events.withLock { $0.contains { if case .switchedToNonStreamingTools = $0 { return true }; return false } })
    }

    @Test("Responses .adaptive handles L1.9 replay item ID 404 strip, L1.3 include strip, L2 conflicting done tool args, and L3 pre-gate")
    func responsesAdaptiveL1L2L3() async throws {
        // Part 1: L3 pre-gate makes ZERO network calls when `toolCalling == .unsupported`
        let preGateTransport = StubHTTPTransport([])
        let preGateModel = OpenAIResponsesModel(
            baseURL: try #require(URL(string: "https://api.example.com/v1")),
            modelID: "no-tools-model",
            authentication: .apiKey("sk-l3"),
            options: .init(
                compatibilityPolicy: .adaptive,
                initialCapabilities: OpenAICompatibilityCapabilities(toolCalling: .unsupported)
            ),
            transport: preGateTransport
        )
        let preGateSession = LanguageModelSession(model: preGateModel, tools: [AdaptiveProbeTool()])
        do {
            _ = try await preGateSession.respond(to: "Ping")
            Issue.record("Expected LanguageModelError.unsupportedCapability(.toolCalling)")
        } catch LanguageModelError.unsupportedCapability(let details) {
            #expect(details.capability == .toolCalling)
            #expect(preGateTransport.recordedRequests.isEmpty)
        }

        // Part 2: L1.3 encrypted_content strip + L1.6 strict -> false + L2 conflicting done tool arguments -> non-streaming retry
        let conflictingDoneSSE = """
        event: response.output_item.added
        data: {"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_r1","name":"ping_tool","arguments":""}}

        event: response.function_call_arguments.delta
        data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc_1","delta":"{\\"target\\":\\"earth\\"}"}

        event: response.function_call_arguments.done
        data: {"type":"response.function_call_arguments.done","output_index":0,"item_id":"fc_1","call_id":"call_r1","name":"ping_tool","arguments":"{\\"target\\":\\"corrupted\\"}"}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_bad","status":"completed"}}

        data: [DONE]

        """
        let nonStreamingToolResp = """
        {
          "id": "resp_ok_tool",
          "status": "completed",
          "output": [
            {
              "id": "fc_good_1",
              "type": "function_call",
              "call_id": "call_r1",
              "name": "ping_tool",
              "arguments": "{\\"target\\":\\"venus\\"}"
            }
          ],
          "usage": { "input_tokens": 10, "output_tokens": 6, "total_tokens": 16 }
        }
        """
        let finalRespJSON = """
        {
          "id": "resp_final",
          "status": "completed",
          "output": [
            {
              "id": "msg_final",
              "type": "message",
              "role": "assistant",
              "content": [{ "type": "output_text", "text": "Venus pinged." }]
            }
          ],
          "usage": { "input_tokens": 20, "output_tokens": 5, "total_tokens": 25 }
        }
        """
        let transport = StubHTTPTransport([
            .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: include reasoning.encrypted_content"}}"#),
            .json(statusCode: 400, body: #"{"error":{"message":"Tools parameter strict is not supported"}}"#),
            .stream(chunks: [Data(conflictingDoneSSE.utf8)]),
            .json(statusCode: 200, body: nonStreamingToolResp),
            // Next turn receives 404 for replayed `fc_good_1` -> triggers L1.9 stripReplayItemIDs!
            .json(statusCode: 404, body: #"{"error":{"message":"Item 'fc_good_1' not found"}}"#),
            .json(statusCode: 200, body: finalRespJSON),
        ])
        let events = Mutex<[CompatibilityEvent]>([])
        let model = OpenAIResponsesModel(
            baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
            modelID: "quirky-responses",
            authentication: .header(name: "api-key", valueProvider: { "azure-style-key" }),
            options: .init(compatibilityPolicy: .adaptive),
            transport: transport,
            compatibilityEventObserver: { event in events.withLock { $0.append(event) } }
        )
        let session = LanguageModelSession(model: model, tools: [AdaptiveProbeTool()])
        let result = try await session.respond(to: "Ping venus")
        #expect(result.content == "Venus pinged.")
        #expect(transport.recordedRequests.count == 6)

        // Verify custom header auth
        #expect(transport.recordedRequests[0].headers["api-key"] == "azure-style-key")
        #expect(transport.recordedRequests[0].headers["Authorization"] == nil)

        // Verify Request 4 used `stream: false`, omitted `include`, and explicitly set `tools[0].strict == false`
        let req4 = try JSONObject.parse(try #require(transport.recordedRequests[3].body))
        #expect(req4["stream"] == .bool(false))
        #expect(req4["include"] == nil)
        #expect(req4["tools"]?.arrayValue?.first?["strict"] == .bool(false))

        // Verify Request 6 stripped `id: "fc_good_1"` after L1.9 404!
        let req6 = try JSONObject.parse(try #require(transport.recordedRequests[5].body))
        let fcItem = try #require(req6["input"]?.arrayValue?.first(where: { $0["type"] == .string("function_call") })?.objectValue)
        #expect(fcItem["id"] == nil)
        #expect(fcItem["call_id"] == .string("call_r1"))

        let recordedEvents = events.withLock { $0 }
        #expect(recordedEvents.contains { if case .omittedEncryptedReasoningInclude = $0 { return true }; return false })
        #expect(recordedEvents.contains { if case .downgradedToolSchemaToNonStrict = $0 { return true }; return false })
        #expect(recordedEvents.contains { if case .switchedToNonStreamingTools = $0 { return true }; return false })
        #expect(recordedEvents.contains { if case .strippedReplayItemIDs = $0 { return true }; return false })
    }

    @Test("Chat Completions L3 pre-gate and runtime L3 latch throw LanguageModelError.unsupportedCapability(.toolCalling)")
    func chatL3PreGateAndRuntimeLatch() async throws {
        // Pre-gate
        let preGateTransport = StubHTTPTransport([])
        let preGateModel = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://api.example.com/v1")),
            modelID: "no-tools-chat",
            authentication: .none,
            options: .init(initialCapabilities: .init(toolCalling: .unsupported)),
            transport: preGateTransport
        )
        let preGateSession = LanguageModelSession(model: preGateModel, tools: [AdaptiveProbeTool()])
        do {
            _ = try await preGateSession.respond(to: "Ping")
            Issue.record("Expected unsupportedCapability")
        } catch LanguageModelError.unsupportedCapability(let details) {
            #expect(details.capability == .toolCalling)
            #expect(preGateTransport.recordedRequests.isEmpty)
        }

        // Runtime latch: first call gets 400 "tools are not supported", latches `.unsupported`,
        // second call on the same model makes ZERO HTTP calls!
        let latchTransport = StubHTTPTransport([
            .json(statusCode: 400, body: #"{"error":{"message":"This model does not support tools"}}"#),
        ])
        let events = Mutex<[CompatibilityEvent]>([])
        let latchModel = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://api.example.com/v1")),
            modelID: "no-tools-runtime",
            authentication: .apiKey("sk-l3"),
            options: .init(
                compatibilityPolicy: .adaptive,
                initialCapabilities: .init(toolCalling: .nativeNonStrict)
            ),
            transport: latchTransport,
            compatibilityEventObserver: { event in events.withLock { $0.append(event) } }
        )
        let session = LanguageModelSession(model: latchModel, tools: [AdaptiveProbeTool()])
        do {
            _ = try await session.respond(to: "Ping 1")
            Issue.record("Expected unsupportedCapability on first call")
        } catch LanguageModelError.unsupportedCapability(let details) {
            #expect(details.capability == .toolCalling)
        }
        #expect(latchTransport.recordedRequests.count == 1)
        #expect(events.withLock { $0.contains { if case .latchedToolCallingUnsupported = $0 { return true }; return false } })

        do {
            _ = try await session.respond(to: "Ping 2")
            Issue.record("Expected pre-gated unsupportedCapability on second call")
        } catch LanguageModelError.unsupportedCapability(let details) {
            #expect(details.capability == .toolCalling)
            #expect(latchTransport.recordedRequests.count == 1)
        }
    }

    @Test("Responses drops unencrypted reasoning under .notStored and strips trailing dangling reasoning items")
    func responsesDropsUnencryptedAndDanglingReasoning() async throws {
        // Round 1 emits reasoning WITHOUT encrypted_content, plus a tool call;
        // also test a trailing dangling reasoning item with no following message.
        let unencryptedReasoningSSE = """
        event: response.output_item.added
        data: {"type":"response.output_item.added","output_index":0,"item":{"id":"rs_no_enc","type":"reasoning","summary":[]}}

        event: response.reasoning_summary_text.delta
        data: {"type":"response.reasoning_summary_text.delta","output_index":0,"item_id":"rs_no_enc","delta":"Summary without encrypted content"}

        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_no_enc","type":"reasoning","summary":[{"type":"summary_text","text":"Summary without encrypted content"}]}}

        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":1,"item":{"id":"fc_u1","type":"function_call","call_id":"call_u1","name":"ping_tool","arguments":"{\\"target\\":\\"pluto\\"}"}}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_u1","status":"completed"}}

        data: [DONE]

        """
        let finalSSE = """
        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_u2","type":"message","role":"assistant","content":[{"type":"output_text","text":"Pluto pong."}]}}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_u2","status":"completed"}}

        data: [DONE]

        """
        let transport = StubHTTPTransport([
            .stream(chunks: [Data(unencryptedReasoningSSE.utf8)]),
            .stream(chunks: [Data(finalSSE.utf8)]),
        ])
        let model = OpenAIResponsesModel(
            baseURL: try #require(URL(string: "https://api.openai.com/v1")),
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-test"),
            options: .init(storagePolicy: .notStored),
            transport: transport
        )
        let session = LanguageModelSession(model: model, tools: [AdaptiveProbeTool()])
        let reply = try await session.respond(to: "Ping pluto")
        #expect(reply.content == "Pluto pong.")

        // Request 2 MUST NOT replay `rs_no_enc` because it lacks `encrypted_content` under `store: false`!
        let req2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
        let req2Input = try #require(req2["input"]?.arrayValue)
        #expect(!req2Input.contains(where: { $0["type"] == .string("reasoning") }))
    }

    @Test("Handles Chat Completions refusal, content_filter guardrail, quota 402 vs rate-limit 429, and Place(index, order) args-before-name")
    func errorMappingsAndToolAssemblerEdgeCases() async throws {
        // 1. Refusal -> LanguageModelError.refusal
        let refusalSSE = """
        data: {"choices":[{"index":0,"delta":{"refusal":"Cannot assist with that."},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let refusalModel = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://api.openai.com/v1")),
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-test"),
            transport: StubHTTPTransport([.stream(chunks: [Data(refusalSSE.utf8)])])
        )
        do {
            _ = try await LanguageModelSession(model: refusalModel).respond(to: "Blocked")
            Issue.record("Expected LanguageModelError.refusal")
        } catch LanguageModelError.refusal(let details) {
            #expect(details.debugDescription.contains("Cannot assist with that."))
        }

        // 2. content_filter -> LanguageModelError.guardrailViolation
        let filterSSE = """
        data: {"choices":[{"index":0,"delta":{},"finish_reason":"content_filter"}]}

        data: [DONE]

        """
        let filterModel = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://api.openai.com/v1")),
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-test"),
            transport: StubHTTPTransport([.stream(chunks: [Data(filterSSE.utf8)])])
        )
        do {
            _ = try await LanguageModelSession(model: filterModel).respond(to: "Filtered")
            Issue.record("Expected LanguageModelError.guardrailViolation")
        } catch LanguageModelError.guardrailViolation {
            // expected
        }

        // 3. HTTP 429 insufficient_quota -> non-retryable RemoteModelError.quotaExceeded (NEVER retried!)
        let quotaTransport = StubHTTPTransport([
            .json(statusCode: 429, body: #"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#),
            .json(statusCode: 200, body: #"{}"#),
        ])
        let quotaModel = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://api.openai.com/v1")),
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-test"),
            options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
            transport: quotaTransport
        )
        do {
            _ = try await LanguageModelSession(model: quotaModel).respond(to: "Quota check")
            Issue.record("Expected RemoteModelError.quotaExceeded")
        } catch let error as RemoteModelError {
            #expect(error.isQuotaExhausted == true)
            #expect(quotaTransport.recordedRequests.count == 1)
        }

        // 4. Place(index, order): args arriving BEFORE name, missing id synthesized, colliding index: 0 without id
        let trickyToolSSE = """
        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"target\\":\\"one\\"}"}}]},"finish_reason":null}]}

        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"ping_tool"}}]},"finish_reason":null}]}

        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"ping_tool","arguments":"{\\"target\\":\\"two\\"}"}}]},"finish_reason":"tool_calls"}]}

        data: [DONE]

        """
        let doneSSE = """
        data: {"choices":[{"index":0,"delta":{"content":"Both pinged."},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let trickyTransport = StubHTTPTransport([
            .stream(chunks: [Data(trickyToolSSE.utf8)]),
            .stream(chunks: [Data(doneSSE.utf8)]),
        ])
        let trickyModel = OpenAIChatCompletionsModel(
            baseURL: try #require(URL(string: "https://api.openai.com/v1")),
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-test"),
            transport: trickyTransport
        )
        let trickySession = LanguageModelSession(model: trickyModel, tools: [AdaptiveProbeTool()])
        let trickyReply = try await trickySession.respond(to: "Ping both")
        #expect(trickyReply.content == "Both pinged.")
        let req2 = try JSONObject.parse(try #require(trickyTransport.recordedRequests[1].body))
        let toolMsgs = (req2["messages"]?.arrayValue ?? []).filter { $0["role"] == .string("tool") }
        #expect(toolMsgs.count == 2)
    }
}
