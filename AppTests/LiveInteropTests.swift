import Foundation
import XCTest
@testable import StrapsMessagesApp

final class LiveInteropTests: XCTestCase {
    func testPairAndExchange() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "StrapsInterop",
                          "Run bash scripts/interop.sh on a Mac.")
        let deadline = ContinuousClock.now + .seconds(240)
        func read(_ name: String) async throws -> String {
            let path = URL.documentsDirectory.appending(path: name)
            while ContinuousClock.now < deadline {
                if FileManager.default.fileExists(atPath: path.path) { return try String(contentsOf: path, encoding: .utf8) }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path.path])
        }
        func write(_ name: String, _ value: String) throws {
            try Data(value.utf8).write(to: URL.documentsDirectory.appending(path: name), options: .atomic)
        }

        try write("ready", "ready")
        let origin = try await read("origin")
        let code = try await read("code")
        let session = try PairingSession(origin: origin, code: code)
        let preview = try await session.preview()
        XCTAssertEqual(preview.label, "Studio")
        XCTAssertEqual(preview.origin, origin)
        let phone = try await session.importPair()
        try write("phone", phone)
        try await session.waitForCommit()
        let confirmation = try await read("confirmation")
        let result = try await session.confirm(number: confirmation)
        let pair = result.document
        XCTAssertEqual(pair.pair, preview.pair)
        try write("paired", pair.pair)

        let expected = try await read("message")
        let relay = Relay()
        let thread = String(repeating: "a", count: 32)
        let latest = try await relay.fetch(pair, latest: true)
        let roster = try XCTUnwrap(latest)
        let payload = try Wire.open(roster.data, pair: pair, mid: roster.mid, latest: true)
        XCTAssertEqual(payload.sessions, [SessionEntry(thread_id: thread, from: "Session")])
        let next = try await relay.fetch(pair, latest: false)
        let head = try XCTUnwrap(next)
        XCTAssertEqual(head.mid, expected)
        let message = try Wire.open(head.data, pair: pair, mid: head.mid, latest: false)
        XCTAssertEqual(message.thread_id, thread)
        XCTAssertEqual(message.from, "Session")
        XCTAssertEqual(message.text, "From Rust")
        try write("received", head.mid)
        try await relay.ack(pair, token: XCTUnwrap(head.ack))

        let mid = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        try write("reservation", "1")
        let reply = Payload(text: "From Swift", thread_id: thread, reply_to: head.mid, seq: 1,
                            sent_at: Int(Date.now.timeIntervalSince1970 * 1000))
        let data = try Wire.seal(reply, pair: pair, mid: mid)
        try await relay.submit(pair, mid: mid, data: data)
        try write("submitted", mid)
    }
}
