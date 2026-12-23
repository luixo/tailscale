// SPDX-License-Identifier: BSD-3-Clause

import Foundation

@main
struct Tests {
    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appendingPathComponent("ts")
        let stub = #"""
        #!/bin/sh
        case "$*" in
          "status --json")
            echo 'version warning' >&2
            if [ -e "$0.login" ]; then
              echo '{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/example"}'
            else
              echo '{"BackendState":"Running","Self":{"HostName":"my-mac","TailscaleIPs":["100.64.0.1"]},
                     "Peer":{"a":{"HostName":"alpha","Online":false,"TailscaleIPs":["fd7a::1"]},
                             "b":{"DNSName":"beta.example.ts.net.","Online":true,"TailscaleIPs":["fd7a::2","100.64.0.2"]}}}'
            fi ;;
          "switch --list --json")
            echo '[{"id":"1234","account":"me","tailnet":"work","selected":true}]' ;;
          "ping --c=3 --timeout=3s -- 100.64.0.2")
            echo "pong from beta (100.64.0.2) via DERP(fra) in 10ms"
            exit 1 ;;
          "ping --c=3 --timeout=3s -- fd7a::1")
            echo "pong from alpha (fd7a::1) via DERP(fra) in 10ms"
            echo "pong from alpha (fd7a::1) via 192.0.2.1:1234 in 3ms" ;;
          "up --accept-dns=false --accept-routes=false --shields-up --timeout=3s")
            touch "$0.login"
            exit 1 ;;
          "up"|"down"|"switch -- 1234"|"logout") ;;
          *) exit 2 ;;
        esac
        """#
        try stub.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let service = Service(executable: cli)
        let state = try await service.status()
        precondition(state.connected && state.Self?.name == "my-mac")
        let all = state.devices(matching: "")
        precondition(all.map(\.key) == ["b", "a"])
        precondition(all.first?.value.address == "100.64.0.2")
        precondition(all.first?.value.dnsTarget == "beta.example.ts.net")
        precondition(state.dnsTarget(matching: " BeTa ") == "beta.example.ts.net")
        precondition(state.dnsTarget(matching: "beta.example.ts.net.") == "beta.example.ts.net")
        precondition(state.dnsTarget(matching: "bet") == nil)
        precondition(state.dnsTarget(matching: "unknown") == nil)
        precondition(state.dnsTarget(matching: "alpha") == nil)
        precondition(HomeDNS.homeName(for: "beta.example.ts.net") == "beta.home.arpa")
        precondition(HomeDNS.homeName(for: "100.64.0.2").isEmpty)
        precondition(all.last?.value.dnsTarget == nil)
        precondition(state.devices(matching: "ALPHA").first?.value.address == "fd7a::1")
        precondition(state.devices(matching: "0.2").count == 1)
        let profiles = try await service.profiles()
        precondition(profiles.first?.selected == true)
        try await service.switchTo(profiles[0])
        let relay = try await service.ping("100.64.0.2")
        let direct = try await service.ping("fd7a::1")
        precondition(relay == "DERP(fra) in 10ms" && direct == "192.0.2.1:1234 in 3ms")
        try await service.disconnect()
        let reconnect = try await service.connect(signIn: false)
        precondition(reconnect == nil)
        try await service.logout()
        let login = try await service.connect(signIn: true)
        precondition(login?.path == "/a/example")
        let invalid = Data(#"{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com.evil.example/a/x","Peer":null}"#.utf8)
        let signedOut = try JSONDecoder().decode(Status.self, from: invalid)
        precondition(signedOut.needsLogin && signedOut.loginURL == nil && signedOut.devices(matching: "").isEmpty)
        print("Route Menu service tests passed")

        let job: [String: Any] = ["Label": HomeDNS.label, "ProgramArguments": [
            "/bin/bash", "/helper", "watch", "10.1.2.1@02:12:34:56:78:ab", "10.1.2.3", "100.64.0.3", "one.test two.test"
        ]]
        let plist = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
        func summary(_ ip: String) -> String? {
            let hosts = ["one.test", "two.test"].map { "\(ip) \($0) # \(HomeDNS.label)" }.joined(separator: "\n")
            return HomeDNS(plist: plist, hosts: hosts)?.summary
        }
        precondition(summary("10.1.2.3") == "Home · 10.1.2.3")
        precondition(summary("100.64.0.3") == "Away · 100.64.0.3")
        precondition(HomeDNS(plist: plist, hosts: "")?.summary == "DNS target unavailable")
        let named: [String: Any] = ["Label": HomeDNS.label, "ProgramArguments": [
            "/bin/bash", "/helper", "watch", "10.1.2.1@02:12:34:56:78:ab",
            "beta.home.arpa", "beta.example.ts.net", "one.test"
        ]]
        let namedPlist = try PropertyListSerialization.data(fromPropertyList: named, format: .xml, options: 0)
        func namedSummary(_ ip: String) -> String? {
            HomeDNS(plist: namedPlist, hosts: "\(ip) one.test # \(HomeDNS.label)\n")?.summary
        }
        precondition(namedSummary("10.1.2.7") == "Home · 10.1.2.7")
        precondition(namedSummary("100.64.1.8") == "Away · 100.64.1.8")
        precondition(namedSummary("0.0.0.0") == "DNS target unavailable")
        let dns = HomeDNS(plist: namedPlist, hosts: "")
        precondition(dns?.suggestedHome(for: "gamma.example.ts.net") == "gamma.home.arpa")
        let custom = HomeDNS(plist: plist, hosts: "")
        precondition(custom?.suggestedHome(for: "gamma.example.ts.net") == "10.1.2.3")
        precondition(custom?.usesDomains == false && custom?.rule == "one.test two.test")
        precondition(HomeDNS.domainRule("Example.test") == "*.example.test")
        let domains = "*.example.test *.other.test *.nested.more.test"
        precondition(HomeDNS.domainRule(" *.EXAMPLE.test., other.test\n*.nested.more.test example.test ") == domains)
        for invalid in ["", ", ", "*", "*.test", "example.*.test", "foo..test", "one.test, https://example.test",
                        "bad-.test", "*.127.0.0.1", String(repeating: "a", count: 64) + ".test"] {
            precondition(HomeDNS.domainRule(invalid) == nil)
        }
        let wildcardJob: [String: Any] = ["Label": HomeDNS.label, "ProgramArguments": [
            "/bin/bash", "/helper", "watch", "10.1.2.1@02:12:34:56:78:ab",
            "beta.home.arpa", "beta.example.ts.net", domains
        ]]
        let wildcardPlist = try PropertyListSerialization.data(fromPropertyList: wildcardJob, format: .xml, options: 0)
        let wildcard = HomeDNS(plist: wildcardPlist, hosts: "")
        precondition(wildcard?.usesDomains == true && wildcard?.rule == domains)
        precondition(wildcard?.names == ["*.example.test", "*.other.test", "*.nested.more.test"])
        let router = "10.1.2.1@02:12:34:56:78:ab"
        let current = ["10.9.8.1@02:00:00:00:00:01", "10.1.2.1@02:12:34:56:78:cd"]
        precondition(HomeDNS.normalizedMAC(" 02-12-34-56-78-AB ") == "02:12:34:56:78:ab")
        precondition(HomeDNS.normalizedMAC("00:00:00:00:00:00") == nil)
        precondition(HomeDNS.normalizedMAC("02:12:34:56:78:zz") == nil)
        let replacement = try HomeDNS.currentMAC(for: router, among: current)
        precondition(replacement == "02:12:34:56:78:cd")
        precondition((try? HomeDNS.currentMAC(for: router, among: [current[0]])) == nil)
        precondition((try? HomeDNS.currentMAC(for: router, among: current + ["10.1.2.1@02:12:34:56:78:ef"])) == nil)
        let dnsTests = Process()
        dnsTests.executableURL = URL(fileURLWithPath: "/bin/bash")
        dnsTests.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("home-dns-test.sh").path]
        try dnsTests.run()
        dnsTests.waitUntilExit()
        precondition(dnsTests.terminationStatus == 0)
    }
}
