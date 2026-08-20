import Foundation
import Testing
@testable import FreebuffCore

struct FreebuffServiceTests {
    @Test
    func routesAuthenticateAndServeModels() async throws {
        let server = LocalHTTPServer(port: 18988)
        let service = FreebuffService(server: server)
        service.installHTTPHandler()
        await service.configure(apiKey: "local-test-key", tokens: ["test-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }

        try await Task.sleep(for: .milliseconds(100))
        let healthURL = URL(string: "http://127.0.0.1:18988/healthz")!
        let (_, healthResponse) = try await URLSession.shared.data(from: healthURL)
        #expect((healthResponse as? HTTPURLResponse)?.statusCode == 200)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:18988/v1/models")!)
        request.setValue("Bearer local-test-key", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("mimo/mimo-v2.5"))
        #expect(String(decoding: data, as: UTF8.self).contains("deepseek/deepseek-v4-flash"))

        let unauthorized = URLRequest(url: URL(string: "http://127.0.0.1:18988/v1/models")!)
        let (_, unauthorizedResponse) = try await URLSession.shared.data(for: unauthorized)
        #expect((unauthorizedResponse as? HTTPURLResponse)?.statusCode == 401)
    }

    @Test
    func customAPIKeyAuthorizesButAuthTokenDoesNot() async throws {
        let server = LocalHTTPServer(port: 18986)
        let service = FreebuffService(server: server)
        service.installHTTPHandler()
        await service.configure(apiKey: "custom-local-key-abcdef", tokens: ["secret-auth-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        // The Freebuff authToken must never be accepted as the local API key.
        var withAuthToken = URLRequest(url: URL(string: "http://127.0.0.1:18986/v1/models")!)
        withAuthToken.setValue("Bearer secret-auth-token-123456", forHTTPHeaderField: "Authorization")
        let (_, authTokenResponse) = try await URLSession.shared.data(for: withAuthToken)
        #expect((authTokenResponse as? HTTPURLResponse)?.statusCode == 401)

        // Only the customized local key is accepted.
        var withCustomKey = URLRequest(url: URL(string: "http://127.0.0.1:18986/v1/models")!)
        withCustomKey.setValue("Bearer custom-local-key-abcdef", forHTTPHeaderField: "Authorization")
        let (_, customKeyResponse) = try await URLSession.shared.data(for: withCustomKey)
        #expect((customKeyResponse as? HTTPURLResponse)?.statusCode == 200)
    }
}
