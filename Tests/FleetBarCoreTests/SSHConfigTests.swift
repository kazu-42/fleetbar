import FleetBarCore
import Testing

@Suite struct SSHConfigTests {
    @Test func concreteAliasesInFileOrder() {
        let config = """
        # A comment with Host in it
        Host *
          ServerAliveInterval 60

        Host alpha beta
          HostName alpha.example.com
          User me
        Host=gamma
        host   delta
        HOST "quoted"
        Host *.internal !excluded web-? ipad
        Match host alpha exec "true"
          User other
        Host alpha
          HostName again.example.com
        """
        #expect(SSHConfig.aliases(in: config) == ["alpha", "beta", "gamma", "delta", "quoted", "ipad"])
    }

    @Test func onlyTheHostKeywordNamesAliases() {
        let config = """
        HostName not-an-alias
        HostKeyAlgorithms ssh-ed25519
          Host indented
        """
        #expect(SSHConfig.aliases(in: config) == ["indented"])
    }

    @Test func emptyOrMissingConfigHasNoAliases() {
        #expect(SSHConfig.aliases(in: "").isEmpty)
        #expect(SSHConfig.aliases(at: .temporaryDirectory.appending(path: "no-such-ssh-config")).isEmpty)
    }
}
