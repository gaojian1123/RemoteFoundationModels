import Foundation
import Testing
import RemoteFoundationModelsWire

@Suite("RemoteAuthentication, Policies, and OutboundRequestObserver")
struct AuthenticationAndObserverTests {
    @Test("Resolves all five RemoteAuthentication modes for bearer and Google API key styles")
    func resolvesAllAuthModes() async throws {
        let bearer = try await RemoteAuthentication.apiKey("sk-test-123").resolvedHeaders(style: .bearer)
        #expect(bearer.headers == ["Authorization": "Bearer sk-test-123"])
        #expect(bearer.sensitiveHeaderNames.contains("authorization"))

        let google = try await RemoteAuthentication.apiKeyProvider { "AIza-secret" }.resolvedHeaders(style: .googleAPIKey)
        #expect(google.headers == ["x-goog-api-key": "AIza-secret"])
        #expect(google.sensitiveHeaderNames.contains("x-goog-api-key"))

        let custom = try await RemoteAuthentication.header(name: "api-key") { "azure-key" }.resolvedHeaders(style: .bearer)
        #expect(custom.headers == ["api-key": "azure-key"])
        #expect(custom.sensitiveHeaderNames.contains("api-key"))

        let multi = try await RemoteAuthentication.headersProvider {
            ["X-Tenant": "acme", "X-Proxy-Token": "tok-99"]
        }.resolvedHeaders(style: .bearer)
        #expect(multi.headers["X-Tenant"] == "acme")
        #expect(multi.headers["X-Proxy-Token"] == "tok-99")
        #expect(multi.sensitiveHeaderNames.contains("x-tenant"))
        #expect(multi.sensitiveHeaderNames.contains("x-proxy-token"))

        let none = try await RemoteAuthentication.none.resolvedHeaders(style: .bearer)
        #expect(none.headers.isEmpty)
        #expect(none.sensitiveHeaderNames.isEmpty)
    }

    @Test("Rejects empty or whitespace-only credentials with RemoteModelError.missingCredentials")
    func rejectsEmptyCredentials() async {
        do {
            _ = try await RemoteAuthentication.apiKey("   \n\t ").resolvedHeaders(style: .bearer)
            Issue.record("Expected missingCredentials error")
        } catch let error as RemoteModelError {
            if case .missingCredentials = error {
                #expect(error.isRetryable == false)
            } else {
                Issue.record("Expected missingCredentials, got \(error)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("OutboundRequestSnapshot strips standard and custom authentication headers")
    func outboundObserverStripsAuthHeaders() throws {
        let url = try #require(URL(string: "https://api.example.com/v1/responses"))
        let body = Data(#"{"store":false}"#.utf8)
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Authorization": "Bearer sk-secret",
                "x-goog-api-key": "AIza-secret",
                "X-Custom-Auth": "custom-secret",
                "Content-Type": "application/json",
                "Accept": "text/event-stream",
            ],
            body: body,
            sensitiveHeaderNames: ["x-custom-auth"]
        )

        let snapshot = OutboundRequestSnapshot.sanitized(
            from: request,
            hasImageAttachments: true
        )

        #expect(snapshot.url == url)
        #expect(snapshot.method == "POST")
        #expect(snapshot.hasImageAttachments == true)
        #expect(snapshot.bodyData == body)
        #expect(snapshot.headers["Content-Type"] == "application/json")
        #expect(snapshot.headers["Accept"] == "text/event-stream")
        #expect(snapshot.headers["Authorization"] == nil)
        #expect(snapshot.headers["x-goog-api-key"] == nil)
        #expect(snapshot.headers["X-Custom-Auth"] == nil)
    }

    @Test("Policy defaults enforce privacy-first notStored and providerDefault cache control")
    func policyDefaults() {
        #expect(ServerStoragePolicy.default == .notStored)
        #expect(ImplicitCacheControl.default == .providerDefault)
    }
}
