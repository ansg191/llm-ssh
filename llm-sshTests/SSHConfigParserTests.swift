import Testing
@testable import llm_ssh

@Suite("ssh_config import")
struct SSHConfigParserTests {
    @Test func hostBlocksAndDefaults() {
        let config = """
        # comment
        Host web
          HostName 10.0.0.5
          User deploy
          Port 2222

        Host db db-replica
          HostName %h.internal
          ProxyJump bastion

        Host *.prod !skip.prod
          User root

        Host *
          User fallback
          IdentityFile ~/.ssh/id_p384
        """
        let result = SSHConfigParser.parse(config)
        #expect(result.entries.map(\.alias) == ["web", "db", "db-replica"])
        #expect(result.warnings.isEmpty)

        let web = result.entries[0]
        #expect(web.hostname == "10.0.0.5")
        #expect(web.user == "deploy")   // the first value wins over Host *
        #expect(web.port == 2222)
        #expect(web.identityFile == "~/.ssh/id_p384")
        #expect(web.proxyJump == nil)

        let db = result.entries[1]
        #expect(db.hostname == "db.internal")
        #expect(db.user == "fallback")
        #expect(db.proxyJump == "bastion")
        #expect(result.entries[2].hostname == "db-replica.internal")
    }

    @Test func optionsBeforeTheFirstHostApplyToAll() {
        let result = SSHConfigParser.parse("User everyone\nHost a\n  HostName a.lan")
        #expect(result.entries.first?.user == "everyone")
    }

    @Test func keywordFormsAndQuotes() {
        let result = SSHConfigParser.parse("""
        host "quoted"
          HOSTNAME="my.host"
          port = 2200
          User=ops
        """)
        let entry = result.entries.first
        #expect(entry?.alias == "quoted")
        #expect(entry?.hostname == "my.host")
        #expect(entry?.port == 2200)
        #expect(entry?.user == "ops")
    }

    @Test func matchAndIncludeAreReported() {
        let result = SSHConfigParser.parse("""
        Host a
          User ann
        Match host a
          User nope
        Include other.conf
        """)
        #expect(result.entries.first?.user == "ann")
        #expect(result.warnings.count == 2)
    }

    @Test func proxyCommandWarnsAndProxyJumpNoneClears() {
        let result = SSHConfigParser.parse("""
        Host a
          ProxyCommand nc -X 5 %h %p
        Host b
          ProxyJump none
        """)
        #expect(result.warnings.count == 1)
        #expect(result.warnings.first?.contains("a uses ProxyCommand") == true)
        #expect(result.entries.last?.proxyJump == nil)
    }

    @Test func aliasesAreDedupedIgnoringCase() {
        #expect(SSHConfigParser.parse("Host Web\nHost web").entries.map(\.alias) == ["Web"])
    }

    @Test(arguments: [
        ("web01", "web??", true),
        ("WEB01", "web*", true),
        ("web", "web*", true),
        ("db", "web*", false),
        ("web1", "web??", false),
        ("a.b.prod", "*.prod", true),
        ("anything", "*", true),
    ])
    func glob(host: String, pattern: String, expected: Bool) {
        #expect(SSHConfigParser.glob(host, pattern) == expected)
    }

    @Test func negatedPatterns() {
        #expect(SSHConfigParser.matches("a.prod", patterns: ["*.prod", "!skip.prod"]))
        #expect(!SSHConfigParser.matches("skip.prod", patterns: ["*.prod", "!skip.prod"]))
        #expect(!SSHConfigParser.matches("x", patterns: ["!y"]))
    }
}
