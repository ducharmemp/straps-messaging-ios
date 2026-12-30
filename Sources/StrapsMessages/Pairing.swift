import Foundation

enum PairingError: String, LocalizedError {
    case code = "Check the code and the HTTPS relay origin."
    case failed = "Pairing failed. Do not approve routes for this attempt. Start again with a new code."
    case expired = "The session expired. Start again with a new code."
    case header = "The relay omitted a valid Slot-Expires-In header. Check the relay proxy."
    case missing = "No session found. Check the code and relay origin."
    case mismatch = "The number does not match. Do not approve these routes."
    case network = "Check the relay origin and network. Start again with a new code."
    case file = "Choose a trusted app pairing document."

    var errorDescription: String? { rawValue }
}

enum PairingCode {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

    static func decode(_ text: String) throws -> Data {
        var bits = -2
        var buffer: UInt16 = 0
        var bytes = Data()
        for byte in text.utf8 where byte != 45 && byte != 32 {
            let upper = (97...122).contains(byte) ? byte - 32 : byte
            let digit: Int
            switch upper {
            case 73, 76: digit = 1
            case 79: digit = 0
            default:
                guard let index = alphabet.firstIndex(of: upper) else { throw PairingError.code }
                digit = index
            }
            guard bytes.count < 16, bits >= 0 || digit <= 7 else { throw PairingError.code }
            buffer = (buffer << 5) | UInt16(digit)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(truncatingIfNeeded: buffer >> bits))
            }
        }
        guard bytes.count == 16, bits == 0 else { throw PairingError.code }
        return bytes
    }

    static func qr(_ text: String) throws -> (origin: String, code: String) {
        let parts = text.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "STRAPS-PAIR-1", PairDocument.validOrigin(parts[1]) else { throw PairingError.code }
        _ = try decode(parts[2])
        return (parts[1], parts[2])
    }
}

func slotDeadline(_ header: String?, requestedAt start: ContinuousClock.Instant) throws -> ContinuousClock.Instant {
    guard let header, header.utf8.allSatisfy({ (48...57).contains($0) }),
          let seconds = Int(header), seconds <= 270 else { throw PairingError.header }
    return start + .seconds(seconds)
}

#if os(iOS)
import CryptoKit

private func bytes(_ text: String) -> Data { Data(text.utf8) }
private func hash(_ input: Data) -> Data { Data(SHA256.hash(data: input)) }
private func domain(_ name: String) -> Data { bytes("straps-pair-v1 \(name)") }
private func hex(_ input: Data) -> String { input.map { String(format: "%02x", $0) }.joined() }
private func unpack(_ data: Data) -> UInt64 { data.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } }

private func unhex(_ text: String, length: Int) throws -> Data {
    let digits = Array(text.utf8)
    guard digits.count == length * 2, digits.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
        throw PairingError.failed
    }
    var result = Data()
    for i in stride(from: 0, to: digits.count, by: 2) {
        guard let byte = UInt8(String(decoding: digits[i...i + 1], as: UTF8.self), radix: 16) else { throw PairingError.failed }
        result.append(byte)
    }
    return result
}

struct PairingExchange {
    let origin: String
    let bound: Data
    let secret: Data
    let slot: String
    let auth: SymmetricKey
    let write: Data

    init(origin: String, code: String) throws {
        guard PairDocument.validOrigin(origin), let length = UInt16(exactly: origin.utf8.count) else { throw PairingError.code }
        let seed = try PairingCode.decode(code)
        func derive(_ name: String, _ count: Int) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: seed), info: domain(name), outputByteCount: count)
        }
        self.origin = origin
        secret = seed
        bound = Data([UInt8(length >> 8), UInt8(truncatingIfNeeded: length)]) + bytes(origin)
        slot = derive("slot", 16).withUnsafeBytes { hex(Data($0)) }
        auth = derive("auth", 32)
        write = derive("write", 32).withUnsafeBytes { Data($0) }
    }

    func answer(_ m1: Data) throws -> (message: Data, shared: Data) {
        let signed = bytes("m1") + bound + m1.dropLast(32)
        guard m1.count == 1280, HMAC<SHA256>.isValidAuthenticationCode(m1.suffix(32), authenticating: signed, using: auth) else {
            throw PairingError.code
        }
        let encoded = Array(m1.prefix(1184))
        for i in stride(from: 0, to: 1152, by: 3) {
            let a = Int(encoded[i]) | (Int(encoded[i + 1] & 15) << 8)
            let b = Int(encoded[i + 1] >> 4) | (Int(encoded[i + 2]) << 4)
            guard a < 3329, b < 3329 else { throw PairingError.failed }
        }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: m1.dropFirst(1184).prefix(32))
        let local = Curve25519.KeyAgreement.PrivateKey()
        let x = try local.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
        guard x.reduce(UInt8(0), |) != 0 else { throw PairingError.failed }
        let kem = try MLKEM768.PublicKey(rawRepresentation: Data(encoded)).encapsulate()
        let shared = x + kem.sharedSecret.withUnsafeBytes { Data($0) }
        guard shared.count == 64, kem.encapsulated.count == 1088 else { throw PairingError.failed }
        let body = local.publicKey.rawRepresentation + kem.encapsulated
        let mac = HMAC<SHA256>.authenticationCode(for: bytes("m2") + bound + hash(m1) + body, using: auth)
        return (body + Data(mac), shared)
    }
}

struct PairingTranscript {
    let exchange: PairingExchange
    let m1: Data
    let m2: Data
    let shared: Data

    func key(_ name: String, nonce: Data = Data(), length: Int = 32) -> SymmetricKey {
        let info = domain(name) + exchange.bound + hash(m1 + m2) + nonce
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared), salt: exchange.secret,
                                      info: info, outputByteCount: length)
    }

    func number(_ name: String, nonce: Data) -> String {
        let value = key(name, nonce: nonce, length: 8).withUnsafeBytes { unpack(Data($0)) }
        return String(format: "%06d", Int(value % 1_000_000))
    }

    func bundle(_ m3: Data) throws -> PairingBundle {
        guard m3.count == 4096 else { throw PairingError.failed }
        let box = try AES.GCM.SealedBox(combined: m3)
        var body = try AES.GCM.open(box, using: key("editor"), authenticating: bytes("m3") + hash(m1 + m2))
        while body.last == 32 { body.removeLast() }
        guard body.last == 125 else { throw PairingError.failed }
        return try PairingBundle(body, origin: exchange.origin, commitment: Data(m1.dropLast(32).suffix(32)))
    }

    func imported(pair: String, m3: Data, nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> Data {
        let body = bytes(#"{"v":1,"status":"imported","pair":"\#(pair)"}"#)
        let aad = bytes("m4") + hash(m1 + m2 + m3)
        guard let result = try AES.GCM.seal(body, using: key("app"), nonce: nonce, authenticating: aad).combined else {
            throw PairingError.failed
        }
        return result
    }

    func verify(_ m5: Data, pair: String, m3: Data, m4: Data) throws {
        guard (28...4096).contains(m5.count) else { throw PairingError.failed }
        let box = try AES.GCM.SealedBox(combined: m5)
        let aad = bytes("m5") + hash(m1 + m2 + m3 + m4)
        let body = try AES.GCM.open(box, using: key("commit"), authenticating: aad)
        let object = try StrictJSON.object(body, keys: ["v", "status", "pair"])
        guard versionOne(object["v"]), object["status"] as? String == "committed", object["pair"] as? String == pair else {
            throw PairingError.failed
        }
    }
}

private func versionOne(_ value: Any?) -> Bool {
    guard let number = value as? NSNumber else { return false }
    return ["i", "q", "s", "l"].contains(String(cString: number.objCType)) && number == 1
}

struct PairingBundle {
    let nonce: Data
    let document: PairDocument
    let check: String

    init(_ body: Data, origin: String, commitment: Data) throws {
        let object = try StrictJSON.object(body, keys: ["v", "r", "label", "app", "routes"])
        guard let value = object["r"] as? String else { throw PairingError.failed }
        nonce = try unhex(value, length: 32)
        guard hash(domain("commit-nonce") + nonce) == commitment, versionOne(object["v"]),
              let label = object["label"] as? String, PairDocument.validLabel(label),
              let app = object["app"] as? [String: Any], versionOne(app["v"]),
              let records = object["routes"] as? [[String: String]], records.count == 2 else { throw PairingError.failed }
        var pair = try PairDocument.parse(JSONSerialization.data(withJSONObject: app))
        guard pair.origin == origin else { throw PairingError.failed }
        let routes = try Self.canonical(records, pair: pair)
        pair.label = label
        pair.routes = routes
        document = pair
        check = Self.approvalCheck(routes)
    }

    private static func canonical(_ records: [[String: String]], pair: PairDocument) throws -> String {
        let fields = ["pair", "direction", "id", "send_sha256", "receive_sha256"]
        var digests = Set<String>()
        var encoded = [String]()
        for (index, record) in records.enumerated() {
            let route = index == 0 ? pair.receive : pair.send
            let direction = index == 0 ? "editor-to-app" : "app-to-editor"
            let digest = try hex(hash(unhex(route.token, length: 32)))
            guard Set(record.keys) == Set(fields), record["pair"] == pair.pair, record["id"] == route.route,
                  record["direction"] == direction, record[index == 0 ? "receive_sha256" : "send_sha256"] == digest else {
                throw PairingError.failed
            }
            for field in ["send_sha256", "receive_sha256"] {
                let value = record[field] ?? ""
                _ = try unhex(value, length: 32)
                guard digests.insert(value).inserted else { throw PairingError.failed }
            }
            encoded.append("{" + fields.map { "\"\($0)\":\"\(record[$0] ?? "")\"" }.joined(separator: ",") + "}")
        }
        return "[" + encoded.joined(separator: ",") + "]"
    }

    static func approvalCheck(_ routes: String) -> String {
        let value = unpack(hash(domain("routes") + bytes(routes))) >> 4
        var output = [UInt8]()
        for i in 0..<12 {
            if i == 4 || i == 8 { output.append(45) }
            output.append(PairingCode.alphabet[Int((value >> (55 - i * 5)) & 31)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func approvalURL(_ document: PairDocument, check: String) -> URL? {
        guard PairDocument.validOrigin(document.origin), let routes = document.routes, approvalCheck(routes) == check else { return nil }
        let fragment = bytes(routes).base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return URL(string: "\(document.origin)/admin/#routes=\(fragment)")
    }
}

private final class SlotDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct SlotResponse {
    let status: Int
    let expiry: String?
    let body: Data

    static func load(_ request: URLRequest) async throws -> SlotResponse {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: SlotDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw PairingError.failed }
        var body = Data()
        if http.statusCode == 200 {
            for try await byte in stream {
                guard body.count < 4096 else { throw PairingError.failed }
                body.append(byte)
            }
        }
        return SlotResponse(status: http.statusCode, expiry: http.value(forHTTPHeaderField: "Slot-Expires-In"), body: body)
    }
}

actor PairingSession {
    private enum Phase {
        case start, inactive
        case preview(PairingTranscript, Data, PairingBundle)
        case imported(PairingTranscript, Data, Data, PairingBundle)
        case committed(PairingBundle, String)
    }

    private let exchange: PairingExchange
    private var phase = Phase.start
    private(set) var deadline = ContinuousClock.now + .seconds(270)

    init(origin: String, code: String) throws {
        exchange = try PairingExchange(origin: origin, code: code)
    }

    private func checkTime(margin: Duration = .zero) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now + margin < deadline else { throw PairingError.expired }
    }

    private func request(_ index: Int, put message: Data? = nil) async throws -> Data {
        guard let url = URL(string: "\(exchange.origin)/v1/pairing/\(exchange.slot)/\(index)") else { throw PairingError.code }
        var request = URLRequest(url: url)
        if let message {
            request.httpMethod = "PUT"
            request.httpBody = exchange.write + message
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        var retries = 0
        while true {
            try checkTime()
            let start = ContinuousClock.now
            let reply: SlotResponse
            do {
                reply = try await SlotResponse.load(request)
            } catch is URLError {
                try checkTime()
                guard retries < 2 else { throw PairingError.network }
                retries += 1
                try await Task.sleep(for: .seconds(1))
                continue
            }
            try checkTime()
            switch reply.status {
            case 408, 503:
                try await Task.sleep(for: .seconds(1))
                continue
            case 404: throw index == 1 ? PairingError.missing : PairingError.expired
            case 200, 201, 204:
                deadline = min(deadline, try slotDeadline(reply.expiry, requestedAt: start))
                try checkTime()
            default: throw PairingError.failed
            }
            if message != nil {
                guard reply.status == 201 || reply.status == 204 else { throw PairingError.failed }
                return Data()
            }
            if reply.status == 200 { return reply.body }
            guard reply.status == 204 else { throw PairingError.failed }
            try await Task.sleep(for: .seconds(2))
        }
    }

    func preview() async throws -> PairDocument {
        guard case .start = phase else { throw PairingError.failed }
        phase = .inactive
        let first = try await request(1)
        let answer = try exchange.answer(first)
        _ = try await request(2, put: answer.message)
        let transcript = PairingTranscript(exchange: exchange, m1: first, m2: answer.message, shared: answer.shared)
        let third = try await request(3)
        let bundle = try transcript.bundle(third)
        try checkTime(margin: .seconds(30))
        phase = .preview(transcript, third, bundle)
        return bundle.document
    }

    func importPair() async throws -> String {
        guard case let .preview(transcript, third, bundle) = phase else { throw PairingError.failed }
        phase = .inactive
        try checkTime(margin: .seconds(30))
        let fourth = try transcript.imported(pair: bundle.document.pair, m3: third)
        do {
            _ = try await request(4, put: fourth)
        } catch PairingError.network {
            guard try await request(4) == fourth else { throw PairingError.failed }
        }
        phase = .imported(transcript, third, fourth, bundle)
        return transcript.number("confirm", nonce: bundle.nonce)
    }

    func waitForCommit() async throws {
        guard case let .imported(transcript, third, fourth, bundle) = phase else { throw PairingError.failed }
        phase = .inactive
        let fifth = try await request(5)
        try transcript.verify(fifth, pair: bundle.document.pair, m3: third, m4: fourth)
        try checkTime()
        deadline = .now + .seconds(180)
        phase = .committed(bundle, transcript.number("confirm-app", nonce: bundle.nonce))
    }

    func confirm(number: String) throws -> (document: PairDocument, check: String) {
        guard case let .committed(bundle, expected) = phase else { throw PairingError.failed }
        phase = .inactive
        try checkTime()
        guard number == expected else { throw PairingError.mismatch }
        return (bundle.document, bundle.check)
    }
}
#endif
