import Foundation
import Testing
@testable import FreebuffCore

struct FreebuffServiceTests {
    @Test
    func localRoutesServeModelsWithoutAPIKey() async throws {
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

        // 本地回环流量免鉴权（同一台机器的用户即可信主体）。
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

    /// 公网模式（隧道开启）必须校验 API Key：无 Key / 错 Key → 401，正确 Key → 200。
    @Test
    func publicModeRequiresValidAPIKey() async throws {
        let server = LocalHTTPServer(port: 18985)
        let service = FreebuffService(server: server)
        service.installHTTPHandler()
        await service.configure(apiKey: "public-mode-key-12345", tokens: ["test-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))
        await service.setPublicMode(true)

        // 无 Key → 401
        let noKey = URLRequest(url: URL(string: "http://127.0.0.1:18985/v1/models")!)
        let (_, noKeyResponse) = try await URLSession.shared.data(for: noKey)
        #expect((noKeyResponse as? HTTPURLResponse)?.statusCode == 401)

        // 错误 Key → 401
        var wrongKey = URLRequest(url: URL(string: "http://127.0.0.1:18985/v1/models")!)
        wrongKey.setValue("Bearer wrong-key-12345", forHTTPHeaderField: "Authorization")
        let (_, wrongKeyResponse) = try await URLSession.shared.data(for: wrongKey)
        #expect((wrongKeyResponse as? HTTPURLResponse)?.statusCode == 401)

        // 正确 Key（x-api-key 形式）→ 200
        var ok = URLRequest(url: URL(string: "http://127.0.0.1:18985/v1/models")!)
        ok.setValue("public-mode-key-12345", forHTTPHeaderField: "x-api-key")
        let (_, okResponse) = try await URLSession.shared.data(for: ok)
        #expect((okResponse as? HTTPURLResponse)?.statusCode == 200)

        // Anthropic 路径 401 使用 Anthropic 错误形状
        var anthropic = URLRequest(url: URL(string: "http://127.0.0.1:18985/v1/messages")!)
        anthropic.httpMethod = "POST"
        anthropic.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        anthropic.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (anthropicData, anthropicResponse) = try await URLSession.shared.data(for: anthropic)
        #expect((anthropicResponse as? HTTPURLResponse)?.statusCode == 401)
        #expect(String(decoding: anthropicData, as: UTF8.self).contains("authentication_error"))

        // healthz 在公网模式免 Key 免限流
        let health = URLRequest(url: URL(string: "http://127.0.0.1:18985/healthz")!)
        let (_, healthResponse) = try await URLSession.shared.data(for: health)
        #expect((healthResponse as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test
    func escapeJSONEscapesControlCharacters() throws {
        let input = "line1\nline2\t\"quoted\"\\back\u{01}\r"
        let escaped = FreebuffService.escapeJSON(input)
        #expect(!escaped.contains("\n"))
        #expect(!escaped.contains("\t"))
        #expect(!escaped.contains("\r"))
        #expect(escaped.contains("\\n"))
        #expect(escaped.contains("\\t"))
        #expect(escaped.contains("\\r"))
        #expect(escaped.contains("\\\""))
        #expect(escaped.contains("\\\\"))
        #expect(escaped.contains("\\u0001"))
        // 转义结果必须是合法 JSON 字符串，且能还原原文。
        let wrapped = "{\"message\":\"\(escaped)\"}"
        let object = try JSONSerialization.jsonObject(with: Data(wrapped.utf8)) as? [String: String]
        #expect(object?["message"] == input)
    }

    @Test
    func clientMessageTruncatesLongDetails() {
        let error = ServiceError.upstreamStatus(403, String(repeating: "x", count: 1000))
        let message = FreebuffService.clientMessage(for: error)
        #expect(message.count <= 301)
        #expect(message.hasSuffix("…"))
    }
}