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

    private func run(_ args: [String]) async throws -> (success: Bool, data: Data) {
        try await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            // Sign-in links and CLI warnings must stay out of logs and JSON.
            process.standardError = FileHandle.nullDevice
            try process.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak process] in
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
