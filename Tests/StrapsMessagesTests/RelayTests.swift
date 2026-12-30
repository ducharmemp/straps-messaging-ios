import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import StrapsMessages

private let mid = String(repeating: "a", count: 32)
private let receipt = String(repeating: "b", count: 32)
private let relay = Relay(protocolClass: MailboxMock.self)

private func document(_ origin: String = "https://relay.example") -> PairDocument {
    let send = Route(route: String(repeating: "1", count: 32), token: String(repeating: "2", count: 64), key: Data(repeating: 3, count: 32))
    let receive = Route(route: String(repeating: "4", count: 32), token: String(repeating: "5", count: 64), key: Data(repeating: 6, count: 32))
    return PairDocument(pair: String(repeating: "7", count: 32), label: "Test", origin: origin, send: send, receive: receive)
}

private final class MailboxMock: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let pair = document()
        let latest = url.lastPathComponent == "latest"
        let route = request.httpMethod == "POST" ? pair.send : pair.receive
        let path = "/v1/mailboxes/" + route.route
        var status = 400
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer " + route.token {
            switch request.httpMethod {
            case "POST" where url.path == path + "/" + mid && request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream":
                status = url.host == "retry.example" ? 204 : 201
            case "DELETE" where url.path == path && request.value(forHTTPHeaderField: "Ack-Token") == receipt:
                status = 204
            case "GET" where url.path == path + (latest ? "/latest" : ""):
                status = 200
                headers = ["message-id": mid, "content-type": "application/octet-stream"]
                if !latest { headers["ack-token"] = receipt }
                chunks = [Data([1, 2]), Data([3])]
                switch url.host {
                case "empty.example": status = 204; chunks = []
                case "absent.example": status = 404
                case "unsupported.example": status = 405
                case "missing.example": headers.removeValue(forKey: "ack-token")
                case "bad.example": headers["message-id"] = mid.uppercased()
                case "type.example": headers["content-type"] = "text/plain"
                case "large.example": chunks = [Data(count: 65_536), Data([1])]
                case "limit.example": chunks = [Data(count: 65_536)]
                case "denied.example": status = 401
                case "redirect.example": status = 307; headers["Location"] = "https://relay.example" + path
                default: break
                }
            default: break
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test func relayReadsAndAcknowledges() async throws {
    let head = try await relay.fetch(document(), latest: false)
    #expect(head?.mid == mid)
    #expect(head?.ack == receipt)
    #expect(head?.data == Data([1, 2, 3]))
    try await relay.ack(document(), token: receipt)
    let latest = try await relay.fetch(document(), latest: true)
    #expect(latest?.mid == mid)
    #expect(latest?.ack == nil)
    let empty = try await relay.fetch(document("https://empty.example"), latest: false)
    #expect(empty == nil)
    let limit = try await relay.fetch(document("https://limit.example"), latest: false)
    #expect(limit?.data.count == 65_536)
}

@Test func optionalLatestSlot() async throws {
    for (host, status) in [("absent", 404), ("unsupported", 405)] {
        let pair = document("https://\(host).example")
        let latest = try await relay.fetch(pair, latest: true)
        #expect(latest == nil)
        await #expect(throws: RelayError.status(status)) { try await relay.fetch(pair, latest: false) }
    }
}
@Test func relaySubmitsAndRetries() async throws {
    try await relay.submit(document(), mid: mid, data: Data([1]))
    try await relay.submit(document("https://retry.example"), mid: mid, data: Data([1]))
    await #expect(throws: RelayError.invalidRequest) { try await relay.submit(document(), mid: mid, data: Data(count: 65_537)) }
    await #expect(throws: RelayError.invalidRequest) { try await relay.submit(document(), mid: "../", data: Data([1])) }
}

@Test func relayRejectsMalformedResponses() async {
    for host in ["missing", "bad", "type", "large"] {
        let pair = document("https://\(host).example")
        await #expect(throws: RelayError.invalidResponse) { try await relay.fetch(pair, latest: false) }
    }
    await #expect(throws: RelayError.status(401)) { try await relay.fetch(document("https://denied.example"), latest: true) }
    await #expect(throws: RelayError.status(307)) { try await relay.fetch(document("https://redirect.example"), latest: true) }
    await #expect(throws: RelayError.invalidRequest) { try await relay.fetch(document("http://relay.example"), latest: true) }
}

@Test func relayCancellation() async {
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await relay.fetch(document(), latest: false)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}
