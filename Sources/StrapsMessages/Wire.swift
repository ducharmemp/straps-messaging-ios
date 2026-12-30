import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

enum Wire {
    private struct Header: Codable {
        let alg: String
        let enc: String
        let v: Int
        let pair: String
        let route: String
        let mid: String
        let direction: String
    }

    private static func id(_ value: String) -> Bool { PairDocument.hex(value, count: 32) }

    private static func title(_ value: String, limit: Int) -> Bool {
        (1...limit).contains(value.utf8.count) && value.utf8.allSatisfy { $0 >= 32 && $0 != 127 }
    }

    private static func timestamp(_ value: Int?) -> Bool {
        guard let value else { return false }
        return (0..<(1 << 53)).contains(value)
    }

    static func plaintext(_ data: Data, version: Int) throws -> Payload {
        guard data.count <= 49_152 else { throw InvalidDocument() }
        var json = data
        if version == 5 {
            guard data.count == 40_960, data.first == 123 else { throw InvalidDocument() }
            while json.last == 32 { json.removeLast() }
            guard json.last == 125 else { throw InvalidDocument() }
        }
        try StrictJSON.validate(json)
        let payload = try JSONDecoder().decode(Payload.self, from: json)
        guard let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw InvalidDocument() }
        var keys = Set(object.keys)
        if version == 5 {
            guard keys == ["sent_at", "sessions"], timestamp(payload.sent_at), let sessions = payload.sessions,
                  sessions.count <= 64, Set(sessions.map(\.thread_id)).count == sessions.count,
                  let entries = object["sessions"] as? [[String: String]],
                  entries.allSatisfy({ Set($0.keys) == ["thread_id", "from"] }),
                  sessions.allSatisfy({ id($0.thread_id) && title($0.from, limit: 256) }) else { throw InvalidDocument() }
            return payload
        }
        guard let text = payload.text, text.utf8.count <= 8192 else { throw InvalidDocument() }
        if let reply = payload.reply_to {
            guard id(reply) else { throw InvalidDocument() }
            keys.remove("reply_to")
        }
        switch version {
        case 1:
            guard keys == ["text"] else { throw InvalidDocument() }
        case 2, 3:
            guard let from = payload.from, title(from, limit: 8192) else { throw InvalidDocument() }
            if version == 3 {
                guard let thread = payload.thread_id, id(thread) else { throw InvalidDocument() }
                keys.remove("thread_id")
            }
            guard keys == ["text", "from"] else { throw InvalidDocument() }
        case 4:
            guard keys == ["text", "thread_id", "seq", "sent_at"], let thread = payload.thread_id, id(thread),
                  let seq = payload.seq, (1...(1 << 20)).contains(seq), timestamp(payload.sent_at) else { throw InvalidDocument() }
        default:
            throw InvalidDocument()
        }
        return payload
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ segment: Substring) throws -> Data {
        let base64 = segment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard !segment.isEmpty, let data = Data(base64Encoded: base64 + padding), encode(data) == segment else {
            throw InvalidDocument()
        }
        return data
    }

    static func open(_ data: Data, pair: PairDocument, mid: String, latest: Bool) throws -> Payload {
        guard data.count <= 65_536, data.allSatisfy({ $0 < 128 }) else { throw InvalidDocument() }
        let body = String(decoding: data, as: UTF8.self)
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[1].isEmpty else { throw InvalidDocument() }
        let protected = try decode(parts[0])
        guard protected.count <= 1024 else { throw InvalidDocument() }
        _ = try StrictJSON.object(protected, keys: ["alg", "enc", "v", "pair", "route", "mid", "direction"])
        let header = try JSONDecoder().decode(Header.self, from: protected)
        let route = pair.receive
        guard header.alg == "dir", header.enc == "A256GCM", header.direction == "editor-to-app",
              id(mid), id(pair.pair), id(route.route), header.pair == pair.pair, header.route == route.route, header.mid == mid,
              latest ? header.v == 5 : (1...3).contains(header.v), route.key.count == 32 else { throw InvalidDocument() }
        let nonce = try decode(parts[2])
        let ciphertext = try decode(parts[3])
        let tag = try decode(parts[4])
        guard nonce.count == 12, tag.count == 16, ciphertext.count <= 49_152 else { throw InvalidDocument() }
        #if canImport(CryptoKit)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
        let bytes = try AES.GCM.open(box, using: SymmetricKey(data: route.key), authenticating: Data(parts[0].utf8))
        return try plaintext(bytes, version: header.v)
        #else
        throw InvalidDocument()
        #endif
    }

    static func seal(_ payload: Payload, pair: PairDocument, mid: String) throws -> Data {
        let route = pair.send
        guard id(mid), id(pair.pair), id(route.route), route.key.count == 32 else { throw InvalidDocument() }
        let version = payload.thread_id == nil ? 1 : 4
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let bytes = try encoder.encode(payload)
        _ = try plaintext(bytes, version: version)
        let header = Header(alg: "dir", enc: "A256GCM", v: version, pair: pair.pair, route: route.route, mid: mid, direction: "app-to-editor")
        let protected = try encoder.encode(header)
        guard protected.count <= 1024 else { throw InvalidDocument() }
        #if canImport(CryptoKit)
        let aad = encode(protected)
        let box = try AES.GCM.seal(bytes, using: SymmetricKey(data: route.key), authenticating: Data(aad.utf8))
        let parts = [aad, "", encode(Data(box.nonce)), encode(box.ciphertext), encode(box.tag)]
        let data = Data(parts.joined(separator: ".").utf8)
        guard data.count <= 65_536 else { throw InvalidDocument() }
        return data
        #else
        throw InvalidDocument()
        #endif
    }
}
