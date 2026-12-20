import Foundation

/// Canned content matching the Tern mockup.
nonisolated enum MockData {
    static let hosts: [Host] = [
        Host(name: "web-01", badge: "R9", tint: .green, address: "agupta@10.20.4.11", os: "Rocky 9",
             status: .live(tabs: 2), group: "web"),
        Host(name: "k8s-cp-01", badge: "U24", tint: .amber, address: "via bastion", os: "Ubuntu 24.04",
             status: .lastSeen("3h ago"), group: "k8s"),
        Host(name: "homelab-nas", badge: "D12", tint: .blue, address: "root@nas.lan", os: "Debian 12",
             status: .lastSeen("Yesterday"), group: "homelab"),
    ]

    static let groups: [HostGroup] = [
        HostGroup(name: "web", hostCount: 4, downCount: 0),
        HostGroup(name: "k8s", hostCount: 5, downCount: 1),
        HostGroup(name: "homelab", hostCount: 6, downCount: 0),
    ]

    static let identities: [Identity] = [
        Identity(name: "iPhone Secure Enclave", detail: "ecdsa-sha2-nistp256 · SHA256:q3Xf…", kind: .secureEnclave),
        Identity(name: "Vault SSH cert", detail: "expires in 7h 12m · auto-renew", kind: .certificate),
        Identity(name: "homelab ed25519", detail: "imported · Face ID to use", kind: .imported),
    ]

    static let providers = ["Anthropic API", "Amazon Bedrock", "Google Vertex AI", "Custom endpoint"]
    static let offlineFallbacks = ["On-device", "Off"]

    static let operatingSystems: [(name: String, badge: String, tint: BadgeTint)] = [
        ("Ubuntu 24.04", "U24", .amber),
        ("Debian 12", "D12", .blue),
        ("Rocky 9", "R9", .green),
        ("Other", "SH", .blue),
    ]

    // MARK: Terminal

    static func initialEntries(for host: Host) -> [TerminalEntry] {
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

    static func suggestions(for host: Host) -> [String] {
        host.name == "web-01"
            ? ["What's filling /var?", "Tail nginx errors"]
            : ["What's running here?", "Check disk space"]
    }

    static func nginxFix(origin: ProposedChange.Origin) -> ProposedChange {
        ProposedChange(
            title: "Run 2 commands on web-01?",
            risk: .medium,
            summary: "Fixes the typo, checks the whole config, and only restarts if the check passes.",
            diff: FileDiff(file: "conf.d/api.conf", summary: "1 line changed", lines: [
                DiffLine(number: 13, kind: .context, text: "location /api/ {"),
                DiffLine(number: 14, kind: .removed, text: "  proxy_passs http://api_up;"),
                DiffLine(number: 14, kind: .added, text: "  proxy_pass http://api_up;"),
                DiffLine(number: 15, kind: .context, text: "}"),
            ]),
            commands: [
                "sudo sed -i '14s/proxy_passs/proxy_pass/' /etc/nginx/conf.d/api.conf",
                "sudo nginx -t && sudo systemctl restart nginx",
            ],
            stats: [
                ImpactStat(label: "Writes", value: "1 file"),
                ImpactStat(label: "Privilege", value: "sudo"),
                ImpactStat(label: "Undo", value: "Backup kept", tone: .good),
            ],
            resultOutput: [
                .output("nginx: the configuration file /etc/nginx/nginx.conf syntax is ok"),
                .output("nginx: configuration file /etc/nginx/nginx.conf test is successful"),
                .output("✓ nginx.service restarted · active (running)", .success),
            ],
            origin: origin
        )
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
    static func shellOutput(for command: String, host: Host) -> [TerminalEntry] {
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

    // MARK: Agent

    static var freeSpaceTask: AgentTask {
        AgentTask(
            title: "Free up space on /var across the web group",
            hosts: [
                HostProgress(name: "web-01", state: .done),
                HostProgress(name: "web-02", state: .waiting),
                HostProgress(name: "web-03", state: .pending),
                HostProgress(name: "web-04", state: .pending),
            ],
            steps: [
                AgentStep(
                    title: "Found the biggest directories",
                    command: "du -xh /var --max-depth=2 | sort -h",
                    detail: "Read-only · auto-approved",
                    state: .done
                ),
                AgentStep(
                    title: "Vacuumed journald to 500 MB on web-01",
                    command: "journalctl --vacuum-size=500M",
                    detail: "Freed 6.2 GB · you approved at 13:49",
                    detailIsSuccess: true,
                    state: .done,
                    hosts: ["web-01"]
                ),
                AgentStep(
                    title: "Delete rotated nginx logs older than 14 days on web-02",
                    detail: "Dry run matched 212 files, 4.8 GB. Can't be undone.",
                    state: .needsApproval,
                    hosts: ["web-02"],
                    change: ProposedChange(
                        title: "Delete 212 files on web-02?",
                        risk: .high,
                        summary: "Deletes rotated nginx logs older than 14 days. A dry run matched 212 files, 4.8 GB.",
                        commands: ["find /var/log/nginx -name '*.gz' -mtime +14 -delete"],
                        stats: [
                            ImpactStat(label: "Deletes", value: "212 files"),
                            ImpactStat(label: "Privilege", value: "sudo"),
                            ImpactStat(label: "Undo", value: "None", tone: .bad),
                        ],
                        origin: .agent
                    ),
                    doneDetail: "Freed 4.8 GB"
                ),
                AgentStep(
                    title: "Repeat on web-03 and web-04",
                    detail: "Same plan, asks again per host",
                    state: .pending,
                    hosts: ["web-03", "web-04"],
                    doneDetail: "Freed 9.6 GB on 2 hosts"
                ),
                AgentStep(
                    title: "Summarize & suggest logrotate change",
                    state: .pending,
                    doneDetail: "Summary ready · suggest rotate weekly, keep 4"
                ),
            ],
            elapsed: 161
        )
    }

    /// A made-up plan for a free-form task typed on the Hosts screen.
    static func plannedTask(for prompt: String, hosts: [Host]) -> AgentTask {
        let names = hosts.prefix(2).map(\.name)
        let title = prompt.prefix(1).uppercased() + prompt.dropFirst()
        return AgentTask(
            title: title,
            hosts: names.map { HostProgress(name: $0, state: .pending) },
            steps: [
                AgentStep(
                    title: "Plan which hosts and commands to use",
                    detail: "Mock agent · nothing is sent to a host",
                    state: .running,
                    doneDetail: "Picked \(names.joined(separator: ", "))"
                ),
                AgentStep(
                    title: "Inspect current state",
                    command: "systemctl --failed; df -h",
                    state: .pending,
                    hosts: names,
                    doneDetail: "Read-only · auto-approved"
                ),
                AgentStep(
                    title: "Apply the change",
                    detail: "Needs your approval",
                    state: .pending,
                    hosts: names,
                    change: ProposedChange(
                        title: "Run 1 command on \(names.count) hosts?",
                        risk: .low,
                        summary: "A placeholder command; the mock agent doesn't generate real plans yet.",
                        commands: ["echo 'mock step for: \(prompt)'"],
                        stats: [
                            ImpactStat(label: "Writes", value: "Nothing"),
                            ImpactStat(label: "Privilege", value: "user"),
                            ImpactStat(label: "Undo", value: "Not needed", tone: .good),
                        ],
                        origin: .agent
                    ),
                    doneDetail: "Ran on \(names.count) hosts"
                ),
                AgentStep(title: "Summarize what changed", state: .pending, doneDetail: "Summary ready"),
            ]
        )
    }
}
