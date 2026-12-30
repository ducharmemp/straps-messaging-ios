import Foundation
import Testing
#if SWIFT_PACKAGE
@testable import StrapsMessages
#else
@testable import StrapsMessagesApp
private final class PairResources {}
#endif

private typealias PairFields = [String: Any]

private func pairingFixture() throws -> PairFields {
    #if SWIFT_PACKAGE
    let bundle = Bundle.module
    #else
    let bundle = Bundle(for: PairResources.self)
    #endif
    let url = try #require(bundle.url(forResource: "pairing-known-answer", withExtension: "json", subdirectory: "Fixtures"))
    let data = try Data(contentsOf: url)
    return try #require(try JSONSerialization.jsonObject(with: data) as? PairFields)
}

private func pairingBytes(_ value: Any?) throws -> Data {
    let text = try #require(value as? String)
    var data = Data()
    var rest = text[...]
    while !rest.isEmpty {
        let octet = try #require(UInt8(rest.prefix(2), radix: 16))
        data.append(octet)
        rest = rest.dropFirst(2)
    }
    return data
}

@Test func pairingCodes() throws {
    let fixture = try pairingFixture()
    let expected = try #require(fixture["expected"] as? PairFields)
    let inputs = try #require(fixture["inputs"] as? PairFields)
    let negative = try #require(fixture["negative"] as? PairFields)
    let secret = try pairingBytes(inputs["secret"])
    let qr = try PairingCode.qr(#require(expected["qr"] as? String))
    #expect(qr.origin == fixture["origin"] as? String)
    #expect(try PairingCode.decode(qr.code) == secret)
    for row in try #require(fixture["aliases"] as? [[String: String]]) {
        let code = try #require(row["code"])
        let alias = try PairingCode.qr("STRAPS-PAIR-1 \(qr.origin) \(code)")
        #expect(alias.code == code)
        #expect(try PairingCode.decode(alias.code) == secret)
    }
    for row in try #require(negative["codes"] as? [[String: String]]) {
        #expect(throws: PairingError.code) { try PairingCode.decode(row["code"] ?? "") }
    }
    for row in try #require(negative["qr"] as? [[String: String]]) {
        #expect(throws: PairingError.code) { try PairingCode.qr(row["text"] ?? "") }
    }
    for row in try #require(negative["origins"] as? [[String: String]]) {
        #expect(!PairDocument.validOrigin(row["origin"] ?? ""))
    }
}

@Test func delayedPairingReply() throws {
    let arrival = ContinuousClock.now
    let start = arrival - .seconds(8)
    let deadline = try slotDeadline("5", requestedAt: start)
    #expect(deadline == arrival - .seconds(3))
}

#if os(iOS)
import CryptoKit

@Test func pairingKnownAnswer() throws {
    let fixture = try pairingFixture()
    let expected = try #require(fixture["expected"] as? PairFields)
    let inputs = try #require(fixture["inputs"] as? PairFields)
    let origin = try #require(fixture["origin"] as? String)
    let code = try #require(expected["code"] as? String)
    let exchange = try PairingExchange(origin: origin, code: code)
    #expect(exchange.slot == expected["slot"] as? String)
    #expect(try pairingBytes(expected["write"]) == exchange.write)
    let m1 = try pairingBytes(expected["m1"])
    let answer = try exchange.answer(m1)
    #expect(answer.message.count == 1152)
    #expect(answer.shared.count == 64)
    let transcript = try PairingTranscript(exchange: exchange, m1: m1, m2: pairingBytes(expected["m2"]), shared: pairingBytes(expected["shared"]))
    for (name, field) in [("app", "k_a"), ("editor", "k_e"), ("commit", "k_c")] {
        let actual = transcript.key(name).withUnsafeBytes { Data($0) }
        #expect(try pairingBytes(expected[field]) == actual)
    }
    let m3 = try pairingBytes(expected["m3"])
    let bundle = try transcript.bundle(m3)
    #expect(bundle.document.label == inputs["label"] as? String)
    #expect(bundle.check == expected["check"] as? String)
    #expect(transcript.number("confirm", nonce: bundle.nonce) == expected["sas"] as? String)
    #expect(transcript.number("confirm-app", nonce: bundle.nonce) == expected["asas"] as? String)
    let pair = bundle.document.pair
    let iv = try AES.GCM.Nonce(data: pairingBytes(inputs["m4_iv"]))
    let m4 = try transcript.imported(pair: pair, m3: m3, nonce: iv)
    #expect(try pairingBytes(expected["m4"]) == m4)
    let m5 = try pairingBytes(expected["m5"])
    try transcript.verify(m5, pair: pair, m3: m3, m4: m4)
    #expect(throws: (any Error).self) { try transcript.verify(m5, pair: "wrong", m3: m3, m4: m4) }
    #expect(throws: (any Error).self) { try transcript.verify(m5, pair: pair, m3: m3, m4: Data()) }
    let negative = try #require(fixture["negative"] as? PairFields)
    for field in ["m1", "m1_agreement"] {
        for row in try #require(negative[field] as? [PairFields]) {
            let bad = try pairingBytes(row["m1"])
            let target = try PairingExchange(origin: row["origin"] as? String ?? origin, code: code)
            #expect(throws: (any Error).self) { try target.answer(bad) }
        }
    }
    for row in try #require(negative["m3"] as? [PairFields]) {
        let bad = try pairingBytes(row["m3"])
        #expect(throws: (any Error).self) { try transcript.bundle(bad) }
    }
    let commitment = try pairingBytes(expected["commitment"])
    for row in try #require(negative["bundles"] as? [PairFields]) {
        let object = try #require(row["bundle"] as? PairFields)
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) { try PairingBundle(data, origin: origin, commitment: commitment) }
    }
}
#endif
