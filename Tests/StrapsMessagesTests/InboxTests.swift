import Foundation
import Testing
@testable import StrapsMessages

private let now = Date(timeIntervalSince1970: 100_000)
private let root = String(repeating: "a", count: 32)
private let child = String(repeating: "b", count: 32)
private let request = String(repeating: "c", count: 32)

private func event(_ data: String, thread: String = root, id: String = root, part: Int = 1, total: Int = 1) throws -> Payload {
    let bytes = try JSONSerialization.data(withJSONObject: ["id": id, "part": part, "total": total, "data": data])
    return Payload(text: "STRAPS/1 " + String(decoding: bytes, as: UTF8.self), from: "Task", thread_id: thread)
}

@Test func inboxGrouping() throws {
    var inbox = Inbox()
    try inbox.accept(Payload(text: "legacy"), mid: root, now: now)
    try inbox.accept(Payload(text: "second", from: "Task"), mid: "2", now: now)
    try inbox.accept(Payload(text: "third", from: "Task", thread_id: root), mid: "3", now: now)
    try inbox.accept(Payload(text: "fourth", from: "Renamed", thread_id: root), mid: "4", now: now.addingTimeInterval(1))
    #expect(inbox.threads.count == 3)
    #expect(inbox.threads.first?.title == "Untitled task")
    #expect(inbox.results("").first?.title == "Renamed")
    #expect(inbox.results("THIRD").first?.id == root)
    let reply = try inbox.outgoing(thread: root, text: " **yes** ", reply: "3", now: now)
    #expect(reply.thread_id == nil)
    #expect(reply.reply_to == "3")
    #expect(reply.text == " **yes** ")
    inbox.markRead(thread: root, mid: "4")
    inbox.markRead(thread: root, mid: "4")
    #expect(inbox.threads.last?.unread == 1)
    #expect(inbox.threads.last?.messages.first?.unread == true)
    for text in [" ", "\0", "STRAPS/1 {}", "STRAPS-ANSWER/1 {", String(repeating: "é", count: 4097)] {
        let invalid = try? inbox.outgoing(thread: root, text: text, now: now)
        #expect(invalid == nil)
    }
}

@Test func inboxListFreshness() throws {
    var inbox = Inbox()
    let list = [SessionEntry(thread_id: root, from: "Listed"), SessionEntry(thread_id: child, from: "Empty")]
    try inbox.accept(Payload(sent_at: 100_000_000, sessions: list), mid: "list", now: now)
    try inbox.accept(Payload(text: "Hello", from: "Original", thread_id: root), mid: "a", now: now)
    inbox = try JSONDecoder().decode(Inbox.self, from: JSONEncoder().encode(inbox))
    try inbox.accept(Payload(sent_at: 100_000_000, sessions: []), mid: "equal", now: now)
    try inbox.accept(Payload(sent_at: 99_999_999, sessions: []), mid: "older", now: now)
    #expect(inbox.threads.first?.title == "Listed")
    #expect(inbox.threads.first?.freshness(now.addingTimeInterval(-86_400)) == "Live")
    #expect(inbox.threads.first?.freshness(now.addingTimeInterval(-86_401)) != "Live")
    let live = try inbox.outgoing(thread: child, text: "start", now: now)
    #expect(live.thread_id == child)
    #expect(live.reply_to == nil)
    let stale = try? inbox.outgoing(thread: root, text: "reply", now: now.addingTimeInterval(7200))
    #expect(stale == nil)
    try inbox.accept(Payload(sent_at: 107_200_001, sessions: list), mid: "future", now: now)
    try inbox.accept(Payload(sent_at: 100_000_001, sessions: []), mid: "corrected", now: now)
    #expect(inbox.threads.count == 1)
    #expect(inbox.threads.first?.title == "Original")
}

@Test func inboxMultipartPermission() throws {
    var inbox = Inbox()
    let start = try event(#"{"kind":"permission","request":"\#(request)","text":"secret"#, total: 2)
    let end = try event(#" token","choices":["Allow once","Deny"]}"#, part: 2, total: 2)
    try inbox.accept(end, mid: "b", now: now)
    #expect(inbox.threads.isEmpty)
    inbox = try JSONDecoder().decode(Inbox.self, from: JSONEncoder().encode(inbox))
    let alert = try inbox.accept(start, mid: "a", now: now)
    #expect(alert == root)
    let duplicate = try inbox.accept(start, mid: "a", now: now)
    #expect(duplicate == nil)
    let prompt = inbox.threads.first?.messages.first
    #expect(prompt?.text == "secret token")
    #expect(prompt?.usesMarkdown == false)
    #expect(prompt?.choices == ["Allow once", "Deny"])
    let chat = try inbox.outgoing(thread: root, text: "hello", now: now)
    #expect(chat.reply_to == "b")
    #expect(chat.thread_id == root)
    let invalid = try? inbox.outgoing(thread: root, text: "Allow", request: request, now: now)
    #expect(invalid == nil)
    let choice = try inbox.outgoing(thread: root, text: "", request: request, choice: 2, now: now)
    #expect(choice.reply_to == request)
    #expect(choice.thread_id == root)
    #expect(choice.text == #"STRAPS-ANSWER/1 {"index":2}"#)
    inbox.pending(choice, thread: root, mid: "answer", now: now)
    #expect(inbox.threads.first?.openRequests == 0)
    #expect(inbox.threads.first?.messages.last?.text == "Answer: Deny")
    let blocked = try? inbox.outgoing(thread: root, text: "chat", now: now)
    #expect(blocked == nil)
    inbox.submitted(mid: "answer")
    #expect(inbox.threads.first?.messages.last?.delivery == "Submitted")
    let late = try? inbox.outgoing(thread: root, text: "", request: request, choice: 1, now: now)
    #expect(late == nil)
}

@Test func inboxFamilies() throws {
    var inbox = Inbox()
    let metadata = try event(#"{"kind":"subagent","parent":"\#(root)","text":"Main","status":"working"}"#, thread: child)
    try inbox.accept(metadata, mid: "child", now: now)
    #expect(inbox.results("").first?.status == "working")
    try inbox.accept(Payload(text: "parent", from: "Main", thread_id: root), mid: "main", now: now)
    let routine = try event(#"{"kind":"agent","text":"**report**"}"#, thread: child, id: child)
    let silent = try inbox.accept(routine, mid: "routine", now: now)
    #expect(silent == nil)
    #expect(inbox.results("").map(\.id) == [root])
    #expect(inbox.results("REPORT").first?.parent == root)
    #expect(inbox.children(of: root).first?.unread == 1)
    #expect(inbox.children(of: root).first?.latestIncoming?.usesMarkdown == true)
    let question = try event(#"{"kind":"question","text":"Where?","free":true,"request":"\#(request)"}"#, thread: child, id: request)
    let alert = try inbox.accept(question, mid: "ask", now: now)
    #expect(alert == child)
    inbox.markRead(thread: child, mid: "ask")
    #expect(inbox.children(of: root).first?.openRequests == 1)
    let answer = try inbox.outgoing(thread: child, text: "here", request: request, now: now)
    #expect(answer.text == #"STRAPS-ANSWER/1 {"text":"here"}"#)
    let closed = try event(#"{"kind":"closed","text":"","request":"\#(request)"}"#, thread: child, id: String(repeating: "d", count: 32))
    try inbox.accept(closed, mid: "closed", now: now)
    #expect(inbox.children(of: root).first?.openRequests == 0)
    let chat = try? inbox.outgoing(thread: child, text: "chat", now: now)
    #expect(chat == nil)
}

@Test func inboxInvalidEvents() throws {
    for data in [#"{"kind":"permission","text":"secret","request":"\#(request)"}"#,
                 #"{"kind":"subagent","parent":"\#(root)","text":"Main","status":"idle"}"#,
                 #"{"kind":"agent","text":"hello","text":"again"}"#,
                 #"{"kind":"question","text":" ","free":true,"request":"\#(request)"}"#,
                 #"{"kind":"assistant","text":"Hello","request":null}"#] {
        var inbox = Inbox()
        try inbox.accept(event(data), mid: "invalid", now: now)
        #expect(inbox.threads.isEmpty)
    }
}
