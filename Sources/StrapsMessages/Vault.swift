import Foundation
#if canImport(CryptoKit)
import CryptoKit
import Security
#endif

enum VaultError: LocalizedError, Equatable {
    case reusedKey
    case invalidReservation
    case lostState
    case unavailable

    var errorDescription: String? {
        switch self {
        case .reusedKey: "The app has used a key from this pairing. Pair again with fresh keys."
        case .invalidReservation: "Invalid message count. Pair again with fresh keys."
        case .lostState: "The app cannot verify its saved state. Reset and pair again. Never reuse old pairing files."
        case .unavailable: "Cannot access secure storage. Unlock the device and retry."
        }
    }
}

struct VaultEntry {
    let pair: String
    let send: Data
    let receive: Data
    let reservations: Int
}

struct VaultLedger {
    let used: Set<Data>
    let active: [String: VaultEntry]

    init(used: Set<Data> = [], active: [String: VaultEntry] = [:]) {
        self.used = used
        self.active = active
    }

    func replacingMachines(with entries: [VaultEntry]) throws -> VaultLedger {
        var history = used
        var next = [String: VaultEntry]()
        for entry in entries {
            guard next[entry.pair] == nil else { throw VaultError.reusedKey }
            guard (0...1 << 20).contains(entry.reservations) else { throw VaultError.invalidReservation }
            if let old = active[entry.pair], old.send == entry.send, old.receive == entry.receive {
                guard entry.reservations >= old.reservations else { throw VaultError.invalidReservation }
            } else {
                guard history.insert(entry.send).inserted, history.insert(entry.receive).inserted else { throw VaultError.reusedKey }
                guard entry.reservations == 0 else { throw VaultError.invalidReservation }
            }
            next[entry.pair] = entry
        }
        return VaultLedger(used: history, active: next)
    }
}

struct VaultRecord: Codable, Equatable {
    let second: Bool
    let key: Data
    let used: Set<Data>
}

@MainActor
protocol VaultStorage {
    func record() throws -> VaultRecord?
    func commit(_ record: VaultRecord, replacing: Bool) throws
    func hasFiles() throws -> Bool
    func read(second: Bool, key: Data) throws -> Data
    func write(_ data: Data, second: Bool) throws -> Data
    func fingerprint(_ key: Data) -> Data
}

@MainActor
final class Vault {
    private let storage: any VaultStorage
    private var current: VaultRecord?
    private var ledger = VaultLedger()

    init(storage: any VaultStorage) { self.storage = storage }

    #if canImport(CryptoKit)
    convenience init() { self.init(storage: DeviceStorage()) }
    #endif

    func load() throws -> Snapshot {
        current = nil
        guard let record = try storage.record() else {
            guard try !storage.hasFiles() else { throw VaultError.lostState }
            try persist(Snapshot(), VaultLedger(used: ledger.used), second: false, replacing: false)
            return Snapshot()
        }
        do {
            let data = try storage.read(second: record.second, key: record.key)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            var active = [String: VaultEntry]()
            for item in entries(snapshot) {
                guard active[item.pair] == nil, record.used.contains(item.send), record.used.contains(item.receive),
                      (0...1 << 20).contains(item.reservations) else { throw VaultError.lostState }
                active[item.pair] = item
            }
            ledger = VaultLedger(used: record.used, active: active)
            current = record
            return snapshot
        } catch {
            throw VaultError.lostState
        }
    }

    func save(_ snapshot: Snapshot) throws {
        guard let current, try storage.record() == current else { throw VaultError.lostState }
        let next = try ledger.replacingMachines(with: entries(snapshot))
        try persist(snapshot, next, second: !current.second, replacing: true)
    }

    func reset() throws {
        let record: VaultRecord?
        do {
            record = try storage.record()
        } catch is DecodingError {
            try persist(Snapshot(), VaultLedger(used: ledger.used), second: false, replacing: true)
            return
        }
        let history = ledger.used.union(record?.used ?? [])
        try persist(Snapshot(), VaultLedger(used: history), second: !(record?.second ?? true), replacing: record != nil)
    }

    private func entries(_ snapshot: Snapshot) -> [VaultEntry] {
        snapshot.machines.map { machine in
            let document = machine.document
            return VaultEntry(pair: document.pair, send: storage.fingerprint(document.send.key),
                              receive: storage.fingerprint(document.receive.key), reservations: machine.reservations)
        }
    }

    private func persist(_ snapshot: Snapshot, _ next: VaultLedger, second: Bool, replacing: Bool) throws {
        let key = try storage.write(JSONEncoder().encode(snapshot), second: second)
        let record = VaultRecord(second: second, key: key, used: next.used)
        try storage.commit(record, replacing: replacing)
        current = record
        ledger = next
    }
}

#if canImport(CryptoKit)
private struct DeviceStorage: VaultStorage {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.straps.messages.vault",
         kSecAttrAccount as String: "snapshot", kSecAttrSynchronizable as String: false]
    }

    func record() throws -> VaultRecord? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw VaultError.unavailable }
        return try JSONDecoder().decode(VaultRecord.self, from: data)
    }

    func commit(_ record: VaultRecord, replacing: Bool) throws {
        var attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(record),
                                        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status: OSStatus
        if replacing {
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        } else {
            attributes.merge(query) { _, new in new }
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw VaultError.unavailable }
    }

    private func directory() throws -> URL {
        let manager = FileManager.default
        var url = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Vault", isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return url
    }

    func hasFiles() throws -> Bool {
        try !FileManager.default.contentsOfDirectory(atPath: directory().path).isEmpty
    }

    func read(second: Bool, key: Data) throws -> Data {
        let data = try Data(contentsOf: directory().appendingPathComponent(second ? "b" : "a"))
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: key))
    }

    func write(_ data: Data, second: Bool) throws -> Data {
        let key = SymmetricKey(size: .bits256)
        guard let sealed = try AES.GCM.seal(data, using: key).combined else { throw VaultError.unavailable }
        let url = try directory().appendingPathComponent(second ? "b" : "a")
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try sealed.write(to: url, options: options)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
        return key.withUnsafeBytes { Data($0) }
    }

    func fingerprint(_ key: Data) -> Data { Data(SHA256.hash(data: key)) }
}
#endif
