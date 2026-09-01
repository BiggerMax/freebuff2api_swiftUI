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

        let unauthenticated = URLRequest(url: URL(string: "http://127.0.0.1:18988/v1/models")!)
        let (_, unauthenticatedResponse) = try await URLSession.shared.data(for: unauthenticated)
        #expect((unauthenticatedResponse as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test
    func localRequestsDoNotRequireAPIKey() async throws {
        let server = LocalHTTPServer(port: 18986)
        let service = FreebuffService(server: server)
        service.installHTTPHandler()
        await service.configure(apiKey: "custom-local-key-abcdef", tokens: ["secret-auth-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        // Local loopback requests work without Authorization.
        let request = URLRequest(url: URL(string: "http://127.0.0.1:18986/v1/models")!)
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }
}
