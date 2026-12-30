import Foundation

struct Message: Identifiable, Codable, Sendable {
    enum Author: String, Codable, Sendable {
        case assistant = "Assistant", agent = "Agent", question = "Question", me = "You", editor = "Editor"
        case permission = "Permission request", closed = "Request closed"
    }

    let id: String
    let author: Author
    let text: String
    let date: Date
    var quote: String?
    var unread = true
    var delivery: String?
    var request: String?
    var choices: [String] = []
    var free = false

    var incoming: Bool { delivery == nil }
    var usesMarkdown: Bool { author == .assistant || author == .agent }
}

private func milliseconds(_ now: Date) -> Int { Int(now.timeIntervalSince1970 * 1000) }

struct Conversation: Identifiable, Codable, Sendable {
    let id: String
    var messages: [Message] = []
    var parent: String?
    var parentTitle: String?
    var status: String?
    fileprivate var listedAt: Int?
    fileprivate var listedTitle: String?
    fileprivate var receivedTitle: String?
    fileprivate var childTitle: String?
    fileprivate var shared = false
    fileprivate var dismissed: Set<String> = []

    var title: String { listedTitle ?? receivedTitle ?? childTitle ?? "Unlisted session" }
    var unread: Int { messages.filter(\.unread).count }
    var openRequests: Int { messages.filter { $0.request != nil }.count }
    var latestIncoming: Message? { messages.last(where: \.incoming) }

    func freshness(_ now: Date) -> String? {
        guard let listedAt else { return nil }
        let age = milliseconds(now) - listedAt
        if (-86_400_000..<7_200_000).contains(age) { return "Live" }
        if age < 0 { return "Listed with a clock ahead of this phone" }
        if age < 86_400_000 { return "Listed \(age / 3_600_000) h ago" }
        return "Listed \(age / 86_400_000) d ago"
    }

    func canCompose(_ now: Date) -> Bool {
        guard parent == nil else { return false }
        if shared || listedAt == nil { return latestIncoming != nil }
        return freshness(now) == "Live"
    }

    fileprivate mutating func dismiss(_ request: String) {
        dismissed.insert(request)
        for index in messages.indices where messages[index].request == request { messages[index].request = nil }
    }

    fileprivate mutating func receive(_ event: SessionEvent, mid: String, from: String?, now: Date) -> String? {
        let author: Message.Author
        switch event.kind {
        case .subagent:
            parent = event.parent
            parentTitle = event.text
            status = event.status
            childTitle = from
            return nil
        case .permission: author = .permission
        case .question: author = .question
        case .closed:
            author = .closed
            if let request = event.request { dismiss(request) }
        case .user: author = .me
        case .agent: author = .agent
        case .assistant: author = .assistant
        }
        shared = true
        receivedTitle = from
        var message = Message(id: mid, author: author, text: event.text, date: now)
        if let request = event.request, !dismissed.contains(request), !messages.contains(where: { $0.request == request }) {
            message.request = request
            message.choices = event.choices ?? []
            message.free = event.free ?? false
        }
        messages.append(message)
        return parent == nil || message.request != nil ? id : nil
    }
}

struct Inbox: Codable, Sendable {
    private(set) var threads: [Conversation] = []
    private var seen: Set<String> = []
    private var parts = SessionParts()
    private var latest: Int?

    func results(_ query: String) -> [Conversation] {
        let ids = Set(threads.map(\.id))
        return threads.filter { thread in
            if query.isEmpty { return thread.parent.map { !ids.contains($0) } ?? true }
            return thread.title.localizedCaseInsensitiveContains(query) || thread.parentTitle?.localizedCaseInsensitiveContains(query) == true
                || thread.messages.contains { $0.text.localizedCaseInsensitiveContains(query) }
        }.sorted { ($0.messages.last?.date ?? .distantPast) > ($1.messages.last?.date ?? .distantPast) }
    }

    func children(of id: String) -> [Conversation] {
        let children = Dictionary(grouping: threads, by: \.parent)
        var descendants = children[id] ?? []
        var index = 0
        while index < descendants.count {
            let parent = descendants[index].id
            descendants.append(contentsOf: children[parent] ?? [])
            index += 1
        }
        return descendants
    }

    private mutating func index(_ id: String) -> Int {
        if let index = threads.firstIndex(where: { $0.id == id }) { return index }
        threads.append(Conversation(id: id))
        return threads.count - 1
    }

    private mutating func update(_ list: [SessionEntry], sent: Int, now: Date) {
        if let latest, latest >= sent, latest <= milliseconds(now) + 7_200_000 { return }
        latest = sent
        for i in threads.indices {
            threads[i].listedTitle = nil
            threads[i].listedAt = nil
        }
        for entry in list {
            let i = index(entry.thread_id)
            threads[i].listedTitle = entry.from
            threads[i].listedAt = sent
        }
        threads.removeAll { $0.messages.isEmpty && $0.listedAt == nil && $0.parent == nil }
    }

    @discardableResult
    mutating func accept(_ payload: Payload, mid: String, now: Date) throws -> String? {
        if let list = payload.sessions {
            guard let sent = payload.sent_at else { throw InboxError.malformed }
            update(list, sent: sent, now: now)
            return nil
        }
        guard let text = payload.text else { throw InboxError.malformed }
        guard seen.insert(mid).inserted else { return nil }
        let id = payload.thread_id ?? "message:" + mid
        if payload.thread_id != nil, text.utf8.starts(with: SessionParts.prefix.utf8) {
            guard let (first, event) = try? parts.receive(text, thread: id, mid: mid) else { return nil }
            if let parent = event.parent, children(of: id).contains(where: { $0.id == parent }) { return nil }
            let i = index(id)
            return threads[i].receive(event, mid: first, from: payload.from, now: now)
        }
        let i = index(id)
        threads[i].receivedTitle = payload.from ?? "Untitled task"
        threads[i].messages.append(Message(id: mid, author: .editor, text: text, date: now))
        return threads[i].parent == nil ? id : nil
    }

    func outgoing(thread: String, text: String, reply: String? = nil, request: String? = nil, choice: Int? = nil, now: Date) throws -> Payload {
        guard !threads.contains(where: { $0.messages.contains(where: { $0.delivery == "Pending" }) }) else { throw InboxError.pending }
        guard let conversation = threads.first(where: { $0.id == thread }) else { throw InboxError.unavailable }
        if let request {
            guard let prompt = conversation.messages.first(where: { $0.request == request }) else { throw InboxError.invalidAnswer }
            let answer = try SessionAnswer.encode(prompt: prompt, choice: choice, text: text)
            return Payload(text: answer, thread_id: thread, reply_to: request)
        }
        guard choice == nil else { throw InboxError.invalidAnswer }
        guard !text.utf8.starts(with: SessionAnswer.prefix.utf8), !text.utf8.starts(with: SessionParts.prefix.utf8) else {
            throw InboxError.reserved
        }
        try SessionAnswer.validate(text)
        guard conversation.canCompose(now) else { throw InboxError.unavailable }
        if let reply, !conversation.messages.contains(where: { $0.id == reply && $0.incoming }) { throw InboxError.unavailable }
        let target = conversation.shared || conversation.listedAt != nil ? thread : nil
        return Payload(text: text, thread_id: target, reply_to: reply ?? conversation.latestIncoming?.id)
    }

    mutating func pending(_ payload: Payload, thread: String, mid: String, now: Date) {
        guard let text = payload.text, let i = threads.firstIndex(where: { $0.id == thread }) else { return }
        var message = Message(id: mid, author: .me, text: text, date: now, unread: false, delivery: "Pending")
        if let reply = payload.reply_to {
            if text.utf8.starts(with: SessionAnswer.prefix.utf8), let prompt = threads[i].messages.first(where: { $0.request == reply }) {
                message = Message(id: mid, author: .me, text: SessionAnswer.label(text, prompt: prompt), date: now,
                                  quote: prompt.text, unread: false, delivery: "Pending")
                threads[i].dismiss(reply)
            } else {
                message.quote = threads[i].messages.first(where: { $0.id == reply && $0.incoming })?.text
            }
        }
        threads[i].messages.append(message)
    }

    mutating func submitted(mid: String) {
        for i in threads.indices {
            if let j = threads[i].messages.firstIndex(where: { $0.id == mid && $0.delivery == "Pending" }) {
                threads[i].messages[j].delivery = "Submitted"
                return
            }
        }
    }

    mutating func markRead(thread: String, mid: String) {
        guard let i = threads.firstIndex(where: { $0.id == thread }), let j = threads[i].messages.firstIndex(where: { $0.id == mid }) else { return }
        threads[i].messages[j].unread = false
    }

    static func sample() -> Inbox {
        var inbox = Inbox()
        let id = String(repeating: "1", count: 32)
        let sample = Message(id: "example", author: .assistant, text: "Search includes **session titles** and `message text`.", date: .now)
        inbox.threads = [Conversation(id: id, messages: [sample], receivedTitle: "Review inbox search", shared: true)]
        return inbox
    }
}
