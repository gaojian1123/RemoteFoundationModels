import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsWire

@Generable
private struct SampleGuidedReceipt {
    @Guide(description: "Merchant title")
    var merchant: String

    @Guide(description: "Total score from 1 to 10", .range(1...10))
    var score: Int

    @Guide(description: "Optional note")
    var note: String?
}

@Suite("FoundationModels Bridge Helpers")
struct FoundationModelsBridgeTests {
    @Test("Encodes GenerationSchema with x-order, normalizes, creates portableSchema, and validates GuideViolations")
    func bridgesGenerationSchemaAndGuideValidation() throws {
        let rawSchema = try GenerationSchemaBridge.encodeToJSONObject(SampleGuidedReceipt.generationSchema)
        let normalized = SchemaNormalizer.normalize(rawSchema)

        #expect(normalized["x-order"] == nil)
        #expect(normalized["additionalProperties"] == .bool(false))
        #expect(normalized["properties"]?.objectValue?.keys == ["merchant", "score", "note"])
        #expect(normalized["required"] == .array([.string("merchant"), .string("score"), .string("note")]))

        let portable = SchemaNormalizer.portableSchema(from: normalized)
        #expect(portable["properties"]?["score"]?["minimum"] == nil)
        #expect(portable["properties"]?["score"]?["maximum"] == nil)
        let scoreDesc = try #require(portable["properties"]?["score"]?["description"]?.stringValue)
        #expect(scoreDesc.contains("1"))
        #expect(scoreDesc.contains("10"))

        // Valid JSON passes
        try GenerationSchemaBridge.validate(
            jsonString: #"{"merchant":"Cafe","score":8,"note":null}"#,
            against: SampleGuidedReceipt.generationSchema
        )

        // Violating @Guide(.range(1...10)) throws GeneratedContent.ParsingError
        do {
            try GenerationSchemaBridge.validate(
                jsonString: #"{"merchant":"Cafe","score":99,"note":null}"#,
                against: SampleGuidedReceipt.generationSchema
            )
            Issue.record("Expected GeneratedContent.ParsingError")
        } catch let error as GeneratedContent.ParsingError {
            #expect(error.rawContent.contains("99"))
            #expect(error.debugDescription.contains("score"))
        } catch {
            Issue.record("Expected GeneratedContent.ParsingError, got \(error)")
        }
    }

    @Test("Maps WireErrorClassification to Apple LanguageModelError, ParsingError, CancellationError, and RemoteModelError")
    func mapsWireErrorsToFoundationModelsErrors() {
        let rateLimitErr = WireErrorClassification.rateLimited(
            resetDate: Date(timeIntervalSince1970: 1_770_000_000),
            retryAfter: .seconds(5),
            providerCode: "rate_limit_exceeded",
            message: "Too fast"
        ).toFoundationModelsError()
        if case LanguageModelError.rateLimited(let details) = rateLimitErr {
            #expect(details.resetDate == Date(timeIntervalSince1970: 1_770_000_000))
        } else {
            Issue.record("Expected LanguageModelError.rateLimited, got \(rateLimitErr)")
        }

        let quotaErr = WireErrorClassification.remote(
            .quotaExceeded(statusCode: 402, providerCode: "resource_exhausted", message: "Billing needed")
        ).toFoundationModelsError()
        if let remote = quotaErr as? RemoteModelError {
            #expect(remote.isQuotaExhausted == true)
        } else {
            Issue.record("Expected RemoteModelError.quotaExceeded, got \(quotaErr)")
        }

        let cancelledErr = WireErrorClassification.cancelled.toFoundationModelsError()
        #expect(cancelledErr is CancellationError)

        let timeoutErr = WireErrorClassification.timeout(message: "Idle timeout").toFoundationModelsError()
        if case LanguageModelError.timeout = timeoutErr {
            // ok
        } else {
            Issue.record("Expected LanguageModelError.timeout, got \(timeoutErr)")
        }
    }

    @Test("ToolPairing retains only paired tool call and tool output IDs")
    func toolPairingFiltersOrphans() throws {
        let pairedArgs = try GeneratedContent(json: #"{"q":"coffee"}"#)
        let orphanArgs = try GeneratedContent(json: #"{"q":"orphan"}"#)

        let transcript = Transcript(entries: [
            .toolCalls(Transcript.ToolCalls([
                Transcript.ToolCall(id: "call_paired", toolName: "lookup", arguments: pairedArgs),
                Transcript.ToolCall(id: "call_orphan", toolName: "lookup", arguments: orphanArgs),
            ])),
            .toolOutput(Transcript.ToolOutput(
                id: "call_paired",
                toolName: "lookup",
                segments: [.text(.init(content: "ok"))]
            )),
            .toolOutput(Transcript.ToolOutput(
                id: "output_orphan",
                toolName: "lookup",
                segments: [.text(.init(content: "stale"))]
            )),
        ])

        let pairing = ToolPairing(transcript: transcript)
        #expect(pairing.isPaired(callID: "call_paired") == true)
        #expect(pairing.isPaired(callID: "call_orphan") == false)
        #expect(pairing.isPaired(callID: "output_orphan") == false)
        #expect(pairing.pairedIDs == ["call_paired"])
    }

    @Test("CanonicalOrigin normalizes host/protocol case and trailing slashes while preserving case-sensitive model IDs")
    func canonicalOriginNormalizes() throws {
        let a = CanonicalOrigin.make(
            endpointBaseURL: try #require(URL(string: "HTTPS://API.OpenAI.com/v1/?foo=bar#frag")),
            protocolID: "Responses",
            modelID: " ModelA "
        )
        let b = CanonicalOrigin.make(
            endpointBaseURL: try #require(URL(string: "https://api.openai.com/v1")),
            protocolID: "responses",
            modelID: "ModelA"
        )
        let c = CanonicalOrigin.make(
            endpointBaseURL: try #require(URL(string: "https://api.openai.com/v1")),
            protocolID: "responses",
            modelID: "modela"
        )
        #expect(a == b)
        #expect(a == "https://api.openai.com/v1|responses|ModelA")
        #expect(a != c)
        #expect(c == "https://api.openai.com/v1|responses|modela")
    }
}
