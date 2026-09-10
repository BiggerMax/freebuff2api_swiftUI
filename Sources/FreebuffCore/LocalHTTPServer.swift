import Foundation
import Network

public final class LocalHTTPServer: @unchecked Sendable {
    public typealias StateHandler = @Sendable (LocalServerState) -> Void
    public typealias RequestHandler = @Sendable (LocalHTTPRequest) async -> LocalHTTPResponse

    private let host: NWEndpoint.Host
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.freebuff2api.local-http", qos: .utility)
    private var listener: NWListener?
    private let maximumRequestBytes = 1_048_576

    public var stateHandler: StateHandler?
    public var requestHandler: RequestHandler?

    public init(host: String = "127.0.0.1", port: UInt16 = 8877, stateHandler: StateHandler? = nil) {
        self.host = NWEndpoint.Host(host)
        self.port = port
        self.stateHandler = stateHandler
    }

    public func start() {
        guard listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        notify(.starting)
        do {
            let listener = try NWListener(using: .tcp, on: nwPort)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.notify(.running)
                case .failed: self?.notify(.failed)
                case .cancelled: self?.notify(.stopped)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            notify(.failed)
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        notify(.stopped)
    }

    private func notify(_ state: LocalServerState) {
        stateHandler?(state)
    }

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.receive(from: connection, buffer: Data()) }
        }
        connection.start(queue: queue)
    }

    /// 一次请求读等待的空闲超时：半开/慢速连接超过此时长直接断开，
    /// 避免异常客户端永久占住连接与缓冲。
    private static let receiveIdleTimeout: TimeInterval = 30

    private func receive(from connection: NWConnection, buffer: Data) {
        let idleTimer = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + Self.receiveIdleTimeout, execute: idleTimer)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            idleTimer.cancel()
            guard let self else {
                connection.cancel()
                return
            }
            // 连接已断开/被取消：立即停止，不要继续递归 receive
            // （否则会在已取消的连接上以错误快速空转）。
            guard error == nil else {
                connection.cancel()
                return
            }
            var combined = buffer
            if let data { combined.append(data) }
            if combined.count > self.maximumRequestBytes {
                self.send(Self.errorResponse(status: 413, message: "request_too_large", preview: combined), on: connection)
                return
            }
            if let request = self.parseRequest(combined, peerAddress: Self.peerAddress(from: connection)) {
                Task {
                    let handler = self.requestHandler
                    let response = await (handler?(request) ?? self.defaultResponse(for: request))
                    self.send(response, on: connection)
                }
            } else if isComplete {
                self.send(Self.errorResponse(status: 400, message: "bad_request", preview: combined), on: connection)
            } else {
                self.receive(from: connection, buffer: combined)
            }
        }
    }

    /// 连接的远端端点（已接受的 TCP 连接 = 客户端地址）。
    static func peerAddress(from connection: NWConnection) -> String? {
        if case .hostPort(let host, _) = connection.endpoint {
            switch host {
            case .ipv4(let addr): return "\(addr)"
            case .ipv6(let addr): return "\(addr)"
            case .name(let name, _): return name
            @unknown default: return nil
            }
        }
        return nil
    }

    /// 回环地址判定（含 IPv4-mapped IPv6 形式）。
    static func isLoopbackAddress(_ address: String?) -> Bool {
        guard let address else { return false }
        switch address {
        case "127.0.0.1", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1", "localhost": return true
        default: return false
        }
    }

    func parseRequest(_ data: Data, peerAddress: String? = nil) -> LocalHTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else { return nil }
        let headerData = data.subdata(in: data.startIndex..<headerRange.lowerBound)
        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let requestParts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard requestParts.count == 3 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let bodyStart = headerRange.upperBound
        let path = requestParts[1].split(separator: "?").first.map(String.init) ?? requestParts[1]

        // Some heavy clients (cc-router, certain proxies) stream the request
        // body with Transfer-Encoding: chunked instead of Content-Length.
        // Decode the chunk stream; the buffer keeps growing until it is whole.
        if (headers["transfer-encoding"] ?? "").lowercased().contains("chunked") {
            let remaining = data.subdata(in: bodyStart..<data.endIndex)
            guard let body = parseChunkedBody(remaining) else { return nil }
            return LocalHTTPRequest(method: requestParts[0], path: path, headers: headers, body: body, peerAddress: peerAddress)
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        guard contentLength >= 0, contentLength <= maximumRequestBytes else { return nil }
        guard data.count >= bodyStart + contentLength else { return nil }
        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        return LocalHTTPRequest(method: requestParts[0], path: path, headers: headers, body: body, peerAddress: peerAddress)
    }

    /// Decodes a `Transfer-Encoding: chunked` request body. Returns nil when the
    /// chunk stream has not fully arrived yet (caller keeps buffering) or when
    /// it is malformed.
    func parseChunkedBody(_ data: Data) -> Data? {
        let crlf = Data("\r\n".utf8)
        let trailersEnd = Data("\r\n\r\n".utf8)
        var cursor = data.startIndex
        var body = Data()
        while true {
            guard let sizeLineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                return nil // size line not complete yet
            }
            let sizeLine = String(decoding: data.subdata(in: cursor..<sizeLineEnd.lowerBound), as: UTF8.self)
            let hex = sizeLine.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(hex, radix: 16) else { return nil }
            cursor = sizeLineEnd.upperBound

            if size == 0 {
                // Final chunk; optional trailer headers are terminated by a
                // blank line, so the body must end with CRLF (or CRLFCRLF).
                let trailing = data.subdata(in: cursor..<data.endIndex)
                if trailing.isEmpty { return nil }
                if trailing == crlf { return body }
                if trailing.count >= trailersEnd.count,
                   trailing.suffix(trailersEnd.count) == trailersEnd { return body }
                return nil
            }
            guard size <= maximumRequestBytes, body.count + size <= maximumRequestBytes else { return nil }
            guard data.endIndex >= cursor + size + 2 else { return nil }
            body.append(data.subdata(in: cursor..<(cursor + size)))
            cursor += size + 2 // skip chunk payload and its trailing CRLF
        }
    }

    private static func errorResponse(status: Int, message: String, preview: Data) -> LocalHTTPResponse {
        // 只取 body 区（去掉请求头），且用完整 JSON 转义（覆盖全部控制符），
        // 避免把原始请求字节（可能含任意控制字符）塞进 JSON 造成客户端解析崩溃。
        let separator = Data("\r\n\r\n".utf8)
        let bodyData: Data
        if let headerRange = preview.range(of: separator) {
            bodyData = preview.subdata(in: headerRange.upperBound..<preview.endIndex)
        } else {
            bodyData = preview
        }
        let previewText = String(decoding: bodyData.prefix(200), as: UTF8.self)
        let escaped = FreebuffService.escapeJSON(previewText)
        return .text(status: status, body: "{\"error\":{\"message\":\"\(message)\",\"preview\":\"\(escaped)\"}}")
    }

    private func defaultResponse(for request: LocalHTTPRequest) -> LocalHTTPResponse {
        if request.method == "OPTIONS" {
            return .data(status: 204, body: Data(), contentType: "application/json")
        }
        if request.method == "GET", request.path == "/healthz" {
            return .text(status: 200, body: "{\"status\":\"ok\",\"version\":\"\(AppInfo.version)\"}")
        }
        if request.method == "GET", (request.path == "/v1/models" || request.path == "/models") {
            return .text(status: 200, body: ModelCatalog.modelsListJSON())
        }
        return .text(status: 501, body: "{\"error\":{\"message\":\"This endpoint is not implemented yet\",\"type\":\"not_implemented\"}}")
    }

    private func send(_ response: LocalHTTPResponse, on connection: NWConnection) {
        let headerLines = response.headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
        let header = Data("HTTP/1.1 \(response.status) \(Self.reason(for: response.status))\r\n\(headerLines)\r\n\r\n".utf8)
        connection.send(content: header, completion: .contentProcessed { [weak self] error in
            guard error == nil else {
                connection.cancel()
                return
            }
            Task { [weak self] in
                guard let self else { connection.cancel(); return }
                do {
                    for try await chunk in response.body {
                        try await self.sendChunk(chunk, on: connection)
                    }
                } catch {
                    // 客户端断开或上游流取消时，直接关闭连接。
                }
                connection.cancel()
            }
        })
    }

    private func sendChunk(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 413: "Payload Too Large"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        default: "Response"
        }
    }
}
