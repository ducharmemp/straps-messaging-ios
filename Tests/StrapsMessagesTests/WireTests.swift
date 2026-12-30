import Foundation
import Testing
#if canImport(CryptoKit)
import CryptoKit
#endif
#if SWIFT_PACKAGE
@testable import StrapsMessages
#else
@testable import StrapsMessagesApp
#endif

private let origin = "https://relay.example"
private let pairID = String(repeating: "1", count: 32)
private let receiveID = String(repeating: "2", count: 32)
private let sendID = String(repeating: "3", count: 32)
private let key = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
private let app = """
{"v":1,"role":"app","origin":"\(origin)","pair":"\(pairID)",
 "send":{"route":"\(sendID)","token":"\(pairID + pairID)","key":"\(sendID + sendID)"},
 "receive":{"route":"\(receiveID)","token":"\(receiveID + receiveID)","key":"\(key)"}}
"""

@Test func parseAppDocument() throws {
    let pair = try PairDocument.parse(Data(app.utf8))
    #expect(pair.label == pairID)
    #expect(pair.receive.key == Data(0..<32))
    #expect(pair.send.route == sendID)
    #expect(pair.origin == origin)
    for (old, new) in [("app", "editor"), ("\"v\":1", "\"v\":true"), ("\"v\":1", "\"v\":1,\"label\":\"test\""),
                       (key, sendID + sendID), (key, key.uppercased()), ("\"\(receiveID)\"", "\"\(sendID)\""),
                       (receiveID + receiveID, pairID + pairID), ("\"key\":", "\"extra\":1,\"key\":")] {
        let invalid = Data(app.replacingOccurrences(of: old, with: new).utf8)
        #expect(throws: (any Error).self) { try PairDocument.parse(invalid) }
    }
}

@Test func canonicalOriginsAndLabels() {
    for value in [origin, "https://localhost:8443", "https://127.0.0.1:1", "https://[::1]:444"] {
        #expect(PairDocument.validOrigin(value))
    }
    for value in [origin + "/", origin + "?", origin + "#", origin + ":443", origin + ":0444", origin + ":65536",
                  "https://a@host", "https://Host", "http://host", "https://127.1", "https://[0:0::1]", "https://0x7f000001"] {
        #expect(!PairDocument.validOrigin(value))
    }
    #expect(PairDocument.validLabel("Work laptop"))
    for label in ["", " work", "work\u{a0}", "my \u{3000}work", "foo\u{34f}", "\u{2065}", "\u{e0fff}", String(repeating: "é", count: 33)] {
        #expect(!PairDocument.validLabel(label))
    }
}

@Test func strictProtocolJSON() throws {
    try StrictJSON.validate(Data(#"{"a":[true,false,0,"\ud83d\ude00"]}"#.utf8))
    for value in [#"{"a":[{"k":0,"\u006b":1}]}"#, #"{"text":"\ud800"}"#, "[1,]", "{\"a\":1,}", "{}{}", "null", "1e0", "1.0", "01", "-0"] {
        #expect(throws: (any Error).self) { try StrictJSON.validate(Data(value.utf8)) }
    }
    #expect(throws: (any Error).self) { try StrictJSON.validate(Data([34, 255, 34])) }
}

private func roster(_ json: String) -> Data {
    Data(json.utf8) + Data(repeating: 32, count: 40_960 - json.utf8.count)
}

@Test func rosterPaddingAndEntries() throws {
    let entry = #"{"thread_id":"\#(pairID)","from":"one"}"#
    let json = #"{"sent_at":0,"sessions":[\#(entry)]}"#
    let data = roster(json)
    let decoded = try Wire.plaintext(data, version: 5)
    #expect(decoded.sessions == [SessionEntry(thread_id: pairID, from: "one")])
    for invalid in [Data(data.dropLast()), roster(" " + json), roster(json + "\n"), roster(json.replacingOccurrences(of: entry, with: entry + "," + entry)),
                    roster(json.replacingOccurrences(of: "one", with: String(repeating: "é", count: 129))),
                    roster(json.replacingOccurrences(of: "\"from\"", with: "\"extra\":0,\"from\""))] {
        #expect(throws: (any Error).self) { try Wire.plaintext(invalid, version: 5) }
    }
}

@Test func payloadVersionsAndLimits() throws {
    let ordinary = Payload(text: String(repeating: "é", count: 4096))
    let titled = Payload(text: "", from: "Title")
    let threaded = Payload(text: "", from: "Title", thread_id: pairID)
    let reply = Payload(text: "", thread_id: pairID, reply_to: receiveID, seq: 1 << 20, sent_at: (1 << 53) - 1)
    for (index, payload) in [ordinary, titled, threaded, reply].enumerated() {
        let data = try JSONEncoder().encode(payload)
        let decoded = try Wire.plaintext(data, version: index + 1)
        #expect(decoded == payload)
        for version in 1...4 where version != index + 1 {
            #expect(throws: (any Error).self) { try Wire.plaintext(data, version: version) }
        }
    }
    for (version, payload) in [(1, Payload(text: String(repeating: "a", count: 8193))), (2, Payload(text: "", from: "x\u{7f}")),
                               (3, Payload(text: "", from: "ok", thread_id: "bad")), (4, Payload(text: "", thread_id: pairID, seq: 0, sent_at: 1)),
                               (4, Payload(text: "", thread_id: pairID, seq: 1, sent_at: 1 << 53))] {
        let data = try JSONEncoder().encode(payload)
        #expect(throws: (any Error).self) { try Wire.plaintext(data, version: version) }
    }
}

#if canImport(CryptoKit)
private final class WireResources {}

private struct Answer: Decodable {
    struct Context: Decodable { let mid: String }
    let context: Context
    let payload: Payload?
    let roster: Payload?
    let envelope: String

    static func fixture(_ version: Int) throws -> Answer {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: WireResources.self)
        #endif
        let name = version == 1 ? "known-answer" : "known-answer-v\(version)"
        let file = try #require(bundle.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Answer.self, from: Data(contentsOf: file))
    }
}

@Test func editorEnvelopes() throws {
    let pair = try PairDocument.parse(Data(app.utf8))
    for version in [1, 2, 3, 5] {
        let fixture = try Answer.fixture(version)
        let bytes = Data(fixture.envelope.utf8)
        let mid = fixture.context.mid
        let decoded = try Wire.open(bytes, pair: pair, mid: mid, latest: version == 5)
        #expect(decoded == (fixture.payload ?? fixture.roster))
        #expect(throws: (any Error).self) { try Wire.open(bytes, pair: pair, mid: pairID, latest: version == 5) }
        #expect(throws: (any Error).self) { try Wire.open(bytes, pair: pair, mid: mid, latest: version != 5) }
        var corrupted = bytes
        corrupted[corrupted.count - 2] = corrupted[corrupted.count - 2] == 65 ? 66 : 65
        #expect(throws: (any Error).self) { try Wire.open(corrupted, pair: pair, mid: mid, latest: version == 5) }
    }
}

private func segment(_ value: Substring) throws -> Data {
    let base = value.replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
    return try #require(Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)))
}

@Test func phoneEnvelopes() throws {
    let pair = try PairDocument.parse(Data(app.utf8))
    for version in [1, 4] {
        let fixture = try Answer.fixture(version)
        let payload = try #require(fixture.payload)
        let mid = fixture.context.mid
        let bytes = try Wire.seal(payload, pair: pair, mid: mid)
        let parts = String(decoding: bytes, as: UTF8.self).split(separator: ".", omittingEmptySubsequences: false)
        try #require(parts.count == 5)
        #expect(parts[1].isEmpty)
        let header = try #require(try JSONSerialization.jsonObject(with: segment(parts[0])) as? [String: Any])
        #expect(header["direction"] as? String == "app-to-editor")
        #expect(header["route"] as? String == sendID)
        #expect(header["v"] as? Int == version)
        let box = try AES.GCM.SealedBox(combined: segment(parts[2]) + segment(parts[3]) + segment(parts[4]))
        let data = try AES.GCM.open(box, using: SymmetricKey(data: pair.send.key), authenticating: Data(parts[0].utf8))
        let decoded = try Wire.plaintext(data, version: version)
        #expect(decoded == payload)
    }
}
#endif
