import Foundation

/// Canned content matching the Tern mockup.
nonisolated enum MockData {
    // MARK: Terminal

    static func initialEntries(for host: SessionHost) -> [TerminalEntry] {
        guard host.name == "web-01" else {
            return [
                .output("Last login: Sat Dec 19 21:04:12 2026 from 10.20.0.5", .muted),
                .output("Welcome to \(host.os) (mock session)", .secondary),
            ]
        }
        return [
            .command("sudo systemctl restart nginx"),
            .output("Job for nginx.service failed because the control process exited with error code.", .error),
            .output(#"See "systemctl status nginx.service" and "journalctl -xeu nginx.service" for details."#),
            .ai(AICard(
                title: "Explained",
                markdown: "I read the journal: `/etc/nginx/conf.d/api.conf:14` has an unknown directive `proxy_passs`, a typo. The old config is still serving traffic.",
                actions: [
                    AIAction(title: "Fix typo & retry", isPrimary: true, kind: .reviewFix),
                    AIAction(title: "Show the line", isPrimary: false, kind: .showLine),
                ]
            )),
            .command("df -h /var"),
            .output("Filesystem      Size  Used Avail Use%"),
            .output([
                OutputSegment(text: "/dev/sda3        40G   37G  3.1G "),
                OutputSegment(text: "93%", style: .error),
            ]),
        ]
    }

    static func suggestions(for host: SessionHost) -> [String] {
        host.name == "web-01"
            ? ["What's filling /var?", "Tail nginx errors"]
            : ["What's running here?", "Check disk space"]
    }

    static let configLines: [TerminalEntry] = [
        .command("sed -n '13,15p' /etc/nginx/conf.d/api.conf"),
        .output("    location /api/ {"),
        .output([
            OutputSegment(text: "        proxy_passs", style: .error),
            OutputSegment(text: " http://api_up;"),
        ]),
        .output("    }"),
    ]

    /// A canned AI answer. Keyword matching stands in for a model call.
    static func reply(to prompt: String, provider: String) -> [TerminalEntry] {
        let p = prompt.lowercased()
        if p.contains("/var") || p.contains("space") || p.contains("disk") || p.contains("filling") {
            return [
                .command("sudo du -xh /var --max-depth=2 | sort -h | tail -4"),
                .output("1.1G\t/var/cache/dnf"),
                .output("4.8G\t/var/log/nginx"),
                .output("6.4G\t/var/log/journal"),
                .output("13G\t/var"),
                .ai(AICard(
                    title: "Answered",
                    markdown: "Most of it is logs: `/var/log/journal` (6.4 GB) and rotated nginx logs in `/var/log/nginx` (4.8 GB). I ran `du` on my own because it's read-only."
                )),
            ]
        }
        if p.contains("nginx") || p.contains("error") || p.contains("log") {
            return [
                .command("sudo tail -n 3 /var/log/nginx/error.log"),
                .output(#"[emerg] unknown directive "proxy_passs" in /etc/nginx/conf.d/api.conf:14"#, .error),
                .output("[warn] upstream timed out (110) while reading response header", .secondary),
                .output("[warn] upstream timed out (110) while reading response header", .secondary),
                .ai(AICard(
                    title: "Explained",
                    markdown: "The failed restart is the `proxy_passs` typo. Since then nginx has only logged upstream timeouts from the old config."
                )),
            ]
        }
        return [
            .ai(AICard(
                title: "Mock reply",
                markdown: "This is a UI mockup, so no model was called. In the real app Tern would send your question and recent terminal output to **\(provider)** and answer here."
            )),
        ]
    }

    /// Fake shell output for a handful of commands.
    static func shellOutput(for command: String, host: SessionHost) -> [TerminalEntry] {
        let name = command.split(separator: " ").first.map(String.init) ?? ""
        switch name {
        case "whoami": return [.output(host.user)]
        case "hostname": return [.output(host.name)]
        case "pwd": return [.output(host.user == "root" ? "/root" : "/home/\(host.user)")]
        case "ls": return [.output("deploy  notes.txt  scripts")]
        case "uptime":
            return [.output(" 14:02:11 up 41 days,  3:12,  2 users,  load average: 0.42, 0.38, 0.35")]
        case "date": return [.output(Date.now.formatted(date: .complete, time: .standard))]
        default: return [.output("(mock) no real shell is connected yet", .muted)]
        }
    }

}
