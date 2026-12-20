import Foundation

nonisolated struct SSHConfigEntry: Identifiable, Hashable {
    var id: String { alias }
    var alias: String
    var hostname: String?
    var user: String?
    var port: Int?
    var identityFile: String?
    var proxyJump: String?
}

nonisolated struct SSHConfigParseResult {
    var entries: [SSHConfigEntry]
    var warnings: [String]
}

/// Reads Host blocks from an OpenSSH client config.
///
/// Follows ssh's rule that the first value found for a keyword wins, walking every block
/// whose patterns match the alias (so "Host *" defaults at the end fill gaps).
/// Match blocks and Include are skipped and reported as warnings.
nonisolated enum SSHConfigParser {
    private struct Block {
        var patterns: [String]
        var options: [(key: String, value: String)] = []
    }

    static func parse(_ text: String) -> SSHConfigParseResult {
        // Options before the first Host line apply to every host.
        var blocks = [Block(patterns: ["*"])]
        var warnings: [String] = []
        var inMatch = false

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let (key, value) = splitKeyword(line) else { continue }
            switch key {
            case "host":
                blocks.append(Block(patterns: value.split(whereSeparator: \.isWhitespace).map { unquote(String($0)) }))
                inMatch = false
            case "match":
                inMatch = true
                warnings.append("Skipped a Match block (Match \(value)). Only Host blocks are imported.")
            case "include":
                warnings.append("Didn't follow Include \(value). Import that file separately.")
            default:
                if !inMatch { blocks[blocks.count - 1].options.append((key, unquote(value))) }
            }
        }

        var seen = Set<String>()
        var aliases: [String] = []
        for block in blocks.dropFirst() {
            for pattern in block.patterns where !pattern.contains("*") && !pattern.contains("?") && !pattern.hasPrefix("!") {
                if seen.insert(pattern.lowercased()).inserted { aliases.append(pattern) }
            }
        }

        let entries = aliases.map { alias -> SSHConfigEntry in
            var values: [String: String] = [:]
            for block in blocks where matches(alias, patterns: block.patterns) {
                for option in block.options where values[option.key] == nil {
                    values[option.key] = option.value
                }
            }
            if values["proxycommand"] != nil, values["proxyjump"] == nil {
                warnings.append("\(alias) uses ProxyCommand, which Tern doesn't support. Set a jump host after importing.")
            }
            let proxyJump = values["proxyjump"].flatMap { $0.lowercased() == "none" ? nil : $0 }
            return SSHConfigEntry(
                alias: alias,
                hostname: values["hostname"].map { $0.replacingOccurrences(of: "%h", with: alias) },
                user: values["user"],
                port: values["port"].flatMap(Int.init),
                identityFile: values["identityfile"],
                proxyJump: proxyJump
            )
        }
        return SSHConfigParseResult(entries: entries, warnings: warnings)
    }

    /// "Key value", "Key=value" or "Key = value"; keywords are case-insensitive.
    private static func splitKeyword(_ line: String) -> (String, String)? {
        guard let separator = line.firstIndex(where: { $0.isWhitespace || $0 == "=" }) else { return nil }
        let key = line[..<separator].lowercased()
        var rest = line[separator...].drop { $0.isWhitespace }
        if rest.first == "=" { rest = rest.dropFirst().drop { $0.isWhitespace } }
        let value = rest.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : (key, value)
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return value }
        return String(value.dropFirst().dropLast())
    }

    static func matches(_ host: String, patterns: [String]) -> Bool {
        var matched = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if glob(host, pattern.dropFirst()) { return false }
            } else if glob(host, pattern) {
                matched = true
            }
        }
        return matched
    }

    /// Case-insensitive glob with * and ?.
    static func glob<S: StringProtocol, P: StringProtocol>(_ string: S, _ pattern: P) -> Bool {
        let s = Array(string.lowercased())
        let p = Array(pattern.lowercased())
        var si = 0, pi = 0
        var starIndex: Int?
        var matchIndex = 0
        while si < s.count {
            if pi < p.count, p[pi] == "?" || p[pi] == s[si] {
                si += 1
                pi += 1
            } else if pi < p.count, p[pi] == "*" {
                starIndex = pi
                matchIndex = si
                pi += 1
            } else if let star = starIndex {
                pi = star + 1
                matchIndex += 1
                si = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}
