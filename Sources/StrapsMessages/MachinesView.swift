#if os(iOS)
import SwiftUI

struct MachinesView: View {
    let store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false
    @State private var removing: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Pair with machine", systemImage: "plus") {
                        store.pairing = true
                        pairing = true
                    }
                    .disabled(store.busy || store.pairing || store.snapshot.machines.count >= 16)
                    if !store.status.isEmpty { Text(verbatim: store.status).font(.callout).textSelection(.enabled) }
                }
                Section {
                    Toggle("Background refresh", isOn: Binding(get: { store.snapshot.backgroundRefresh }, set: { enabled in
                        Task { await store.settings(backgroundRefresh: enabled, notifications: store.snapshot.notifications) }
                    }))
                    Toggle("Notifications", isOn: Binding(get: { store.snapshot.notifications }, set: { enabled in
                        Task { await store.settings(backgroundRefresh: store.snapshot.backgroundRefresh, notifications: enabled) }
                    }))
                } footer: {
                    Text("iOS schedules background checks. Notifications omit message text.")
                }
                .disabled(store.busy || store.pairing)
                ForEach(store.snapshot.machines, id: \.id) { machine in
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(machine.document.label, systemImage: "desktopcomputer").font(.headline)
                            Text(verbatim: machine.document.origin)
                            Text("Pair ID: \(machine.id)").font(.callout.monospaced())
                            if let check = machine.check { Text("Approval check: \(check)").font(.callout.monospaced()) }
                        }
                        .textSelection(.enabled)
                        if let check = machine.check { ApprovalButton(document: machine.document, check: check) }
                        if machine.pending != nil { RetryButton(store: store, pair: machine.id) }
                        Button("Remove", role: .destructive) { removing = machine.id }
                            .disabled(store.busy || store.pairing)
                    }
                }
            }
            .navigationTitle("Machines")
            .toolbar { Button("Done") { dismiss() } }
            .sheet(isPresented: $pairing, onDismiss: { store.pairing = false }) {
                PairingView(knownOrigins: Set(store.snapshot.machines.map(\.document.origin))) { document, check in
                    try store.add(document, check)
                }
            }
            .confirmationDialog("Remove machine?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { pair in
                Button("Remove", role: .destructive) { store.remove(pair: pair) }
                    .disabled(store.busy || store.pairing)
            } message: { pair in
                Text("Remove pair \(pair) and delete its history, drafts and pending submission from this phone? The relay keeps its routes.")
            }
        }
    }
}

struct RetryButton: View {
    let store: AppStore
    let pair: String

    var body: some View {
        Button("Retry saved submission", systemImage: "arrow.clockwise") { Task { await store.retry(pair: pair) } }
            .disabled(store.busy || store.pairing || store.locked)
    }
}
#endif
