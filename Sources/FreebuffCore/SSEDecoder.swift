import Foundation

public struct ServerSentEvent: Sendable, Equatable {
    public let event: String?
    public let data: String

    public init(event: String?, data: String) {
        self.event = event
        self.data = data
    }
}

public struct SSEDecoder: Sendable {
    private var pending = Data()
    private let maxLineBytes: Int

    public init(maxLineBytes: Int = 64 * 1024) {
        self.maxLineBytes = maxLineBytes
    }

    public mutating func append(_ data: Data) throws -> [ServerSentEvent] {
        pending.append(data)
        guard pending.count <= maxLineBytes || pending.contains(0x0A) else {
            throw SSEDecoderError.lineTooLong
        }
        var events: [ServerSentEvent] = []

        while let separator = pending.range(of: Data([0x0A])) {
            let rawLine = pending.subdata(in: pending.startIndex..<separator.lowerBound)
            pending.removeSubrange(pending.startIndex...separator.lowerBound)
            if rawLine.count > maxLineBytes { throw SSEDecoderError.lineTooLong }
            if pending.count > maxLineBytes * 2 { throw SSEDecoderError.lineTooLong }

            let line = String(decoding: rawLine, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty {
                if let event = flushEvent() { events.append(event) }
            } else if line.hasPrefix("event:") {
                currentEvent = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                currentData.append(String(line.dropFirst(5).trimmingCharacters(in: .whitespaces)))
            }
        }
        return events
    }

    public mutating func finish() -> [ServerSentEvent] {
        guard let event = flushEvent() else { return [] }
        return [event]
    }

    private var currentEvent: String?
    private var currentData: [String] = []

    private mutating func flushEvent() -> ServerSentEvent? {
        guard !currentData.isEmpty else {
            currentEvent = nil
            return nil
        }
        let event = ServerSentEvent(event: currentEvent, data: currentData.joined(separator: "\n"))
        currentEvent = nil
        currentData.removeAll(keepingCapacity: true)
        return event
    }
}

public enum SSEDecoderError: Error, Equatable {
    case lineTooLong
}
