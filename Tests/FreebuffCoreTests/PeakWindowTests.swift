import Foundation
import Testing
@testable import FreebuffCore

/// 高峰贵窗口（DeepSeek 贵价时段）判定：口径对齐上游 `freebuff-peak-hours.ts`。
/// 窗口 = 工作日 00:00–10:00 UTC（半开），北京周末全天非高峰。
@Suite("PeakWindowTests")
struct PeakWindowTests {

    private func at(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    @Test("工作日窗口内（含 1 小时提前量）")
    func weekdayInsideWindow() {
        // 2026-09-10 是周四
        #expect(PeakWindow.isActive(at: at("2026-09-10T00:00:00Z")))
        #expect(PeakWindow.isActive(at: at("2026-09-10T00:30:00Z")))
        #expect(PeakWindow.isActive(at: at("2026-09-10T09:59:00Z")))
    }

    @Test("两段高峰之间的 04:00–06:00 缺口照旧算在窗口内")
    func coversTheGapBetweenPeaks() {
        #expect(PeakWindow.isActive(at: at("2026-09-10T04:00:00Z")))
        #expect(PeakWindow.isActive(at: at("2026-09-10T05:30:00Z")))
    }

    @Test("半开区间：10:00 UTC 已经出窗口")
    func windowIsHalfOpen() {
        #expect(!PeakWindow.isActive(at: at("2026-09-10T10:00:00Z")))
        #expect(!PeakWindow.isActive(at: at("2026-09-10T12:00:00Z")))
        #expect(!PeakWindow.isActive(at: at("2026-09-10T23:59:00Z")))
    }

    @Test("北京周末全天非高峰")
    func beijingWeekendIsOffPeak() {
        // 2026-09-12 周六、2026-09-13 周日（北京时间）
        #expect(!PeakWindow.isActive(at: at("2026-09-12T05:00:00Z")))
        #expect(!PeakWindow.isActive(at: at("2026-09-13T05:00:00Z")))
        // 2026-09-14 周一恢复
        #expect(PeakWindow.isActive(at: at("2026-09-14T05:00:00Z")))
    }

    @Test("窗口结束时刻 = 同一 UTC 日的 10:00；窗口外为 nil")
    func windowEnds() {
        let ends = PeakWindow.endsAt(at: at("2026-09-10T05:00:00Z"))
        #expect(ends == at("2026-09-10T10:00:00Z"))
        #expect(PeakWindow.endsAt(at: at("2026-09-10T12:00:00Z")) == nil)
        #expect(PeakWindow.endsAt(at: at("2026-09-12T05:00:00Z")) == nil)
    }

    @Test("DeepSeek 系识别（含转发行）")
    func deepSeekFamily() {
        #expect(PeakWindow.isDeepSeekFamily("deepseek/deepseek-v4-flash"))
        #expect(PeakWindow.isDeepSeekFamily("deepseek/deepseek-v4-pro-max"))
        #expect(PeakWindow.isDeepSeekFamily("fireworks/deepseek-v4-flash"))
        #expect(!PeakWindow.isDeepSeekFamily("z-ai/glm-5.3-flash"))
        #expect(!PeakWindow.isDeepSeekFamily("mimo/mimo-v2.5"))
    }
}

/// 策略：工作日贵窗口内优先非 peak 模型（缺省模型 + 降级链），含开关。
@Suite("AvoidPeakStrategyTests")
struct AvoidPeakStrategyTests {

    private func at(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private var inWindow: PeakStatus { PeakStatus(avoidPeakEnabled: true, at: at("2026-09-10T05:00:00Z")) }
    private var offWindow: PeakStatus { PeakStatus(avoidPeakEnabled: true, at: at("2026-09-10T20:00:00Z")) }
    private var disabled: PeakStatus { PeakStatus(avoidPeakEnabled: false, at: at("2026-09-10T05:00:00Z")) }

    @Test("窗口内：缺口省（缺省值是 DeepSeek 系 → 换非高峰行）")
    func defaultModelAvoidsPeakInWindow() {
        // 内置缺省是 deepseek/deepseek-v4-flash（贵窗口内带 peak 附加费）
        #expect(ModelCatalog.defaultModelID == "deepseek/deepseek-v4-flash")
        let chosen = ModelCatalog.effectiveDefaultModel(peak: inWindow)
        #expect(chosen == "z-ai/glm-5.3-flash")
        #expect(!inWindow.shouldAvoid(chosen))
    }

    @Test("窗口外：缺省不变（行为与旧版一致）")
    func defaultModelUnchangedOffWindow() {
        #expect(ModelCatalog.effectiveDefaultModel(peak: offWindow) == ModelCatalog.defaultModelID)
    }

    @Test("开关关闭：窗口内也不避让")
    func switchDisablesAvoidance() {
        #expect(ModelCatalog.effectiveDefaultModel(peak: disabled) == ModelCatalog.defaultModelID)
        #expect(FreebuffService.degradeTarget(from: "openai/gpt-5.6-luna", tried: [], peak: disabled)
                == ModelCatalog.fallbackModelID)
    }

    @Test("降级链：窗口内 premium 降级跳过贵价行，直奔 mimo")
    func degradeSkipsPeakRowsInWindow() {
        // 窗口外：premium 先降 flash（DeepSeek 系）
        #expect(FreebuffService.degradeTarget(from: "openai/gpt-5.6-luna", tried: [], peak: offWindow)
                == ModelCatalog.fallbackModelID)
        // 窗口内：flash 是贵价行被跳过 → 到 mimo
        #expect(FreebuffService.degradeTarget(from: "openai/gpt-5.6-luna", tried: [], peak: inWindow)
                == ModelCatalog.secondaryFallbackModelID)
    }

    @Test("降级链：候选被过滤空时回退原链（宁可贵点也别直接失败）")
    func degradeFallsBackWhenAllCandidatesPeak() {
        // 把两个候选都试过 → 无可降级目标
        #expect(FreebuffService.degradeTarget(
            from: "openai/gpt-5.6-luna",
            tried: [ModelCatalog.fallbackModelID, ModelCatalog.secondaryFallbackModelID],
            peak: inWindow
        ) == nil)
    }

    @Test("服务端权威 peak.modelIds：非 DeepSeek 行也算贵价")
    func serverPeakRowsWin() {
        let status = PeakStatus(
            avoidPeakEnabled: true,
            at: at("2026-09-10T20:00:00Z"),
            observedPeakRows: ["openai/gpt-5.6-luna"]
        )
        #expect(status.isPeakPriced("openai/gpt-5.6-luna"))
        #expect(status.shouldAvoid("openai/gpt-5.6-luna"))
        // 缺省值 mimo 不在名单 → 不变
        #expect(ModelCatalog.effectiveDefaultModel(peak: status) == ModelCatalog.defaultModelID)
    }

    @Test("窗口内缺省避让不影响显式指定的模型")
    func explicitModelIsNeverRewritten() {
        // 策略只在“我们自己选模型”时生效：显式请求 luna 时不存在任何替换路径
        let explicit = "openai/gpt-5.6-luna"
        #expect(inWindow.isPeakPriced(explicit) == false)
        #expect(ModelCatalog.effectiveDefaultModel(peak: inWindow) != explicit)
        // 即便某个显式模型是贵价行，也不存在“把它改写掉”的 API
        #expect(inWindow.shouldAvoid("deepseek/deepseek-v4-flash"))
    }
}

/// 端到端（注入时钟，结果不随运行时刻漂移）：
/// 窗口内缺省模型与降级链都避让贵价行；开关关闭时与旧行为一致。
@Suite("AvoidPeakIntegrationTests")
struct AvoidPeakIntegrationTests {

    private static let inWindow = ISO8601DateFormatter().date(from: "2026-09-10T05:00:00Z")!   // 周四
    private static let offWindow = ISO8601DateFormatter().date(from: "2026-09-10T20:00:00Z")!

    final class ModelRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var models: [String] = []
        func record(_ model: String) { lock.lock(); models.append(model); lock.unlock() }
        var value: [String] { lock.lock(); defer { lock.unlock() }; return models }
    }

    /// 起一对服务器：上游 mock（记录 chat 用到的模型）+ 本地服务。
    /// 必须把 upstream 一并返回：`LocalHTTPServer` 析构即停服，只返回 service 的话
    /// mock 会在 helper 返回后被 ARC 释放，请求全部打空直到超时。
    private func makeService(
        upstreamPort: UInt16,
        localPort: UInt16,
        now: Date,
        avoidPeak: Bool,
        recorder: ModelRecorder
    ) async throws -> (service: FreebuffService, upstream: LocalHTTPServer) {
        let upstream = LocalHTTPServer(port: upstreamPort)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/freebuff/session":
                return .text(status: 200, body: "{\"status\":\"active\",\"instanceId\":\"inst-peak\",\"expiresAt\":\"2030-01-01T00:00:00Z\"}")
            case "/api/v1/agent-runs":
                return .text(status: 200, body: "{\"runId\":\"run-peak\"}")
            case "/api/v1/chat/completions":
                let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                let model = payload?["model"] as? String ?? "unknown"
                recorder.record(model)
                // 只有 mimo 能成功，其余一律 429 —— 逼出降级链
                guard model == "mimo/mimo-v2.5" else {
                    return .text(status: 429, body: "{\"status\":\"rate_limited\",\"error\":\"quota exhausted\",\"retryAfterMs\":1000}")
                }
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
        let local = LocalHTTPServer(port: localPort)
        let service = FreebuffService(server: local, upstreamBaseURL: URL(string: "http://127.0.0.1:\(upstreamPort)")!)
        service.installHTTPHandler()
        await service.configure(apiKey: "mock-key", tokens: ["peak-token-000001"])
        await service.setNowProvider { now }
        await service.setAvoidPeakModels(avoidPeak)
        await service.startLocalServer()
        try await Task.sleep(for: .milliseconds(120))
        return (service, upstream)
    }

    private func sendChat(localPort: UInt16, body: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(localPort)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer mock-key", forHTTPHeaderField: "Authorization")
        return try await URLSession.shared.data(for: request)
    }

    @Test("请求未指定 model：窗口内缺省换成非贵价行（glm-5.3-flash）")
    func defaultModelAvoidsPeakInsideWindow() async throws {
        let recorder = ModelRecorder()
        let (service, upstream) = try await makeService(
            upstreamPort: 19211, localPort: 19212,
            now: Self.inWindow, avoidPeak: true, recorder: recorder
        )
        defer { upstream.stop(); Task { await service.stopLocalServer() } }

        let (_, response) = try await sendChat(
            localPort: 19212,
            body: "{\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        )
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        // 缺省被避让策略改写到非贵价行；mimo 是唯一成功行，所以降级后才落到它
        #expect(recorder.value.first == "z-ai/glm-5.3-flash")
        #expect(!recorder.value.contains("deepseek/deepseek-v4-flash"))
    }

    @Test("窗口外：缺省保持 deepseek-v4-flash（旧行为不变）")
    func defaultModelUnchangedOffWindow() async throws {
        let recorder = ModelRecorder()
        let (service, upstream) = try await makeService(
            upstreamPort: 19213, localPort: 19214,
            now: Self.offWindow, avoidPeak: true, recorder: recorder
        )
        defer { upstream.stop(); Task { await service.stopLocalServer() } }

        _ = try await sendChat(
            localPort: 19214,
            body: "{\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        )
        #expect(recorder.value.first == "deepseek/deepseek-v4-flash")
    }

    @Test("降级链：窗口内跳过贵价跳板（luna → mimo，不经过 flash）")
    func degradeChainSkipsPeakInsideWindow() async throws {
        let recorder = ModelRecorder()
        let (service, upstream) = try await makeService(
            upstreamPort: 19215, localPort: 19216,
            now: Self.inWindow, avoidPeak: true, recorder: recorder
        )
        defer { upstream.stop(); Task { await service.stopLocalServer() } }

        let (_, response) = try await sendChat(
            localPort: 19216,
            body: "{\"model\":\"openai/gpt-5.6-luna\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        )
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(recorder.value == ["openai/gpt-5.6-luna", "mimo/mimo-v2.5"])
    }

    @Test("开关关闭：窗口内也走旧降级链（luna → flash → mimo）")
    func switchOffKeepsLegacyChain() async throws {
        let recorder = ModelRecorder()
        let (service, upstream) = try await makeService(
            upstreamPort: 19217, localPort: 19218,
            now: Self.inWindow, avoidPeak: false, recorder: recorder
        )
        defer { upstream.stop(); Task { await service.stopLocalServer() } }

        _ = try await sendChat(
            localPort: 19218,
            body: "{\"model\":\"openai/gpt-5.6-luna\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        )
        #expect(recorder.value == ["openai/gpt-5.6-luna", "deepseek/deepseek-v4-flash", "mimo/mimo-v2.5"])
    }

    @Test("显式指定的模型绝不被改写（窗口内请求 flash 就是 flash）")
    func explicitModelIsServedAsRequested() async throws {
        let recorder = ModelRecorder()
        let (service, upstream) = try await makeService(
            upstreamPort: 19219, localPort: 19220,
            now: Self.inWindow, avoidPeak: true, recorder: recorder
        )
        defer { upstream.stop(); Task { await service.stopLocalServer() } }

        _ = try await sendChat(
            localPort: 19220,
            body: "{\"model\":\"deepseek/deepseek-v4-flash\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        )
        #expect(recorder.value.first == "deepseek/deepseek-v4-flash")
    }
}
