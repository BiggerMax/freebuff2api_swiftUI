import Foundation

// MARK: - 上游 chat 流增量模型

/// 上游 chat 流单个 chunk 解析出的增量（文本片段 + 工具调用分段）。
struct AssistantToolCall: Sendable {
    let index: Int
    var id: String
    var name: String
    var arguments: String
}

struct AssistantDelta: Sendable {
    let text: String?
    let toolCalls: [AssistantToolCall]
}

struct CollectedAssistant: Sendable {
    let text: String
    let toolCalls: [AssistantToolCall]
}

// MARK: - Responses / Anthropic 协议适配（SSE 流式转换）

extension FreebuffService {
    /// Streams a Responses-API-compatible SSE sequence. Codex and other
    /// Responses clients discard `output_text.delta` events unless an output
    /// item and content part were announced first (`response.output_item.added`
    /// then `response.content_part.added`); without them the CLI shows no
    /// output at all. Function calls are announced the same way and streamed
    /// via `response.function_call_arguments.delta`.
    func makeResponsesStream(from stream: AsyncThrowingStream<Data, Error>, model: String) -> AsyncThrowingStream<Data, Error> {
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

    func makeAnthropicStream(from stream: AsyncThrowingStream<Data, Error>, model: String) -> AsyncThrowingStream<Data, Error> {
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

    /// 把上游 chat 流 chunk 解析为增量（多行 `data:` 事件逐行解析）。
    func assistantDeltas(from chunk: Data) -> [AssistantDelta] {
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

    /// 组装一个 SSE 事件帧（`event:` + `data:` 两行）。
    func sseEvent(name: String, data: Data) -> Data {
        var result = Data("event: \(name)\n".utf8)
        result.append(Data("data: \(String(decoding: data, as: UTF8.self))\n\n".utf8))
        return result
    }
}