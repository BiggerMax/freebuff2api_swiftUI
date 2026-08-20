import Foundation
import Testing
@testable import FreebuffCore

struct LocalHTTPServerTests {
    @Test
    func servesHealthAndModels() async throws {
        let server = LocalHTTPServer(port: 18987)
        server.start()
        defer { server.stop() }

        try await Task.sleep(for: .milliseconds(100))
        let healthURL = URL(string: "http://127.0.0.1:18987/healthz")!
        let (healthData, healthResponse) = try await URLSession.shared.data(from: healthURL)
        #expect((healthResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: healthData, as: UTF8.self).contains("\"status\":\"ok\""))

        let modelsURL = URL(string: "http://127.0.0.1:18987/v1/models")!
        let (modelsData, modelsResponse) = try await URLSession.shared.data(from: modelsURL)
        #expect((modelsResponse as? HTTPURLResponse)?.statusCode == 200)
        let modelsJSON = String(decoding: modelsData, as: UTF8.self)
        #expect(modelsJSON.contains("mimo/mimo-v2.5"))
        #expect(modelsJSON.contains("deepseek/deepseek-v4-flash"))
    }

    @Test
    func modelsListIsGroupedAndCarriesCapabilities() throws {
        let json = ModelCatalog.modelsListJSON()
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let data = try #require(object["data"] as? [[String: Any]])
        #expect(data.count == ModelCatalog.local.count)

        // Standard tier first, then premium — every model is covered.
        let categories = data.compactMap { $0["category"] as? String }
        #expect(categories == ["standard", "premium", "premium", "premium", "premium", "premium"])
        #expect(data.first?["id"] as? String == "mimo/mimo-v2.5")

        // Capability fields on a premium model.
        let luna = try #require(data.first { ($0["id"] as? String) == "openai/gpt-5.6-luna" })
        #expect(luna["category"] as? String == "premium")
        #expect(luna["category_label"] as? String == "高级")
        #expect(luna["agent"] as? String == "base2-free-luna")
        #expect(luna["streaming"] as? Bool == true)
        #expect(luna["reasoning_efforts"] as? [String] == ["low", "medium", "high", "max"])

        // Standard model carries the tier and an empty reasoning list.
        let mimo = try #require(data.first { ($0["id"] as? String) == "mimo/mimo-v2.5" })
        #expect(mimo["category"] as? String == "standard")
        #expect(mimo["category_label"] as? String == "标准")
        #expect(mimo["reasoning_efforts"] as? [String] == [])

        // glm models are grouped into the premium tier.
        let glm = try #require(data.first { ($0["id"] as? String) == "z-ai/glm-5.2" })
        #expect(glm["category"] as? String == "premium")
    }

    @Test
    func parsesChunkedRequestBody() {
        let server = LocalHTTPServer()
        let payload = #"{"model":"mimo/mimo-v2.5","messages":[{"role":"user","content":"你好"}]}"#
        let chunk = Data(payload.utf8)
        let chunked = Data("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n".utf8)
            + Data(String(chunk.count, radix: 16).utf8) + Data("\r\n".utf8)
            + chunk + Data("\r\n0\r\n\r\n".utf8)

        let request = server.parseRequest(chunked)
        #expect(request != nil)
        #expect(request?.method == "POST")
        #expect(request?.path == "/v1/chat/completions")
        #expect(request?.body == chunk)
    }

    @Test
    func parsesChunkedBodyArrivingInPieces() {
        let server = LocalHTTPServer()
        let payload = "{\"hello\":\"world\"}"
        let header = Data("POST /v1/chat/completions HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let chunk = Data(payload.utf8)
        let chunkFrame = Data(String(chunk.count, radix: 16).utf8) + Data("\r\n".utf8) + chunk + Data("\r\n".utf8)
        let terminator = Data("0\r\n\r\n".utf8)

        // Only the header has arrived so far: the request must not be parsed yet.
        #expect(server.parseRequest(header) == nil)
        // Header + part of a chunk frame: still incomplete.
        #expect(server.parseRequest(header + chunkFrame.prefix(chunkFrame.count - 2)) == nil)
        // The full stream is now available.
        let request = server.parseRequest(header + chunkFrame + terminator)
        #expect(request?.body == chunk)
    }

    @Test
    func parsesChunkedBodyWithTrailers() {
        let server = LocalHTTPServer()
        let payload = "abc"
        let chunked = Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
            + Data("3;ext=1\r\nabc\r\n0\r\nX-Trailer: yes\r\n\r\n".utf8)
        let request = server.parseRequest(chunked)
        #expect(request?.body == Data(payload.utf8))
    }

    @Test
    func rejectsMalformedChunkedBody() {
        let server = LocalHTTPServer()
        let badSize = Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzzz\r\nhello\r\n0\r\n\r\n".utf8)
        #expect(server.parseRequest(badSize) == nil)
        // A chunk declaring more bytes than it delivers must also fail.
        let shortChunk = Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n10\r\nabc\r\n0\r\n\r\n".utf8)
        #expect(server.parseRequest(shortChunk) == nil)
    }
}
