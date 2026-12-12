import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import RemoteFoundationModelsWire

@Suite("GeminiInteractions Streaming & Wire Request Contract")
struct GeminiInteractionsStreamingTests {
    @Test("Streams SSE text across byte boundaries, strips auth in observer, and accounts thought tokens into output")
    func streamsTextAndAccountsUsage() async throws {
        let transport = StubHTTPTransport([
            try StubHTTPResponse.sseFixture(
                named: "gemini-text-streaming.sse",
                chunking: .splitUTF8AndCRLF
            ),
        ])

        let observedSnapshots = Mutex<[OutboundRequestSnapshot]>([])
        let model = GeminiInteractionsModel(
            modelID: "gemini-4-hydrogen",
            authentication: .apiKey("gm-test-secret"),
            options: GeminiInteractionsOptions(
                apiVersion: .v1beta,
                storagePolicy: .notStored,
                cacheControl: .providerDefault,
                thinkingSummaries: .auto
            ),
            transport: transport,
            outboundRequestObserver: { snapshot in
                observedSnapshots.withLock { $0.append(snapshot) }
            }
        )

        let initialTranscript = Transcript(entries: [
            .instructions(.init(segments: [.text(.init(content: "First rule."))], toolDefinitions: [])),
            .instructions(.init(segments: [.text(.init(content: "Second rule."))], toolDefinitions: [])),
        ])
        let session = LanguageModelSession(model: model, transcript: initialTranscript)

        let stream = session.streamResponse(
            to: Prompt("Say hello"),
            options: GenerationOptions(
                sampling: .random(top: 40),
                temperature: 0.7,
                maximumResponseTokens: 1024
            ),
            contextOptions: ContextOptions(reasoningLevel: .moderate)
        )

        var partialOutputs: [String] = []
        for try await snapshot in stream {
            partialOutputs.append(snapshot.content)
        }
        let finalResponse = try await stream.collect()

        // Verify incremental streaming snapshots arrived and assembled step.start + step.delta text.
        #expect(partialOutputs.count >= 2)
        #expect(finalResponse.content == "你好，世界！")

        // Verify usage math: output.total = total_output_tokens (15) + total_thought_tokens (35) = 50.
        #expect(finalResponse.usage.input.totalTokenCount == 120)
        #expect(finalResponse.usage.input.cachedTokenCount == 40)
        #expect(finalResponse.usage.output.totalTokenCount == 50)
        #expect(finalResponse.usage.output.reasoningTokenCount == 35)

        // Verify wire HTTP request & headers
        let recorded = transport.recordedRequests
        #expect(recorded.count == 1)
        let req = recorded[0]
        #expect(req.method == "POST")
        #expect(req.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        #expect(req.headers["x-goog-api-key"] == "gm-test-secret")
        #expect(req.headers["Authorization"] == nil)
        #expect(req.headers["Accept"] == "text/event-stream")
        #expect(req.headers["Content-Type"] == "application/json")

        // Verify OutboundRequestObserver stripped auth header
        let snapshots = observedSnapshots.withLock { $0 }
        #expect(snapshots.count == 1)
        #expect(snapshots[0].url == req.url)
        #expect(snapshots[0].hasImageAttachments == false)
        #expect(snapshots[0].headers["x-goog-api-key"] == nil)
        #expect(snapshots[0].headers["Authorization"] == nil)

        // Verify wire JSON body
        let body = try JSONObject.parse(try #require(req.body))
        #expect(body["model"] == .string("gemini-4-hydrogen"))
        #expect(body["store"] == .bool(false))
        #expect(body["stream"] == .bool(true))
        #expect(body["previous_interaction_id"] == nil)
        #expect(body["background"] == nil)
        #expect(body["cache_control"] == nil)
        #expect(body["system_instruction"] == .string("First rule.\n\nSecond rule."))

        let genConfig = try #require(body["generation_config"]?.objectValue)
        #expect(genConfig["thinking_level"] == .string("medium"))
        #expect(genConfig["thinking_summaries"] == .string("auto"))
        #expect(genConfig["max_output_tokens"] == .integer(1024))
        // Deprecated sampling parameters MUST be omitted by default
        #expect(genConfig["temperature"] == nil)
        #expect(genConfig["top_p"] == nil)
        #expect(genConfig["top_k"] == nil)
        #expect(genConfig["stream_function_call_arguments"] == nil)
        #expect(body["tools"] == nil)
        #expect(genConfig["tool_choice"] == nil)
    }

    @Test("Emits cache_control: off, thinking_summaries: none, reasoning levels, and opt-in deprecated sampling")
    func respectsCacheControlThinkingAndDeprecatedSamplingOptIn() async throws {
        let transport = StubHTTPTransport([
            try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
            try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
        ])

        let model = GeminiInteractionsModel(
            modelID: "gemini-2.5-flash",
            authentication: .apiKey("gm-key"),
            options: GeminiInteractionsOptions(
                apiVersion: .v1,
                storagePolicy: .notStored,
                cacheControl: .off,
                thinkingLevel: .low,
                thinkingSummaries: .none,
                sendsDeprecatedSamplingParameters: true
            ),
            transport: transport
        )

        let session = LanguageModelSession(model: model)
        // Request 1: falls back to options.thinkingLevel (.low) and emits temperature + top_k
        _ = try await session.respond(
            to: Prompt("First"),
            options: GenerationOptions(sampling: .random(top: 32), temperature: 0.4)
        )
        // Request 2: overrides thinking_level via ContextOptions.reasoningLevel (.deep -> high) and emits top_p
        _ = try await session.respond(
            to: Prompt("Second"),
            options: GenerationOptions(sampling: .random(probabilityThreshold: 0.9)),
            contextOptions: ContextOptions(reasoningLevel: .deep)
        )

        #expect(transport.recordedRequests.count == 2)
        let req1 = transport.recordedRequests[0]
        #expect(req1.url.absoluteString == "https://generativelanguage.googleapis.com/v1/interactions")
        let body1 = try JSONObject.parse(try #require(req1.body))
        #expect(body1["cache_control"] == .string("off"))
        #expect(body1["store"] == .bool(false))
        let gc1 = try #require(body1["generation_config"]?.objectValue)
        #expect(gc1["thinking_level"] == .string("low"))
        #expect(gc1["thinking_summaries"] == .string("none"))
        #expect(gc1["temperature"] == .double(0.4))
        #expect(gc1["top_k"] == .integer(32))
        #expect(gc1["top_p"] == nil)

        let body2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
        let gc2 = try #require(body2["generation_config"]?.objectValue)
        #expect(gc2["thinking_level"] == .string("high"))
        #expect(gc2["top_p"] == .double(0.9))
    }

    @Test("Handles unary application/json responses gracefully")
    func handlesUnaryJSONResponse() async throws {
        let unaryBody = """
        {
          "id": "int_unary_1",
          "model": "gemini-4-hydrogen",
          "status": "completed",
          "steps": [
            {
              "type": "thought",
              "signature": "SIG_UNARY",
              "summary": [{"type": "text", "text": "Brief thought."}]
            },
            {
              "type": "model_output",
              "content": [{"type": "text", "text": "Unary reply"}]
            }
          ],
          "usage": {
            "total_input_tokens": 20,
            "total_cached_tokens": 5,
            "total_output_tokens": 10,
            "total_thought_tokens": 8
          }
        }
        """
        let transport = StubHTTPTransport([
            StubHTTPResponse.json(statusCode: 200, body: unaryBody),
        ])
        let model = GeminiInteractionsModel(
            modelID: "gemini-4-hydrogen",
            authentication: .apiKey("gm-key"),
            transport: transport
        )
        let session = LanguageModelSession(model: model)
        let response = try await session.respond(to: Prompt("Hello"))
        #expect(response.content == "Unary reply")
        #expect(response.usage.input.totalTokenCount == 20)
        #expect(response.usage.input.cachedTokenCount == 5)
        #expect(response.usage.output.totalTokenCount == 18)
        #expect(response.usage.output.reasoningTokenCount == 8)
    }

    @Test("Throws RemoteModelError.streamInterrupted when stream ends before interaction.completed")
    func throwsStreamInterruptedOnPrematureEOF() async throws {
        let prematureSSE = """
        event: interaction.created
        data: {"event_type":"interaction.created","interaction":{"id":"int_cut","status":"in_progress"}}

        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Partial"}}

        data: [DONE]

        """
        let transport = StubHTTPTransport([
            .stream(
                statusCode: 200,
                headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
                chunks: [Data(prematureSSE.utf8)]
            ),
        ])
        let model = GeminiInteractionsModel(
            modelID: "gemini-4-hydrogen",
            authentication: .apiKey("gm-key"),
            options: GeminiInteractionsOptions(retryPolicy: .disabled),
            transport: transport
        )
        let session = LanguageModelSession(model: model)

        do {
            _ = try await session.respond(to: Prompt("Hi"))
            Issue.record("Expected RemoteModelError.streamInterrupted")
        } catch let error as RemoteModelError {
            if case .streamInterrupted = error {
                // expected
            } else {
                Issue.record("Expected streamInterrupted, got \(error)")
            }
        } catch {
            Issue.record("Expected RemoteModelError.streamInterrupted, got \(error)")
        }
    }
}
