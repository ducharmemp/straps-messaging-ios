import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct InvalidDocument: Error {}

struct StrictJSON {
    private let bytes: [UInt8]
    private var offset = 0

    static func validate(_ data: Data) throws {
        guard String(validating: data, as: UTF8.self) != nil else { throw InvalidDocument() }
        var parser = StrictJSON(bytes: Array(data))
        try parser.value(depth: 0)
        parser.space()
        guard parser.offset == data.count else { throw InvalidDocument() }
    }

    static func object(_ data: Data, keys: Set<String>) throws -> [String: Any] {
        try validate(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], Set(object.keys) == keys else {
            throw InvalidDocument()
        }
        return object
    }

    private var next: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    private mutating func space() {
        while let byte = next, byte == 32 || byte == 9 || byte == 10 || byte == 13 { offset += 1 }
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard next == byte else { return false }
        offset += 1
        return true
    }

    private mutating func string() throws -> String {
        let start = offset
        guard take(34) else { throw InvalidDocument() }
        while let byte = next {
            offset += 1
            if byte == 34 { return try JSONDecoder().decode(String.self, from: Data(bytes[start..<offset])) }
            guard byte >= 32 else { throw InvalidDocument() }
            if byte == 92 { offset += 1 }
        }
        throw InvalidDocument()
    }

    private mutating func value(depth: Int) throws {
        space()
        guard depth < 32, let byte = next else { throw InvalidDocument() }
        switch byte {
        case 123:
            offset += 1
            space()
            if take(125) { return }
            var keys = Set<String>()
            repeat {
                space()
                let key = try string()
                space()
                guard keys.insert(key).inserted, take(58) else { throw InvalidDocument() }
                try value(depth: depth + 1)
                space()
            } while take(44)
            guard take(125) else { throw InvalidDocument() }
        case 91:
            offset += 1
            space()
            if take(93) { return }
            repeat {
                try value(depth: depth + 1)
                space()
            } while take(44)
            guard take(93) else { throw InvalidDocument() }
        case 34:
            _ = try string()
        case 48:
            offset += 1
        case 49...57:
            while let digit = next, (48...57).contains(digit) { offset += 1 }
        case 116, 102:
            let literal = byte == 116 ? "true" : "false"
            guard bytes[offset...].starts(with: literal.utf8) else { throw InvalidDocument() }
            offset += literal.utf8.count
        default:
            throw InvalidDocument()
        }
    }
}

struct Route: Codable, Sendable, Equatable {
    let route: String
    let token: String
    let key: Data

    fileprivate static func parse(_ value: Any?) throws -> Route {
        guard let object = value as? [String: String], Set(object.keys) == ["route", "token", "key"],
              let route = object["route"], PairDocument.hex(route, count: 32),
              let token = object["token"], PairDocument.hex(token, count: 64),
              let hex = object["key"], PairDocument.hex(hex, count: 64) else { throw InvalidDocument() }
        var bytes = Data()
        var remaining = hex[...]
        while !remaining.isEmpty {
            guard let byte = UInt8(remaining.prefix(2), radix: 16) else { throw InvalidDocument() }
            bytes.append(byte)
            remaining = remaining.dropFirst(2)
        }
        return Route(route: route, token: token, key: bytes)
    }
}

struct PairDocument: Codable, Sendable, Equatable {
    let pair: String
    var label: String
    let origin: String
    let send: Route
    let receive: Route
    var routes: String? = nil

    static func parse(_ data: Data) throws -> PairDocument {
        let fields = try StrictJSON.object(data, keys: ["v", "role", "origin", "pair", "send", "receive"])
        struct Version: Decodable { let v: Int }
        guard try JSONDecoder().decode(Version.self, from: data).v == 1, fields["role"] as? String == "app",
              let origin = fields["origin"] as? String, validOrigin(origin),
              let pair = fields["pair"] as? String, hex(pair, count: 32) else { throw InvalidDocument() }
        let send = try Route.parse(fields["send"])
        let receive = try Route.parse(fields["receive"])
        guard send.route != receive.route, send.token != receive.token, send.key != receive.key else { throw InvalidDocument() }
        return PairDocument(pair: pair, label: pair, origin: origin, send: send, receive: receive)
    }

    static func hex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validOrigin(_ value: String) -> Bool {
        guard value.utf8.allSatisfy({ $0 < 128 }), let url = URLComponents(string: value), url.scheme == "https",
              let host = url.percentEncodedHost, !host.isEmpty, host == host.lowercased() else { return false }
        var origin = "https://" + host
        if let port = url.port {
            guard (0...65535).contains(port), port != 443 else { return false }
            origin += ":\(port)"
        }
        guard value == origin else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") {
            let address = String(host.dropFirst().dropLast())
            var ip = in6_addr()
            guard inet_pton(AF_INET6, address, &ip) == 1 else { return false }
            let bytes = withUnsafeBytes(of: ip) { Array($0) }
            let words = stride(from: 0, to: 16, by: 2).map { String(Int(bytes[$0]) * 256 + Int(bytes[$0 + 1]), radix: 16) }
            var longest = 0..<0
            for start in words.indices where words[start] == "0" {
                let end = words[start...].firstIndex(where: { $0 != "0" }) ?? words.count
                if end - start > longest.count { longest = start..<end }
            }
            if longest.count < 2 { return address == words.joined(separator: ":") }
            return address == words[..<longest.lowerBound].joined(separator: ":") + "::" + words[longest.upperBound...].joined(separator: ":")
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty && $0.first != "-" && $0.last != "-" }),
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              let last = labels.last else { return false }
        if last.allSatisfy(\.isNumber) || (last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit)) {
            return labels.count == 4 && labels.allSatisfy { part in
                guard let byte = UInt8(part) else { return false }
                return String(byte) == part
            }
        }
        return true
    }

    static func validLabel(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        var afterSpace = true
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0...31, 127...159, 0xad, 0x34f, 0x600...0x605, 0x61c, 0x6dd, 0x70f, 0x890...0x891, 0x8e2,
                 0x115f...0x1160, 0x17b4...0x17b5, 0x180b...0x180f, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f,
                 0x2800, 0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff0...0xfffb, 0x110bd, 0x110cd, 0x13430...0x1343f,
                 0x1bca0...0x1bca3, 0x1d173...0x1d17a, 0xe0000...0xe0fff:
                return false
            case 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000:
                if afterSpace { return false }
                afterSpace = true
            default:
                afterSpace = false
            }
        }
        return !afterSpace
    }
}
