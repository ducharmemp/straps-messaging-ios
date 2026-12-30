#if os(iOS)
import SwiftUI

struct ChatDraft {
    var text = ""
    var reply: String?
    var explicit = false
    var position: String?
    var answers: [String: String] = [:]
}

struct ConversationView: View {
    let store: AppStore
    let chat: Chat
    @Binding var path: [Destination]
    @Binding var draft: ChatDraft
    @FocusState private var composing: Bool
    @Environment(\.scenePhase) private var phase
    @State private var reviewing: Message?
    @State private var switching = false
    @State private var showingChildren = false
    @State private var visible: [String] = []
    @State private var sending = false

    private var thread: Conversation { chat.thread }
    private var blocked: Bool { store.busy || store.pairing || chat.machine.pending != nil || sending }
    private var quote: Message? {
        if let reply = draft.reply { return thread.messages.first { $0.id == reply } }
        return draft.text.isEmpty ? thread.latestIncoming : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            InboxStatus(store: store)
            header
            history
            Divider()
            if chat.machine.pending != nil { RetryButton(store: store, pair: chat.id.pair).padding(8) }
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if thread.canCompose(context.date) {
                    composer.padding().background(.bar)
                } else if !draft.text.isEmpty {
                    ScrollView { Text(verbatim: draft.text).textSelection(.enabled) }
                        .frame(maxHeight: 100).padding(8).accessibilityLabel("Unsent draft")
                }
            }
        }
        .navigationTitle(thread.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button { switching = true } label: {
                    HStack { Text(verbatim: thread.title).lineLimit(1); Image(systemName: "chevron.down") }.font(.headline)
                }
            }
            ToolbarItem(placement: .primaryAction) { RefreshButton(store: store) }
        }
        .sheet(isPresented: $switching) { picker(Chat.results(store.snapshot.machines, query: ""), children: false) }
        .sheet(isPresented: $showingChildren) { picker(chat.children.map { Chat(machine: chat.machine, thread: $0) }, children: true) }
        .sheet(item: $reviewing) { prompt in review(prompt) }
        .onChange(of: thread.messages.compactMap(\.request)) { _, requests in
            draft.answers = draft.answers.filter { requests.contains($0.key) }
            if let request = reviewing?.request, !requests.contains(request) { reviewing = nil }
        }
        .onChange(of: path.last) {
            if path.last != chat.id { switching = false; showingChildren = false; reviewing = nil }
        }
    }

    private var header: some View {
        VStack(spacing: 5) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let freshness = thread.freshness(context.date)
                HStack {
                    Text(verbatim: chat.machine.document.label).lineLimit(1)
                    if let freshness { Text(verbatim: freshness) }
                    if thread.parent != nil { Text(verbatim: freshness == "Live" ? thread.status ?? "Unknown" : "Unknown") }
                    Text("\(thread.unread) unread")
                }.foregroundStyle(.secondary)
            }
            let children = chat.children
            if !children.isEmpty {
                let requests = children.reduce(0) { $0 + $1.openRequests }
                let unread = children.reduce(0) { $0 + $1.unread }
                Button("Subagents: \(children.count) · \(unread) unread · \(requests) open requests") { showingChildren = true }
            }
        }.font(.caption).padding(8)
    }

    private func picker(_ chats: [Chat], children: Bool) -> some View {
        NavigationStack {
            List(chats) { target in
                Button {
                    switching = false
                    showingChildren = false
                    if children { path.append(target.id) } else { path = [target.id] }
                } label: { ChatSummary(chat: target) }.buttonStyle(.plain)
            }
            .navigationTitle(children ? "Subagents" : "Conversations")
            .toolbar { Button("Cancel") { switching = false; showingChildren = false } }
        }
    }

    private var reading: Bool {
        phase == .active && path.last == chat.id && reviewing == nil && !showingChildren && !switching
    }

    private var history: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(thread.messages) { message in messageRow(message) }
            }.scrollTargetLayout().padding()
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollPosition(id: $draft.position, anchor: .top)
        .scrollDismissesKeyboard(.interactively)
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.001) { mids in visible = mids }
        .onChange(of: reading ? visible : [], initial: true) { _, mids in
            let ids = Set(mids)
            for message in thread.messages where message.unread && ids.contains(message.id) {
                store.markRead(pair: chat.id.pair, thread: chat.id.thread, mid: message.id)
            }
        }
        .overlay {
            if thread.messages.isEmpty { ContentUnavailableView("No messages yet", systemImage: "bubble.left") }
        }
    }

    private func messageRow(_ message: Message) -> some View {
        let mine = message.author == .me
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: message.author.rawValue).bold()
                Text(message.date, style: .time).foregroundStyle(.secondary)
                Spacer()
                if let delivery = message.delivery { Text(verbatim: delivery) }
                if message.incoming && thread.parent == nil {
                    Button("Reply", systemImage: "arrowshape.turn.up.left") {
                        draft.reply = message.id
                        draft.explicit = true
                        composing = true
                    }
                }
            }.font(.caption)
            if let quote = message.quote { Text(verbatim: quote).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            if message.usesMarkdown { MarkdownView(text: message.text) }
            else { Text(verbatim: message.text).textSelection(.enabled) }
            if message.request != nil {
                Button("Review and answer") { reviewing = message }.buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(mine ? Color.accentColor.opacity(0.14) : Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .padding(mine ? .leading : .trailing, 28)
    }

    private var composer: some View {
        VStack {
            if let quote {
                Button {
                    draft.reply = draft.text.isEmpty ? nil : thread.latestIncoming?.id
                    draft.explicit = false
                } label: {
                    HStack {
                        Image(systemName: "arrowshape.turn.up.left")
                        Text(verbatim: quote.text).lineLimit(1)
                        Spacer()
                    }.foregroundStyle(.secondary)
                }.accessibilityHint("Return to the latest message")
            }
            HStack(alignment: .bottom) {
                TextField("Message", text: Binding(get: { draft.text }, set: { value in
                    if !draft.explicit {
                        if value.isEmpty { draft.reply = nil }
                        else if draft.text.isEmpty { draft.reply = thread.latestIncoming?.id }
                    }
                    draft.text = value
                }), axis: .vertical)
                .lineLimit(1...5).textFieldStyle(.roundedBorder).focused($composing)
                Button("Send message", systemImage: "arrow.up.circle.fill") { send() }
                    .labelStyle(.iconOnly).font(.title).disabled(blocked || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.disabled(sending)
    }

    private func send() {
        let text = draft.text
        let reply = quote?.id
        sending = true
        Task {
            defer { sending = false }
            if await store.send(pair: chat.id.pair, thread: chat.id.thread, text: text, reply: reply, request: nil, choice: nil),
               draft.text == text, draft.reply == reply {
                draft.text = ""
                draft.reply = nil
                draft.explicit = false
            }
        }
    }

    private func review(_ prompt: Message) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(verbatim: chat.machine.document.label).font(.headline)
                    Text(verbatim: chat.machine.document.origin).font(.caption)
                    Text("Pair ID: \(chat.id.pair)").font(.caption.monospaced())
                    Text(verbatim: thread.title).font(.headline)
                    if prompt.author == .permission {
                        Text("Approval can let the editor run commands or change files on this machine.").bold()
                    }
                    Text(verbatim: prompt.text).textSelection(.enabled)
                    if let request = prompt.request, thread.messages.contains(where: { $0.id == prompt.id && $0.request == request }) {
                        ForEach(prompt.choices.indices, id: \.self) { index in
                            Button { answer(request, choice: index + 1) } label: {
                                Text(verbatim: "\(index + 1). \(prompt.choices[index])").frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.bordered).disabled(blocked)
                        }
                        if prompt.free {
                            let answerText = Binding(get: { draft.answers[request] ?? "" }, set: { draft.answers[request] = $0 })
                            TextField("Answer", text: answerText, axis: .vertical).textFieldStyle(.roundedBorder)
                            Button("Send answer") { answer(request, choice: nil) }.buttonStyle(.borderedProminent).disabled(blocked)
                        }
                    }
                    InboxStatus(store: store)
                }.padding()
            }
            .navigationTitle(prompt.author.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { reviewing = nil } }
        }
    }

    private func answer(_ request: String, choice: Int?) {
        let text = choice == nil ? draft.answers[request] ?? "" : ""
        sending = true
        Task {
            defer { sending = false }
            guard path.last == chat.id, reviewing?.request == request else { return }
            if await store.send(pair: chat.id.pair, thread: chat.id.thread, text: text, reply: nil, request: request, choice: choice) {
                draft.answers[request] = nil
                if reviewing?.request == request { reviewing = nil }
            }
        }
    }
}
#endif
