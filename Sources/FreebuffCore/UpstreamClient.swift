import Foundation

public struct UpstreamResponse: Sendable {
    public let statusCode: Int
    public let data: Data

    public init(statusCode: Int, data: Data) {
        self.statusCode = statusCode
        self.data = data
    }
}

public enum UpstreamClientError: Error, LocalizedError {
    case invalidResponse
    case httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: "上游响应无效"
        case .httpStatus(let status): "上游返回 HTTP \(status)"
        }
    }
}

public actor UpstreamClient {
    private let baseURL: URL
    private let session: URLSession

    /// 相邻上游请求之间的最小间隔（秒），对应 freebuff2api 上游串行链的
    /// CHAIN_GAP_MS：每个请求发起前固定 `sleep`，让免费通道的请求错开。
    /// 单一连接（httpMaximumConnectionsPerHost = 1）再保证串行化 —— 共同
    /// 还原了原版全局 `enqueue` 的“串行队列 + 300ms 间距”语义。
    private static let chainGap: TimeInterval = 0.3

    public init(baseURL: URL = URL(string: "https://www.codebuff.com")!) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 单一连接天然把同一 host 的请求串行化（freebuff2api 全局串行链的等价物）。
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    /// 请求发起前的固定错峰：与原版 `enqueue` 每次任务前 `sleep(CHAIN_GAP_MS)`
    /// 行为一致。在单连接串行化之上再拉开时隙，降低免费通道突发并发风险。
    private func paceNext() async -> Void {
        try? await Task.sleep(for: .seconds(Self.chainGap))
    }

    /// 本客户端只承载 session/run/广告/usage 等短交互，默认 10s 快失败（对齐
    /// Node 版 SESSION_TIMEOUT_MS）：卡住的建会话请求会同时占着全局串行闸 +
    /// 会话闸，把同会话后续请求和所有账号的请求一起拖死。流式走 `stream`
    ///（自身不限总时长）；如将来有长轮询类调用，请显式传更大的 `timeout`。
    public func request(
        path: String,
        method: String = "GET",
        token: String? = nil,
        body: Data? = nil,
        headers extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 10
    ) async throws -> UpstreamResponse {
        await paceNext()
        let url = baseURL.appending(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw UpstreamClientError.invalidResponse }
        return UpstreamResponse(statusCode: httpResponse.statusCode, data: data)
    }

    public func stream(
        path: String,
        token: String,
        body: Data,
        headers extraHeaders: [String: String] = [:]
    ) async throws -> (URLSession.AsyncBytes, Int) {
        await paceNext()
        let url = baseURL.appending(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 60 * 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }

        let (bytes, response) = try await session.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw UpstreamClientError.invalidResponse }
        return (bytes, httpResponse.statusCode)
    }
}
