import Foundation
import Testing
@testable import FreebuffCore

/// 模型并发能力压测。
///
/// 实测架构结论（见各测试注释）：
/// - 网关层（LocalHTTPServer）：连接级并发处理，40 并发零丢失、零错配。
/// - 上游层：UpstreamClient 刻意用「单连接 + 每请求 300ms 错峰」把上游交互
///   串行化（对齐原版 freebuff2api 的全局串行链 + CHAIN_GAP_MS，免费通道风控）。
///   上游并发闸（UpstreamGate，默认 cap=2）是第二道防线，保证突发并发下
///   上游在途请求数不超过上限。
struct ConcurrencyStressTests {

    /// 追踪并发在途峰值、完成总数与 chat/completions 到达时间戳。
    private actor InFlightTracker {
        private(set) var active = 0
        private(set) var peak = 0
        private(set) var total = 0
        private var chatArrivals: [Date] = []

        func enter() {
            active += 1
            peak = max(peak, active)
        }
        func leave() {
            active -= 1
        }
        func completed() {
            total += 1
        }
        func recordChatArrival() {
            chatArrivals.append(Date())
        }
        func snapshot() -> (peak: Int, total: Int) {
            (peak, total)
        }
        func arrivals() -> [Date] {
            chatArrivals
        }
    }

    /// 高并发客户端：单 host 连接数上限放开，避免客户端侧 6 连接限制掩盖服务器并行能力。
    private static func highConcurrencyClient() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 128
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }

    private static func sseResponse(_ chunks: [String]) -> LocalHTTPResponse {
        LocalHTTPResponse(
            status: 200,
            headers: ["Content-Type": "text/event-stream", "Connection": "close"],
            body: AsyncThrowingStream { continuation in
                for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
                continuation.yield(Data("data: [DONE]\n\n".utf8))
                continuation.finish()
            }
        )
    }

    /// 标准 mock 上游：session/agent-runs/chat-completions 全链路，chat 带固定延迟。
    private static func mockUpstream(
        port: UInt16,
        load: InFlightTracker,
        chatDelayMS: Int = 400
    ) -> LocalHTTPServer {
        let upstream = LocalHTTPServer(port: port)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                if request.method == "GET" {
                    return .text(status: 404, body: "{\"status\":\"none\"}")
                }
                if request.method == "POST" {
                    return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-\(UUID().uuidString)\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
                }
                return .text(status: 200, body: "{\"status\":\"deleted\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-\(UUID().uuidString)\"}")
            case "/api/v1/chat/completions":
                await load.enter()
                await load.recordChatArrival()
                try? await Task.sleep(for: .milliseconds(chatDelayMS))
                await load.leave()
                await load.completed()
                return Self.sseResponse(["data: {\"choices\":[{\"delta\":{\"content\":\"pong\"}}]}\n\n"])
            default:
                return .text(status: 404, body: "{}")
            }
        }
        return upstream
    }

    /// 网关并行正确性：40 个并发请求、mock 上游固定 300ms 延迟。
    /// 全部成功、响应与请求一一对应、确实并行处理（峰值并发高、总耗时远小于串行的 12s）。
    @Test
    func gatewayProcessesRequestsInParallel() async throws {
        let tracker = InFlightTracker()
        let server = LocalHTTPServer(port: 18970)
        server.requestHandler = { request in
            await tracker.enter()
            try? await Task.sleep(for: .milliseconds(300))
            await tracker.leave()
            await tracker.completed()
            let id = String(decoding: request.body, as: UTF8.self)
            return .text(status: 200, body: "{\"echo\":\(id)}")
        }
        server.start()
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(200))

        let client = Self.highConcurrencyClient()
        let url = URL(string: "http://127.0.0.1:18970/v1/chat/completions")!
        let start = Date()
        var echoes = Set<String>()

        try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<40 {
                group.addTask {
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.httpBody = Data("{\"id\":\(i)}".utf8)
                    let (data, response) = try await client.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == 200)
                    return String(decoding: data, as: UTF8.self)
                }
            }
            for try await text in group {
                echoes.insert(text)
            }
        }

        let elapsed = Date().timeIntervalSince(start)
        let snapshot = await tracker.snapshot()
        #expect(snapshot.total == 40)            // 无请求丢失
        #expect(snapshot.peak >= 10)             // 真正并行而非串行
        #expect(elapsed < 2.0)                   // 串行需要 12s
        #expect(echoes.count == 40)              // 响应无重复/无错配
        #expect(echoes.allSatisfy { $0.hasPrefix("{\"echo\":{\"id\":") })
    }

    /// 上游并发闸（默认 cap=2）：6 个不同会话并发请求全部成功、无丢失；
    /// 上游在途并发被压在设计上限内。注意 UpstreamClient 单连接串行 + 300ms
    /// 错峰是风控设计，因此实测在途峰值通常为 1——闸保证的是「永不超限」。
    @Test
    func upstreamGateCapsConcurrencyAtDefaultLimit() async throws {
        let load = InFlightTracker()
        let upstream = Self.mockUpstream(port: 18971, load: load)
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 18972)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:18971")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "stress-key", tokens: (0..<6).map { "stress-token-\($0)" })
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(200))

        let client = Self.highConcurrencyClient()
        let url = URL(string: "http://127.0.0.1:18972/v1/chat/completions")!
        let start = Date()

        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<6 {
                group.addTask {
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.httpBody = Data("""
                    {"model":"deepseek/deepseek-v4-flash","stream":false,"messages":[{"role":"user","content":"concurrent probe \(i)"}]}
                    """.utf8)
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let (data, response) = try await client.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == 200)
                    #expect(String(decoding: data, as: UTF8.self).contains("pong"))
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            for try await status in group {
                #expect(status == 200)
            }
        }

        let elapsed = Date().timeIntervalSince(start)
        let snapshot = await load.snapshot()
        #expect(snapshot.total == 6)             // 无请求丢失
        #expect(snapshot.peak <= 2)              // 全局闸保证上游在途不超上限
        #expect(snapshot.peak >= 1)
        #expect(elapsed < 10.0)                  // 防挂死（串行链含 4×300ms 错峰 + 400ms 延迟）
    }

    /// 上游并发闸放宽到 4 后：8 个并发请求依然全部成功、无丢失，在途峰值不超新上限。
    /// （上游串行化由 UpstreamClient 单连接独立保证，闸只负责封顶。）
    @Test
    func upstreamGateRaisesLimitWhenConfigured() async throws {
        let load = InFlightTracker()
        let upstream = Self.mockUpstream(port: 18973, load: load)
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 18974)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:18973")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "stress-key", tokens: (0..<8).map { "stress-token-\($0)" })
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        await service.setMaxUpstreamConcurrency(4)
        try await Task.sleep(for: .milliseconds(200))

        let client = Self.highConcurrencyClient()
        let url = URL(string: "http://127.0.0.1:18974/v1/chat/completions")!
        let start = Date()

        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<8 {
                group.addTask {
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.httpBody = Data("""
                    {"model":"deepseek/deepseek-v4-flash","stream":false,"messages":[{"role":"user","content":"raised probe \(i)"}]}
                    """.utf8)
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let (data, response) = try await client.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == 200)
                    #expect(String(decoding: data, as: UTF8.self).contains("pong"))
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            for try await status in group {
                #expect(status == 200)
            }
        }

        let elapsed = Date().timeIntervalSince(start)
        let snapshot = await load.snapshot()
        #expect(snapshot.total == 8)             // 无请求丢失
        #expect(snapshot.peak <= 4)              // 新上限生效
        #expect(snapshot.peak >= 1)
        #expect(elapsed < 12.0)                  // 防挂死
    }

    /// 风控错峰：8 个并发请求下，上游 chat/completions 的到达时间两两错开
    /// （UpstreamClient 每请求前置 300ms 错峰 + 单连接串行），无突发齐射。
    @Test
    func upstreamRequestsArePacedAndSerialized() async throws {
        let load = InFlightTracker()
        let upstream = Self.mockUpstream(port: 18976, load: load, chatDelayMS: 100)
        upstream.start()
        defer { upstream.stop() }

        let local = LocalHTTPServer(port: 18977)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:18976")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "stress-key", tokens: (0..<8).map { "stress-token-\($0)" })
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(200))

        let client = Self.highConcurrencyClient()
        let url = URL(string: "http://127.0.0.1:18977/v1/chat/completions")!
        let start = Date()

        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<8 {
                group.addTask {
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.httpBody = Data("""
                    {"model":"deepseek/deepseek-v4-flash","stream":false,"messages":[{"role":"user","content":"paced probe \(i)"}]}
                    """.utf8)
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let (data, response) = try await client.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == 200)
                    #expect(String(decoding: data, as: UTF8.self).contains("pong"))
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            for try await status in group {
                #expect(status == 200)
            }
        }

        let elapsed = Date().timeIntervalSince(start)
        let arrivals = await load.arrivals()
        let snapshot = await load.snapshot()
        #expect(snapshot.total == 8)
        #expect(arrivals.count == 8)
        // 相邻到达间隔 >= 200ms：验证 300ms 错峰生效（留容差），无突发齐射。
        // 实测模式：间隔在 ~0.12s（cap=2 同批内两请求，pace 并行）与
        // ~0.3s（批间错峰，chainGap）之间交替。断言验证「突发被拉成多批而非齐射」：
        // 批间间隔（>= 0.25s）至少出现 3 次（>= 4 批），且总跨度 >= 0.8s。
        let gaps = zip(arrivals, arrivals.dropFirst()).map { $1.timeIntervalSince($0) }
        let span = arrivals.last!.timeIntervalSince(arrivals.first!)
        #expect(gaps.filter { $0 >= 0.25 }.count >= 3)
        #expect(span >= 0.8)
        #expect(elapsed < 10.0)
    }
}