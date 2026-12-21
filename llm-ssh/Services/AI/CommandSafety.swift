import Foundation

/// Decides which commands the assistant may run without asking.
///
/// Deliberately strict: a command counts as read-only only when every program in it is on
/// an allowlist with arguments that can't write, delete, follow forever or run other programs.
/// No redirects, substitutions, chaining, variables or environment prefixes. Anything this
/// doesn't recognize needs the user's approval.
nonisolated enum CommandSafety {
    static func isReadOnly(_ command: String) -> Bool {
        guard command.count <= 400, let segments = pipeline(command), !segments.isEmpty else { return false }
        return segments.allSatisfy(segmentIsReadOnly)
    }

    /// Commands that get a Face ID check when "Face ID for sudo & deletes" is on.
    static func needsBiometrics(_ command: String) -> Bool {
        let words = command
            .components(separatedBy: CharacterSet(charactersIn: " \t;|&()\u{60}\"'"))
            .map { ($0 as NSString).lastPathComponent }
        let elevate: Set<String> = ["sudo", "su", "doas", "pkexec", "run0"]
        let destroy: Set<String> = ["rm", "rmdir", "shred", "unlink", "dd", "wipefs", "truncate", "-delete"]
        return words.contains { elevate.contains($0) || destroy.contains($0) || $0.hasPrefix("mkfs") }
    }

    // MARK: Parsing

    /// Splits on unquoted pipes into word lists. Nil when the command uses any shell feature
    /// beyond plain words, quotes and pipes.
    static func pipeline(_ command: String) -> [[String]]? {
        var segments: [[String]] = []
        var words: [String] = []
        var word = ""
        var inWord = false
        var quote: Character?
        let forbidden: Set<Character> = [";", "&", ">", "<", "\u{60}", "$", "(", ")", "{", "}", "\\", "!", "\n", "\r", "*", "?", "[", "~", "#"]

        func endWord() {
            if inWord { words.append(word) }
            word = ""
            inWord = false
        }

        for char in command {
            if let open = quote {
                if char == open {
                    quote = nil
                } else if open == "\"" && (char == "$" || char == "\u{60}" || char == "\\") {
                    return nil
                } else if char == "\n" || char == "\r" {
                    return nil
                } else {
                    word.append(char)
                }
                continue
            }
            switch char {
            case "'", "\"":
                quote = char
                inWord = true
            case " ", "\t":
                endWord()
            case "|":
                endWord()
                guard !words.isEmpty else { return nil }   // also rejects "||" and a leading pipe
                segments.append(words)
                words = []
            default:
                if forbidden.contains(char) { return nil }
                word.append(char)
                inWord = true
            }
        }
        guard quote == nil else { return nil }
        endWord()
        guard !words.isEmpty else { return nil }
        segments.append(words)
        return segments
    }

    // MARK: Rules

    /// Programs that only read, whatever their arguments (minus the listed flags).
    private static let plain: [String: Set<String>] = [
        "cat": [], "head": [], "wc": [], "cut": [], "tr": [], "nl": [], "column": [],
        "grep": [], "egrep": [], "fgrep": [], "zgrep": [], "zcat": [],
        "tail": ["-f", "-F", "--follow", "--retry"],
        "sort": ["-o", "--output", "-T", "--temporary-directory", "--compress-program"],
        "ls": [], "stat": [], "file": [], "du": [], "df": [], "free": [], "uptime": [], "uname": [],
        "whoami": [], "id": [], "groups": [], "w": [], "who": [], "last": [], "lastlog": [],
        "ps": [], "pgrep": [], "pstree": [], "ss": [], "netstat": [], "lsblk": [], "lscpu": [],
        "lsmem": [], "lspci": [], "lsusb": [], "lsof": [], "nproc": [], "vmstat": [], "iostat": [],
        "mpstat": [], "which": [], "whereis": [], "printenv": [], "getent": [], "pwd": [], "echo": [],
        "md5sum": [], "sha1sum": [], "sha256sum": [], "sha512sum": [], "basename": [], "dirname": [],
        "realpath": [], "readlink": [], "dig": [], "nslookup": [], "host": [], "env": [],
        "dmesg": ["-c", "-C", "--clear", "--read-clear", "-D", "--console-off", "-E", "--console-on", "-n", "--console-level"],
    ]

    private static func segmentIsReadOnly(_ words: [String]) -> Bool {
        guard let program = words.first, !program.contains("/"), !program.contains("=") else { return false }
        let args = Array(words.dropFirst())
        let options = args.filter { $0.hasPrefix("-") }
        let operands = args.filter { !$0.hasPrefix("-") }

        if program == "env" { return args.isEmpty }   // "env cmd" would run cmd
        if let banned = plain[program] {
            return !options.contains { option in banned.contains { option == $0 || option.hasPrefix($0 + "=") } }
        }
        switch program {
        case "uniq":
            return operands.count <= 1   // a second operand is an output file
        case "hostname":
            return operands.isEmpty      // "hostname NAME" renames the machine
        case "date":
            return !options.contains { $0 == "-s" || $0.hasPrefix("--set") } && operands.allSatisfy { $0.hasPrefix("+") }
        case "ping", "ping6":
            return options.contains { $0 == "-c" || $0.hasPrefix("-c") }
        case "top":
            return options.contains("-b") && options.contains { $0 == "-n" || $0.hasPrefix("-n") }
        case "find":
            let writes: Set<String> = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"]
            return !args.contains(where: writes.contains)
        case "journalctl":
            let banned = ["-f", "--follow", "--vacuum", "--rotate", "--flush", "--sync", "--relinquish-var",
                          "--smart-relinquish-var", "--setup-keys", "--update-catalog", "--cursor-file"]
            return !options.contains { option in banned.contains { option == $0 || option.hasPrefix($0) } }
        case "systemctl":
            let reads: Set<String> = ["status", "is-active", "is-enabled", "is-failed", "list-units", "list-unit-files",
                                      "list-timers", "list-sockets", "list-dependencies", "show", "cat"]
            return operands.first.map(reads.contains) ?? true
        case "docker", "podman":
            guard let sub = operands.first else { return false }
            if ["ps", "images", "inspect", "version", "info", "top", "port", "history"].contains(sub) { return true }
            if sub == "logs" { return !options.contains { $0 == "-f" || $0 == "--follow" } }
            if sub == "stats" { return options.contains("--no-stream") }
            return false
        case "kubectl":
            guard let sub = operands.first,
                  ["get", "describe", "logs", "top", "version", "cluster-info", "api-resources", "explain"].contains(sub)
            else { return false }
            return !options.contains { ["-f", "--follow", "-w", "--watch", "--watch-only"].contains($0) || $0.hasPrefix("--watch") }
        case "git":
            guard let sub = args.first else { return false }   // no global options like -C or -c
            switch sub {
            case "status", "log", "diff", "show", "rev-parse", "blame", "ls-files", "shortlog", "describe":
                return !options.contains { $0.hasPrefix("--output") || $0 == "--ext-diff" }
            case "branch":
                let writes = ["-d", "-D", "-m", "-M", "-c", "-C", "-f", "--delete", "--move", "--copy", "--force",
                              "--set-upstream-to", "-u", "--unset-upstream", "--edit-description"]
                return !options.contains(where: writes.contains) && operands.count <= 1
            case "remote":
                return args.dropFirst().allSatisfy { $0 == "-v" || $0 == "--verbose" }
            default:
                return false
            }
        case "ip":
            let writes: Set<String> = ["add", "del", "delete", "set", "flush", "change", "replace", "append",
                                       "prepend", "exec", "save", "restore", "-batch", "-b", "-force"]
            return !args.contains(where: writes.contains)
        case "crontab":
            return args == ["-l"]
        default:
            return false
        }
    }
}

/// Masks credentials in text before it goes to a language model.
nonisolated enum SecretRedactor {
    private static let rules: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----[\s\S]*?(-----END [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----|\z)"#, "[private key removed]"),
            (#"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#, "[redacted]"),
            (#"\bsk-(ant-)?[A-Za-z0-9_\-]{20,}"#, "[redacted]"),
            (#"\b(gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})"#, "[redacted]"),
            (#"\bxox[abprs]-[A-Za-z0-9\-]{10,}"#, "[redacted]"),
            (#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, "[redacted]"),
            (#"(?i)\bBearer\s+[A-Za-z0-9._~+/\-]{12,}=*"#, "Bearer [redacted]"),
            (#"(?i)\b([a-z][a-z0-9+.\-]*://[^\s:/@]+:)[^\s@/]+@"#, "$1[redacted]@"),
            (#"(?i)\b((?:[a-z0-9_]*_)?(?:password|passwd|passphrase|secret|token|api[_\-]?key|access[_\-]?key|private[_\-]?key|client[_\-]?secret|auth[_\-]?token))(\s*[:=]\s*)("[^"]*"|'[^']*'|\S+)"#, "$1$2[redacted]"),
        ]
        return specs.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    static func redact(_ text: String) -> String {
        var result = text
        for (regex, template) in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }
}
