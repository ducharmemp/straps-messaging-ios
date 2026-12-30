import Foundation

enum InboxError: LocalizedError {
    case malformed, unavailable, invalidText, reserved, invalidAnswer, pending

    var errorDescription: String? {
        switch self {
        case .malformed: "Invalid session message."
        case .unavailable: "Refresh the session list or select an incoming message."
        case .invalidText: "Enter nonblank text without NUL. The encoded message must fit in 8192 UTF-8 bytes."
        case .reserved: "Straps reserves this prefix for session messages and answers."
        case .invalidAnswer: "Check the open request and choose an available answer."
        case .pending: "Retry the saved submission before sending another message."
        }
    }
}

private func object(_ data: Data) throws -> [String: Any] {
    try StrictJSON.validate(data)
    guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          !fields.values.contains(where: { $0 is NSNull }) else { throw InboxError.malformed }
    return fields
}

private func identifier(_ value: String) -> Bool {
    value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

struct SessionEvent: Decodable {
    enum Kind: String, Decodable { case user, assistant, agent, permission, question, closed, subagent }
    let kind: Kind
    let text: String
    let parent: String?
    let status: String?
    let request: String?
    let choices: [String]?
    let free: Bool?

    static func decode(_ data: Data, thread: String) throws -> Self {
        let keys = Set(try object(data).keys)
        let event = try JSONDecoder().decode(Self.self, from: data)
        if event.kind == .subagent {
            guard keys == ["kind", "text", "parent", "status"], let parent = event.parent, identifier(parent), parent != thread,
                  let status = event.status, ["working", "idle", "unknown"].contains(status), (1...8192).contains(event.text.utf8.count),
                  !event.text.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { throw InboxError.malformed }
            return event
        }
        guard keys.isSubset(of: ["kind", "text", "choices", "free", "request"]) else { throw InboxError.malformed }
        switch event.kind {
        case .permission, .question, .closed:
            guard let request = event.request, identifier(request) else { throw InboxError.malformed }
            if event.kind != .closed {
                guard !event.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      event.choices?.isEmpty == false || event.free == true else { throw InboxError.malformed }
            }
        default:
            guard event.request == nil else { throw InboxError.malformed }
        }
        return event
    }
}

struct SessionParts: Codable, Sendable {
    static let prefix = "STRAPS/1 "
    private struct Part: Decodable {
        let id: String
        let part: Int
        let total: Int
        let data: String
    }
    private struct Assembly: Codable, Sendable {
        let mid: String
        let total: Int
        var fragments: [Int: String] = [:]
    }
    private var partial: [String: Assembly] = [:]
    private var finished: Set<String> = []

    mutating func receive(_ text: String, thread: String, mid: String) throws -> (String, SessionEvent)? {
        let data = Data(text.utf8.dropFirst(Self.prefix.utf8.count))
        guard Set(try object(data).keys) == ["id", "part", "total", "data"] else { throw InboxError.malformed }
        let part = try JSONDecoder().decode(Part.self, from: data)
        guard identifier(part.id), part.part > 0, part.part <= part.total, part.total <= Int32.max else { throw InboxError.malformed }
        let key = thread + ":" + part.id
        guard !finished.contains(key) else { return nil }
        var assembly = partial.removeValue(forKey: key) ?? Assembly(mid: mid, total: part.total)
        if part.total != assembly.total || assembly.fragments[part.part].map({ !$0.utf8.elementsEqual(part.data.utf8) }) == true {
            finished.insert(key)
            return nil
        }
        assembly.fragments[part.part] = part.data
        guard assembly.fragments.count == assembly.total else {
            partial[key] = assembly
            return nil
        }
        finished.insert(key)
        let body = (1...assembly.total).compactMap { assembly.fragments[$0] }.joined()
        return (assembly.mid, try SessionEvent.decode(Data(body.utf8), thread: thread))
    }
}

struct SessionAnswer: Codable {
    static let prefix = "STRAPS-ANSWER/1 "
    let index: Int?
    let text: String?

    static func encode(prompt: Message, choice: Int?, text: String) throws -> String {
        if let choice {
            guard text.isEmpty, choice > 0, choice <= prompt.choices.count else { throw InboxError.invalidAnswer }
        } else {
            guard prompt.free else { throw InboxError.invalidAnswer }
            try validate(text)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(Self(index: choice, text: choice == nil ? text : nil))
        let answer = prefix + String(decoding: data, as: UTF8.self)
        try validate(answer)
        return answer
    }

    static func validate(_ text: String) throws {
        guard text.utf8.count <= 8192, !text.utf8.contains(0), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw InboxError.invalidText
        }
    }

    static func label(_ text: String, prompt: Message) -> String {
        let data = Data(text.utf8.dropFirst(prefix.utf8.count))
        guard let answer = try? JSONDecoder().decode(Self.self, from: data) else { return text }
        if let index = answer.index, index > 0, index <= prompt.choices.count { return "Answer: " + prompt.choices[index - 1] }
        return "Answer: " + (answer.text ?? "")
    }
}
