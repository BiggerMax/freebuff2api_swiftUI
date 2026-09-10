import Foundation

public struct LocalHTTPRequest: Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data
    /// 对端地址（NWConnection 远端端点），用于区分本地回环直连与隧道转发流量。
    public let peerAddress: String?

    public init(method: String, path: String, headers: [String: String] = [:], body: Data = Data(), peerAddress: String? = nil) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.peerAddress = peerAddress
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

public struct LocalHTTPResponse: Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: AsyncThrowingStream<Data, Error>

    public init(status: Int, headers: [String: String] = [:], body: AsyncThrowingStream<Data, Error>) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func data(
        status: Int,
        body: Data,
        contentType: String = "application/json",
        extraHeaders: [String: String] = [:]
    ) -> LocalHTTPResponse {
        LocalHTTPResponse(
            status: status,
            headers: [
                "Content-Type": contentType,
                "Content-Length": String(body.count),
                "Connection": "close",
                "Access-Control-Allow-Origin": "*",
                "Access-Control-Allow-Headers": "Content-Type, Authorization, x-api-key",
                "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
            ].merging(extraHeaders) { _, new in new },
            body: AsyncThrowingStream { continuation in
                continuation.yield(body)
                continuation.finish()
            }
        )
    }

    public static func text(status: Int, body: String) -> LocalHTTPResponse {
        data(status: status, body: Data(body.utf8), contentType: "application/json")
    }
}
