import Foundation
import Testing
@testable import StrapsMessages

@MainActor
private final class MemoryStorage: VaultStorage {
    var saved: VaultRecord?
    var files: [Bool: (key: Data, data: Data)] = [:]
    var corrupt = false
    var locked = false
    var rejectCommit = false
    private var generation: UInt8 = 0

    func record() throws -> VaultRecord? {
        if locked { throw VaultError.unavailable }
        if corrupt { return try JSONDecoder().decode(VaultRecord.self, from: Data()) }
        return saved
    }
    func hasFiles() throws -> Bool { !files.isEmpty }
    func fingerprint(_ key: Data) -> Data { key }

    func commit(_ record: VaultRecord, replacing: Bool) throws {
        guard !rejectCommit, replacing == (saved != nil) else { throw VaultError.unavailable }
        saved = record
        corrupt = false
    }

    func read(second: Bool, key: Data) throws -> Data {
        guard let file = files[second], file.key == key else { throw VaultError.lostState }
        return file.data
    }

    func write(_ data: Data, second: Bool) throws -> Data {
        generation += 1
        let key = Data([generation])
        files[second] = (key, data)
        return key
    }
}

private func machine(_ send: UInt8 = 1, _ receive: UInt8 = 2, _ pair: String = "first") -> Machine {
    let a = Route(route: "a", token: "t", key: Data(repeating: send, count: 32))
    let b = Route(route: "b", token: "v", key: Data(repeating: receive, count: 32))
    return Machine(document: PairDocument(pair: pair, label: "Example", origin: "https://example.org", send: a, receive: b))
}

@Test @MainActor func vaultReservations() throws {
    let storage = MemoryStorage()
    let vault = Vault(storage: storage)
    var state = try vault.load()
    state.machines = [machine()]
    try vault.save(state)
    state.machines[0].reservations = 1 << 20
    try vault.save(state)
    let restarted = Vault(storage: storage)
    let restored = try restarted.load()
    #expect(restored.machines.first?.reservations == 1 << 20)
    for count in [-1, 0, (1 << 20) + 1] {
        state.machines[0].reservations = count
        #expect(throws: VaultError.invalidReservation) { try restarted.save(state) }
    }
    try restarted.save(restored)
    #expect(throws: VaultError.lostState) { try vault.save(restored) }
}

@Test @MainActor func vaultRetiresBothDirections() throws {
    let storage = MemoryStorage()
    let vault = Vault(storage: storage)
    var state = try vault.load()
    state.machines = [machine()]
    try vault.save(state)
    try vault.save(Snapshot())
    let restarted = Vault(storage: storage)
    _ = try restarted.load()
    for old in [machine(), machine(3, 1, "second"), machine(2, 3), machine(4, 4)] {
        state.machines = [old]
        #expect(throws: VaultError.reusedKey) { try restarted.save(state) }
    }
    state.machines = [machine(3, 4)]
    try restarted.save(state)
    try restarted.reset()
    let empty = try restarted.load()
    #expect(empty.machines.isEmpty)
    #expect(throws: VaultError.reusedKey) { try restarted.save(state) }
}

@Test @MainActor func vaultCommitFailureAndRollback() throws {
    let storage = MemoryStorage()
    let vault = Vault(storage: storage)
    var state = try vault.load()
    let old = storage.files
    state.machines = [machine()]
    try vault.save(state)
    storage.rejectCommit = true
    #expect(throws: VaultError.unavailable) { try vault.reset() }
    let restored = try vault.load()
    #expect(restored.machines.first?.document.pair == "first")
    storage.rejectCommit = false
    try vault.save(restored)
    storage.files = old
    #expect(throws: VaultError.lostState) { try vault.load() }
    #expect(throws: VaultError.lostState) { try vault.save(restored) }
    storage.files = [:]
    #expect(throws: VaultError.lostState) { try vault.load() }
    try vault.reset()
    storage.saved = nil
    #expect(throws: VaultError.lostState) { try vault.load() }
}

@Test @MainActor func vaultResetReplacesCorruptRecord() throws {
    let storage = MemoryStorage()
    let vault = Vault(storage: storage)
    var state = try vault.load()
    state.machines = [machine()]
    try vault.save(state)
    storage.corrupt = true
    #expect(throws: DecodingError.self) { try vault.load() }
    try vault.reset()
    let restarted = Vault(storage: storage)
    let empty = try restarted.load()
    #expect(empty.machines.isEmpty)
    #expect(throws: VaultError.reusedKey) { try restarted.save(state) }
}

@Test @MainActor func vaultResetRequiresKeychainAccess() throws {
    let storage = MemoryStorage()
    let vault = Vault(storage: storage)
    var state = try vault.load()
    state.machines = [machine()]
    try vault.save(state)
    let saved = storage.saved
    let keys = storage.files.mapValues { $0.key }
    storage.locked = true
    #expect(throws: VaultError.unavailable) { try vault.load() }
    #expect(throws: VaultError.unavailable) { try vault.reset() }
    #expect(storage.saved == saved)
    #expect(storage.files.mapValues { $0.key } == keys)
    storage.locked = false
    let restored = try vault.load()
    #expect(restored.machines.first?.document.pair == "first")
}
