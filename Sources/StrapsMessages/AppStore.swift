#if os(iOS)
import BackgroundTasks
import Foundation
import Observation
import UserNotifications

extension Vault: SnapshotStorage {}

@MainActor @Observable
final class AppStore {
    static let refreshID = "org.straps.messages.refresh"
    private let vault = Vault()
    private var delivery: Delivery?
    private(set) var snapshot = Snapshot()
    var destination: Destination?
    var status = ""
    var pairing = false
    private(set) var busy = false
    private(set) var locked = true
    var active = false

    init(load: Bool = true) {
        if load { reload() }
    }

    func reload() {
        guard !busy, !pairing else { return }
        do {
            let service = try Delivery(storage: vault, relay: Relay())
            service.changed = { [weak self] in self?.snapshot = $0 }
            service.received = { [weak self] in self?.notify($0) }
            snapshot = service.state
            delivery = service
            locked = false
            status = ""
        } catch {
            locked = true
            delivery = nil
            status = "Cannot read saved state. Unlock the phone and retry. Reset requires fresh pairing keys."
        }
    }

    func reset() {
        guard locked, !busy, !pairing else { return }
        do {
            try vault.reset()
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
            reload()
            schedule()
        } catch { status = "Reset failed. Unlock the phone and retry." }
    }

    func add(_ document: PairDocument, _ check: String?) throws {
        guard let delivery, !busy else { throw DeliveryError.storage }
        try delivery.commit { state in
            guard state.machines.count < 16 else { throw DeliveryError.full }
            guard !state.machines.contains(where: { $0.id == document.pair }) else { throw DeliveryError.duplicate }
            state.machines.append(Machine(document: document, check: check))
        }
        status = "Machine added."
        schedule()
    }

    func remove(pair: String) {
        guard !busy, !pairing, let delivery else { return }
        do {
            try delivery.commit { $0.machines.removeAll { $0.id == pair } }
            schedule()
            status = "Machine removed from phone."
        } catch { status = "Could not save removal." }
    }

    func markRead(pair: String, thread: String, mid: String) {
        guard let delivery, !pairing else { return }
        do {
            guard try delivery.machine(pair).inbox.threads.first(where: { $0.id == thread })?.messages.contains(where: { $0.id == mid && $0.unread }) == true else { return }
            try delivery.edit(pair) { $0.inbox.markRead(thread: thread, mid: mid) }
        } catch { status = "Could not save read status." }
    }

    func send(pair: String, thread: String, text: String, reply: String?, request: String?, choice: Int?) async -> Bool {
        guard !busy, !pairing, let delivery else { return false }
        do {
            try delivery.prepare(pair: pair, thread: thread, text: text, reply: reply, request: request, choice: choice) {
                try Wire.seal($0, pair: $1, mid: $2)
            }
        } catch {
            status = (error as? LocalizedError)?.errorDescription ?? "Message not saved. Check the session and message length."
            return false
        }
        await retry(pair: pair)
        return true
    }

    func retry(pair: String) async {
        guard !busy, !pairing, let delivery else { return }
        busy = true
        defer { busy = false }
        do {
            try await delivery.retry(pair)
            status = "Submitted to relay."
        } catch { status = "Pending. Retry saved submission in Machines." }
    }

    func refresh() async {
        guard !busy, !pairing, let delivery, !snapshot.machines.isEmpty else { return }
        busy = true
        defer { busy = false }
        var errors: [String] = []
        for machine in snapshot.machines {
            guard !Task.isCancelled else { return }
            do {
                try await delivery.poll(machine.id) { try Wire.open($0, pair: $1, mid: $2, latest: $3) }
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? "Refresh failed."
                errors.append("\(machine.document.label): \(reason)")
            }
        }
        status = errors.joined(separator: "\n")
    }

    func settings(backgroundRefresh: Bool, notifications: Bool) async {
        guard let delivery, !pairing, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            var allowed = notifications
            if notifications && !snapshot.notifications {
                allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            }
            try delivery.commit {
                $0.backgroundRefresh = backgroundRefresh
                $0.notifications = allowed
            }
            status = notifications && !allowed ? "Allow notifications in iOS Settings." : ""
            schedule()
        } catch { status = "Could not save refresh settings." }
    }

    func schedule() {
        let scheduler = BGTaskScheduler.shared
        scheduler.cancel(taskRequestWithIdentifier: Self.refreshID)
        guard locked || (snapshot.backgroundRefresh && !snapshot.machines.isEmpty) else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do { try scheduler.submit(request) } catch { status = "iOS background refresh unavailable." }
    }

    private func notify(_ target: Destination) {
        guard !active, snapshot.notifications else { return }
        let content = UNMutableNotificationContent()
        content.title = "Straps Messages"
        content.body = "New message"
        content.sound = .default
        content.userInfo = ["pair": target.pair, "thread": target.thread]
        let request = UNNotificationRequest(identifier: target.pair + ":" + target.thread, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    #if DEBUG
    static func preview() -> AppStore {
        let store = AppStore(load: false)
        let route = Route(route: "sample", token: "", key: Data())
        let doc = PairDocument(pair: "preview", label: "Studio", origin: "https://relay.example.org", send: route, receive: route)
        store.snapshot.machines = [Machine(document: doc, inbox: Inbox.sample())]
        store.locked = false
        return store
    }
    #endif
}
#endif
