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
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-glm\",\"model\":\"deepseek/deepseek-v4-flash\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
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
                guard payload?["model"] as? String == "deepseek/deepseek-v4-flash" else {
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
        // 未知模型现在会被显式拒绝（400），此处使用目录内模型验证工具调用转换。
        request.httpBody = Data("{\"model\":\"deepseek/deepseek-v4-flash\",\"max_tokens\":100,\"messages\":[{\"role\":\"user\",\"content\":\"find swift\"}]}".utf8)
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
    func keepsLiveIdleSessionsAndReapsOnlyExpired() async throws {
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

        // Idle-but-live sessions must survive the reaper: deleting one forces a
        // quota-burning recreate on the next request (premium pool is 4/day).
        await service.reapIdleSessions(now: started.addingTimeInterval(11 * 60))
        #expect(await state.isDeleted() == false)

        // A request after the reap still reuses the live session.
        let second = try await sendChat()
        #expect(second.contains("reaped ok"))
        #expect(await state.posts() == 0)

        // Only genuinely expired sessions are reclaimed (mock expiresAt is
        // 2030-01-01, so reap past that date).
        await service.reapIdleSessions(now: Date(timeIntervalSince1970: 1924905600)) // 2031-01-01
        #expect(await state.isDeleted())

        // A fresh request creates a new session instead of reusing the reaped one.
        let third = try await sendChat()
        #expect(third.contains("reaped ok"))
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

        await service.releaseSession(token: "mock-token-123456")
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

        // 最近使用优先（用完一个账号再换下一个）：首次请求无 session 归属，按配置
        // 顺序落到 alpha；第二个请求（不同模型）同样锁定 alpha——alpha 的 session
        // 模型不匹配时在同一账号上切模型，而不是摊到 beta。
        #expect(try await sendChat(model: "mimo/mimo-v2.5").contains("usage ok"))
        #expect(try await sendChat(model: "deepseek/deepseek-v4-flash").contains("usage ok"))

        let usage = await service.accountUsageSnapshot()
        #expect(usage.count == 2)

        let alpha = usage.first { $0.maskedToken == AccountPool.maskedID(for: "token-alpha-0001") }
        #expect(alpha?.requestCount == 2)
        #expect(alpha?.bytesIn ?? 0 > 0)
        #expect(alpha?.bytesOut ?? 0 > 0)
        #expect(alpha?.model == "deepseek/deepseek-v4-flash")
        #expect(alpha?.expiresAt?.timeIntervalSinceNow ?? 0 > 0)
        #expect(alpha?.isCooling == false)

        let beta = usage.first { $0.maskedToken == AccountPool.maskedID(for: "token-beta-0002") }
        // beta 未被占用：额度留在下一个账号，等 alpha 失败/冷却后才启用。
        #expect(beta?.requestCount == 0)
        #expect(beta?.totalBytes == 0)

        // A token that never served a request stays at zero.
        await service.configure(apiKey: "mock-key", tokens: ["token-alpha-0001", "token-beta-0002", "token-gamma-0003"])
        let extended = await service.accountUsageSnapshot()
        let gamma = extended.first { $0.maskedToken == AccountPool.maskedID(for: "token-gamma-0003") }
        #expect(gamma?.requestCount == 0)
        #expect(gamma?.totalBytes == 0)
        #expect(gamma?.model == nil)
    }

    @Test
    func stickyConversationPinsToOneAccount() async throws {
        // 会话级粘性：两次轮次拥有相同的稳定消息头部（同一个首条 user 消息）和模型，
        // 应固定复用同一个账号，而不是每次都 round-robin 到下一个账号。
        // 复现原问题：Claude Code 一次会话的多个请求被摊到多个账号、同时建 session。
        let upstream = LocalHTTPServer(port: 19060)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                switch request.method {
                case "GET":
                    // 每个账号一开始都没有 session，走 POST 创建。
                    return .text(status: 200, body: "{\"status\":\"none\"}")
                case "POST":
                    let model = request.headers["x-freebuff-model"] ?? "mimo/mimo-v2.5"
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-\(model.replacingOccurrences(of: "/", with: "-"))\",\"model\":\"\(model)\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                default:
                    return .text(status: 200, body: "{\"status\":\"deleted\"}")
                }
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-sticky\"}")
            case "/api/v1/chat/completions":
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"sticky ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19061)
        let usageDefaults = TunnelUsageDefaults(suiteName: "test.integration.sticky.\(UUID().uuidString)")
        defer { usageDefaults.removePersistentDomain() }
        let service = FreebuffService(
            server: local,
            upstreamBaseURL: URL(string: "http://127.0.0.1:19060")!,
            accountUsage: AccountUsageTracker(defaults: usageDefaults)
        )
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["sticky-alpha-0001", "sticky-beta-0002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendTurn() async throws {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19061/v1/chat/completions")!)
            request.httpMethod = "POST"
            // 两次轮次消息头部一致（首个 user 消息相同），体现同一会话的连续性。
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"sticky start\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self).contains("sticky ok"))
        }

        try await sendTurn()
        try await sendTurn()

        let usage = await service.accountUsageSnapshot()
        #expect(usage.count == 2)

        let alpha = usage.first { $0.maskedToken == AccountPool.maskedID(for: "sticky-alpha-0001") }
        let beta = usage.first { $0.maskedToken == AccountPool.maskedID(for: "sticky-beta-0002") }
        // 同一会话的两个轮次都钉在同一个账号上：alpha 服务了全部，beta 未被占用。
        #expect(alpha?.requestCount == 2)
        #expect(beta?.requestCount == 0)

        // 只有一个账号持有 session。
        let sessions = await service.activeSessions()
        #expect(sessions.count == 1)
        #expect(sessions.first?.maskedToken == AccountPool.maskedID(for: "sticky-alpha-0001"))
    }

    @Test
    func concurrentSameConversationRequestsSerializeToOneAccount() async throws {
        // 并发同会话：两个请求同时到达，会话闸让“选址 + 建/复用 session”串行排队，
        // 后到者等待前者建好 session 后复用。断言：只创建了一个上游 session，
        // 两个请求都成功且由同一账号服务（而不是各自 round-robin 到两个账号）。
        final class SessionCreationCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let creations = SessionCreationCounter()

        let upstream = LocalHTTPServer(port: 19062)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                switch request.method {
                case "GET":
                    // 一开始没有 session，每次请求都走创建（便于统计并发是否串行）。
                    return .text(status: 200, body: "{\"status\":\"none\"}")
                case "POST":
                    creations.increment()
                    let model = request.headers["x-freebuff-model"] ?? "mimo/mimo-v2.5"
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-\(model.replacingOccurrences(of: "/", with: "-"))\",\"model\":\"\(model)\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                default:
                    return .text(status: 200, body: "{\"status\":\"deleted\"}")
                }
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-concurrent\"}")
            case "/api/v1/chat/completions":
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"concurrent ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19063)
        let usageDefaults = TunnelUsageDefaults(suiteName: "test.integration.concurrent.\(UUID().uuidString)")
        defer { usageDefaults.removePersistentDomain() }
        let service = FreebuffService(
            server: local,
            upstreamBaseURL: URL(string: "http://127.0.0.1:19062")!,
            accountUsage: AccountUsageTracker(defaults: usageDefaults)
        )
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["concurrent-alpha-01", "concurrent-beta-02"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendTurn() async throws {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19063/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"concurrent start\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self).contains("concurrent ok"))
        }

        // 同一会话的两个请求并发触发。
        async let first: Void = sendTurn()
        async let second: Void = sendTurn()
        _ = try await (first, second)

        let usage = await service.accountUsageSnapshot()
        let alpha = usage.first { $0.maskedToken == AccountPool.maskedID(for: "concurrent-alpha-01") }
        let beta = usage.first { $0.maskedToken == AccountPool.maskedID(for: "concurrent-beta-02") }
        // 两个并发请求被同一个账号串行承接，另一个账号完全未被占用。
        #expect([alpha?.requestCount ?? 0, beta?.requestCount ?? 0].sorted() == [0, 2])

        // 关键：因为它们串行排队复用 session，上游 session 只创建了一次。
        #expect(creations.value == 1)
    }

    @Test
    func strictFullSerializationHoldsGateThroughStreamConsumption() async throws {
        // 严格全程串行：同会话的第二个请求必须等到第一个请求的**响应流被完整消费**
        // （SSE 结束）才开始处理，而不是只等到“session 建好”就放行。
        // 复现路径：R1 的流中途被卡住（等信号），R2 并发到达——若闸只覆盖选址阶段，
        // R2 会立刻进入上游 chat；若全程串行，R2 会一直等在闸上直到 R1 流结束。
        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() -> Int { lock.lock(); count += 1; let v = count; lock.unlock(); return v }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        final class GateSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var resumed = false
            func wait() async {
                await withCheckedContinuation { c in
                    lock.lock()
                    if resumed { lock.unlock(); c.resume() } else { continuation = c; lock.unlock() }
                }
            }
            func resume() {
                lock.lock()
                resumed = true
                let c = continuation
                continuation = nil
                lock.unlock()
                c?.resume()
            }
        }
        let hits = HitCounter()
        let releaseR1 = GateSignal()

        let upstream = LocalHTTPServer(port: 19070)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-full\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-full\"}")
            case "/api/v1/chat/completions":
                let n = hits.increment()
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        Task {
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"full-\(n) a\"}}]}\n\n".utf8))
                            if n == 1 {
                                // 第一个请求的流卡在这里：第二个请求若已被闸拦下，
                                // 就不会到达这里（hits 保持 1）。
                                await releaseR1.wait()
                            }
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"full-\(n) b\"}}]}\n\n".utf8))
                            continuation.yield(Data("data: [DONE]\n\n".utf8))
                            continuation.finish()
                        }
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19071)
        let usageDefaults = TunnelUsageDefaults(suiteName: "test.integration.fullserial.\(UUID().uuidString)")
        defer { usageDefaults.removePersistentDomain() }
        let service = FreebuffService(
            server: local,
            upstreamBaseURL: URL(string: "http://127.0.0.1:19070")!,
            accountUsage: AccountUsageTracker(defaults: usageDefaults)
        )
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["full-alpha-0001", "full-beta-0002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        // 发送一次会话请求（非流式，读完整响应；服务端流内部被卡住直到信号）。
        func sendTurn(id: Int) async throws -> String {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19071/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 10
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"strict full start\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains("full-\(id)"))
            return text
        }

        // R1 先行，直到它的上游 chat 已开始（hits == 1，流被卡住、闸被占用）。
        async let first: String = sendTurn(id: 1)
        while hits.value < 1 { try await Task.sleep(for: .milliseconds(20)) }

        // R2：同会话并发到达，必须被闸拦下，不得到达上游 chat。
        async let second: String = sendTurn(id: 2)
        try await Task.sleep(for: .milliseconds(250))
        #expect(hits.value == 1)

        // 放行 R1 的流：R1 完整结束后闸释放，R2 才开始处理并成功。
        releaseR1.resume()
        _ = try await first
        _ = try await second
        #expect(hits.value == 2)
    }

    @Test
    func gateWaitTimeoutFallsBackToNormalRotation() async throws {
        // 会话闸等待超时：R1 的响应流卡死（上游不结束），同会话的 R2 排队超过
        // conversationGateTimeout（测试里 400ms）后放弃串行、按普通轮换处理并
        // 照常成功——而不是被卡死的 R1 永远拖住。粘性 pin + session 复用仍让
        // R2 落在同一账号上。
        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() -> Int { lock.lock(); count += 1; let v = count; lock.unlock(); return v }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        final class GateSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var resumed = false
            func wait() async {
                await withCheckedContinuation { c in
                    lock.lock()
                    if resumed { lock.unlock(); c.resume() } else { continuation = c; lock.unlock() }
                }
            }
            func resume() {
                lock.lock()
                resumed = true
                let c = continuation
                continuation = nil
                lock.unlock()
                c?.resume()
            }
        }
        let hits = HitCounter()
        let releaseR1 = GateSignal()

        let upstream = LocalHTTPServer(port: 19072)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-timeout\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-timeout\"}")
            case "/api/v1/chat/completions":
                let n = hits.increment()
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        Task {
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"timeout-\(n)\"}}]}\n\n".utf8))
                            if n == 1 {
                                // R1 的流永远卡在这里（模拟卡死的上游），直到测试收尾放行。
                                await releaseR1.wait()
                            }
                            continuation.yield(Data("data: [DONE]\n\n".utf8))
                            continuation.finish()
                        }
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19073)
        let usageDefaults = TunnelUsageDefaults(suiteName: "test.integration.gatetimeout.\(UUID().uuidString)")
        defer { usageDefaults.removePersistentDomain() }
        let service = FreebuffService(
            server: local,
            upstreamBaseURL: URL(string: "http://127.0.0.1:19072")!,
            accountUsage: AccountUsageTracker(defaults: usageDefaults),
            conversationGateTimeout: 0.4
        )
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["timeout-alpha-01", "timeout-beta-02"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendTurn(id: Int) async throws -> String {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19073/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"timeout start\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains("timeout-\(id)"))
            return text
        }

        // R1 先行：等它到达上游 chat（hits == 1）后，闸已被 R1 持有且流被卡住。
        async let first: String = sendTurn(id: 1)
        while hits.value < 1 { try await Task.sleep(for: .milliseconds(20)) }

        // R2 同会话并发到达：排队 400ms 后放弃串行，按普通轮换成功——此时 R1 仍卡死。
        let second = try await sendTurn(id: 2)
        #expect(second.contains("timeout-2"))
        // R2 完成时 R1 必然还没完成（其流仍卡在信号上）：证明 R2 绕过了闸。
        #expect(hits.value == 2)

        // 收尾：放行 R1，让它正常结束，闸随之释放。
        releaseR1.resume()
        _ = try await first
        #expect(hits.value == 2)

        // 超时降级路径仍保持会话粘性：两个请求都由同一个账号服务。
        let usage = await service.accountUsageSnapshot()
        let alpha = usage.first { $0.maskedToken == AccountPool.maskedID(for: "timeout-alpha-01") }
        let beta = usage.first { $0.maskedToken == AccountPool.maskedID(for: "timeout-beta-02") }
        #expect(alpha?.requestCount == 2)
        #expect(beta?.requestCount == 0)
    }

    @Test
    func failedRotationDoesNotPolluteConversationPin() async throws {
        // pin 只在成功后写入：会话在 alpha 上成功过（pin=alpha），随后一次请求在
        // alpha 上 429（短冷却）、轮换到 beta 得到 unsupported combo 而失败。
        // 下一轮请求必须仍优先 alpha（pin 未被失败轮换污染成 beta），而不是先浪费
        // 一轮去试已知失败的 beta。
        final class TokenCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [String: Int] = [:]
            func hit(_ token: String) -> Int { lock.lock(); let v = (counts[token] ?? 0) + 1; counts[token] = v; lock.unlock(); return v }
        }
        let chatHits = TokenCounter()

        let upstream = LocalHTTPServer(port: 19074)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-pin\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-pin\"}")
            case "/api/v1/chat/completions":
                let auth = request.header("authorization") ?? ""
                let token = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)) : ""
                let hit = chatHits.hit(token)
                if token == "pin-beta-0002" {
                    // beta 的模型/模式组合不被支持：不冷却、立即中止（配合失败轮换测试）。
                    return .text(status: 400, body: "{\"error\":\"free_mode_invalid_agent_model\"}")
                }
                if hit == 2 {
                    // alpha 仅在第二次调用时限流（短冷却 300ms），让 R2 轮换到 beta。
                    return .text(status: 429, body: "{\"error\":\"rate limited\",\"retryAfterMs\":300}")
                }
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"pin-a ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19075)
        let usageDefaults = TunnelUsageDefaults(suiteName: "test.integration.pinwrite.\(UUID().uuidString)")
        defer { usageDefaults.removePersistentDomain() }
        let service = FreebuffService(
            server: local,
            upstreamBaseURL: URL(string: "http://127.0.0.1:19074")!,
            accountUsage: AccountUsageTracker(defaults: usageDefaults)
        )
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["pin-alpha-0001", "pin-beta-0002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendTurn() async throws -> Int {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19075/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"pin start\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }

        // R1：alpha 成功，pin=alpha。
        #expect(try await sendTurn() == 200)
        // R2：alpha 限流（冷却）→ 轮换到 beta 得到 unsupported combo，请求失败。
        #expect(try await sendTurn() == 400)
        // 等 alpha 的 300ms 冷却过期。
        try await Task.sleep(for: .milliseconds(450))
        // R3：pin 仍指向 alpha（未被失败轮换污染成 beta），alpha 直接成功；
        // 若 pin 被污染成 beta，R3 会先去试 beta 并得到 400。
        #expect(try await sendTurn() == 200)

        let usage = await service.accountUsageSnapshot()
        let alpha = usage.first { $0.maskedToken == AccountPool.maskedID(for: "pin-alpha-0001") }
        let beta = usage.first { $0.maskedToken == AccountPool.maskedID(for: "pin-beta-0002") }
        #expect(alpha?.requestCount == 2)
        #expect(beta?.requestCount == 0)
    }

    @Test
    func streamingSerializationHoldsGateUntilSSEDoneAndSkipsOtherConversations() async throws {
        // 流式路径的全程串行：R1 走 stream:true（SSE 由本地服务器 send 循环消费，
        // 正是 Claude Code 的生产路径），其流在中途被卡住——同会话的 R2 必须等到
        // R1 的 SSE 完整输出（含 [DONE]）后才放行；而不同会话（R3，不同首条 user
        // 消息）完全不受影响，立即完成。
        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() -> Int { lock.lock(); count += 1; let v = count; lock.unlock(); return v }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        final class GateSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var resumed = false
            func wait() async {
                await withCheckedContinuation { c in
                    lock.lock()
                    if resumed { lock.unlock(); c.resume() } else { continuation = c; lock.unlock() }
                }
            }
            func resume() {
                lock.lock()
                resumed = true
                let c = continuation
                continuation = nil
                lock.unlock()
                c?.resume()
            }
        }
        let hits = HitCounter()
        let releaseR1 = GateSignal()

        let upstream = LocalHTTPServer(port: 19076)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-stream\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-stream\"}")
            case "/api/v1/chat/completions":
                let n = hits.increment()
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        Task {
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"stream-\(n) a\"}}]}\n\n".utf8))
                            if n == 1 {
                                // R1 的流卡在这里（模拟长响应/卡死上游），闸被持有。
                                await releaseR1.wait()
                            }
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"stream-\(n) b\"}}]}\n\n".utf8))
                            continuation.yield(Data("data: [DONE]\n\n".utf8))
                            continuation.finish()
                        }
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19077)
        let usageDefaults = TunnelUsageDefaults(suiteName: "test.integration.streamserial.\(UUID().uuidString)")
        defer { usageDefaults.removePersistentDomain() }
        let service = FreebuffService(
            server: local,
            upstreamBaseURL: URL(string: "http://127.0.0.1:19076")!,
            accountUsage: AccountUsageTracker(defaults: usageDefaults)
        )
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["stream-alpha-01", "stream-beta-02"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func sendTurn(messages: String, streaming: Bool) async throws -> (Int, String) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19077/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":\(streaming),\"messages\":[{\"role\":\"user\",\"content\":\"\(messages)\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
        }

        // R1：流式请求先行，等它到达上游 chat（hits == 1）后闸被持有、流被卡住。
        async let first: (Int, String) = sendTurn(messages: "stream conv A", streaming: true)
        while hits.value < 1 { try await Task.sleep(for: .milliseconds(20)) }

        // R2：同会话并发到达（流式），应在闸上排队；R3：不同会话，应不受影响。
        async let second: (Int, String) = sendTurn(messages: "stream conv A", streaming: true)
        async let third: (Int, String) = sendTurn(messages: "stream conv B", streaming: false)

        // R3（不同 conversationKey）在 R1 的流仍被卡住时即可完成：互不阻塞。
        let (thirdStatus, thirdText) = try await third
        #expect(thirdStatus == 200)
        #expect(thirdText.contains("stream-2"))

        // R2 同会话仍被闸拦着：R1 的 SSE 尚未到 [DONE]，R2 不得到达上游 chat。
        try await Task.sleep(for: .milliseconds(250))
        #expect(hits.value == 2)

        // 放行 R1 的流：SSE 完整输出（含 [DONE]）后闸才释放，R2 随后成功。
        releaseR1.resume()
        let (firstStatus, firstText) = try await first
        #expect(firstStatus == 200)
        #expect(firstText.contains("stream-1"))
        #expect(firstText.contains("[DONE]"))
        let (secondStatus, secondText) = try await second
        #expect(secondStatus == 200)
        #expect(secondText.contains("stream-3"))
        #expect(hits.value == 3)
    }

    @Test
    func auxiliaryPrunerRunFailureDoesNotCoolAccount() async throws {
        // 场景：context-pruner 辅助 run 创建被上游 429 拒绝，但主 run 已成功。
        // 期望主请求仍然成功、账号不进入冷却（修复“刚开始使用就进入冷却”的根因之一）。
        let upstream = LocalHTTPServer(port: 19012)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-prune\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                // 区分主 run 与 context-pruner run：只有带 ancestor 的 pruner 才失败。
                if let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                   (payload["ancestorRunIds"] as? [Any])?.isEmpty == false {
                    return .text(status: 429, body: "{\"error\":\"rate limited\",\"retryAfterMs\":60000}")
                }
                return .text(status: 200, body: "{\"runId\":\"run-main-prune\"}")
            case "/api/v1/chat/completions":
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"pruned main ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19013)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19012")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["prune-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19013/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("pruned main ok"))

        let status = await service.accountPoolStatus()
        #expect(status.available == 1)
        #expect(status.coolingDown == 0)
    }

    @Test
    func unsupportedModelComboAbendsWithErrorNotCooldown() async throws {
        // 场景：free 模式不支持请求的 agent+model 组合，上游对每个账号都返回
        // free_mode_invalid_agent_model。期望：不轮换（首个账号即中止）、不冷却，
        // 客户端拿到 400 与明确错误信息，而不是“所有账号都在冷却”。
        let upstream = LocalHTTPServer(port: 19018)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-combo\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-combo\"}")
            case "/api/v1/chat/completions":
                return .text(status: 400, body: "{\"error\":{\"code\":\"free_mode_invalid_agent_model\",\"message\":\"free mode does not support this agent/model\"}}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19019)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19018")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["combo-token-a12345", "combo-token-b67890"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19019/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 400)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("不受支持"))

        // 关键断言：两个账号都没有被冷却。
        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 0)
        #expect(status.available == 2)
    }

    @Test
    func retiredLunaAgentAbortsWithoutCooldownOrRotation() async throws {
        // 场景：旧会话绑定了退役 Luna agent，上游对任何账号都返回 403
        // free_mode_legacy_luna_agent（“This conversation uses a retired Luna
        // agent…”）。这是 08-30 重试风暴的根因：旧实现把它当普通可轮换失败，
        // 全池账号依次重试 + 冷却驱逐，几秒一轮反复打。期望：会话级拒绝应直接
        // 终止——不轮换（只打第一个账号）、不冷却，丢弃并删除该账号的旧会话实例
        // （下次请求重新建会话），客户端拿到明确错误而不是“所有账号都在冷却”。
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let chatAttempts = Counter()
        let sessionCreates = Counter()
        let sessionDeletes = Counter()

        let upstream = LocalHTTPServer(port: 19008)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                if request.method == "DELETE" {
                    sessionDeletes.increment()
                    return .text(status: 200, body: "{}")
                }
                sessionCreates.increment()
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-luna\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-luna\"}")
            case "/api/v1/chat/completions":
                chatAttempts.increment()
                return .text(status: 403, body: "{\"error\":\"free_mode_legacy_luna_agent\",\"message\":\"This conversation uses a retired Luna agent. Update Freebuff if needed, then start a new conversation.\"}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19009)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19008")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["luna-token-000001", "luna-token-000002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func chatRequest() async throws -> (Data, URLResponse) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19009/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            return try await URLSession.shared.data(for: request)
        }

        // 第一次请求：会话级拒绝 → 明确错误，且只打了第一个账号（不轮换）。
        let (data, response) = try await chatRequest()
        #expect((response as? HTTPURLResponse)?.statusCode == 400)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("不受支持"))
        #expect(!text.contains("所有账号正在冷却"))
        #expect(chatAttempts.value == 1)
        #expect(sessionDeletes.value == 1)

        // 第二次请求：被丢弃的旧会话实例重建后再打（不是复用缓存实例），
        // 且依然只打第一个账号、不冷却。
        let (_, _) = try await chatRequest()
        #expect(sessionCreates.value == 2)
        #expect(chatAttempts.value == 2)

        // 关键断言：两个账号都没有被冷却（会话级拒绝不污染账号健康）。
        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 0)
        #expect(status.available == 2)
    }

    @Test
    func ratelimitWithoutHintCoolsFiveMinutes() async throws {
        // 场景：chat/completions 首次 429（无 retryAfterMs）→ 冷却采用 workers
        // 版默认值 5 分钟（300s），而不是更短的指数退避。
        let upstream = LocalHTTPServer(port: 19014)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-backoff\",\"model\":\"deepseek/deepseek-v4-flash\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-backoff\"}")
            case "/api/v1/chat/completions":
                return .text(status: 429, body: "{\"error\":\"too many requests\"}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19015)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19014")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["backoff-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19015/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"deepseek/deepseek-v4-flash\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        // 单账号 429 后不应直接抛 429 给客户端，而是尝试完候选后报告 cooling。
        // 请求模型即保底模型（DeepSeek V4 Flash），不再二次降级，因此只烧一次。
        _ = try? await URLSession.shared.data(for: request)

        let details = await service.accountDetails()
        #expect(details.count == 1)
        let detail = details[0]
        #expect(detail.isCooling == true)
        #expect(detail.consecutiveFailures == 1)
        // 无 retryAfterMs 提示时采用 workers 版默认冷却 5 分钟（300s）。
        let window = detail.coolsUntil?.timeIntervalSinceNow ?? 9999
        #expect(window > 240)
        #expect(window <= 310)
    }

    private final class RequestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    @Test
    func ipCappedFailureFailsFastWithoutBurningAccounts() async throws {
        // 场景：上游返回 IP 级限流（ip_capped）。此时轮换账号毫无意义
        // （共享同一出口 IP），旧行为会把所有账号逐个烧进冷却。
        // 期望：只尝试 1 个账号即停止，且不进入冷却。
        let chatAttempts = RequestCounter()
        let upstream = LocalHTTPServer(port: 19022)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-ipcap\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-ipcap\"}")
            case "/api/v1/chat/completions":
                chatAttempts.increment()
                return .text(status: 429, body: "{\"status\":\"ip_capped\",\"error\":\"ip capped\",\"retryAfterMs\":60000}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19023)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19022")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["ipcap-token-000001", "ipcap-token-000002", "ipcap-token-000003"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19023/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        _ = try? await URLSession.shared.data(for: request)

        // 只尝试了第一个账号，没有轮换烧光整个池子。
        #expect(chatAttempts.value == 1)
        // 没有任何账号进入冷却（IP 级失败不是账号的错）。
        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 0)
        #expect(status.available == 3)
    }

    @Test
    func accountHoldsOnlyOneSessionAcrossModelSwitches() async throws {
        // 一个账号同时只应持有一个上游 session：切换模型时先释放旧 session 再建新的，
        // 任意时刻 activeSessions 里该账号最多一条记录。
        final class SessionRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var createdModels: [String] = []
            private(set) var deletedIDs: [String] = []
            private var counter = 0
            func recordCreated(model: String) -> String {
                lock.lock(); defer { lock.unlock() }
                counter += 1
                createdModels.append(model)
                return "inst-\(counter)"
            }
            func recordDeleted(id: String) {
                lock.lock(); defer { lock.unlock() }
                deletedIDs.append(id)
            }
        }
        let recorder = SessionRecorder()

        let upstream = LocalHTTPServer(port: 19020)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                switch request.method {
                case "GET":
                    return .text(status: 404, body: "{\"error\":\"no session\"}")
                case "POST":
                    let model = request.headers["x-freebuff-model"] ?? "unknown"
                    let id = recorder.recordCreated(model: model)
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"\(id)\",\"model\":\"\(model)\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                case "DELETE":
                    if let id = request.headers["x-freebuff-instance-id"] {
                        recorder.recordDeleted(id: id)
                    }
                    return .text(status: 200, body: "{}")
                default:
                    return .text(status: 405, body: "{}")
                }
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-single-session\"}")
            case "/api/v1/chat/completions":
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"single session ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19021)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19020")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["single-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func chat(_ model: String) async throws {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19021/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"\(model)\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }

        try await chat("mimo/mimo-v2.5")
        try await chat("openai/gpt-5.6-luna")

        let sessions = await service.activeSessions()
        #expect(sessions.count == 1)
        #expect(sessions.first?.model == "openai/gpt-5.6-luna")
        #expect(recorder.createdModels == ["mimo/mimo-v2.5", "openai/gpt-5.6-luna"])
        // 切换模型时旧 session 被显式释放
        #expect(recorder.deletedIDs.count == 1)
    }

    @Test
    func quotaExhaustedModelDegradesToFallback() async throws {
        // 场景：用户指定的 Premium 模型（GPT-5.6 Luna）在所有账号上都用量耗尽
        // （429 配额限流，服务器建议冷却 60 秒）。降级到保底模型前发现：全部账号
        // 都在冷却，且最早到期者仍在驱逐宽限（15s）之外——此时**不再**无条件驱逐
        // 重试，而是把 retryAfter 交还客户端退避，避免 429 风暴反复打同一批账号。
        final class ModelAttemptRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var models: [String] = []
            func record(_ model: String) {
                lock.lock(); models.append(model); lock.unlock()
            }
            var value: [String] { lock.lock(); defer { lock.unlock() }; return models }
        }
        let attempts = ModelAttemptRecorder()

        let upstream = LocalHTTPServer(port: 19030)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-degrade\",\"model\":\"deepseek/deepseek-v4-flash\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-degrade\"}")
            case "/api/v1/chat/completions":
                let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                let model = payload?["model"] as? String ?? "unknown"
                attempts.record(model)
                if model == "openai/gpt-5.6-luna" {
                    // Premium 模型配额耗尽：每个账号都返回 429（带服务器建议冷却窗口）。
                    return .text(status: 429, body: "{\"status\":\"rate_limited\",\"error\":\"quota exhausted\",\"retryAfterMs\":60000}")
                }
                if model == "deepseek/deepseek-v4-flash" {
                    return LocalHTTPResponse(
                        status: 200,
                        headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                        body: AsyncThrowingStream { continuation in
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"fallback ok\"}}]}\n\n".utf8))
                            continuation.yield(Data("data: [DONE]\n\n".utf8))
                            continuation.finish()
                        }
                    )
                }
                return .text(status: 404, body: "{\"error\":\"unknown model\"}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19031)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19030")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["degrade-token-000001", "degrade-token-000002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19031/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"openai/gpt-5.6-luna\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        // 关键断言：两个账号的 Premium 额度都耗尽、双双进入 60s 冷却，且最早到期者
        // 仍在驱逐宽限（15s）之外。此时不允许“无条件驱逐重试”（8-30 的重试风暴
        // 正是这么打出来的），直接把 retryAfter 交还客户端退避。
        #expect((response as? HTTPURLResponse)?.statusCode == 429)
        #expect(String(decoding: data, as: UTF8.self).contains("所有账号正在冷却"))
        // 降级轮询未实际发起：没有账号在驱逐宽限内可用，保底模型不再被尝试
        // （避免对同一批 429 账号反复重试）。
        #expect(attempts.value == ["openai/gpt-5.6-luna", "openai/gpt-5.6-luna"])

        // 两个账号都仍在冷却，没有被驱逐的账号。
        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 2)
        #expect(status.available == 0)
    }

    @Test
    func quotaExhaustedEvictsOnlyWithinGraceWindow() async throws {
        // 场景：两个账号 429 时服务器建议冷却 10 秒。全部账号都在冷却，但最早到期者
        // 剩余时间已进入驱逐宽限（≤ 15s）——宽限机制只挡“长时间空转重试”，不挡临近
        // 冷却到期的正常恢复：驱逐该账号继续降级到保底模型，请求最终成功。
        final class ModelAttemptRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var models: [String] = []
            func record(_ model: String) {
                lock.lock(); models.append(model); lock.unlock()
            }
            var value: [String] { lock.lock(); defer { lock.unlock() }; return models }
        }
        let attempts = ModelAttemptRecorder()

        let upstream = LocalHTTPServer(port: 19052)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-grace\",\"model\":\"deepseek/deepseek-v4-flash\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-grace\"}")
            case "/api/v1/chat/completions":
                let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                let model = payload?["model"] as? String ?? "unknown"
                attempts.record(model)
                if model == "openai/gpt-5.6-luna" {
                    return .text(status: 429, body: "{\"status\":\"rate_limited\",\"error\":\"quota exhausted\",\"retryAfterMs\":10000}")
                }
                if model == "deepseek/deepseek-v4-flash" {
                    return LocalHTTPResponse(
                        status: 200,
                        headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                        body: AsyncThrowingStream { continuation in
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"fallback ok\"}}]}\n\n".utf8))
                            continuation.yield(Data("data: [DONE]\n\n".utf8))
                            continuation.finish()
                        }
                    )
                }
                return .text(status: 404, body: "{\"error\":\"unknown model\"}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19053)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19052")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["grace-token-000001", "grace-token-000002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19053/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"openai/gpt-5.6-luna\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        // 最早到期冷却已进宽限 → 驱逐一个账号继续降级服务，客户端拿到 200。
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("fallback ok"))
        // 两个账号各试一次 Premium 模型，随后在被驱逐的账号上用保底模型成功。
        #expect(attempts.value == ["openai/gpt-5.6-luna", "openai/gpt-5.6-luna", "deepseek/deepseek-v4-flash"])

        // 仅被驱逐的账号离开冷却；另一个仍在 10s 冷却中。
        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 1)
        #expect(status.available == 1)
    }

    @Test
    func fallbackExhaustionDoesNotLoopForever() async throws {
        // 场景：保底模型（deepseek/deepseek-v4-flash）自身也全账号 429。期望：
        // 降级链走到 MiMo，但全部账号仍在冷却且超出驱逐宽限，无可用候选，
        // 不再发起上游调用、不无限循环，把“所有账号冷却”如实返回给客户端。
        let upstream = LocalHTTPServer(port: 19032)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-flash-cap\",\"model\":\"deepseek/deepseek-v4-flash\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-flash-cap\"}")
            case "/api/v1/chat/completions":
                return .text(status: 429, body: "{\"status\":\"rate_limited\",\"error\":\"quota exhausted\",\"retryAfterMs\":60000}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19033)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19032")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["flashcap-token-0001", "flashcap-token-0002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19033/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"deepseek/deepseek-v4-flash\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 429)
        #expect(String(decoding: data, as: UTF8.self).contains("冷却"))

        // 驱逐了一个账号的冷却去尝试降级前已全部冷却；失败后该账号重新进入冷却。
        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 2)
    }

    @Test
    func ipScopedRateLimitDoesNotTriggerDegradation() async throws {
        // 场景：ip_capped 是 IP 级限流，与模型无关——换模型同样失败。
        // 期望：快速失败返回错误，不触发模型降级的额外一轮轮询。
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let chatAttempts = Counter()

        let upstream = LocalHTTPServer(port: 19034)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-nodeg\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-nodeg\"}")
            case "/api/v1/chat/completions":
                chatAttempts.increment()
                return .text(status: 429, body: "{\"status\":\"ip_capped\",\"error\":\"ip capped\",\"retryAfterMs\":60000}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19035)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19034")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["nodeg-token-000001", "nodeg-token-000002"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19035/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"openai/gpt-5.6-luna\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        _ = try? await URLSession.shared.data(for: request)

        // IP 级失败只尝试一个账号即中止，且没有因降级再发起任何额外请求。
        #expect(chatAttempts.value == 1)
    }

    @Test
    func firesNormalClientBehaviorAdsAndUsageOncePerWindow() async throws {
        // 对齐 workers 正常客户端行为层：建会话前应触发广告链（/ads 拉取 +
        // /ads/impression 曝光）与 usage 触碰，各一次（30 分钟节流窗口内），
        // 且 usage 携带 token 派生的稳定指纹（enhanced- 前缀）。
        final class BehaviorRecorder: @unchecked Sendable {
            let lock = NSLock()
            var ads = 0
            var impressions = 0
            var usages = 0
            var lastAdsBody = ""
            var lastUsageBody = ""
            func record(_ path: String, body: String) {
                lock.lock(); defer { lock.unlock() }
                switch path {
                case "/api/v1/ads": ads += 1; lastAdsBody = body
                case "/api/v1/ads/impression": impressions += 1
                case "/api/v1/usage": usages += 1; lastUsageBody = body
                default: break
                }
            }
        }
        let recorder = BehaviorRecorder()

        let upstream = LocalHTTPServer(port: 19040)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/ads":
                recorder.record("/api/v1/ads", body: String(decoding: request.body, as: UTF8.self))
                return .text(status: 200, body: "{\"ads\":[{\"impUrl\":\"https://ads.example/imp/1\"}]}")
            case "/api/v1/ads/impression":
                recorder.record("/api/v1/ads/impression", body: "")
                return .text(status: 200, body: "{}")
            case "/api/v1/usage":
                recorder.record("/api/v1/usage", body: String(decoding: request.body, as: UTF8.self))
                return .text(status: 200, body: "{}")
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-behavior\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-behavior\"}")
            case "/api/v1/chat/completions":
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"behavior ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19041)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19040")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["behavior-token-0001"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19041/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("behavior ok"))

        // 广告链与 usage 各触发一次（30 分钟节流窗口内不重复）。
        #expect(recorder.ads == 1)
        #expect(recorder.impressions == 1)
        #expect(recorder.usages == 1)
        // 广告请求走官方 gravity provider 签名。
        #expect(recorder.lastAdsBody.contains("gravity"))
        // usage 携带 token 派生的稳定指纹。
        #expect(recorder.lastUsageBody.contains("enhanced-"))
    }

    @Test
    func staleSessionGateRecreatesSessionWithoutCooldown() async throws {
        // 对齐 workers SESSION_GATE_RECOVERY：chat 返回 409 session_superseded
        // （状态码+错误码精确匹配）说明缓存 instance 已失效——删除旧实例、强制
        // 重建同模型会话后原地重试一次；不是限流，不计冷却、不禁用账号。
        final class GateRecorder: @unchecked Sendable {
            let lock = NSLock()
            var sessionPosts = 0
            var deletes: [String] = []
            func recordPost() { lock.lock(); sessionPosts += 1; lock.unlock() }
            func recordDelete(_ id: String) { lock.lock(); deletes.append(id); lock.unlock() }
        }
        let recorder = GateRecorder()

        let upstream = LocalHTTPServer(port: 19042)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                if request.method == "DELETE" {
                    recorder.recordDelete(request.headers["x-freebuff-instance-id"] ?? "?")
                    return .text(status: 200, body: "{}")
                }
                if request.method == "POST" {
                    recorder.recordPost()
                    let id = recorder.sessionPosts == 1 ? "inst-s1" : "inst-s\(recorder.sessionPosts)"
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"\(id)\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                }
                return .text(status: 404, body: "{\"error\":\"no session\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-gate\"}")
            case "/api/v1/chat/completions":
                let instance = request.headers["x-freebuff-instance-id"] ?? ""
                if instance == "inst-s1" {
                    // 首个实例已被顶替：僵死会话网关（状态码+错误码精确匹配）。
                    return .text(status: 409, body: "{\"error\":{\"code\":\"session_superseded\",\"message\":\"Another instance has taken over\"}}")
                }
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"gate recovered ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19043)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19042")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["gatetoken-000001"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19043/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        // 客户端无感知：重建后成功返回。
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("gate recovered ok"))
        // 旧实例被显式删除，且重建了恰好一个新会话。
        #expect(recorder.deletes == ["inst-s1"])
        #expect(recorder.sessionPosts == 2)
        // 不冷却、不禁用：网关错误不是账号问题。
        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 0)
        #expect(status.disabled == 0)
    }

    @Test
    func emptyStreamRecreatesSessionAndRetries() async throws {
        // 对齐 workers EmptyUpstreamStreamError：上游 200 但空流视为同模型会话
        // 脏状态——删除旧实例、强制重建后原地重试一次；仍失败才冷却换号。
        final class EmptyStreamRecorder: @unchecked Sendable {
            let lock = NSLock()
            var sessionPosts = 0
            var deletes: [String] = []
            func recordPost() { lock.lock(); sessionPosts += 1; lock.unlock() }
            func recordDelete(_ id: String) { lock.lock(); deletes.append(id); lock.unlock() }
        }
        let recorder = EmptyStreamRecorder()

        let upstream = LocalHTTPServer(port: 19044)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                if request.method == "DELETE" {
                    recorder.recordDelete(request.headers["x-freebuff-instance-id"] ?? "?")
                    return .text(status: 200, body: "{}")
                }
                if request.method == "POST" {
                    recorder.recordPost()
                    let id = recorder.sessionPosts == 1 ? "inst-e1" : "inst-e\(recorder.sessionPosts)"
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"\(id)\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                }
                return .text(status: 404, body: "{\"error\":\"no session\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-empty\"}")
            case "/api/v1/chat/completions":
                let instance = request.headers["x-freebuff-instance-id"] ?? ""
                if instance == "inst-e1" {
                    // 200 但零数据：空流。
                    return LocalHTTPResponse(
                        status: 200,
                        headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                        body: AsyncThrowingStream { continuation in continuation.finish() }
                    )
                }
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"empty recovered ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19045)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19044")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["emptytoken-000001"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19045/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("empty recovered ok"))
        #expect(recorder.deletes == ["inst-e1"])
        #expect(recorder.sessionPosts == 2)

        let status = await service.accountPoolStatus()
        #expect(status.coolingDown == 0)
        #expect(status.disabled == 0)
    }

    @Test
    func unknownModelRejectedButFlashAvailable() async throws {
        // 对齐 workers resolveModelConfig：未知模型显式 400 unsupported_model，
        // 不静默回退到 mimo agent，也不发起任何上游调用；
        // flash 已从 PAUSED_MODELS 移除（官方客户端恢复提供 07/31 快照），正常放行。
        final class UpstreamHits: @unchecked Sendable {
            let lock = NSLock()
            var hits = 0
            func increment() { lock.lock(); hits += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return hits }
        }
        let hits = UpstreamHits()

        let upstream = LocalHTTPServer(port: 19046)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                if request.method == "POST" {
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-flash\",\"model\":\"deepseek/deepseek-v4-flash\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                }
                return .text(status: 404, body: "{}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-flash\"}")
            case "/api/v1/chat/completions":
                hits.increment()
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"flash ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19047)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19046")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["pausetoken-00001"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func post(_ body: String) async throws -> (Data, Int) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19047/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        // 未知模型 → 400 unsupported_model，且未打任何上游请求。
        let (unknownBody, unknownStatus) = try await post(
            "{\"model\":\"nonexistent/model-9x\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        )
        #expect(unknownStatus == 400)
        #expect(String(decoding: unknownBody, as: UTF8.self).contains("unsupported_model"))
        #expect(hits.value == 0)

        // /v1/models 包含全部内置模型（flash 未被暂停）。
        var modelsRequest = URLRequest(url: URL(string: "http://127.0.0.1:19047/v1/models")!)
        modelsRequest.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
        let (modelsData, _) = try await URLSession.shared.data(for: modelsRequest)
        #expect(String(decoding: modelsData, as: UTF8.self).contains("mimo/mimo-v2.5"))
        #expect(String(decoding: modelsData, as: UTF8.self).contains("deepseek/deepseek-v4-flash"))

        // flash 请求正常进入上游链路（不再被本地拒绝）。
        let (flashBody, flashStatus) = try await post(
            "{\"model\":\"deepseek/deepseek-v4-flash\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        )
        #expect(flashStatus == 200)
        #expect(String(decoding: flashBody, as: UTF8.self).contains("flash ok"))
        #expect(hits.value >= 1)
    }

    @Test
    func upstreamPayloadMatchesWorkersProtocolContract() async throws {
        // 对齐 workers buildUpstreamPayload 的协议契约：
        // - BUFFY 前缀字节级注入 + system 消息 ephemeral cache_control；
        // - stop 默认哨兵 / provider.data_collection deny；
        // - codebuff_metadata.client_id = clientIdForSession(instanceID)、cost_mode=free；
        // - end_turn 工具签名注入。
        final class BodyRecorder: @unchecked Sendable {
            let lock = NSLock()
            var bodies: [String] = []
            func record(_ body: String) { lock.lock(); bodies.append(body); lock.unlock() }
            var last: String { lock.lock(); defer { lock.unlock() }; return bodies.last ?? "" }
        }
        let recorder = BodyRecorder()

        let upstream = LocalHTTPServer(port: 19048)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-meta\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                // 固定 runId，便于断言 client_id = stableFingerprint(runId)。
                return .text(status: 200, body: "{\"runId\":\"run-meta-fixed\"}")
            case "/api/v1/chat/completions":
                recorder.record(String(decoding: request.body, as: UTF8.self))
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"meta ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19049)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19048")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["metatoken-000001"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        // 带 tools + 自定义 system：验证 end_turn 签名与 BUFFY 前缀注入。
        var request = URLRequest(url: URL(string: "http://127.0.0.1:19049/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"mimo/mimo-v2.5","stream":false,"messages":[{"role":"system","content":"helpful mode"},{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"my_tool","parameters":{"type":"object","properties":{}}}}]}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        let payload = try #require(try JSONSerialization.jsonObject(with: Data(recorder.last.utf8)) as? [String: Any])
        // BUFFY 字节级前缀（无换行）+ ephemeral cache_control。
        let messages = try #require(payload["messages"] as? [[String: Any]])
        let system = try #require(messages.first { ($0["role"] as? String) == "system" })
        #expect((system["content"] as? String)?.hasPrefix("You are Buffy, the strategic coding assistant.") == true)
        #expect((system["cache_control"] as? [String: Any])?["type"] as? String == "ephemeral")
        // 官方 stop 哨兵与隐私声明。
        #expect((payload["stop"] as? [String])?.first == "\"cb_easp\"")
        #expect((payload["provider"] as? [String: Any])?["data_collection"] as? String == "deny")
        // 工具集签名：end_turn 已混入。
        let tools = try #require(payload["tools"] as? [[String: Any]])
        #expect(tools.contains { (($0["function"] as? [String: Any])?["name"] as? String) == "end_turn" })
        // metadata 契约：client_id = clientIdForSession(instanceID) 会话级稳定，cost_mode=free。
        let metadata = try #require(payload["codebuff_metadata"] as? [String: Any])
        #expect(metadata["client_id"] as? String == FreebuffService.clientIdForSession(instanceID: "instance-meta"))
        #expect(metadata["run_id"] as? String == "run-meta-fixed")
        #expect(metadata["cost_mode"] as? String == "free")
        #expect((metadata["freebuff_instance_id"] as? String)?.isEmpty == false)
    }

    @Test
    func quotaExhaustedChainDegradesToMimo() async throws {
        // 降级链：Premium（Luna）耗尽 → Flash 耗尽 → 最终保底 MiMo 成功。
        // 各轮 429 带 retryAfterMs=1000（1s 冷却，在 15s 驱逐宽限内），
        // 降级轮才能实际打到上游；MiMo 返回正常流，整单 200。
        final class ModelAttemptRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var models: [String] = []
            func record(_ model: String) {
                lock.lock(); models.append(model); lock.unlock()
            }
            var value: [String] { lock.lock(); defer { lock.unlock() }; return models }
        }
        let attempts = ModelAttemptRecorder()

        let upstream = LocalHTTPServer(port: 19038)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-chain\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-chain\"}")
            case "/api/v1/chat/completions":
                let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                let model = payload?["model"] as? String ?? "unknown"
                attempts.record(model)
                if model == "mimo/mimo-v2.5" {
                    return LocalHTTPResponse(
                        status: 200,
                        headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                        body: AsyncThrowingStream { continuation in
                            continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"mimo ok\"}}]}\n\n".utf8))
                            continuation.yield(Data("data: [DONE]\n\n".utf8))
                            continuation.finish()
                        }
                    )
                }
                return .text(status: 429, body: "{\"status\":\"rate_limited\",\"error\":\"quota exhausted\",\"retryAfterMs\":1000}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19039)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19038")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["chain-token-000001"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19039/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"openai/gpt-5.6-luna\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("mimo ok"))
        // Luna → Flash → MiMo 各打一次上游，不多不少，不打转。
        #expect(attempts.value == ["openai/gpt-5.6-luna", "deepseek/deepseek-v4-flash", "mimo/mimo-v2.5"])
    }

    @Test
    func defaultReasoningEffortInjectedWhenAbsent() async throws {
        // 全局默认档 high：Luna 未带 effort → 注入 high；
        // MiMo 无 ladder → 不注（跟随上游）；显式带的 ultra → 钳到 max。
        final class EffortRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var efforts: [String] = []
            private(set) var models: [String] = []
            func record(model: String, effort: String?) {
                lock.lock(); models.append(model); efforts.append(effort ?? "-"); lock.unlock()
            }
        }
        let recorder = EffortRecorder()

        let upstream = LocalHTTPServer(port: 19010)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-effort\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-effort\"}")
            case "/api/v1/chat/completions":
                let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                recorder.record(
                    model: payload?["model"] as? String ?? "?",
                    effort: payload?["reasoning_effort"] as? String
                )
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19011)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19010")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["effort-token-000001"])
        await service.setDefaultReasoningEffort("high")
        await service.setMaxUpstreamConcurrency(1)
        #expect(await service.upstreamConcurrencyLimit() == 1)
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        func chat(model: String, effortJSON: String) async throws {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:19011/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"model\":\"\(model)\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]\(effortJSON)}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }

        try await chat(model: "openai/gpt-5.6-luna", effortJSON: "")
        try await chat(model: "mimo/mimo-v2.5", effortJSON: "")
        try await chat(model: "openai/gpt-5.6-luna", effortJSON: ",\"reasoning_effort\":\"ultra\"")
        #expect(recorder.models == ["openai/gpt-5.6-luna", "mimo/mimo-v2.5", "openai/gpt-5.6-luna"])
        // Luna 注 high；MiMo 无 ladder 不注；ultra 钳到 max。
        #expect(recorder.efforts == ["high", "-", "max"])
    }

    /// 无 tools 请求的 max_tokens 不上游透传，但本地按字符预算硬截断（非流式）。
    @Test
    func maxTokensWithoutToolsCapsNonStreamingOutputLocally() async throws {
        // 上游返回远超出预算的长文本；捕获上游 body 验证 max_tokens 已被剥离。
        let longText = String(repeating: "ABCD", count: 100) // 400 字符
        final class BodyRecorder: @unchecked Sendable {
            let lock = NSLock()
            var bodies: [String] = []
            func record(_ body: String) { lock.lock(); bodies.append(body); lock.unlock() }
        }
        let recorder = BodyRecorder()

        let upstream = LocalHTTPServer(port: 19080)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-cap\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-cap\"}")
            case "/api/v1/chat/completions":
                recorder.record(String(decoding: request.body, as: UTF8.self))
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"\(longText)\"}}]}\n\n"
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(chunk.utf8))
                        continuation.yield(Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n".utf8))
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

        let local = LocalHTTPServer(port: 19081)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19080")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19081/v1/chat/completions")!)
        request.httpMethod = "POST"
        // max_tokens = 20 → 本地预算 80 字符；不带 tools。
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":false,\"max_tokens\":20,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        // max_tokens 不上游透传（风控），由本地预算截断。
        #expect(!recorder.bodies[0].contains("max_tokens"))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let message = (object?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
        let content = message?["content"] as? String ?? ""
        #expect(content.count <= 80)
        #expect(content == String(content.prefix(80)))
        #expect(content.hasPrefix("ABCD"))
    }

    /// 无 tools 的流式请求在本地预算耗尽时补 finish_reason=length 并以 [DONE] 收尾。
    @Test
    func maxTokensWithoutToolsCapsStreamingOutputWithLengthFinish() async throws {
        let upstream = LocalHTTPServer(port: 19082)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-cap2\",\"model\":\"mimo/mimo-v2.5\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-cap2\"}")
            case "/api/v1/chat/completions":
                let first = String(repeating: "A", count: 30)
                let second = String(repeating: "B", count: 30)
                let chunks = [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"\(first)\"}}]}\n\n",
                    "data: {\"choices\":[{\"delta\":{\"content\":\"\(second)\"}}]}\n\n",
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
                    "data: [DONE]\n\n",
                ]
                return LocalHTTPResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream", "Connection": "close"],
                    body: AsyncThrowingStream { continuation in
                        for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
                        continuation.finish()
                    }
                )
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 19083)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19082")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19083/v1/chat/completions")!)
        request.httpMethod = "POST"
        // max_tokens = 10 → 本地预算 40 字符：首 chunk 30 A 全过，次 chunk 只放行 10 B。
        request.httpBody = Data("{\"model\":\"mimo/mimo-v2.5\",\"stream\":true,\"max_tokens\":10,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(text.contains("[DONE]"))
        #expect(text.contains("\"finish_reason\":\"length\""))
        // 30 个 A 全过 + 次 chunk 只放行 10 个 B（上游第二段 30 B 被截断丢弃）。
        #expect(text.filter { $0 == "A" }.count == 30)
        #expect(text.filter { $0 == "B" }.count == 10)
        #expect(!text.contains(String(repeating: "B", count: 30)))
    }

    @Test
    func anthropicToolResultAndThinkingMessagesUseAcceptedContentShapes() async throws {
        // 回归：上游 OpenAI 兼容层拒绝 content=null 的 user 消息
        // （“content should be a string or a list”）与仅有忽略块的 assistant
        // 消息（“content or tool_calls must be set”）。仅含 tool_result 的 user
        // 消息必须跳过包装，thinking-only assistant 消息 content 用空串占位。
        let upstream = LocalHTTPServer(port: 19100)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"instance-shape\",\"model\":\"deepseek/deepseek-v4-flash\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-shape\"}")
            case "/api/v1/chat/completions":
                guard let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                      let messages = payload["messages"] as? [[String: Any]]
                else {
                    return .text(status: 404, body: "{\"error\":\"missing messages\"}")
                }
                // 1) 仅含 tool_result 的 user 消息不得生成 content=null 的包装消息。
                let hasNullUserContent = messages.contains { message in
                    message["role"] as? String == "user" && message["content"] is NSNull
                }
                guard !hasNullUserContent else {
                    return .text(status: 404, body: "{\"error\":\"user message with null content\"}")
                }
                // 2) 仅有 thinking 块的 assistant 消息 content 应为空串（null 会被上游拒绝）。
                let thinkingAssistant = messages.contains { message in
                    message["role"] as? String == "assistant" && (message["content"] as? String) == ""
                }
                guard thinkingAssistant else {
                    return .text(status: 404, body: "{\"error\":\"missing thinking assistant placeholder\"}")
                }
                // 3) tool_result 应转换为独立的 role=tool 消息。
                let toolMessages = messages.filter { $0["role"] as? String == "tool" }
                guard toolMessages.count == 1, toolMessages[0]["tool_call_id"] as? String == "call_1" else {
                    return .text(status: 404, body: "{\"error\":\"missing tool message\"}")
                }
                // 4) assistant 的 tool_calls 保持标准形状（content null + tool_calls）。
                let assistantToolCall = messages.contains { message in
                    message["role"] as? String == "assistant"
                        && message["content"] is NSNull
                        && (message["tool_calls"] as? [[String: Any]])?.isEmpty == false
                }
                guard assistantToolCall else {
                    return .text(status: 404, body: "{\"error\":\"missing assistant tool_calls message\"}")
                }
                let chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"shape ok\"}}]}\n\n"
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

        let local = LocalHTTPServer(port: 19101)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:19100")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["mock-token-123456"])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:19101/v1/messages")!)
        request.httpMethod = "POST"
        let body = """
        {"model":"deepseek/deepseek-v4-flash","max_tokens":100,"messages":[
          {"role":"user","content":"first ask"},
          {"role":"assistant","content":[{"type":"thinking","thinking":"think step"}]},
          {"role":"user","content":"use the tool"},
          {"role":"assistant","content":[{"type":"tool_use","id":"call_1","name":"lookup","input":{"q":"swift"}}]},
          {"role":"user","content":[{"type":"tool_result","tool_use_id":"call_1","content":"result"}]}
        ]}
        """
        request.httpBody = Data(body.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(text.contains("shape ok"))
    }
}
