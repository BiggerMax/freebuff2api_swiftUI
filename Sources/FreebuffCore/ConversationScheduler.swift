import Foundation

// MARK: - 会话级粘性（单会话固定账号，避免并发请求摊到多个账号）

/// 会话 pin：conversationKey → 该会话当前锁定的账号（带打点时间）。
/// 让一次客户端会话（同模型）固定复用一个账号，避免 Claude Code 这类并发
/// 客户端把一次会话的多个请求轮询到不同账号、同时占用多个账号的 session。
struct ConversationPin: Sendable {
    let token: String
    let pinnedAt: Date
}

/// 每会话一个 FIFO 闸：acquire 时若已被占用则挂起排队（最多等 `timeout`，
/// 超时返回 false 由调用方放弃排队、按普通轮换处理），release 时把所有权
/// 交给队首。保证同一 key 的临界区严格串行；超时放行的请求不持有闸、
/// 不参与串行（属于降级模式，避免卡死的上游响应流把整个会话拖死）。
final class ConversationGate: @unchecked Sendable {
    /// 队列中的等待者：以实例身份作为“谁有资格被 release 唤醒”的凭据，
    /// 超时哨兵从队列移除自己即自动失去唤醒资格，杜绝重复 resume。
    private final class Waiter {
        let continuation: CheckedContinuation<Bool, Never>
        init(continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [Waiter] = []

    /// 尝试获取闸。闸空闲时立即返回 true（成为唯一持有者）；被占用时排队，
    /// 等待超过 `timeout` 秒仍未获准则把自己移出队列并返回 false。
    /// 返回 false 的调用方**没有**持有闸，其后续流式响应不得调用 release。
    func acquire(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isLocked {
                let waiter = Waiter(continuation: continuation)
                waiters.append(waiter)
                lock.unlock()
                // 超时哨兵：到时若仍在队列中（尚未被 release 唤醒），
                // 先移除自己再通知调用方放弃排队（移除与唤醒互斥，
                // 保证 continuation 恰好被 resume 一次）。
                Task {
                    try? await Task.sleep(for: .seconds(timeout))
                    if self.removeWaiterIfQueued(waiter) {
                        continuation.resume(returning: false)
                    }
                }
            } else {
                isLocked = true
                lock.unlock()
                continuation.resume(returning: true)
            }
        }
    }

    /// 若等待者仍在队列中则移除并返回 true（调用方随后 resume 它，此时
    /// 它已丧失被 release 唤醒的资格）；已被 release 弹出则返回 false。
    private func removeWaiterIfQueued(_ waiter: Waiter) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = waiters.firstIndex(where: { $0 === waiter }) else { return false }
        waiters.remove(at: index)
        return true
    }

    func release() {
        var next: CheckedContinuation<Bool, Never>?
        lock.lock()
        if let first = waiters.first {
            waiters.removeFirst()
            next = first.continuation
            // isLocked 保持 true：所有权直接交给队首等待者。
        } else {
            isLocked = false
        }
        lock.unlock()
        next?.resume(returning: true)
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isLocked && waiters.isEmpty
    }
}

extension FreebuffService {
    /// 从请求推导会话键：同一客户端会话（同模型）在各轮次共享 messages 的稳定头部
    /// （system/developer 提示 + 首条 user 消息），以此区分会话。追加在后面的
    /// assistant/tool 消息不参与指纹——它们随轮次增长，一旦纳入会导致跨轮 key 漂移。
    /// 模型也纳入键：同一会话切换模型是不同上下文，不应强行锁定同一账号
    /// （与 accountHoldsOnlyOneSessionAcrossModelSwitches 的语义一致）。
    func conversationKey(for messages: [[String: Any]], model: String) -> String? {
        var lead: [[String: Any]]
        if let first = messages.first,
           ["system", "developer"].contains(first["role"] as? String ?? "") {
            let firstUser = messages.dropFirst().first { ($0["role"] as? String) == "user" }
            lead = firstUser.map { [first, $0] } ?? [first]
        } else {
            lead = Array(messages.prefix(1))
        }
        guard !lead.isEmpty else { return nil }
        var seed = model + "\n"
        for message in lead {
            seed += (message["role"] as? String ?? "?") + "|"
            seed += contentText(message["content"])
            seed += "\n"
        }
        if seed.count > 2048 { seed = String(seed.prefix(2048)) }
        guard !seed.isEmpty else { return nil }
        return Self.fingerprint64(seed)
    }

    static func fingerprint64(_ value: String) -> String {
        var h1: UInt32 = 0x811c_9dc5
        var h2: UInt32 = 0x0100_0193
        for byte in value.utf8 {
            h1 = (h1 ^ UInt32(byte)) &* 0x0100_0193
            h2 = (h2 ^ UInt32(byte)) &* 0x85eb_ca6b
        }
        return String(format: "conv-%08x%08x", h1, h2)
    }

    func pruneConversationPins(now: Date) {
        conversationPins = conversationPins.filter {
            now.timeIntervalSince($0.value.pinnedAt) < Self.conversationPinTTL
        }
        // 顺带回收不再被占用/等待的会话闸，避免字典无限增长。
        conversationGates = conversationGates.filter { !$0.value.isEmpty }
    }

    /// 解析会话当前锁定的账号：TTL 内、仍在账号池、未被上游判为永久不可用才有效。
    func pinnedToken(for key: String, now: Date) -> String? {
        pruneConversationPins(now: now)
        guard let pin = conversationPins[key] else { return nil }
        let valid = now.timeIntervalSince(pin.pinnedAt) < Self.conversationPinTTL
            && accountPool.allTokens.contains(pin.token)
            && !accountPool.isDisabled(token: pin.token)
        if !valid { conversationPins.removeValue(forKey: key) }
        return valid ? pin.token : nil
    }

    func pinConversation(key: String, to token: String, now: Date) {
        conversationPins[key] = ConversationPin(token: token, pinnedAt: now)
    }

    /// 单一模型的账号轮询主循环：按 LRU 顺序尝试候选账号，可轮换的失败
    /// （401/403/429）冷却当前账号后换下一个，直到成功或候选用尽。
    ///
    /// 会话级**严格全程串行**外层：同一会话（conversationKey 相同）的请求，
    /// 从进入本方法（选号 + 建/复用 session）一直串行到响应流被完整消费
    /// （SSE 输出结束 / 非流式响应收集完毕）才释放闸——后到者整段排队等待，
    /// 期间绝不各自 round-robin 到不同账号、同时占用多个账号的 session。
    /// 排队超过 `conversationGateTimeout` 秒（默认 60s）则放弃串行、按普通轮换
    /// 处理（不持有闸、返回的流也不参与闸的释放），防止卡死的上游响应流把整个
    /// 会话的后续请求拖死。不同会话互不阻塞；key 为 nil（无法识别会话）的
    /// 一次性请求不加闸，直接运行。
    func rotateChatStream(
        messages: [[String: Any]],
        model: String,
        parameters: [String: Any],
        requestBodyBytes: Int64
    ) async throws -> AsyncThrowingStream<Data, Error> {
        let convoKey = conversationKey(for: messages, model: model)
        guard let key = convoKey else {
            return try await performRotation(
                messages: messages,
                model: model,
                parameters: parameters,
                requestBodyBytes: requestBodyBytes,
                convoKey: nil
            )
        }
        let gate = conversationGates[key] ?? {
            let gate = ConversationGate()
            conversationGates[key] = gate
            return gate
        }()
        // 先 acquire 再进入 performRotation：同一会话的后继请求在此排队，
        // 直到前一个请求的响应流被完整消费。排队超时则放弃串行，降级为
        // 普通轮换——此时不持有闸，后续不能 release。
        let acquired = await gate.acquire(timeout: conversationGateTimeout)
        guard acquired else {
            Self.appendDiagnosticLog("conversation gate wait timed out after \(Int(conversationGateTimeout))s, proceeding without serialization (key \(key))")
            return try await performRotation(
                messages: messages,
                model: model,
                parameters: parameters,
                requestBodyBytes: requestBodyBytes,
                convoKey: key
            )
        }
        do {
            let stream = try await performRotation(
                messages: messages,
                model: model,
                parameters: parameters,
                requestBodyBytes: requestBodyBytes,
                convoKey: key
            )
            // 闸随响应流持有：流被完整消费（或失败终止）后才 release，实现
            // “同会话从收到请求到产完响应全程串行”。流的消费方（本地 HTTP
            // 服务器的 send 循环 / 非流式 collectAssistant）走完后这里释放闸。
            let gated = AsyncThrowingStream<Data, Error> { continuation in
                Task {
                    defer { gate.release() }
                    do {
                        for try await chunk in stream {
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            return gated
        } catch {
            gate.release()
            throw error
        }
    }
}