#if os(iOS)
import SwiftUI

struct Chat: Identifiable {
    let machine: Machine
    let thread: Conversation

    var id: Destination { Destination(pair: machine.id, thread: thread.id) }
    var children: [Conversation] { machine.inbox.children(of: thread.id) }

    static func results(_ machines: [Machine], query: String) -> [Chat] {
        machines.flatMap { machine in
            let threads = !query.isEmpty && machine.document.label.localizedCaseInsensitiveContains(query)
                ? machine.inbox.threads : machine.inbox.results(query)
            return threads.map { Chat(machine: machine, thread: $0) }
        }.sorted { ($0.thread.messages.last?.date ?? .distantPast) > ($1.thread.messages.last?.date ?? .distantPast) }
    }
}

struct ChatSummary: View {
    let chat: Chat

    var body: some View {
        let thread = chat.thread
        let children = chat.children
        let unread = children.reduce(thread.unread) { $0 + $1.unread }
        let requests = children.reduce(thread.openRequests) { $0 + $1.openRequests }
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: thread.title).font(.headline).lineLimit(2)
                Spacer()
                if unread > 0 {
                    Text("\(unread)").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3).background(.blue, in: Capsule())
                        .accessibilityLabel("\(unread) unread")
                }
            }
            HStack {
                Label(chat.machine.document.label, systemImage: "desktopcomputer").lineLimit(1)
                Spacer()
                if let last = thread.messages.last { Text(last.date, style: .time) }
            }.font(.caption).foregroundStyle(.secondary)
            if let parent = thread.parentTitle {
                Text("Parent: \(parent)").font(.caption).lineLimit(2)
                Text(verbatim: thread.freshness(.now) == "Live" ? thread.status ?? "Unknown" : "Unknown").font(.caption)
            }
            if requests > 0 { Label("Open requests: \(requests)", systemImage: "questionmark.bubble").font(.callout.bold()) }
            Text(verbatim: thread.messages.last?.text ?? "No messages yet").lineLimit(2).foregroundStyle(.secondary)
        }.padding(.vertical, 5)
    }
}

struct MessagesView: View {
    let store: AppStore
    @State private var query = ""
    @State private var showingMachines = false
    @State private var confirmingReset = false
    @State private var path: [Destination] = []
    @State private var drafts: [Destination: ChatDraft] = [:]

    private var machines: [Machine] { store.snapshot.machines }
    private var destinations: Set<Destination> {
        Set(machines.flatMap { machine in machine.inbox.threads.map { Destination(pair: machine.id, thread: $0.id) } })
    }

    var body: some View {
        if store.locked {
            recovery
        } else {
            NavigationStack(path: $path) {
                conversations.navigationDestination(for: Destination.self) { target in
                    if let machine = machines.first(where: { $0.id == target.pair }),
                       let thread = machine.inbox.threads.first(where: { $0.id == target.thread }) {
                        ConversationView(store: store, chat: Chat(machine: machine, thread: thread), path: $path,
                                         draft: Binding(get: { drafts[target] ?? ChatDraft() }, set: { value in
                                             if destinations.contains(target) { drafts[target] = value }
                                         })).id(target)
                    }
                }
            }
            .sheet(isPresented: $showingMachines) { MachinesView(store: store) }
            .onChange(of: destinations, initial: true) { _, valid in
                path.removeAll { !valid.contains($0) }
                let pairs = Set(machines.map(\.id))
                drafts = drafts.filter { valid.contains($0.key) || (pairs.contains($0.key.pair) && !$0.value.text.isEmpty) }
            }
            .onChange(of: machines.map(\.id)) { _, ids in
                drafts = drafts.filter { ids.contains($0.key.pair) }
            }
            .onChange(of: store.destination, initial: true) { openNotification() }
            .onChange(of: store.pairing) { openNotification() }
        }
    }

    private func openNotification() {
        guard let target = store.destination, !store.pairing else { return }
        showingMachines = false
        query = ""
        store.destination = nil
        guard let machine = machines.first(where: { $0.id == target.pair }),
              let thread = machine.inbox.threads.first(where: { $0.id == target.thread }) else {
            path = []
            return
        }
        path = []
        if let parent = thread.parent, machine.inbox.threads.contains(where: { $0.id == parent }) {
            path.append(Destination(pair: target.pair, thread: parent))
        }
        path.append(target)
    }

    private var conversations: some View {
        let results = Chat.results(machines, query: query)
        return VStack(spacing: 0) {
            InboxStatus(store: store)
            List {
                ForEach(machines.filter { $0.pending != nil }) { machine in
                    VStack(alignment: .leading) {
                        Text(verbatim: machine.document.label).font(.caption)
                        RetryButton(store: store, pair: machine.id)
                    }
                }
                ForEach(results) { chat in
                    NavigationLink(value: chat.id) { ChatSummary(chat: chat) }
                }
                if results.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView {
                            Label("No messages yet", systemImage: "bubble.left.and.bubble.right")
                        } actions: {
                            Button("Manage machines") { showingMachines = true }.buttonStyle(.borderedProminent)
                        }
                    } else { ContentUnavailableView.search(text: query) }
                }
            }.listStyle(.plain)
        }
        .navigationTitle("Messages")
        .searchable(text: $query, prompt: "Task, machine or message")
        .toolbar {
            RefreshButton(store: store)
            Button("Manage machines", systemImage: "desktopcomputer") { showingMachines = true }
        }
    }

    private var recovery: some View {
        ContentUnavailableView {
            Label("Cannot open messages", systemImage: "lock")
        } description: {
            Text(verbatim: store.status)
        } actions: {
            Button("Try again") { store.reload() }
            Button("Reset local data", role: .destructive) { confirmingReset = true }
        }
        .alert("Delete all local data?", isPresented: $confirmingReset) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                drafts = [:]
                path = []
                store.reset()
            }
        } message: {
            Text("You lose all pairs, messages and pending submissions. Pair each machine again. Do not import an old pairing document.")
        }
    }
}

struct RefreshButton: View {
    let store: AppStore

    var body: some View {
        Button("Refresh inbox", systemImage: "arrow.clockwise") { Task { await store.refresh() } }
            .disabled(store.busy || store.pairing || store.snapshot.machines.isEmpty)
    }
}

struct InboxStatus: View {
    let store: AppStore
    @State private var expanded = false

    var body: some View {
        if !store.status.isEmpty {
            Button { expanded.toggle() } label: {
                Text(verbatim: store.status).lineLimit(expanded ? nil : 1).font(.caption).padding(8)
            }
        }
    }
}

#if DEBUG
#Preview("Messages") { MessagesView(store: .preview()) }
#Preview("Dark") { MessagesView(store: .preview()).preferredColorScheme(.dark) }
#endif
#endif
