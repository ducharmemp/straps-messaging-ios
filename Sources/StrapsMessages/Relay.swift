import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum RelayError: LocalizedError, Equatable {
    case invalidRequest, invalidResponse, unavailable, status(Int)

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "The app could not prepare the relay request."
        case .invalidResponse: "The relay returned an invalid response."
        case .unavailable: "The app could not reach the relay. Check your connection and retry."
        case .status(401): "The relay rejected the credentials (401). Check that the relay operator approved the pair."
        case .status(429): "The relay mailbox is full. Retry after the editor receives its messages."
        case .status(let code): "The relay returned HTTP \(code)."
        }
    }
}

private let envelopeLimit = 65_536
private let envelopeType = "application/octet-stream"

private func validHex(_ value: String, length: Int) -> Bool {
    PairDocument.hex(value, count: length)
}

struct Relay: Sendable {
    private let protocolClass: URLProtocol.Type?

    init(protocolClass: URLProtocol.Type? = nil) {
        self.protocolClass = protocolClass
    }

    func fetch(_ pair: PairDocument, latest: Bool) async throws -> (mid: String, data: Data, ack: String?)? {
        let request = try request(pair, method: "GET", suffix: latest ? "/latest" : "")
        let (response, data) = try await perform(request, accepted: latest ? [200, 204, 404, 405] : [200, 204])
        if response.statusCode != 200 { return nil }
        guard response.value(forHTTPHeaderField: "Content-Type") == envelopeType,
              let mid = response.value(forHTTPHeaderField: "Message-Id"), validHex(mid, length: 32), !data.isEmpty else {
            throw RelayError.invalidResponse
        }
        if latest { return (mid, data, nil) }
        guard let token = response.value(forHTTPHeaderField: "Ack-Token"), validHex(token, length: 32) else {
            throw RelayError.invalidResponse
        }
        return (mid, data, token)
    }

    func ack(_ pair: PairDocument, token: String) async throws {
        guard validHex(token, length: 32) else { throw RelayError.invalidRequest }
        var request = try request(pair, method: "DELETE")
        request.setValue(token, forHTTPHeaderField: "Ack-Token")
        _ = try await perform(request, accepted: [204])
    }

    func submit(_ pair: PairDocument, mid: String, data: Data) async throws {
        guard validHex(mid, length: 32), (1...envelopeLimit).contains(data.count) else { throw RelayError.invalidRequest }
        var request = try request(pair, method: "POST", suffix: "/" + mid)
        request.setValue(envelopeType, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        _ = try await perform(request, accepted: [201, 204])
    }

    private func request(_ pair: PairDocument, method: String, suffix: String = "") throws -> URLRequest {
        let route = method == "POST" ? pair.send : pair.receive
        guard validHex(route.route, length: 32), validHex(route.token, length: 64),
              PairDocument.validOrigin(pair.origin),
              let url = URL(string: pair.origin + "/v1/mailboxes/" + route.route + suffix) else { throw RelayError.invalidRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer " + route.token, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private func perform(_ request: URLRequest, accepted: Set<Int>) async throws -> (HTTPURLResponse, Data) {
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 20
        if let protocolClass { configuration.protocolClasses = [protocolClass] }
        let (stream, continuation) = AsyncStream<RelayTransfer.Reply>.makeStream()
        let delegate = RelayTransfer(accepted: accepted, continuation: continuation)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request).resume()
        var iterator = stream.makeAsyncIterator()
        guard let result = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return try result.get()
    }
}

private final class RelayTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Reply = Result<(HTTPURLResponse, Data), RelayError>
    private let accepted: Set<Int>
    private let continuation: AsyncStream<Reply>.Continuation
    private var body = Data()
    private var failure: RelayError?

    init(accepted: Set<Int>, continuation: AsyncStream<Reply>.Continuation) {
        self.accepted = accepted
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        failure = .status(response.statusCode)
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = .invalidResponse
            return completionHandler(.cancel)
        }
        if !accepted.contains(http.statusCode) { failure = .status(http.statusCode) }
        else if response.expectedContentLength > envelopeLimit { failure = .invalidResponse }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard data.count <= envelopeLimit - body.count else {
            failure = .invalidResponse
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation.finish() }
        if let failure { continuation.yield(.failure(failure)) }
        else if error != nil { continuation.yield(.failure(.unavailable)) }
        else if let http = task.response as? HTTPURLResponse, accepted.contains(http.statusCode), [200, 404, 405].contains(http.statusCode) || body.isEmpty {
            continuation.yield(.success((http, body)))
        } else { continuation.yield(.failure(.invalidResponse)) }
    }
}
