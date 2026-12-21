import Testing
@testable import llm_ssh

@Suite("Read-only command rules")
struct CommandSafetyTests {
    @Test(arguments: [
        "ls -la /var/log",
        "df -h",
        "cat /etc/os-release | grep ID",
        "tail -n 50 /var/log/syslog",
        "grep \"a|b\" app.log",
        "echo 'hello world'",
        "journalctl -u nginx --since today",
        "systemctl",
        "systemctl status nginx",
        "docker ps -a",
        "docker logs web",
        "docker stats --no-stream",
        "kubectl get pods -n prod",
        "git status",
        "git log --oneline -5",
        "git branch",
        "git remote -v",
        "ip addr show",
        "ping -c 3 example.com",
        "top -b -n 1",
        "date +%s",
        "uniq counts.txt",
        "hostname",
        "crontab -l",
        "find /var/log -name syslog",
        "env",
        "ps aux | sort -k3 | head",
    ])
    func readOnly(command: String) {
        #expect(CommandSafety.isReadOnly(command))
    }

    @Test(arguments: [
        "",
        "rm -rf /tmp/x",
        "ls; rm x",
        "ls && reboot",
        "cat a > b",
        "cat < a",
        "echo $(whoami)",
        "echo $HOME",
        "echo \"$HOME\"",
        "ls *",
        "cat ~/.ssh/config",
        "echo 'unterminated",
        "ls |",
        "| ls",
        "ls || true",
        "tail -f /var/log/syslog",
        "tail --follow=name app.log",
        "sort -o out.txt in.txt",
        "find . -delete",
        "find . -name x -fprint out",
        "systemctl restart nginx",
        "journalctl -f",
        "journalctl --vacuum-size=1G",
        "docker run alpine",
        "docker logs -f web",
        "docker stats",
        "docker",
        "kubectl delete pod web",
        "kubectl get pods -w",
        "git push",
        "git -C /srv status",
        "git branch -D main",
        "git remote add origin x",
        "ip link set eth0 down",
        "crontab -r",
        "hostname newname",
        "date -s 2020-01-01",
        "ping example.com",
        "top",
        "uniq a b",
        "env rm -rf /",
        "/bin/ls",
        "FOO=1 ls",
        "sudo ls",
        "dmesg -c",
        "unknown-tool --version",
    ])
    func needsApproval(command: String) {
        #expect(!CommandSafety.isReadOnly(command))
    }

    @Test func longCommandsNeedApproval() {
        #expect(!CommandSafety.isReadOnly("echo " + String(repeating: "a", count: 400)))
    }

    @Test func pipelineSplitsOnUnquotedPipes() {
        #expect(CommandSafety.pipeline("cat a | grep 'b | c'") == [["cat", "a"], ["grep", "b | c"]])
        #expect(CommandSafety.pipeline("echo \"\"") == [["echo", ""]])
        #expect(CommandSafety.pipeline("ls; pwd") == nil)
    }

    @Test(arguments: [
        ("sudo systemctl restart nginx", true),
        ("/usr/bin/sudo ls", true),
        ("rm -rf /tmp/x", true),
        ("find . -name '*.tmp' -delete", true),
        ("dd if=/dev/zero of=/dev/sdb", true),
        ("mkfs.ext4 /dev/sdb1", true),
        ("ls | xargs rm", true),
        ("ls -la", false),
        ("echo firm", false),
        ("systemctl status sshd", false),
    ])
    func biometrics(command: String, expected: Bool) {
        #expect(CommandSafety.needsBiometrics(command) == expected)
    }
}

@Suite("Secret redaction")
struct SecretRedactorTests {
    @Test(arguments: [
        ("key AKIAABCDEFGHIJKLMNOP here", "key [redacted] here"),
        ("Authorization: Bearer abcdef1234567890xyz", "Authorization: Bearer [redacted]"),
        ("postgres://admin:hunter2@db:5432/app", "postgres://admin:[redacted]@db:5432/app"),
        ("DB_PASSWORD=hunter2", "DB_PASSWORD=[redacted]"),
        ("api_key: \"two words\"", "api_key: [redacted]"),
        ("client-secret = abc", "client-secret = [redacted]"),
    ])
    func redacts(input: String, expected: String) {
        #expect(SecretRedactor.redact(input) == expected)
    }

    @Test func tokens() {
        let samples = [
            "sk-ant-" + String(repeating: "x", count: 40),
            "ghp_" + String(repeating: "A", count: 36),
            "xoxb-1234567890-abcdef",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.c2lnbmF0dXJlLXZhbHVl",
        ]
        for secret in samples {
            let redacted = SecretRedactor.redact("value \(secret) end")
            #expect(redacted == "value [redacted] end", "\(secret)")
        }
    }

    @Test func privateKeyBlocks() {
        let text = "before\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----\nafter"
        #expect(SecretRedactor.redact(text) == "before\n[private key removed]\nafter")
        // A key cut off mid-way (a truncated screen) is removed to the end.
        #expect(SecretRedactor.redact("x\n-----BEGIN RSA PRIVATE KEY-----\nMIIE") == "x\n[private key removed]")
    }

    @Test(arguments: [
        "total 12\ndrwxr-xr-x 2 root root 4096 Jan  1 00:00 .",
        "the password policy requires 12 characters",
        "Filesystem Size Used Avail Use% Mounted on",
    ])
    func leavesOrdinaryTextAlone(text: String) {
        #expect(SecretRedactor.redact(text) == text)
    }
}
