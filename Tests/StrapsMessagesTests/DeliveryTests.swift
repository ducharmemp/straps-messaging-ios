import Foundation
import Testing
@testable import StrapsMessages

@MainActor
private final class DeliveryFixture: SnapshotStorage, Mailbox {
    let pair = String(repeating: "a", count: 32)
    let first = String(repeating: "1", count: 32)
    let second = String(repeating: "2", count: 32)
    let bytes = Data([0, 255, 10, 13, 128])
    var saved = Data()
    var failSave = false
    var loseSubmissionResponse = false
    var cancelOnFetch = false
    var failLatest = false
    var queue: [String] = []
    var events: [String] = []
    var submissions: [Submission] = []
    var sealed: [Payload] = []
    var notifications: [Destination] = []

    init(reservations: Int = 0) throws {
        let send = Route(route: "send", token: "s", key: Data(repeating: 1, count: 32))
        let receive = Route(route: "receive", token: "r", key: Data(repeating: 2, count: 32))
        let document = PairDocument(pair: pair, label: "Mac", origin: "https://example.org", send: send, receive: receive)
        var machine = Machine(document: document, reservations: reservations)
        let entries = [SessionEntry(thread_id: first, from: "First"), SessionEntry(thread_id: second, from: "Second")]
        let list = Payload(sent_at: Int(Date.now.timeIntervalSince1970 * 1000), sessions: entries)
        try machine.inbox.accept(list, mid: "list", now: .now)
        saved = try JSONEncoder().encode(Snapshot(machines: [machine]))
    }

    func load() throws -> Snapshot { try JSONDecoder().decode(Snapshot.self, from: saved) }

    func save(_ snapshot: Snapshot) throws {
        if failSave { throw DeliveryError.storage }
        saved = try JSONEncoder().encode(snapshot)
        events.append("save")
    }

    func reset() throws { try save(Snapshot()) }

    func fetch(_ pair: PairDocument, latest: Bool) async throws -> (mid: String, data: Data, ack: String?)? {
        events.append(latest ? "latest" : "fetch")
        if latest && failLatest { throw URLError(.badServerResponse) }
        guard !latest, !queue.isEmpty else { return nil }
        if cancelOnFetch { withUnsafeCurrentTask { $0?.cancel() } }
        let mid = queue.removeFirst()
        return (mid, bytes, "ack-" + mid)
    }

    func ack(_ pair: PairDocument, token: String) async throws { events.append(token) }

    func submit(_ pair: PairDocument, mid: String, data: Data) async throws {
        submissions.append(Submission(mid: mid, data: data))
        if loseSubmissionResponse { throw URLError(.timedOut) }
    }

    func restore() throws -> Delivery {
        let delivery = try Delivery(storage: self, relay: self)
        delivery.received = { self.notifications.append($0) }
        return delivery
    }

    func prepare(_ delivery: Delivery, thread: String, failAfterSeal: Bool = false) throws {
        try delivery.prepare(pair: pair, thread: thread, text: "Hello", reply: nil, request: nil, choice: nil) { payload, _, _ in
            events.append("seal")
            sealed.append(payload)
            failSave = failAfterSeal
            return bytes
        }
    }

    func poll(_ delivery: Delivery) async throws {
        try await delivery.poll(pair) { _, _, _, _ in
            self.events.append("open")
            return Payload(text: "Reply", thread_id: self.first)
        }
    }
}

@MainActor
struct DeliveryTests {
    @Test func failedReservationPreventsEncryption() throws {
        let fixture = try DeliveryFixture()
        let delivery = try fixture.restore()
        fixture.failSave = true
        var failed = false
        do { try fixture.prepare(delivery, thread: fixture.first) } catch DeliveryError.storage { failed = true }
        #expect(failed)
        #expect(fixture.sealed.isEmpty)
        #expect(delivery.state.machines.first?.reservations == 0)
        let saved = try fixture.load()
        #expect(saved.machines.first?.reservations == 0)
    }

    @Test func restartAfterEncryptionConsumesReservation() throws {
        let fixture = try DeliveryFixture()
        let delivery = try fixture.restore()
        var failed = false
        do { try fixture.prepare(delivery, thread: fixture.first, failAfterSeal: true) } catch DeliveryError.storage { failed = true }
        #expect(failed)
        #expect(fixture.events == ["save", "seal"])
        #expect(fixture.sealed.first?.seq == 1)
        #expect(delivery.state.machines.first?.pending == nil)
        fixture.failSave = false
        let restored = try fixture.restore()
        #expect(restored.state.machines.first?.reservations == 1)
        #expect(restored.state.machines.first?.pending == nil)
        try fixture.prepare(restored, thread: fixture.second)
        #expect(fixture.sealed.last?.seq == 2)
        #expect(fixture.sealed.last?.thread_id == fixture.second)
    }

    @Test func finalReservationAllowsRetryButNoNewEncryption() async throws {
        let limit = 1 << 20
        let fixture = try DeliveryFixture(reservations: limit - 1)
        let delivery = try fixture.restore()
        try fixture.prepare(delivery, thread: fixture.first)
        #expect(fixture.sealed.first?.seq == limit)
        let restored = try fixture.restore()
        try await restored.retry(fixture.pair)
        #expect(fixture.submissions.count == 1)
        var exhausted = false
        do { try fixture.prepare(restored, thread: fixture.second) } catch DeliveryError.exhausted { exhausted = true }
        #expect(exhausted)
        #expect(fixture.sealed.count == 1)
        let saved = try fixture.load()
        #expect(saved.machines.first?.reservations == limit)
    }

    @Test func lostResponseBlocksOtherThreadsUntilExactRetry() async throws {
        let fixture = try DeliveryFixture()
        let delivery = try fixture.restore()
        try fixture.prepare(delivery, thread: fixture.first)
        let mid = delivery.state.machines.first?.pending?.mid
        #expect(mid?.count == 32)
        fixture.loseSubmissionResponse = true
        var timedOut = false
        do { try await delivery.retry(fixture.pair) } catch let error as URLError { timedOut = error.code == .timedOut }
        #expect(timedOut)
        let restored = try fixture.restore()
        let machine = try restored.machine(fixture.pair)
        #expect(machine.pending?.mid == mid)
        #expect(machine.pending?.data == fixture.bytes)
        #expect(machine.inbox.threads.first?.messages.last?.delivery == "Pending")
        var blocked = false
        do { try fixture.prepare(restored, thread: fixture.second) } catch DeliveryError.pending { blocked = true }
        #expect(blocked)
        #expect(fixture.sealed.count == 1)
        fixture.loseSubmissionResponse = false
        try await restored.retry(fixture.pair)
        #expect(fixture.submissions.count == 2)
        #expect(fixture.submissions.map(\.mid) == [mid, mid].compactMap { $0 })
        #expect(fixture.submissions.map(\.data) == [fixture.bytes, fixture.bytes])
        let saved = try fixture.load()
        #expect(saved.machines.first?.pending == nil)
        #expect(saved.machines.first?.reservations == 1)
        #expect(saved.machines.first?.inbox.threads.first?.messages.last?.delivery == "Submitted")
        try fixture.prepare(restored, thread: fixture.second)
        #expect(fixture.sealed.last?.seq == 2)
    }

    @Test func latestFailureDoesNotBlockMailbox() async throws {
        let fixture = try DeliveryFixture()
        let delivery = try fixture.restore()
        fixture.failLatest = true
        fixture.queue = ["one"]
        var failed = false
        do { try await fixture.poll(delivery) } catch let error as URLError { failed = error.code == .badServerResponse }
        #expect(failed)
        #expect(fixture.events == ["latest", "fetch", "open", "save", "ack-one", "fetch"])
    }

    @Test func failedSaveAfterSubmissionRetainsExactRetry() async throws {
        let fixture = try DeliveryFixture()
        let delivery = try fixture.restore()
        try fixture.prepare(delivery, thread: fixture.first)
        fixture.failSave = true
        var failed = false
        do { try await delivery.retry(fixture.pair) } catch DeliveryError.storage { failed = true }
        #expect(failed)
        fixture.failSave = false
        let restored = try fixture.restore()
        try await restored.retry(fixture.pair)
        #expect(fixture.submissions.count == 2)
        #expect(fixture.submissions.first?.mid == fixture.submissions.last?.mid)
        #expect(fixture.submissions.map(\.data) == [fixture.bytes, fixture.bytes])
    }
    @Test func canceledFetchLeavesItemUnacknowledged() async throws {
        let fixture = try DeliveryFixture()
        let delivery = try fixture.restore()
        fixture.queue = ["one"]
        fixture.cancelOnFetch = true
        let task = Task { try await fixture.poll(delivery) }
        var canceled = false
        do { try await task.value } catch is CancellationError { canceled = true }
        #expect(canceled)
        #expect(fixture.events == ["latest", "fetch"])
        #expect(fixture.notifications.isEmpty)
        fixture.cancelOnFetch = false
        fixture.queue = ["one"]
        try await fixture.poll(delivery)
        #expect(fixture.notifications.count == 1)
    }

    @Test func saveBeforeAckAndDeduplicateAfterRestart() async throws {
        let fixture = try DeliveryFixture()
        let delivery = try fixture.restore()
        fixture.queue = ["one"]
        fixture.failSave = true
        var failed = false
        do { try await fixture.poll(delivery) } catch DeliveryError.storage { failed = true }
        #expect(failed)
        #expect(fixture.events == ["latest", "fetch", "open"])
        #expect(fixture.notifications.isEmpty)
        #expect(delivery.state.machines.first?.inbox.threads.first?.messages.count == 0)
        fixture.failSave = false
        fixture.events.removeAll()
        fixture.queue = ["one"]
        try await fixture.poll(delivery)
        #expect(fixture.events == ["latest", "fetch", "open", "save", "ack-one", "fetch"])
        let restored = try fixture.restore()
        fixture.queue = ["one"]
        try await fixture.poll(restored)
        let acknowledgements = fixture.events.filter { $0 == "ack-one" }
        #expect(acknowledgements.count == 2)
        #expect(fixture.notifications == [Destination(pair: fixture.pair, thread: fixture.first)])
        let saved = try fixture.load()
        #expect(saved.machines.first?.inbox.threads.first?.messages.map(\.id) == ["one"])
    }
}
