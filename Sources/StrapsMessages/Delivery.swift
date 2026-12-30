import Foundation

struct SessionEntry: Codable, Sendable, Equatable {
    let thread_id: String
    let from: String
}

struct Payload: Codable, Sendable, Equatable {
    var text: String?
    var from: String?
    var thread_id: String?
    var reply_to: String?
    var seq: Int?
    var sent_at: Int?
    var sessions: [SessionEntry]?
}

struct Destination: Hashable, Codable, Sendable {
    let pair: String
    let thread: String
}

struct Submission: Codable, Sendable {
    let mid: String
    let data: Data
}

struct Machine: Codable, Sendable, Identifiable {
    let document: PairDocument
    var check: String?
    var inbox = Inbox()
    var reservations = 0
    var pending: Submission?
    var id: String { document.pair }
}

struct Snapshot: Codable, Sendable {
    var machines: [Machine] = []
    var backgroundRefresh = true
    var notifications = false
}

enum DeliveryError: LocalizedError {
    case removed, pending, exhausted, duplicate, full, storage, invalid

    var errorDescription: String? {
        switch self {
        case .removed: "Machine no longer available."
        case .pending: "Retry the saved submission for this machine first."
        case .exhausted: "Message limit reached. Pair again with fresh keys."
        case .duplicate: "Machine already paired."
        case .full: "Remove a machine before adding another."
        case .storage: "Could not save changes. Check storage and retry."
        case .invalid: "Rejected an invalid relay message."
        }
    }
}

@MainActor
protocol SnapshotStorage: AnyObject {
    func load() throws -> Snapshot
    func save(_ snapshot: Snapshot) throws
    func reset() throws
}

protocol Mailbox: Sendable {
    func fetch(_ pair: PairDocument, latest: Bool) async throws -> (mid: String, data: Data, ack: String?)?
    func ack(_ pair: PairDocument, token: String) async throws
    func submit(_ pair: PairDocument, mid: String, data: Data) async throws
}

extension Relay: Mailbox {}

@MainActor
final class Delivery {
    let storage: any SnapshotStorage
    let relay: any Mailbox
    private(set) var state: Snapshot
    var changed: (Snapshot) -> Void = { _ in }
    var received: (Destination) -> Void = { _ in }
    private var running: Set<String> = []

    init(storage: any SnapshotStorage, relay: any Mailbox) throws {
        self.storage = storage
        self.relay = relay
        state = try storage.load()
    }

    func commit(_ change: (inout Snapshot) throws -> Void) throws {
        var next = state
        try change(&next)
        try storage.save(next)
        state = next
        changed(next)
    }

    func edit(_ pair: String, _ change: (inout Machine) throws -> Void) throws {
        try commit { snapshot in
            guard let index = snapshot.machines.firstIndex(where: { $0.id == pair }) else { throw DeliveryError.removed }
            try change(&snapshot.machines[index])
        }
    }

    func machine(_ id: String) throws -> Machine {
        guard let machine = state.machines.first(where: { $0.id == id }) else { throw DeliveryError.removed }
        return machine
    }

    func prepare(pair: String, thread: String, text: String, reply: String?, request: String?, choice: Int?,
                 seal: (Payload, PairDocument, String) throws -> Data) throws {
        let target = try machine(pair)
        guard target.pending == nil, !running.contains(pair) else { throw DeliveryError.pending }
        guard (0..<(1 << 20)).contains(target.reservations) else { throw DeliveryError.exhausted }
        let now = Date.now
        var payload = try target.inbox.outgoing(thread: thread, text: text, reply: reply, request: request, choice: choice, now: now)
        try edit(pair) { $0.reservations += 1 }
        if payload.thread_id != nil {
            payload.seq = target.reservations + 1
            payload.sent_at = Int(now.timeIntervalSince1970 * 1000)
        }
        var random = SystemRandomNumberGenerator()
        let mid = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }.joined()
        let data = try seal(payload, target.document, mid)
        try edit(pair) { machine in
            machine.pending = Submission(mid: mid, data: data)
            machine.inbox.pending(payload, thread: thread, mid: mid, now: now)
        }
    }

    func retry(_ pair: String) async throws {
        let target = try machine(pair)
        guard let saved = target.pending else { return }
        guard running.insert(pair).inserted else { throw DeliveryError.pending }
        defer { running.remove(pair) }
        try Task.checkCancellation()
        try await relay.submit(target.document, mid: saved.mid, data: saved.data)
        try Task.checkCancellation()
        try edit(pair) { machine in
            guard machine.pending?.mid == saved.mid else { throw DeliveryError.removed }
            machine.inbox.submitted(mid: saved.mid)
            machine.pending = nil
        }
    }

    func poll(_ pair: String, open: (Data, PairDocument, String, Bool) throws -> Payload) async throws {
        guard running.insert(pair).inserted else { throw DeliveryError.pending }
        defer { running.remove(pair) }
        let document = try machine(pair).document
        var rejected = false
        var latestError: Error?
        for index in 0...20 {
            try Task.checkCancellation()
            let latest = index == 0
            let response: (mid: String, data: Data, ack: String?)?
            do {
                response = try await relay.fetch(document, latest: latest)
            } catch {
                try Task.checkCancellation()
                guard latest, !(error is CancellationError) else { throw error }
                latestError = error
                continue
            }
            guard let item = response else {
                if latest { continue }
                break
            }
            try Task.checkCancellation()
            let current = try machine(pair)
            guard current.document.receive.key == document.receive.key else { throw DeliveryError.removed }
            var inbox = current.inbox
            var notify: String?
            do {
                let payload = try open(item.data, document, item.mid, latest)
                notify = try inbox.accept(payload, mid: item.mid, now: .now)
            } catch {
                rejected = true
                if let token = item.ack { try await relay.ack(document, token: token) }
                continue
            }
            try edit(pair) { $0.inbox = inbox }
            if let notify { received(Destination(pair: pair, thread: notify)) }
            if let token = item.ack { try await relay.ack(document, token: token) }
        }
        if let latestError { throw latestError }
        if rejected { throw DeliveryError.invalid }
    }
}
