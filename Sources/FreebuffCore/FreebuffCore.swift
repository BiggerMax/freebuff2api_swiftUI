import Foundation

/// A single cached upstream session, surfaced in the settings UI so each account's
/// occupied model slot and remaining time can be inspected and released manually.
public struct ActiveSessionInfo: Sendable, Identifiable, Equatable {
    public let id: String
    public let maskedToken: String
    public let model: String
    public let expiresAt: Date

    public init(id: String, maskedToken: String, model: String, expiresAt: Date) {
        self.id = id
        self.maskedToken = maskedToken
        self.model = model
        self.expiresAt = expiresAt
    }

    public var remaining: TimeInterval { expiresAt.timeIntervalSinceNow }
}

public actor FreebuffService {
    public let upstream: UpstreamClient
    public let server: LocalHTTPServer

    private var apiKey = "freebuff-default-key"
    private var accountPool = AccountPool()
    private var sessions: [String: SessionInfo] = [:]
    private var runs: [String: RunInfo] = [:]
    private var publicMode = false
    private let rateLimiter = RateLimiter()
    private let tunnelUsage: TunnelUsageTracker
    private let accountUsage: AccountUsageTracker
    private static let sessionReaperInterval: TimeInterval = 60
    private static let idleSessionLifetime: TimeInterval = 30 * 60
    private var sessionReaperTask: Task<Void, Never>?

    private struct SessionInfo: Sendable {
        let token: String
        let instanceID: String
        let model: String
        let expiresAt: Date
        let lastUsedAt: Date
    }

    private struct RunInfo: Sendable {
        let runID: String
        let childRunID: String
        let token: String
    }

    private struct ChatContext: Sendable {
        let token: String
        let model: String
        let instanceID: String
        let runID: String
    }

    private struct AssistantToolCall: Sendable {
        let index: Int
        var id: String
        var name: String
        var arguments: String
    }

    private struct AssistantDelta: Sendable {
        let text: String?
        let toolCalls: [AssistantToolCall]
    }

    private struct CollectedAssistant: Sendable {
        let text: String
        let toolCalls: [AssistantToolCall]
    }

    public init(
        server: LocalHTTPServer = LocalHTTPServer(),
        upstreamBaseURL: URL = URL(string: "https://www.codebuff.com")!,
        tunnelUsage: TunnelUsageTracker = TunnelUsageTracker(),
        accountUsage: AccountUsageTracker = AccountUsageTracker()
    ) {
        self.upstream = UpstreamClient(baseURL: upstreamBaseURL)
        self.server = server
        self.tunnelUsage = tunnelUsage
        self.accountUsage = accountUsage
    }

    /// Installs the request bridge after actor initialization, avoiding a strong UI/server cycle.
    nonisolated public func installHTTPHandler() {
        server.requestHandler = { [weak self] request in
            guard let self else {
                return .text(status: 503, body: "{\"error\":\"service_unavailable\"}")
            }
            return await self.handle(request)
        }
    }

    public func configure(apiKey: String, tokens: [String]) {
        self.apiKey = apiKey.isEmpty ? "freebuff-default-key" : apiKey
        self.accountPool.configure(tokens: tokens)
    }

    public func startLocalServer() {
        server.start()
        startSessionReaper()
    }

    public func stopLocalServer() {
        sessionReaperTask?.cancel()
        sessionReaperTask = nil
        server.stop()
    }

    /// Runs a background loop that periodically releases upstream sessions that
    /// have been idle for a while, so a leftover session from a previous model
    /// no longer holds the account's single session slot or sits inside the
    /// daily premium session budget after a model switch.
    private func startSessionReaper() {
        guard sessionReaperTask == nil else { return }
        sessionReaperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.sessionReaperInterval))
                guard let self else { return }
                await self.reapIdleSessions()
            }
        }
    }

    /// Deletes upstream sessions idle longer than the threshold and drops cached
    /// entries whose upstream session has already expired. Best-effort: a failed
    /// DELETE is ignored, but the local cache entry is still removed.
    func reapIdleSessions(now: Date = Date()) async {
        let cutoff = now.addingTimeInterval(-Self.idleSessionLifetime)
        let staleKeys = sessions.keys.filter { key in
            guard let session = sessions[key] else { return false }
            return session.lastUsedAt < cutoff || session.expiresAt <= now
        }
        for key in staleKeys {
            guard let session = sessions[key] else { continue }
            sessions.removeValue(forKey: key)
            _ = try? await upstream.request(
                path: "/api/v1/freebuff/session",
                method: "DELETE",
                token: session.token,
                headers: ["x-freebuff-instance-id": session.instanceID]
            )
        }
    }

    /// Best-effort release of every cached upstream session. Called when the app
    /// exits so sessions from the account pool are not left occupying the
    /// account's single session slot after quitting.
    public func releaseAllSessions() async {
        let entries = sessions
        sessions.removeAll(keepingCapacity: false)
        for session in entries.values {
            _ = try? await upstream.request(
                path: "/api/v1/freebuff/session",
                method: "DELETE",
                token: session.token,
                headers: ["x-freebuff-instance-id": session.instanceID]
            )
        }
    }

    public func accountPoolStatus() -> AccountPoolStatus {
        accountPool.status()
    }

    /// Enables public-facing enforcement (per-client rate limiting).
    /// Only turn this on while a tunnel is active.
    public func setPublicMode(_ enabled: Bool) {
        publicMode = enabled
    }

    public func accountDetails() -> [AccountDetail] {
        accountPool.details()
    }

    /// Snapshot of the sessions currently held in the account pool, for display
    /// in the settings UI (account, model and remaining time per session).
    public func activeSessions() -> [ActiveSessionInfo] {
        sessions.values.map { session in
            ActiveSessionInfo(
                id: session.instanceID,
                maskedToken: AccountPool.maskedID(for: session.token),
                model: session.model,
                expiresAt: session.expiresAt
            )
        }.sorted { $0.maskedToken < $1.maskedToken }
    }

    /// Releases a single cached session (upstream DELETE + local cache removal).
    /// No-op when the session is no longer cached.
    public func releaseSession(token: String, model: String) async {
        let key = "\(token.prefix(16)):\(model)"
        guard let session = sessions.removeValue(forKey: key) else { return }
        _ = try? await upstream.request(
            path: "/api/v1/freebuff/session",
            method: "DELETE",
            token: session.token,
            headers: ["x-freebuff-instance-id": session.instanceID]
        )
    }

    public func tunnelUsageSnapshot() async -> TunnelUsageSnapshot {
        await tunnelUsage.snapshot()
    }

    /// Re-fetches the model catalog from the upstream repository and applies
    /// it as the effective catalog used by the UI, `/v1/models` and request
    /// fallbacks. Returns the refreshed catalog.
    public func refreshModelCatalog() async throws -> [ModelDescriptor] {
        let fetched = try await ModelCatalogFetcher.fetch()
        ModelCatalog.applyRemote(fetched)
        return ModelCatalog.local
    }

    /// Today's per-account usage ledger merged with each account's current
    /// session and cooling state, ordered like the configured tokens.
    public func accountUsageSnapshot() async -> [AccountUsageEntry] {
        let usage = await accountUsage.snapshot()
        let details = accountPool.details()
        return accountPool.allTokens.map { token in
            let masked = AccountPool.maskedID(for: token)
            let counters = usage[AccountUsageTracker.storageKey(for: token)] ?? .zero
            // Sessions are cached per (token-prefix, model); surface the most
            // recently used one for this account.
            let session = sessions.values
                .filter { $0.token == token }
                .max { $0.lastUsedAt < $1.lastUsedAt }
            let detail = details.first { $0.maskedID == masked }
            return AccountUsageEntry(
                maskedToken: masked,
                requestCount: counters.requestCount,
                bytesIn: counters.bytesIn,
                bytesOut: counters.bytesOut,
                model: session?.model,
                expiresAt: session?.expiresAt,
                isCooling: detail?.isCooling ?? false,
                coolsUntil: detail?.coolsUntil,
                lastUsedAt: detail?.lastUsed
            )
        }
    }

    public func complete(messages: [ChatMessage], model: String) async throws -> String {
        let payload = messages.map { ["role": $0.role.rawValue, "content": $0.content] as [String: Any] }
        let stream = try await makeChatStream(messages: payload, model: model)
        return try await collectAssistantText(from: stream)
    }

    private func handle(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        let shouldTrack = publicMode && request.method != "OPTIONS"
        if shouldTrack {
            await tunnelUsage.recordRequest(bytesIn: Int64(request.body.count))
        }

        let response = await route(request)
        let logged = shouldTrack ? trackedResponse(response) : response
        // One line per request so misbehaving clients (LobeChat, pi,
        // cc-router, …) can be diagnosed from stdout/console logs.
        print("[freebuff2api] \(request.method) \(request.path) -> \(logged.status)")
        return logged
    }

    private func route(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        if request.method == "OPTIONS" {
            return .data(status: 204, body: Data())
        }
        if publicMode, request.method == "GET", request.path == "/healthz" {
            return .text(status: 200, body: healthJSON())
        }
        if publicMode, request.method != "OPTIONS", request.path != "/healthz" {
            let clientIP = Self.clientIP(from: request)
            guard await rateLimiter.allow(clientIP) else {
                if isAnthropicPath(request.path) {
                    return anthropicError(status: 429, type: "rate_limit_error", message: "Too many requests, please slow down")
                }
                return .text(status: 429, body: "{\"error\":{\"message\":\"Rate limit exceeded\",\"type\":\"rate_limit_error\"}}")
            }
        }
        if request.method == "GET", request.path == "/healthz" {
            return .text(status: 200, body: healthJSON())
        }

        guard authorized(request) else {
            if isAnthropicPath(request.path) {
                return anthropicError(status: 401, type: "authentication_error", message: "Invalid API key")
            }
            return .text(status: 401, body: "{\"error\":{\"message\":\"Invalid API key\",\"type\":\"auth_error\"}}")
        }
        if request.method == "GET", (request.path == "/v1/models" || request.path == "/models") {
            return .text(status: 200, body: modelsJSON())
        }
        if request.method == "POST", (request.path == "/v1/chat/completions" || request.path == "/chat/completions") {
            return await handleChatCompletions(request)
        }
        if request.method == "POST", (request.path == "/v1/responses" || request.path == "/responses") {
            return await handleResponses(request)
        }
        if request.method == "POST", (request.path == "/v1/messages/count_tokens" || request.path == "/messages/count_tokens") {
            return handleAnthropicCountTokens(request)
        }
        if request.method == "POST", (request.path == "/v1/messages" || request.path == "/messages") {
            return await handleAnthropicMessages(request)
        }
        return .text(status: 404, body: "{\"error\":{\"message\":\"Not found\",\"type\":\"not_found\"}}")
    }

    private func trackedResponse(_ response: LocalHTTPResponse) -> LocalHTTPResponse {
        let tracker = tunnelUsage
        let body = AsyncThrowingStream<Data, Error> { continuation in
            Task {
                do {
                    for try await chunk in response.body {
                        await tracker.recordResponse(bytesOut: Int64(chunk.count))
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        return LocalHTTPResponse(status: response.status, headers: response.headers, body: body)
    }

    private func authorized(_ request: LocalHTTPRequest) -> Bool {
        let expected = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if expected.isEmpty { return false }
        if let authorization = request.header("authorization"), authorization.hasPrefix("Bearer ") {
            return String(authorization.dropFirst(7)) == expected
        }
        return request.header("x-api-key") == expected
    }

    private func healthJSON() -> String {
        let status = accountPool.status()
        let accountState = status.total == 0 ? "not_configured" : (status.available > 0 ? "configured" : "cooling_down")
        return "{\"status\":\"ok\",\"version\":\"\(AppInfo.version)\",\"accounts\":\(status.total),\"available_accounts\":\(status.available),\"cooling_down_accounts\":\(status.coolingDown),\"account_state\":\"\(accountState)\"}"
    }

    private func modelsJSON() -> String {
        ModelCatalog.modelsListJSON()
    }

    private func handleChatCompletions(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return .text(status: 400, body: "{\"error\":{\"message\":\"Invalid JSON body\",\"type\":\"invalid_request_error\"}}")
        }
        let model = json["model"] as? String ?? ModelCatalog.local[0].id
        let messages = json["messages"] as? [[String: Any]] ?? []
        do {
            let stream = try await makeChatStream(messages: messages, model: model, parameters: json, requestBodyBytes: Int64(request.body.count))
            if json["stream"] as? Bool == true {
                return LocalHTTPResponse(
                    status: 200,
                    headers: [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Cache-Control": "no-cache",
                        "Connection": "close",
                        "Access-Control-Allow-Origin": "*",
                    ],
                    body: stream
                )
            }
            let completed = try await collectAssistant(from: stream)
            var message: [String: Any] = ["role": "assistant", "content": completed.text]
            if !completed.toolCalls.isEmpty { message["tool_calls"] = openAIToolCalls(completed.toolCalls) }
            let response: [String: Any] = [
                "id": "chatcmpl-\(UUID().uuidString)",
                "object": "chat.completion",
                "created": Int(Date().timeIntervalSince1970),
                "model": model,
                "choices": [[
                    "index": 0,
                    "message": message,
                    "finish_reason": completed.toolCalls.isEmpty ? "stop" : "tool_calls",
                ]],
                "usage": [
                    "prompt_tokens": 0,
                    "completion_tokens": max(1, completed.text.split { $0 == " " || $0 == "\n" }.count),
                    "total_tokens": 0,
                ],
            ]
            return try jsonResponse(response)
        } catch let error as ServiceError {
            let status: Int
            switch error {
            case .allAccountsCooling: status = 429
            case .missingToken: status = 503
            default: status = 502
            }
            return .text(status: status, body: "{\"error\":{\"message\":\"\(escapeJSON(error.localizedDescription))\",\"type\":\"upstream_error\"}}")
        } catch {
            return .text(status: 502, body: "{\"error\":{\"message\":\"\(escapeJSON(error.localizedDescription))\",\"type\":\"upstream_error\"}}")
        }
    }

    private func handleResponses(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return .text(status: 400, body: "{\"error\":{\"message\":\"Invalid JSON body\",\"type\":\"invalid_request_error\"}}")
        }
        let model = json["model"] as? String ?? ModelCatalog.local[0].id
        let messages = responseMessages(from: json)
        let chatParameters = responsesToChatParameters(json)
        do {
            let stream = try await makeChatStream(messages: messages, model: model, parameters: chatParameters, requestBodyBytes: Int64(request.body.count))
            if json["stream"] as? Bool == true {
                return LocalHTTPResponse(
                    status: 200,
                    headers: [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Cache-Control": "no-cache",
                        "Connection": "close",
                        "Access-Control-Allow-Origin": "*",
                    ],
                    body: makeResponsesStream(from: stream, model: model)
                )
            }
            let text = try await collectAssistantText(from: stream)
            return try jsonResponse(responseObject(model: model, text: text))
        } catch {
            return .text(status: 502, body: "{\"error\":{\"message\":\"\(escapeJSON(error.localizedDescription))\",\"type\":\"upstream_error\"}}")
        }
    }

    private func handleAnthropicCountTokens(_ request: LocalHTTPRequest) -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return anthropicError(status: 400, type: "invalid_request_error", message: "Invalid JSON body")
        }
        let messages = anthropicMessages(from: json)
        let system = contentText(json["system"])
        let totalCharacters = messages.reduce(system.count) { partial, message in
            partial + contentText(message["content"]).count
        }
        let estimatedTokens = max(1, (totalCharacters + 3) / 4)
        return .text(status: 200, body: "{\"input_tokens\":\(estimatedTokens)}")
    }

    private func handleAnthropicMessages(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return anthropicError(status: 400, type: "invalid_request_error", message: "Invalid JSON body")
        }
        let requestedModel = json["model"] as? String ?? ModelCatalog.local[0].id
        // Anthropic-compatible clients usually send Claude model names. The
        // upstream only accepts Freebuff model IDs, so resolve aliases before
        // creating the session and building the upstream payload.
        let model = anthropicModelID(for: requestedModel)
        let messages = anthropicMessages(from: json)
        let system = contentText(json["system"])
        var openAIMessages: [[String: Any]] = []
        if !system.isEmpty { openAIMessages.append(["role": "system", "content": system]) }
        openAIMessages.append(contentsOf: messages)
        var parameters = json
        if let tools = json["tools"] { parameters["tools"] = openAITools(from: tools) }
        if let toolChoice = json["tool_choice"] { parameters["tool_choice"] = openAIToolChoice(from: toolChoice) }

        do {
            let stream = try await makeChatStream(messages: openAIMessages, model: model, parameters: parameters, requestBodyBytes: Int64(request.body.count))
            if json["stream"] as? Bool == true {
                return LocalHTTPResponse(
                    status: 200,
                    headers: [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Cache-Control": "no-cache",
                        "Connection": "close",
                        "Access-Control-Allow-Origin": "*",
                    ],
                    body: makeAnthropicStream(from: stream, model: model)
                )
            }
            let completed = try await collectAssistant(from: stream)
            return try jsonResponse(anthropicResponse(model: model, text: completed.text, toolCalls: completed.toolCalls))
        } catch {
            return anthropicError(status: 502, type: "api_error", message: error.localizedDescription)
        }
    }

    private func responseMessages(from json: [String: Any]) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        if let instructions = json["instructions"] as? String, !instructions.isEmpty {
            messages.append(["role": "system", "content": instructions])
        }
        if let input = json["input"] as? String {
            messages.append(["role": "user", "content": input])
        } else if let input = json["input"] as? [[String: Any]] {
            for item in input {
                let role = item["role"] as? String ?? "user"
                let content = contentText(item["content"])
                if !content.isEmpty { messages.append(["role": role, "content": content]) }
            }
        }
        return messages
    }

    private func anthropicMessages(from json: [String: Any]) -> [[String: Any]] {
        guard let rawMessages = json["messages"] as? [[String: Any]] else { return [] }
        var result: [[String: Any]] = []
        for message in rawMessages {
            let role = message["role"] as? String ?? "user"
            guard let blocks = message["content"] as? [[String: Any]] else {
                let content = contentText(message["content"])
                if !content.isEmpty { result.append(["role": role, "content": content]) }
                continue
            }

            var textParts: [String] = []
            var toolCalls: [[String: Any]] = []
            var toolResults: [[String: Any]] = []
            for block in blocks {
                switch block["type"] as? String {
                case "text", "input_text":
                    if let text = block["text"] as? String { textParts.append(text) }
                case "tool_use":
                    guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                    let input = block["input"] as? [String: Any] ?? [:]
                    let arguments = (try? JSONSerialization.data(withJSONObject: input)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    toolCalls.append([
                        "id": id,
                        "type": "function",
                        "function": ["name": name, "arguments": arguments],
                    ])
                case "tool_result":
                    guard let toolCallID = block["tool_use_id"] as? String else { continue }
                    toolResults.append([
                        "role": "tool",
                        "tool_call_id": toolCallID,
                        "content": contentText(block["content"]),
                    ])
                default:
                    if let text = block["text"] as? String { textParts.append(text) }
                }
            }

            if !textParts.isEmpty || !toolCalls.isEmpty {
                var assistantMessage: [String: Any] = ["role": role]
                if !textParts.isEmpty { assistantMessage["content"] = textParts.joined(separator: "\n") }
                else { assistantMessage["content"] = NSNull() }
                if !toolCalls.isEmpty { assistantMessage["tool_calls"] = toolCalls }
                result.append(assistantMessage)
            }
            if !toolResults.isEmpty { result.append(contentsOf: toolResults) }
        }
        return result
    }

    private func openAITools(from value: Any) -> [[String: Any]] {
        guard let tools = value as? [[String: Any]] else { return [] }
        return tools.compactMap { tool in
            guard let name = tool["name"] as? String else { return nil }
            var function: [String: Any] = ["name": name]
            if let description = tool["description"] as? String { function["description"] = description }
            function["parameters"] = tool["input_schema"] as? [String: Any] ?? ["type": "object"]
            return ["type": "function", "function": function]
        }
    }

    private func openAIToolChoice(from value: Any) -> Any {
        if let choice = value as? String {
            return choice == "any" ? "required" : choice
        }
        if let choice = value as? [String: Any], let name = choice["name"] as? String {
            return ["type": "function", "function": ["name": name]]
        }
        return "auto"
    }

    private func anthropicModelID(for requestedModel: String) -> String {
        let trimmed = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = ModelCatalog.local.first(where: { $0.id == trimmed }) {
            return exact.id
        }

        let shortName = trimmed
            .replacingOccurrences(of: "anthropic/", with: "", options: [.caseInsensitive])
            .lowercased()
        if let suffixMatch = ModelCatalog.local.first(where: {
            $0.id.lowercased().hasSuffix("/\(shortName)")
        }) {
            return suffixMatch.id
        }

        // Keep the Anthropic adapter usable with clients whose model is
        // configured as a Claude name (for example claude-sonnet-4-*).
        // This is the same compatibility behavior as the legacy adapter.
        return ModelCatalog.local[0].id
    }

    private func contentText(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let blocks = value as? [[String: Any]] {
            return blocks.compactMap { block in
                if let text = block["text"] as? String { return text }
                if let content = block["content"] { return contentText(content) }
                return nil
            }.joined(separator: "\n")
        }
        return ""
    }

    private func responseObject(model: String, text: String, id: String? = nil) -> [String: Any] {
        let responseID = id ?? "resp_\(UUID().uuidString)"
        return [
            "id": responseID,
            "object": "response",
            "status": "completed",
            "created_at": Int(Date().timeIntervalSince1970),
            "model": model,
            "output": [[
                "id": "msg_\(UUID().uuidString)",
                "type": "message",
                "role": "assistant",
                "content": [["type": "output_text", "text": text, "annotations": []]],
            ]],
            "output_text": text,
            "usage": ["input_tokens": 0, "output_tokens": max(1, text.count / 4), "total_tokens": max(1, text.count / 4)],
        ]
    }

    private func anthropicResponse(model: String, text: String, toolCalls: [AssistantToolCall]) -> [String: Any] {
        var content: [[String: Any]] = []
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        for call in toolCalls {
            let input = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
            content.append(["type": "tool_use", "id": call.id, "name": call.name, "input": input])
        }
        return [
            "id": "msg_\(UUID().uuidString)",
            "type": "message",
            "role": "assistant",
            "model": model,
            "content": content,
            "stop_reason": toolCalls.isEmpty ? "end_turn" : "tool_use",
            "stop_sequence": NSNull(),
            "usage": ["input_tokens": 0, "output_tokens": max(1, (text.count / 4) + toolCalls.count)],
        ]
    }

    /// Streams a Responses-API-compatible SSE sequence. Codex and other
    /// Responses clients discard `output_text.delta` events unless an output
    /// item and content part were announced first (`response.output_item.added`
    /// then `response.content_part.added`); without them the CLI shows no
    /// output at all. Function calls are announced the same way and streamed
    /// via `response.function_call_arguments.delta`.
    private func makeResponsesStream(from stream: AsyncThrowingStream<Data, Error>, model: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            Task {
                let responseID = "resp_\(UUID().uuidString)"
                if let created = try? JSONSerialization.data(withJSONObject: ["type": "response.created", "response": ["id": responseID, "object": "response", "status": "in_progress", "model": model]]) {
                    continuation.yield(sseEvent(name: "response.created", data: created))
                }
                func emit(_ event: String, _ object: [String: Any]) {
                    if let data = try? JSONSerialization.data(withJSONObject: object) {
                        continuation.yield(sseEvent(name: event, data: data))
                    }
                }
                // Ordered output items in first-appearance order: nil == text item,
                // otherwise the upstream tool-call index.
                var itemOrder: [Int?] = []
                // Text item state.
                var textItemID: String?
                var textOutputIndex: Int?
                var textArguments = ""
                // Tool-call item state keyed by upstream tool index.
                var toolItems: [Int: (id: String, index: Int, name: String, callID: String, arguments: String)] = [:]
                var nextOutputIndex = 0
                func startTextItem() {
                    guard textItemID == nil else { return }
                    let id = "msg_\(UUID().uuidString)"
                    let index = nextOutputIndex
                    nextOutputIndex += 1
                    textItemID = id
                    textOutputIndex = index
                    itemOrder.append(nil)
                    emit("response.output_item.added", [
                        "type": "response.output_item.added",
                        "output_index": index,
                        "item": ["id": id, "type": "message", "role": "assistant", "status": "in_progress", "content": []],
                    ])
                    emit("response.content_part.added", [
                        "type": "response.content_part.added",
                        "item_id": id,
                        "output_index": index,
                        "content_index": 0,
                        "part": ["type": "output_text", "text": "", "annotations": []],
                    ])
                }
                func startToolItem(_ call: AssistantToolCall) {
                    guard toolItems[call.index] == nil else { return }
                    let id = "fc_\(UUID().uuidString)"
                    let index = nextOutputIndex
                    nextOutputIndex += 1
                    toolItems[call.index] = (id: id, index: index, name: call.name, callID: call.id, arguments: "")
                    itemOrder.append(call.index)
                    emit("response.output_item.added", [
                        "type": "response.output_item.added",
                        "output_index": index,
                        "item": ["id": id, "type": "function_call", "status": "in_progress", "name": call.name, "arguments": "", "call_id": call.id],
                    ])
                }
                do {
                    for try await chunk in stream {
                        for delta in assistantDeltas(from: chunk) {
                            if let text = delta.text, !text.isEmpty {
                                startTextItem()
                                textArguments += text
                                emit("response.output_text.delta", [
                                    "type": "response.output_text.delta",
                                    "item_id": textItemID!,
                                    "output_index": textOutputIndex!,
                                    "content_index": 0,
                                    "delta": text,
                                ])
                            }
                            for call in delta.toolCalls {
                                startToolItem(call)
                                toolItems[call.index]!.arguments += call.arguments
                                emit("response.function_call_arguments.delta", [
                                    "type": "response.function_call_arguments.delta",
                                    "item_id": toolItems[call.index]!.id,
                                    "output_index": toolItems[call.index]!.index,
                                    "delta": call.arguments,
                                ])
                            }
                        }
                    }
                    // Closing events in output-index order.
                    for key in itemOrder {
                        if let key {
                            let item = toolItems[key]!
                            emit("response.function_call_arguments.done", [
                                "type": "response.function_call_arguments.done",
                                "item_id": item.id,
                                "output_index": item.index,
                                "arguments": item.arguments,
                            ])
                            emit("response.output_item.done", [
                                "type": "response.output_item.done",
                                "output_index": item.index,
                                "item": [
                                    "id": item.id,
                                    "type": "function_call",
                                    "status": "completed",
                                    "name": item.name,
                                    "arguments": item.arguments,
                                    "call_id": item.callID,
                                ],
                            ])
                        } else if let id = textItemID, let index = textOutputIndex {
                            emit("response.output_text.done", [
                                "type": "response.output_text.done",
                                "item_id": id,
                                "output_index": index,
                                "content_index": 0,
                                "text": textArguments,
                            ])
                            emit("response.content_part.done", [
                                "type": "response.content_part.done",
                                "item_id": id,
                                "output_index": index,
                                "content_index": 0,
                                "part": ["type": "output_text", "text": textArguments, "annotations": []],
                            ])
                            emit("response.output_item.done", [
                                "type": "response.output_item.done",
                                "output_index": index,
                                "item": [
                                    "id": id,
                                    "type": "message",
                                    "status": "completed",
                                    "role": "assistant",
                                    "content": [["type": "output_text", "text": textArguments, "annotations": []]],
                                ],
                            ])
                        }
                    }
                    // Full output array for response.completed.
                    var output: [[String: Any]] = []
                    for key in itemOrder {
                        if let key {
                            let item = toolItems[key]!
                            output.append([
                                "id": item.id,
                                "type": "function_call",
                                "status": "completed",
                                "name": item.name,
                                "arguments": item.arguments,
                                "call_id": item.callID,
                            ])
                        } else if let id = textItemID {
                            output.append([
                                "id": id,
                                "type": "message",
                                "status": "completed",
                                "role": "assistant",
                                "content": [["type": "output_text", "text": textArguments, "annotations": []]],
                            ])
                        }
                    }
                    emit("response.completed", [
                        "type": "response.completed",
                        "response": [
                            "id": responseID,
                            "object": "response",
                            "status": "completed",
                            "created_at": Int(Date().timeIntervalSince1970),
                            "model": model,
                            "output": output,
                            "output_text": textArguments,
                            "usage": ["input_tokens": 0, "output_tokens": max(1, textArguments.count / 4), "total_tokens": max(1, textArguments.count / 4)],
                        ],
                    ])
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }

    private func makeAnthropicStream(from stream: AsyncThrowingStream<Data, Error>, model: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            Task {
                let messageID = "msg_\(UUID().uuidString)"
                let start: [String: Any] = ["type": "message_start", "message": ["id": messageID, "type": "message", "role": "assistant", "model": model, "content": [], "stop_reason": NSNull(), "stop_sequence": NSNull(), "usage": ["input_tokens": 0, "output_tokens": 0]]]
                if let data = try? JSONSerialization.data(withJSONObject: start) { continuation.yield(sseEvent(name: "message_start", data: data)) }
                var nextBlockIndex = 0
                var textBlockIndex: Int?
                var toolBlockIndexes: [Int: Int] = [:]
                var sawToolCall = false
                do {
                    for try await chunk in stream {
                        for delta in assistantDeltas(from: chunk) {
                            if let text = delta.text, !text.isEmpty {
                                if textBlockIndex == nil {
                                    textBlockIndex = nextBlockIndex
                                    nextBlockIndex += 1
                                    let payload: [String: Any] = ["type": "content_block_start", "index": textBlockIndex!, "content_block": ["type": "text", "text": ""]]
                                    if let data = try? JSONSerialization.data(withJSONObject: payload) { continuation.yield(sseEvent(name: "content_block_start", data: data)) }
                                }
                                let payload: [String: Any] = ["type": "content_block_delta", "index": textBlockIndex!, "delta": ["type": "text_delta", "text": text]]
                                if let data = try? JSONSerialization.data(withJSONObject: payload) { continuation.yield(sseEvent(name: "content_block_delta", data: data)) }
                            }
                            for call in delta.toolCalls {
                                sawToolCall = true
                                if let textIndex = textBlockIndex {
                                    if let data = try? JSONSerialization.data(withJSONObject: ["type": "content_block_stop", "index": textIndex]) { continuation.yield(sseEvent(name: "content_block_stop", data: data)) }
                                    textBlockIndex = nil
                                }
                                if toolBlockIndexes[call.index] == nil {
                                    let blockIndex = nextBlockIndex
                                    nextBlockIndex += 1
                                    toolBlockIndexes[call.index] = blockIndex
                                    let payload: [String: Any] = ["type": "content_block_start", "index": blockIndex, "content_block": ["type": "tool_use", "id": call.id.isEmpty ? "tool_call_\(call.index)" : call.id, "name": call.name, "input": [:]]]
                                    if let data = try? JSONSerialization.data(withJSONObject: payload) { continuation.yield(sseEvent(name: "content_block_start", data: data)) }
                                }
                                if !call.arguments.isEmpty, let blockIndex = toolBlockIndexes[call.index] {
                                    let payload: [String: Any] = ["type": "content_block_delta", "index": blockIndex, "delta": ["type": "input_json_delta", "partial_json": call.arguments]]
                                    if let data = try? JSONSerialization.data(withJSONObject: payload) { continuation.yield(sseEvent(name: "content_block_delta", data: data)) }
                                }
                            }
                        }
                    }
                    if let textIndex = textBlockIndex, let data = try? JSONSerialization.data(withJSONObject: ["type": "content_block_stop", "index": textIndex]) { continuation.yield(sseEvent(name: "content_block_stop", data: data)) }
                    for blockIndex in toolBlockIndexes.values.sorted() {
                        if let data = try? JSONSerialization.data(withJSONObject: ["type": "content_block_stop", "index": blockIndex]) { continuation.yield(sseEvent(name: "content_block_stop", data: data)) }
                    }
                    let stopReason = sawToolCall ? "tool_use" : "end_turn"
                    if let data = try? JSONSerialization.data(withJSONObject: ["type": "message_delta", "delta": ["stop_reason": stopReason, "stop_sequence": NSNull()], "usage": ["output_tokens": 0]]) { continuation.yield(sseEvent(name: "message_delta", data: data)) }
                    if let data = try? JSONSerialization.data(withJSONObject: ["type": "message_stop"]) { continuation.yield(sseEvent(name: "message_stop", data: data)) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }

    private func assistantDeltas(from chunk: Data) -> [AssistantDelta] {
        let text = String(decoding: chunk, as: UTF8.self)
        return text.components(separatedBy: "\n").compactMap { line in
            guard line.hasPrefix("data:") else { return nil }
            let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard value != "[DONE]", let data = value.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = object["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any]
            else { return nil }
            var toolCalls: [AssistantToolCall] = []
            if let rawCalls = delta["tool_calls"] as? [[String: Any]] {
                for rawCall in rawCalls {
                    let index = rawCall["index"] as? Int ?? 0
                    let function = rawCall["function"] as? [String: Any]
                    toolCalls.append(AssistantToolCall(
                        index: index,
                        id: rawCall["id"] as? String ?? "",
                        name: function?["name"] as? String ?? "",
                        arguments: function?["arguments"] as? String ?? ""
                    ))
                }
            }
            return AssistantDelta(text: delta["content"] as? String, toolCalls: toolCalls)
        }
    }

    private func sseEvent(name: String, data: Data) -> Data {
        var result = Data("event: \(name)\n".utf8)
        result.append(Data("data: \(String(decoding: data, as: UTF8.self))\n\n".utf8))
        return result
    }

    private static func clientIP(from request: LocalHTTPRequest) -> String {
        if let ip = request.header("cf-connecting-ip"), !ip.isEmpty { return ip }
        if let forwarded = request.header("x-forwarded-for"), let first = forwarded.split(separator: ",").first {
            return String(first).trimmingCharacters(in: .whitespaces)
        }
        return "unknown"
    }

    private func isAnthropicPath(_ path: String) -> Bool {
        path == "/v1/messages" || path == "/messages" || path == "/v1/messages/count_tokens" || path == "/messages/count_tokens"
    }

    private func anthropicError(status: Int, type: String, message: String) -> LocalHTTPResponse {
        let body = "{\"type\":\"error\",\"error\":{\"type\":\"\(escapeJSON(type))\",\"message\":\"\(escapeJSON(message))\"}}"
        return .text(status: status, body: body)
    }

    private func makeChatStream(
        messages: [[String: Any]],
        model: String,
        parameters: [String: Any] = [:],
        requestBodyBytes: Int64 = 0
    ) async throws -> AsyncThrowingStream<Data, Error> {
        guard accountPool.count > 0 else { throw ServiceError.missingToken }
        let preferred = sessions.values.first {
            $0.model == model && $0.expiresAt > Date().addingTimeInterval(60)
        }?.token
        let candidates = accountPool.orderedCandidates(preferredToken: preferred)
        guard !candidates.isEmpty else {
            let retryAfter = Int(accountPool.retryAfter() ?? 0)
            throw ServiceError.allAccountsCooling(retryAfter)
        }

        var lastError: Error?
        for token in candidates {
            do {
                let stream = try await makeChatStream(
                    for: token,
                    messages: messages,
                    model: model,
                    parameters: parameters
                )
                accountPool.recordUsage(token: token)
                await accountUsage.recordRequest(token: token, bytesIn: requestBodyBytes)
                return accountUsage.trackedStream(token: token, stream: stream)
            } catch let error as ServiceError {
                guard shouldRotate(for: error) else { throw error }
                accountPool.markCooldown(token: token, for: cooldownDuration(for: error))
                accountPool.recordFailure(token: token)
                lastError = error
            } catch {
                throw error
            }
        }
        if accountPool.status().available == 0 {
            throw ServiceError.allAccountsCooling(Int(accountPool.retryAfter() ?? 0))
        }
        throw lastError ?? ServiceError.allAccountsCooling(Int(accountPool.retryAfter() ?? 0))
    }

    private func makeChatStream(
        for token: String,
        messages: [[String: Any]],
        model: String,
        parameters: [String: Any]
    ) async throws -> AsyncThrowingStream<Data, Error> {
        let session = try await ensureSession(token: token, model: model)
        let agent = ModelCatalog.local.first(where: { $0.id == model })?.agent ?? "base2-free-mimo"
        let run = try await startRunChain(token: token, agent: agent)
        let context = ChatContext(token: token, model: model, instanceID: session.instanceID, runID: run.runID)
        let body = try makeUpstreamBody(messages: messages, model: model, session: session, runID: run.runID, parameters: parameters)
        let upstreamResponse = try await upstream.stream(
            path: "/api/v1/chat/completions",
            token: token,
            body: body,
            headers: [
                "x-freebuff-instance-id": session.instanceID,
                "User-Agent": Self.freebuffSDKUserAgent,
            ]
        )
        guard (200..<300).contains(upstreamResponse.1) else {
            await finishRunChain(context: context)
            let detail = await Self.upstreamErrorDetail(upstreamResponse.0)
            throw ServiceError.upstreamStatus(upstreamResponse.1, detail)
        }

        return AsyncThrowingStream { continuation in
            Task {
                var decoder = SSEDecoder()
                do {
                    for try await line in upstreamResponse.0.lines {
                        let events = try decoder.append(Data((line + "\n").utf8))
                        for event in events where !event.data.isEmpty {
                            for payload in event.data.split(separator: "\n", omittingEmptySubsequences: true) {
                                continuation.yield(Data("data: \(payload)\n\n".utf8))
                            }
                        }
                    }
                    for event in decoder.finish() where !event.data.isEmpty {
                        for payload in event.data.split(separator: "\n", omittingEmptySubsequences: true) {
                            continuation.yield(Data("data: \(payload)\n\n".utf8))
                        }
                    }
                    continuation.yield(Data("data: [DONE]\n\n".utf8))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                await self.finishRunChain(context: context)
            }
        }
    }

    private func shouldRotate(for error: ServiceError) -> Bool {
        switch error {
        case .upstreamStatus(let status, _), .sessionFailed(let status, _), .runFailed(let status):
            return [401, 403, 429].contains(status)
        case .allAccountsCooling, .missingToken, .invalidJSON:
            return false
        }
    }

    private func cooldownDuration(for error: ServiceError) -> TimeInterval {
        switch error {
        case .upstreamStatus(let status, _), .sessionFailed(let status, _), .runFailed(let status):
            return status == 429 ? 5 * 60 : 10 * 60
        case .allAccountsCooling, .missingToken, .invalidJSON:
            return 60
        }
    }

    private func collectAssistantText(from stream: AsyncThrowingStream<Data, Error>) async throws -> String {
        try await collectAssistant(from: stream).text
    }

    private func collectAssistant(from stream: AsyncThrowingStream<Data, Error>) async throws -> CollectedAssistant {
        var content = ""
        var calls: [Int: AssistantToolCall] = [:]
        let maxTextCharacters = 1_000_000
        let maxToolArgumentCharacters = 256_000
        for try await chunk in stream {
            for delta in assistantDeltas(from: chunk) {
                if let text = delta.text, content.count < maxTextCharacters {
                    content += String(text.prefix(maxTextCharacters - content.count))
                }
                for call in delta.toolCalls {
                    var existing = calls[call.index] ?? call
                    if !call.id.isEmpty { existing.id = call.id }
                    if !call.name.isEmpty { existing.name += call.name }
                    if existing.arguments.count < maxToolArgumentCharacters {
                        existing.arguments += String(call.arguments.prefix(maxToolArgumentCharacters - existing.arguments.count))
                    }
                    calls[call.index] = existing
                }
            }
        }
        return CollectedAssistant(text: content, toolCalls: calls.values.sorted { $0.index < $1.index })
    }

    private func openAIToolCalls(_ calls: [AssistantToolCall]) -> [[String: Any]] {
        calls.map { call in
            [
                "id": call.id,
                "type": "function",
                "function": ["name": call.name, "arguments": call.arguments],
            ]
        }
    }

    private func ensureSession(token: String, model: String) async throws -> SessionInfo {
        let key = "\(token.prefix(16)):\(model)"
        let now = Date()
        if let cached = sessions[key], cached.expiresAt > now.addingTimeInterval(60) {
            let refreshed = SessionInfo(
                token: cached.token,
                instanceID: cached.instanceID,
                model: cached.model,
                expiresAt: cached.expiresAt,
                lastUsedAt: now
            )
            sessions[key] = refreshed
            return refreshed
        }

        let current = try await upstream.request(
            path: "/api/v1/freebuff/session",
            token: token,
            headers: ["x-freebuff-include-unused-rate-limits": "1"]
        )
        if current.statusCode == 200,
           let object = try? jsonObject(current.data),
           object["status"] as? String == "active",
           let instanceID = object["instanceId"] as? String {
            if object["model"] as? String == nil || object["model"] as? String == model {
                let session = SessionInfo(token: token, instanceID: instanceID, model: model, expiresAt: expiry(from: object), lastUsedAt: now)
                sessions[key] = session
                return session
            }

            // Freebuff permits only one active model session per account. A
            // different active model must be explicitly released first;
            // otherwise the following POST returns HTTP 409 model_locked.
            _ = try? await upstream.request(
                path: "/api/v1/freebuff/session",
                method: "DELETE",
                token: token,
                headers: ["x-freebuff-instance-id": instanceID]
            )
        }

        let instanceID = UUID().uuidString
        let created = try await upstream.request(
            path: "/api/v1/freebuff/session",
            method: "POST",
            token: token,
            headers: [
                "x-freebuff-model": model,
                "x-freebuff-instance-id": instanceID,
            ]
        )
        guard created.statusCode == 200,
              let object = try? jsonObject(created.data),
              object["status"] as? String == "active",
              let returnedID = object["instanceId"] as? String
        else {
            throw ServiceError.sessionFailed(created.statusCode, String(String(decoding: created.data, as: UTF8.self).prefix(300)))
        }
        let session = SessionInfo(token: token, instanceID: returnedID, model: model, expiresAt: expiry(from: object), lastUsedAt: now)
        sessions[key] = session
        return session
    }

    private func startRunChain(token: String, agent: String) async throws -> RunInfo {
        let main = try await startRun(token: token, agent: agent, ancestors: [])
        let child = try await startRun(token: token, agent: "context-pruner", ancestors: [main])
        let run = RunInfo(runID: main, childRunID: child, token: token)
        runs[main] = run
        return run
    }

    private func startRun(token: String, agent: String, ancestors: [String]) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "action": "START",
            "agentId": agent,
            "ancestorRunIds": ancestors,
        ])
        let response = try await upstream.request(path: "/api/v1/agent-runs", method: "POST", token: token, body: body)
        guard response.statusCode == 200,
              let object = try? jsonObject(response.data),
              let runID = object["runId"] as? String
        else {
            throw ServiceError.runFailed(response.statusCode)
        }
        return runID
    }

    private func finishRunChain(context: ChatContext) async {
        guard let run = runs.removeValue(forKey: context.runID) else { return }
        guard let body = try? JSONSerialization.data(withJSONObject: [
            "action": "FINISH",
            "runId": run.runID,
            "status": "completed",
            "totalSteps": 1,
            "directCredits": 0,
            "totalCredits": 0,
        ]) else { return }
        _ = try? await upstream.request(path: "/api/v1/agent-runs", method: "POST", token: run.token, body: body)
    }

    private static let freebuffSDKUserAgent = "ai-sdk/openai-compatible/0.0.141/codebuff"

    private static let reasoningEffortRank = ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    private static var endTurnTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "end_turn",
                "description": "Signal the end of the current task.",
                "parameters": ["type": "object", "properties": [:] as [String: Any]],
            ],
        ]
    }

    /// Clamps a requested reasoning effort down to the nearest rung the model
    /// exposes (same behavior as the reference handler), leaving unknown or
    /// already-valid values untouched.
    private static func clampReasoningEffort(_ requested: String, for model: String) -> String {
        guard let allowed = ModelCatalog.reasoningEfforts[model], !allowed.isEmpty else { return requested }
        let wantedRank = reasoningEffortRank.firstIndex(of: requested) ?? -1
        guard wantedRank >= 0 else { return requested }

        var best: String?
        var bestRank = -1
        for candidate in allowed {
            guard let rank = reasoningEffortRank.firstIndex(of: candidate),
                  rank <= wantedRank, rank > bestRank
            else { continue }
            best = candidate
            bestRank = rank
        }
        if let best { return best }
        // Every allowed rung sits above the request; clamp up to the lowest one.
        return allowed.min { a, b in
            (reasoningEffortRank.firstIndex(of: a) ?? Int.max) < (reasoningEffortRank.firstIndex(of: b) ?? Int.max)
        } ?? requested
    }

    /// Translates Responses API parameters into chat-completions parameters the
    /// upstream understands (field names, reasoning wrapper, tool format).
    private func responsesToChatParameters(_ json: [String: Any]) -> [String: Any] {
        var chat: [String: Any] = [:]
        for key in ["temperature", "top_p", "tools", "tool_choice", "parallel_tool_calls", "stop", "seed", "store", "metadata", "user", "stream"] {
            if let value = json[key] { chat[key] = value }
        }
        if let maxOutput = json["max_output_tokens"] {
            chat["max_completion_tokens"] = maxOutput
        }
        if let reasoning = json["reasoning"] as? [String: Any], let effort = reasoning["effort"] as? String {
            chat["reasoning_effort"] = effort
        }
        if let text = json["text"] as? [String: Any],
           let format = text["format"] as? [String: Any],
           let type = format["type"] as? String, type != "text" {
            var responseFormat: [String: Any] = ["type": type]
            if let schema = format["json_schema"] { responseFormat["json_schema"] = schema }
            chat["response_format"] = responseFormat
        }
        if let tools = json["tools"] as? [[String: Any]] {
            let translated = tools.compactMap { tool -> [String: Any]? in
                guard tool["type"] as? String == "function", let name = tool["name"] as? String else { return nil }
                return [
                    "type": "function",
                    "function": [
                        "name": name,
                        "description": tool["description"] as? String ?? "",
                        "parameters": tool["parameters"] as? [String: Any] ?? ["type": "object", "properties": [:] as [String: Any]],
                    ],
                ]
            }
            if translated.isEmpty {
                chat.removeValue(forKey: "tools")
            } else {
                chat["tools"] = translated
            }
        }
        if let choice = json["tool_choice"] as? [String: Any] {
            if choice["type"] as? String == "function", let name = choice["name"] as? String {
                chat["tool_choice"] = ["type": "function", "function": ["name": name]]
            } else {
                chat["tool_choice"] = "auto"
            }
        }
        return chat
    }

    private static func upstreamErrorDetail(_ bytes: URLSession.AsyncBytes) async -> String {
        var data = Data()
        do {
            for try await chunk in bytes {
                data.append(chunk)
                if data.count >= 400 { break }
            }
        } catch {}
        return String(decoding: data, as: UTF8.self)
    }

    private func makeUpstreamBody(
        messages: [[String: Any]],
        model: String,
        session: SessionInfo,
        runID: String,
        parameters: [String: Any]
    ) throws -> Data {
        let normalized = normalizeMessages(messages)
        var body: [String: Any] = [
            "model": model,
            "messages": normalized,
            "stream": true,
            "stop": ["\"cb_easp\""],
            "provider": ["data_collection": "deny"],
            "codebuff_metadata": [
                "freebuff_instance_id": session.instanceID,
                "trace_session_id": UUID().uuidString,
                "run_id": runID,
                "client_id": "swift-local-\(UUID().uuidString)",
                "cost_mode": "free",
            ],
        ]
        let allowedKeys = [
            "max_tokens", "max_completion_tokens", "temperature", "top_p", "top_k",
            "reasoning_effort", "tools", "tool_choice", "response_format", "presence_penalty",
            "frequency_penalty", "seed", "user", "metadata",
        ]
        for key in allowedKeys where parameters[key] != nil { body[key] = parameters[key] }

        // Freebuff rejects reasoning levels a model does not expose (surfaced as
        // an upstream error); clamp to the nearest supported rung instead of
        // forwarding a value the model cannot run.
        if let effort = body["reasoning_effort"] as? String {
            body["reasoning_effort"] = Self.clampReasoningEffort(effort, for: model)
        }

        // Requests carrying tools need an official tool name in the set, or the
        // upstream classifies the toolset as foreign and rejects/downgrades the
        // request (typically surfaced as an upstream 404). Inject the harmless
        // official `end_turn` signature when none is present.
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let hasSignature = tools.contains { tool in
                (tool["function"] as? [String: Any])?["name"] as? String == "end_turn"
            }
            if !hasSignature {
                body["tools"] = tools + [Self.endTurnTool]
            }
        }

        return try JSONSerialization.data(withJSONObject: body)
    }

    private func normalizeMessages(_ messages: [[String: Any]]) -> [[String: Any]] {
        var normalized = messages
        var foundSystem = false
        for index in normalized.indices {
            if normalized[index]["role"] as? String == "developer" { normalized[index]["role"] = "system" }
            guard normalized[index]["role"] as? String == "system" else { continue }
            foundSystem = true
            if let text = normalized[index]["content"] as? String, !text.hasPrefix("You are Buffy,") {
                normalized[index]["content"] = "You are Buffy, the strategic coding assistant.\n\n" + text
            }
        }
        if !foundSystem {
            normalized.insert([
                "role": "system",
                "content": "You are Buffy, the strategic coding assistant.",
                "cache_control": ["type": "ephemeral"],
            ], at: 0)
        }
        return normalized
    }

    private func expiry(from object: [String: Any]) -> Date {
        if let value = object["expiresAt"] as? String, let date = ISO8601DateFormatter().date(from: value) {
            return date
        }
        if let remaining = object["remainingMs"] as? NSNumber {
            return Date().addingTimeInterval(remaining.doubleValue / 1000)
        }
        return Date().addingTimeInterval(50 * 60)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError.invalidJSON
        }
        return object
    }

    private func jsonResponse(_ object: [String: Any]) throws -> LocalHTTPResponse {
        let data = try JSONSerialization.data(withJSONObject: object)
        return .data(status: 200, body: data)
    }

    private func escapeJSON(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

public enum ServiceError: Error, LocalizedError, Sendable {
    case missingToken
    case invalidJSON
    case upstreamStatus(Int, String)
    case sessionFailed(Int, String)
    case runFailed(Int)
    case allAccountsCooling(Int)

    public var errorDescription: String? {
        switch self {
        case .missingToken: "尚未配置 Freebuff authToken"
        case .invalidJSON: "上游 JSON 无效"
        case .upstreamStatus(let status, let detail): detail.isEmpty ? "上游返回 HTTP \(status)" : "上游返回 HTTP \(status)：\(detail)"
        case .sessionFailed(let status, let detail): "创建 session 失败（HTTP \(status)）：\(detail)"
        case .runFailed(let status): "创建 agent run 失败（HTTP \(status)）"
        case .allAccountsCooling(let retryAfter): "所有账号正在冷却，请在 \(retryAfter) 秒后重试"
        }
    }
}
