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

    public init(baseURL: URL = URL(string: "https://www.codebuff.com")!) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    public func request(
        path: String,
        method: String = "GET",
        token: String? = nil,
        body: Data? = nil,
        headers extraHeaders: [String: String] = [:]
    ) async throws -> UpstreamResponse {
        let url = baseURL.appending(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 45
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
