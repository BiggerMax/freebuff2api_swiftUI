import Foundation
import Testing
@testable import FreebuffCore

struct ProtocolAdapterTests {
    @Test
    func anthropicCountTokensDoesNotRequireUpstreamToken() async throws {
        let server = LocalHTTPServer(port: 18989)
        let service = FreebuffService(server: server)
        service.installHTTPHandler()
        await service.configure(apiKey: "adapter-test-key", tokens: [])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:18989/v1/messages/count_tokens")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"system\":\"Be concise\",\"messages\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"call_1\",\"name\":\"lookup\",\"input\":{\"q\":\"swift\"}}]},{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"call_1\",\"content\":\"result\"}]}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer adapter-test-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("input_tokens"))
    }

    @Test
    func anthropicAuthenticationUsesAnthropicErrorShape() async throws {
        let server = LocalHTTPServer(port: 18990)
        let service = FreebuffService(server: server)
        service.installHTTPHandler()
        await service.configure(apiKey: "adapter-test-key", tokens: [])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:18990/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 502)
        #expect(String(decoding: data, as: UTF8.self).contains("api_error"))
    }
}
