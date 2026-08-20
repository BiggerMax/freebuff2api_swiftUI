import Foundation
import Testing
@testable import FreebuffCore

private actor SessionMockState {
    private var didDelete = false

    func markDeleted() {
        didDelete = true
    }

    func canCreateNewSession() -> Bool {
        didDelete
    }
}

private actor IdleSessionMockState {
    private var deleted = false
    private var postCount = 0

    func markDeleted() {
        deleted = true
    }

    func isDeleted() -> Bool {
        deleted
    }

    func recordPost() {
        postCount += 1
    }

    func posts() -> Int {
        postCount
    }
}

struct UpstreamMockTests {
    @Test
    func convertsUpstreamToolCallsToAnthropicResponse() async throws {
        func sse(_ object: [String: Any]) -> Data {
            let json = try! JSONSerialization.data(withJSONObject: object)
            return Data("data: \(String(decoding: json, as: UTF8.self))\n\n".utf8)
        }

        let chunks = [
            sse(["choices": [["delta": ["content": "lookup result"]]]]),
            sse(["choices": [["delta": ["tool_calls": [[
                "index": 0,
                "id": "call_1",
                "function": ["name": "lookup", "arguments": "{\"q\":\"swift\""]
            ]]]]]]),
            sse(["choices": [["delta": ["tool_calls": [[
                "index": 0,
                "function": ["arguments": "}"]
            ]]]]]]),
        ]
        let upstream = LocalHTTPServer(port: 18991)
        let sessionState = SessionMockState()
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                if request.method == "GET" {
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-glm\",\"model\":\"z-ai/glm-5.2\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                }
                if request.method == "DELETE" {
                    await sessionState.markDeleted()
                    return .text(status: 200, body: "{\"status\":\"deleted\"}")
                }
                if request.method == "POST" {
                    guard await sessionState.canCreateNewSession() else {
                        return .text(status: 409, body: "{\"status\":\"model_locked\"}")
                    }
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-1\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                }
                return .text(status: 404, body: "{\"status\":\"none\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-1\"}")
            case "/api/v1/chat/completions":
                let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                guard payload?["model"] as? String == "mimo/mimo-v2.5" else {
                    return .text(status: 404, body: "{\"error\":\"unknown model\"}")
                }
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        for chunk in chunks { continuation.yield(chunk) }
                        continuation.yield(Data("data: [DONE]\n\n".utf8))
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 18992)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:18991")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:18992/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"claude-sonnet-4-20250514\",\"max_tokens\":100,\"messages\":[{\"role\":\"user\",\"content\":\"find swift\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(text.contains("tool_use"))
        #expect(text.contains("call_1"))
        #expect(text.contains("lookup"))
    }

    @Test
    func sendsEndTurnSignatureForLunaToolRequests() async throws {
        let upstream = LocalHTTPServer(port: 18994)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-luna\",\"model\":\"openai/gpt-5.6-luna\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-luna\"}")
            case "/api/v1/chat/completions":
                guard let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                      payload["model"] as? String == "openai/gpt-5.6-luna",
                      let tools = payload["tools"] as? [[String: Any]],
                      tools.contains(where: { ($0["function"] as? [String: Any])?["name"] as? String == "end_turn" })
                else {
                    return .text(status: 404, body: "{\"error\":\"missing end_turn signature\"}")
                }
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"luna tool signature ok\"}}]}\n\n"
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(chunk.utf8))
                        continuation.yield(Data("data: [DONE]\n\n".utf8))
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 18995)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:18994")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:18995/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("""
        {"model":"openai/gpt-5.6-luna","stream":false,"messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"bash","parameters":{"type":"object","properties":{}}}}]}
        """.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(text.contains("luna tool signature ok"))
    }

    @Test
    func translatesResponsesToolsToChatFormat() async throws {
        let upstream = LocalHTTPServer(port: 18996)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-mimo\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-mimo\"}")
            case "/api/v1/chat/completions":
                guard let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                      let tools = payload["tools"] as? [[String: Any]],
                      tools.contains(where: { ($0["function"] as? [String: Any])?["name"] as? String == "search" })
                else {
                    return .text(status: 404, body: "{\"error\":\"tools not translated\"}")
                }
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"responses tools ok\"}}]}\n\n"
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(chunk.utf8))
                        continuation.yield(Data("data: [DONE]\n\n".utf8))
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 18997)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:18996")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:18997/v1/responses")!)
        request.httpMethod = "POST"
        request.httpBody = Data("""
        {"model":"mimo/mimo-v2.5","stream":false,"input":"hi","tools":[{"type":"function","name":"search","description":"Search","parameters":{"type":"object","properties":{}}}]}
        """.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(text.contains("responses tools ok"))
    }

    @Test
    func responsesStreamAnnouncesItemsBeforeDeltas() async throws {
        let upstream = LocalHTTPServer(port: 19004)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-stream\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-stream\"}")
            case "/api/v1/chat/completions":
                let chunks = [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n",
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"cmd\\\":\\\"ls\\\"}\"}}]}}]}\n\n",
                    "data: [DONE]\n\n",
                ]
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        for chunk in chunks {
                            continuation.yield(Data(chunk.utf8))
                        }
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19005)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19004")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19005/v1/responses")!)
        request.httpMethod = "POST"
        request.httpBody = Data("""
        {"model":"mimo/mimo-v2.5","stream":true,"input":"hi","tools":[{"type":"function","name":"bash","description":"Run a command","parameters":{"type":"object","properties":{}}}]}
        """.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let text = String(decoding: data, as: UTF8.self)

        // Codex discards output_text.delta unless an item and part were
        // announced first — assert the full required sequence is present.
        #expect(text.contains("event: response.created"))
        #expect(text.contains("event: response.output_item.added"))
        #expect(text.contains("event: response.content_part.added"))
        #expect(text.contains("event: response.output_text.delta"))
        #expect(text.contains("event: response.output_text.done"))
        #expect(text.contains("event: response.content_part.done"))
        #expect(text.contains("event: response.output_item.done"))
        #expect(text.contains("event: response.completed"))
        // Deltas must carry an item_id pointing at the announced item.
        #expect(text.contains("\"item_id\":\"msg_"))
        // Function-call streaming is announced and deltas reference its item.
        #expect(text.contains("\"type\":\"function_call\""))
        #expect(text.contains("event: response.function_call_arguments.delta"))
        #expect(text.contains("\"item_id\":\"fc_"))

        // Ordering: item added -> part added -> delta -> part done -> item done -> completed.
        let addedIndex = text.range(of: "event: response.output_item.added")!.lowerBound
        let partIndex = text.range(of: "event: response.content_part.added")!.lowerBound
        let deltaIndex = text.range(of: "event: response.output_text.delta")!.lowerBound
        let doneIndex = text.range(of: "event: response.output_item.done")!.lowerBound
        let completedIndex = text.range(of: "event: response.completed")!.lowerBound
        #expect(addedIndex < partIndex)
        #expect(partIndex < deltaIndex)
        #expect(deltaIndex < doneIndex)
        #expect(doneIndex < completedIndex)
        // The text delta content arrives intact.
        #expect(text.contains("\\\"你好\\\"") || text.contains("你好"))
    }

    @Test
    func reapsIdleSessionsToFreeAccountSlot() async throws {
        let state = IdleSessionMockState()
        let upstream = LocalHTTPServer(port: 18998)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                switch request.method {
                case "DELETE":
                    await state.markDeleted()
                    return .text(status: 200, body: "{\"status\":\"deleted\"}")
                case "GET":
                    if await state.isDeleted() {
                        return .text(status: 200, body: "{\"status\":\"none\"}")
                    }
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-idle\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                case "POST":
                    await state.recordPost()
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-fresh\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                default:
                    return .text(status: 404, body: "{}")
                }
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-idle\"}")
            case "/api/v1/chat/completions":
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"reaped ok\"}}]}\n\n"
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(chunk.utf8))
                        continuation.yield(Data("data: [DONE]\n\n".utf8))
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 18999)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:18998")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendChat() async throws -> String {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:18999/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            return String(decoding: data, as: UTF8.self)
        }

        let started = Date()
        let first = try await sendChat()
        #expect(first.contains("reaped ok"))
        // The first request reused the existing active session, no new one created.
        #expect(await state.posts() == 0)

        // Simulate the periodic reaper firing after the session went idle.
        await service.reapIdleSessions(now: started.addingTimeInterval(31 * 60))
        #expect(await state.isDeleted())

        // A fresh request creates a new session instead of reusing the reaped one.
        let second = try await sendChat()
        #expect(second.contains("reaped ok"))
        #expect(await state.posts() == 1)
    }

    @Test
    func releasesAllSessionsOnExit() async throws {
        let state = IdleSessionMockState()
        let upstream = LocalHTTPServer(port: 19000)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                switch request.method {
                case "DELETE":
                    await state.markDeleted()
                    return .text(status: 200, body: "{\"status\":\"deleted\"}")
                case "GET":
                    if await state.isDeleted() {
                        return .text(status: 200, body: "{\"status\":\"none\"}")
                    }
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-idle\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                case "POST":
                    await state.recordPost()
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-fresh\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                default:
                    return .text(status: 404, body: "{}")
                }
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-idle\"}")
            case "/api/v1/chat/completions":
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"release ok\"}}]}\n\n"
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(chunk.utf8))
                        continuation.yield(Data("data: [DONE]\n\n".utf8))
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19001)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19000")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendChat() async throws -> String {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19001/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            return String(decoding: data, as: UTF8.self)
        }

        let first = try await sendChat()
        #expect(first.contains("release ok"))
        #expect(await state.posts() == 0)

        await service.releaseAllSessions()
        #expect(await state.isDeleted())

        // A fresh request after the exit cleanup creates a new session.
        let second = try await sendChat()
        #expect(second.contains("release ok"))
        #expect(await state.posts() == 1)
    }

    @Test
    func exposesAndReleasesActiveSessions() async throws {
        let state = IdleSessionMockState()
        let upstream = LocalHTTPServer(port: 19002)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                switch request.method {
                case "DELETE":
                    await state.markDeleted()
                    return .text(status: 200, body: "{\"status\":\"deleted\"}")
                case "GET":
                    if await state.isDeleted() {
                        return .text(status: 200, body: "{\"status\":\"none\"}")
                    }
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-idle\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                case "POST":
                    await state.recordPost()
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-fresh\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                default:
                    return .text(status: 404, body: "{}")
                }
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-idle\"}")
            case "/api/v1/chat/completions":
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"session list ok\"}}]}\n\n"
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(chunk.utf8))
                        continuation.yield(Data("data: [DONE]\n\n".utf8))
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19003)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19002")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19003/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        let sessions = await service.activeSessions()
        #expect(sessions.count == 1)
        #expect(sessions.first?.model == "mimo/mimo-v2.5")
        #expect(sessions.first?.maskedToken == "mock••••3456")
        #expect(sessions.first?.expiresAt.timeIntervalSinceNow ?? 0 > 0)

        await service.releaseSession(token: "mock-token-123456", model: "mimo/mimo-v2.5")
        #expect(await state.isDeleted())
        #expect(await service.activeSessions().isEmpty)
    }

    @Test
    func recordsPerAccountUsageAcrossRequests() async throws {
        let upstream = LocalHTTPServer(port: 19006)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                switch request.method {
                case "GET":
                    // A mismatched existing model forces a clean POST below.
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-old\",\"model\":\"unused-model\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                case "POST":
                    let requested = request.header("x-freebuff-model") ?? "mimo/mimo-v2.5"
                    let safeID = requested.replacingOccurrences(of: "/", with: "-")
                    let body = "{\"status\":\"active\",\"instanceId\":\"instance-\(safeID)\",\"model\":\"\(requested)\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}"
                    return .text(status: 200, body: body)
                default:
                    return .text(status: 200, body: "{\"status\":\"deleted\"}")
                }
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-usage\"}")
            case "/api/v1/chat/completions":
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"usage ok\"}}]}\n\n"
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(chunk.utf8))
                        continuation.yield(Data("data: [DONE]\n\n".utf8))
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19007)
        // Isolated ledger: the default tracker persists to the shared
        // UserDefaults.standard and would accumulate across test runs.
        let usageDefaults = TunnelUsageDefaults(suiteName: "test.integration.usage.\(UUID().uuidString)")
        defer { usageDefaults.removePersistentDomain() }
        let service = FreebuffService(
            server: local,
            upstreamBaseURL: URL(string: "http://127.0.0.1:19006")!,
            accountUsage: AccountUsageTracker(defaults: usageDefaults)
        )
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["token-alpha-0001", "token-beta-0002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendChat(model: String) async throws -> String {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19007/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"\(model)\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            return String(decoding: data, as: UTF8.self)
        }

        // First request (mimo) has no session owner -> least-recently-used
        // picks token-alpha. Second request (different model) cannot reuse
        // alpha's session, so the LRU slot falls to token-beta.
        #expect(try await sendChat(model: "mimo/mimo-v2.5").contains("usage ok"))
        #expect(try await sendChat(model: "deepseek/deepseek-v4-flash").contains("usage ok"))

        let usage = await service.accountUsageSnapshot()
        #expect(usage.count == 2)

        let alpha = usage.first { $0.maskedToken == AccountPool.maskedID(for: "token-alpha-0001") }
        #expect(alpha?.requestCount == 1)
        #expect(alpha?.bytesIn ?? 0 > 0)
        #expect(alpha?.bytesOut ?? 0 > 0)
        #expect(alpha?.model == "mimo/mimo-v2.5")
        #expect(alpha?.expiresAt?.timeIntervalSinceNow ?? 0 > 0)
        #expect(alpha?.isCooling == false)

        let beta = usage.first { $0.maskedToken == AccountPool.maskedID(for: "token-beta-0002") }
        #expect(beta?.requestCount == 1)
        #expect(beta?.bytesIn ?? 0 > 0)
        #expect(beta?.bytesOut ?? 0 > 0)
        #expect(beta?.model == "deepseek/deepseek-v4-flash")
        #expect(beta?.isCooling == false)

        // A token that never served a request stays at zero.
        await service.configure(apiKey: "mock-key", tokens: ["token-alpha-0001", "token-beta-0002", "token-gamma-0003"])
        let extended = await service.accountUsageSnapshot()
        let gamma = extended.first { $0.maskedToken == AccountPool.maskedID(for: "token-gamma-0003") }
        #expect(gamma?.requestCount == 0)
        #expect(gamma?.totalBytes == 0)
        #expect(gamma?.model == nil)
    }
}
