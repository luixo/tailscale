// SPDX-License-Identifier: BSD-3-Clause

import Foundation

struct Device: Decodable {
    let HostName: String?
    let DNSName: String?
    let TailscaleIPs: [String]?
    let Online: Bool?

    var address: String? {
        TailscaleIPs?.first(where: { $0.contains(".") }) ?? TailscaleIPs?.first
    }

    // Quad100 needs the peer's fully qualified name, even when the system
    // resolver can expand a short name using the current tailnet search suffix.
    var dnsTarget: String? {
        guard let address, address.contains(".") else { return nil }
        var fqdn = DNSName?.lowercased() ?? ""
        if fqdn.hasSuffix(".") { fqdn.removeLast() }
        return fqdn.hasSuffix(".ts.net") ? fqdn : address
    }

    var name: String {
        if let label = DNSName?.split(separator: ".").first { return String(label) }
        if let host = HostName, !host.isEmpty { return host }
        return address ?? "Unnamed device"
    }
}

struct Status: Decodable {
    let BackendState: String
    let HaveNodeKey: Bool?
    let AuthURL: String?
    let Health: [String]?
    let `Self`: Device?
    let Peer: [String: Device]?

    var connected: Bool { BackendState == "Running" }
    var needsLogin: Bool {
        BackendState == "NeedsLogin" || (BackendState == "Stopped" && HaveNodeKey != true)
    }

    var title: String {
        if needsLogin { return "Signed out" }
        switch BackendState {
        case "Running": return "Connected"
        case "Stopped": return "Disconnected"
        case "NeedsMachineAuth": return "Awaiting approval"
        case "Starting": return "Connecting…"
        default: return "Starting service…"
        }
    }

    var loginURL: URL? {
        guard let value = AuthURL, let url = URL(string: value),
              url.scheme == "https", url.host == "login.tailscale.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        return url
    }

    func devices(matching query: String) -> [(key: String, value: Device)] {
        (Peer ?? [:]).filter { _, device in
            query.isEmpty || device.name.localizedCaseInsensitiveContains(query)
                || device.TailscaleIPs?.contains(where: { $0.contains(query) }) == true
        }.sorted { lhs, rhs in
            let online = lhs.value.Online == true
            if online != (rhs.value.Online == true) { return online }
            let order = lhs.value.name.localizedStandardCompare(rhs.value.name)
            return order == .orderedSame ? lhs.key < rhs.key : order == .orderedAscending
        }
    }

    func dnsTarget(matching input: String) -> String? {
        guard connected else { return nil }
        let text = HomeDNS.normalizedName(input)
        guard !text.isEmpty else { return nil }
        let matches = (Peer ?? [:]).values.compactMap { device -> String? in
            guard let target = device.dnsTarget else { return nil }
            return target == text || device.name.lowercased() == text ? target : nil
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

struct Profile: Decodable, Identifiable {
    let id: String
    let account: String
    let tailnet: String
    let selected: Bool
}

// Use the service's fixed socket wrapper even if the official app is installed.
struct Service {
    let executable: URL

    init(executable: URL = URL(fileURLWithPath: "/Library/TailscaleRoute/ts")) {
        self.executable = executable
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    fileprivate func run(_ args: [String], timeout: Int = 15,
                         includeErrors: Bool = false) async throws -> (success: Bool, data: Data) {
        try await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            // Sign-in links and CLI warnings must stay out of logs and JSON.
            if includeErrors { process.standardError = output }
            else { process.standardError = FileHandle.nullDevice }
            try process.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) { [weak process] in
                if let process, process.isRunning { process.terminate() }
            }
            // Drain large status responses before waiting for the process to exit.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus == 0, data)
        }.value
    }

    func status() async throws -> Status {
        let result = try await run(["status", "--json"])
        guard result.success else { throw Failure("Check that the service is running and installed with --menu.") }
        return try JSONDecoder().decode(Status.self, from: result.data)
    }

    func profiles() async throws -> [Profile] {
        let result = try await run(["switch", "--list", "--json"])
        guard result.success else { throw Failure("Unable to list accounts.") }
        return try JSONDecoder().decode([Profile].self, from: result.data)
    }

    func connect(signIn: Bool) async throws -> URL? {
        // Only bare "up" preserves all preferences on an existing profile.
        let args = signIn
            ? ["up", "--accept-dns=false", "--accept-routes=false", "--shields-up", "--timeout=3s"]
            : ["up"]
        let result = try await run(args)
        if result.success { return nil }
        // up times out while waiting for the browser. The daemon retains the URL.
        let state = try await status()
        if state.connected || state.BackendState == "NeedsMachineAuth" { return nil }
        if let url = state.loginURL { return url }
        throw Failure("Couldn’t connect. Check the service and your account permissions.")
    }

    func disconnect() async throws {
        guard try await run(["down"]).success else { throw Failure("Couldn’t disconnect.") }
    }

    func switchTo(_ profile: Profile) async throws {
        guard try await run(["switch", "--", profile.id]).success else {
            throw Failure("Couldn’t switch accounts.")
        }
    }

    func logout() async throws {
        guard try await run(["logout"]).success else { throw Failure("Couldn’t sign out.") }
    }

    func ping(_ address: String) async throws -> String {
        let reply = try await run(["ping", "--c=3", "--timeout=3s", "--", address])
        // A relayed pong is useful even if the CLI exits nonzero waiting for direct UDP.
        let lines = String(decoding: reply.data, as: UTF8.self).split(separator: "\n")
        guard let pong = lines.last(where: { $0.hasPrefix("pong from ") }),
              let via = pong.range(of: " via ", options: .backwards) else {
            throw Failure("No reply from \(address).")
        }
        return String(pong[via.upperBound...])
    }
}

struct HomeDNS {
    static let label = "io.github.luixo.route-menu.home-dns"
    let router: String
    let lan: String
    let away: String
    let names: [String]
    private var current: String?

    var usesDomains: Bool { names.first?.hasPrefix("*.") == true }
    var rule: String { names.joined(separator: " ") }

    var summary: String {
        guard let current, !current.isEmpty, current != "0.0.0.0" else {
            return "DNS target unavailable"
        }
        // The helper accepts only RFC 1918 addresses at home and CGNAT away.
        if current == lan || (lan.hasSuffix(".home.arpa") && !current.hasPrefix("100.")) {
            return "Home · \(current)"
        }
        if current == away || (away.hasSuffix(".ts.net") && current.hasPrefix("100.")) {
            return "Away · \(current)"
        }
        return "Check DNS settings"
    }

    static func homeName(for target: String) -> String {
        guard target.hasSuffix(".ts.net"), let label = target.split(separator: ".").first else { return "" }
        return "\(label).home.arpa"
    }

    static func normalizedName(_ input: String) -> String {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        return name
    }

    func suggestedHome(for target: String) -> String {
        lan == Self.homeName(for: away) ? Self.homeName(for: target) : lan
    }

    static func domainRule(_ input: String) -> String? {
        var domains = [String]()
        let label = #"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"#
        for part in input.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            var zone = normalizedName(String(part))
            if zone.hasPrefix("*.") { zone.removeFirst(2) }
            guard zone.utf8.count <= 253,
                  zone.range(of: "^(?![0-9.]+$)(?:\(label)\\.)+\(label)$", options: .regularExpression) != nil
            else { return nil }
            let pattern = "*." + zone
            if !domains.contains(pattern) { domains.append(pattern) }
        }
        let rule = domains.joined(separator: " ")
        return !rule.isEmpty && rule.utf8.count <= 2048 ? rule : nil
    }

    init?(plist: Data, hosts: String) {
        guard let job = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              job["Label"] as? String == Self.label, let args = job["ProgramArguments"] as? [String],
              args.count == 7, args[2] == "watch" else { return nil }
        router = args[3]
        lan = args[4]
        away = args[5]
        let hostnames = args[6].split(separator: " ").map(String.init)
        guard !hostnames.isEmpty else { return nil }
        names = hostnames
        guard !usesDomains else { return }
        let lines = Set(hosts.components(separatedBy: "\n"))
        let suffix = " \(hostnames[0]) # \(Self.label)"
        if let first = lines.first(where: { $0.hasSuffix(suffix) }) {
            let ip = String(first.dropLast(suffix.count))
            if hostnames.allSatisfy({ lines.contains("\(ip) \($0) # \(Self.label)") }) {
                current = ip
            }
        }
    }

    static func installed() async -> HomeDNS? {
        let url = URL(fileURLWithPath: "/Library/LaunchDaemons/\(label).plist")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let hosts = (try? String(contentsOfFile: "/etc/hosts", encoding: .utf8)) ?? ""
        guard var dns = HomeDNS(plist: data, hosts: hosts) else { return nil }
        if dns.usesDomains {
            // All domains use the same listener and current destination.
            let shell = Service(executable: URL(fileURLWithPath: "/bin/bash"))
            if let result = try? await shell.run([script(), "answer", dns.names[0]]), result.success {
                dns.current = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return dns
    }

    private static func script() throws -> String {
        guard let path = Bundle.main.path(forResource: "home-dns", ofType: "sh") else {
            throw Service.Failure("Missing Home/Away DNS script. Reinstall Route Menu.")
        }
        return path
    }

    static func routers() async throws -> [String] {
        let shell = Service(executable: URL(fileURLWithPath: "/bin/bash"))
        let result = try await shell.run([script(), "routers"])
        guard result.success else { throw Service.Failure("Couldn’t read the current network.") }
        return String(decoding: result.data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    static func normalizedMAC(_ value: String) -> String? {
        let mac = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "-", with: ":")
        guard mac != "00:00:00:00:00:00",
              mac.range(of: #"^([0-9a-f]{2}:){5}[0-9a-f]{2}$"#, options: .regularExpression) != nil
        else { return nil }
        return mac
    }

    static func currentMAC(for router: String, among routers: [String]) throws -> String {
        let prefix = String(router.prefix { $0 != "@" }) + "@"
        let matches = routers.filter { $0.hasPrefix(prefix) }
        guard !matches.isEmpty else { throw Service.Failure("No active router with that IP address.") }
        guard matches.count == 1 || matches.contains(router) else {
            throw Service.Failure("Multiple routers have this IP. Enter the MAC manually.")
        }
        let match = matches.contains(router) ? router : matches[0]
        guard let mac = normalizedMAC(String(match.dropFirst(prefix.count))) else {
            throw Service.Failure("Couldn’t read the router MAC.")
        }
        return mac
    }

    static func configure(_ arguments: [String]) async throws {
        // Pass data as argv through both interpreters, including paths with spaces or quotes.
        let source = """
        on run argv
            set cmd to "/bin/bash"
            repeat with arg in argv
                set cmd to cmd & " " & quoted form of (contents of arg)
            end repeat
            do shell script cmd with administrator privileges
        end run
        """
        let prompt = Service(executable: URL(fileURLWithPath: "/usr/bin/osascript"))
        let result = try await prompt.run(["-e", source, script()] + arguments, timeout: 120, includeErrors: true)
        guard result.success else {
            let problem = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Service.Failure(problem.isEmpty ? "Administrator approval timed out." : problem)
        }
    }
}
