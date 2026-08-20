import Foundation
import Testing
@testable import FreebuffCore

struct SSEDecoderTests {
    @Test
    func decodesEventsAcrossChunks() throws {
        var decoder = SSEDecoder()
        let first = try decoder.append(Data("event: message\ndata: hello\n".utf8))
        #expect(first.isEmpty)

        let second = try decoder.append(Data("data: world\n\n".utf8))
        #expect(second == [ServerSentEvent(event: "message", data: "hello\nworld")])
    }

    @Test
    func flushesFinalEvent() throws {
        var decoder = SSEDecoder()
        _ = try decoder.append(Data("data: done\n".utf8))
        #expect(decoder.finish() == [ServerSentEvent(event: nil, data: "done")])
    }

    @Test
    func localCatalogIsAvailable() {
        #expect(ModelCatalog.local.contains { $0.id == "mimo/mimo-v2.5" })
    }
}
