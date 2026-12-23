// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import ServiceManagement
import SwiftUI

@main
struct RouteMenu: App {
    @StateObject private var model = MenuModel()

    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
        } label: {
            Image(systemName: model.status?.connected == true ? "network" : "circle.dashed")
                .accessibilityLabel("Route Menu: \(model.title)")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class MenuModel: ObservableObject {
    let service = Service()
    @Published var status: Status?
    @Published var profiles: [Profile] = []
    @Published var busy: String?
    @Published var message: String?
    @Published var unavailable: String?
    @Published var homeDNS: HomeDNS?
    private var refreshing = false

    var title: String { status?.title ?? (unavailable == nil ? "Checking…" : "Service unavailable") }

    init() {
        refresh()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh(accounts: Bool = false) {
        guard !refreshing, busy == nil else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            await readStatus(accounts: accounts || profiles.isEmpty)
        }
    }

    private func readStatus(accounts: Bool) async {
        homeDNS = await HomeDNS.installed()
        do {
            status = try await service.status()
            unavailable = nil
            if accounts { profiles = (try? await service.profiles()) ?? [] }
        } catch {
            status = nil
            profiles = []
            unavailable = "Check that TailscaleRoute is installed with --menu for this Mac account."
        }
    }

    func perform(_ label: String, action: @escaping () async throws -> Void) {
        guard busy == nil else { return }
        busy = label
        message = nil
        Task {
            do { try await action() }
            catch { message = error.localizedDescription }
            await readStatus(accounts: true)
            busy = nil
        }
    }

    func connect(signIn: Bool) {
        perform(signIn ? "Requesting sign-in…" : "Connecting…") {
            if let url = try await self.service.connect(signIn: signIn), !NSWorkspace.shared.open(url) {
                self.message = "Couldn’t open the sign-in page."
            }
        }
    }

    func copy(_ address: String) {
        NSPasteboard.general.clearContents()
        message = NSPasteboard.general.setString(address, forType: .string) ? "Copied \(address)" : "Copy failed."
    }
}

@MainActor
struct Panel: View {
    @ObservedObject var model: MenuModel
    @State private var query = ""
    @State private var confirmLogout = false
    @State private var showDNS = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showDNS {
                DNSSettings(model: model).id(model.homeDNS.map { [$0.router, $0.lan, $0.away, $0.rule] })
            } else {
                overview
                if let dns = model.homeDNS {
                    Button { showDNS = true } label: {
                        Label(dns.summary, systemImage: "house").font(.callout)
                    }.buttonStyle(.borderless).help("Home/Away DNS settings")
                }
            }
            if let busy = model.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(busy).lineLimit(1)
                }
            } else if let text = model.message {
                HStack {
                    Text(text).font(.callout).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button { model.message = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("Dismiss")
                }
            }
            if confirmLogout {
                Text("Sign out and expire this device’s key? You’ll need to sign in again.")
                HStack {
                    Button("Cancel") { confirmLogout = false }
                    Button("Sign out", role: .destructive) {
                        confirmLogout = false
                        model.perform("Signing out…") { try await model.service.logout() }
                    }
                }
            }
            Divider()
            if showDNS {
                Button("Done") { showDNS = false }.disabled(model.busy != nil)
            } else {
                footer
            }
        }
        .padding(16)
        .frame(width: 356)
        .onAppear {
            model.refresh(accounts: true)
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
        .onDisappear {
            query = ""
            confirmLogout = false
            model.message = nil
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "network")
                    .font(.title)
                    .foregroundStyle(model.status?.connected == true ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title).font(.headline)
                    Text(model.profiles.first(where: { $0.selected })?.account ?? "Route Menu")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                connectionControl.disabled(model.busy != nil)
            }

            if let reason = model.unavailable {
                Text(reason).foregroundStyle(.secondary)
                Link("Open setup guide", destination: URL(string: "https://github.com/luixo/tailscale/blob/macos/route-service/docs/macos-route-service.md#menu-bar-app")!)
            }
            if let status = model.status {
                if let device = status.Self, let ip = device.address {
                    HStack {
                        Label(device.name, systemImage: "laptopcomputer").lineLimit(1)
                        Spacer()
                        Button { model.copy(ip) } label: {
                            Label(ip, systemImage: "doc.on.doc").font(.system(.caption, design: .monospaced))
                        }.buttonStyle(.borderless).help("Copy this Mac’s Tailscale IP")
                    }
                }
                if let warning = status.Health?.first {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3).help(warning)
                }
                if status.connected { peers(status) }
            }
        }
    }

    @ViewBuilder private var connectionControl: some View {
        if let status = model.status {
            if status.needsLogin {
                Button("Sign in") { model.connect(signIn: true) }.buttonStyle(.borderedProminent)
            } else if status.connected || status.BackendState == "Starting" {
                Button("Disconnect") {
                    model.perform("Disconnecting…") { try await model.service.disconnect() }
                }
            } else if status.BackendState == "Stopped" {
                Button("Connect") { model.connect(signIn: false) }.buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder private func peers(_ status: Status) -> some View {
        let rows = status.devices(matching: query)
        Divider()
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find a device or IP", text: $query).textFieldStyle(.plain)
            Text("\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
        }
        if rows.isEmpty {
            Text(query.isEmpty ? "No other devices" : "No matching devices")
                .foregroundStyle(.secondary).padding(.vertical, 8)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows, id: \.key) { row in
                        deviceRow(row.value).frame(height: 46)
                    }
                }
            }.frame(height: CGFloat(min(6, rows.count) * 46))
        }
    }

    private func deviceRow(_ device: Device) -> some View {
        let online = device.Online == true
        return HStack(spacing: 10) {
            Image(systemName: online ? "circle.fill" : "circle")
                .font(.system(size: 8)).foregroundStyle(online ? Color.green : Color.secondary)
                .accessibilityLabel(online ? "Online" : "Offline").help(online ? "Online" : "Offline")
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).fontWeight(.medium).lineLimit(1)
                Text(device.address ?? "No address").font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let ip = device.address {
                Button { model.copy(ip) } label: { Label("Copy IP", systemImage: "doc.on.doc") }
                    .help("Copy IP")
                Button {
                    model.perform("Pinging \(device.name)…") {
                        let result = try await model.service.ping(ip)
                        model.message = "\(device.name) via \(result)"
                    }
                } label: { Label("Ping", systemImage: "waveform.path.ecg") }
                    .disabled(model.busy != nil).help("Ping \(device.name)")
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
    }

    private var footer: some View {
        HStack {
            Menu {
                ForEach(model.profiles) { profile in
                    Button("\(profile.selected ? "✓ " : "")\(profile.account) · \(profile.tailnet)") {
                        model.perform("Switching accounts…") { try await model.service.switchTo(profile) }
                    }.disabled(profile.selected || model.busy != nil || confirmLogout)
                }
                if model.status?.HaveNodeKey == true {
                    Button("Sign out…") { confirmLogout = true }.disabled(model.busy != nil)
                }
                Divider()
                Button("Home/Away DNS…") { showDNS = true }
                    .disabled(model.busy != nil || confirmLogout)
                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { enabled in Task { @MainActor in await setLaunchAtLogin(enabled) } }
                ))
                Link("Manage devices", destination: URL(string: "https://login.tailscale.com/admin/machines")!)
            } label: {
                Label("Settings", systemImage: "gearshape")
            }.menuStyle(.borderlessButton).fixedSize()
            Spacer()
            Button { model.refresh(accounts: true) } label: {
                Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
            }.keyboardShortcut("r").disabled(model.busy != nil).help("Refresh")
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
                .help("Quit Route Menu and leave the service running")
        }.buttonStyle(.borderless)
    }

    private func setLaunchAtLogin(_ enabled: Bool) async {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try await SMAppService.mainApp.unregister() }
        } catch {
            model.message = "Couldn’t change startup settings. Check Login Items in System Settings."
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

@MainActor
private struct DNSSettings: View {
    @ObservedObject var model: MenuModel
    @State private var routers: [String] = []
    @State private var router = ""
    @State private var draftMAC: String?
    @State private var draftHome: String?
    @State private var draftAway: String?
    @State private var draftDomains: String?

    private var domains: String { draftDomains ?? model.homeDNS?.names.joined(separator: "\n") ?? "" }
    private var rule: String? {
        if let dns = model.homeDNS, !dns.usesDomains { return dns.rule }
        return HomeDNS.domainRule(domains)
    }

    private var identity: String { model.homeDNS?.router ?? router }
    private var routerIP: String { String(identity.prefix { $0 != "@" }) }
    private var savedMAC: String { String(identity.split(separator: "@").last ?? "") }
    private var mac: String? { HomeDNS.normalizedMAC(draftMAC ?? savedMAC) }

    private var away: String? {
        // Keep the saved full name until the user edits it, even across account changes.
        guard let draftAway else { return model.homeDNS?.away }
        return model.status?.dnsTarget(matching: draftAway)
    }

    private var awayText: String {
        if let draftAway { return draftAway }
        guard let target = model.homeDNS?.away else { return "" }
        return target.hasSuffix(".ts.net") ? String(target.prefix { $0 != "." }) : target
    }

    private var homeText: String {
        if let draftHome { return draftHome }
        guard let away else { return model.homeDNS?.lan ?? "" }
        return model.homeDNS?.suggestedHome(for: away) ?? HomeDNS.homeName(for: away)
    }

    private var home: String { HomeDNS.normalizedName(homeText) }

    private var canSave: Bool {
        guard model.busy == nil, let mac, let away, let rule, !home.isEmpty else { return false }
        if let dns = model.homeDNS {
            return mac != savedMAC || home != dns.lan || away != dns.away || rule != dns.rule
        }
        return !router.isEmpty
    }

    @ViewBuilder private var domainEditor: some View {
        Text("Domains")
        TextField("*.example.test, *.other.test", text: Binding(
            get: { domains }, set: { draftDomains = $0 }
        ), axis: .vertical)
            .lineLimit(2...4)
            .accessibilityLabel("Domains")
            .disabled(model.busy != nil)
        if !domains.isEmpty && rule == nil {
            Text("Enter valid domains such as example.test or *.example.test, separated by commas or new lines.")
                .font(.caption).foregroundStyle(.red)
        } else {
            Text("Separate domains with commas or new lines. Each domain and all its subdomains, including public names, point to this server. The *. prefix is optional.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var targetEditor: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                Text("Away")
                HStack {
                    TextField("Tailscale device name", text: Binding(
                        get: { awayText },
                        set: { draftAway = $0 }
                    )).accessibilityLabel("Away Tailscale device").help(away ?? "Type a device name or choose a peer")
                    Menu {
                        ForEach(model.status?.devices(matching: "") ?? [], id: \.key) { row in
                            if let target = row.value.dnsTarget {
                                Button("\(row.value.name) · \(row.value.address ?? target)") {
                                    draftAway = target
                                }
                            }
                        }
                    } label: {
                        Label("Choose a Tailscale device", systemImage: "chevron.down.circle")
                            .labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .disabled(model.status?.connected != true)
                }
            }
            GridRow {
                Text("Home")
                TextField("server.home.arpa or LAN IPv4", text: Binding(
                    get: { homeText }, set: { draftHome = $0 }
                )).accessibilityLabel("Home hostname or private IPv4 address")
            }
            if draftAway != nil && away == nil {
                Text("Connect to Tailscale and choose a matching device.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.disabled(model.busy != nil)
    }

    @ViewBuilder private var macEditor: some View {
        HStack {
            TextField("Router MAC", text: Binding(
                get: { draftMAC ?? savedMAC },
                set: { draftMAC = $0 }
            ))
            .font(.system(.body, design: .monospaced))
            .accessibilityLabel("Home router MAC address")
            Button("Read current MAC") {
                let selected = identity
                model.perform("Reading router MAC…") {
                    let current = try await HomeDNS.routers()
                    guard selected == identity else { return }
                    let value = try HomeDNS.currentMAC(for: selected, among: current)
                    if model.homeDNS == nil {
                        routers = current
                        router = "\(routerIP)@\(value)"
                    }
                    draftMAC = value
                }
            }
        }.disabled(model.busy != nil)
        if mac == nil {
            Text("Enter six hexadecimal pairs, for example 02:12:34:56:78:ab.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        Text("Home/Away DNS").font(.headline)
            .onChange(of: identity) { _ in draftMAC = nil }
        if let dns = model.homeDNS {
            Label(dns.summary, systemImage: "network")
            if dns.usesDomains {
                domainEditor
            } else {
                Text(dns.names.joined(separator: "\n")).textSelection(.enabled)
                Text("These exact names are still active. Remove this rule to set up wildcard domains.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            targetEditor
            Text("Home router: \(routerIP)")
            macEditor
            Text("Use Read current MAC only on your home network.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Save changes…") {
                guard let mac, let away, let rule else { return }
                let args = ["update", dns.router, mac, dns.lan, dns.away, home, away, dns.rule, rule]
                model.perform("Saving DNS settings…") { try await HomeDNS.configure(args) }
            }.disabled(!canSave)
            Button("Remove Home/Away DNS…", role: .destructive) {
                model.perform("Removing DNS settings…") { try await HomeDNS.configure(["remove"]) }
            }.disabled(model.busy != nil)
        } else {
            Text("Set up at home. This router’s IP and hardware address identify your home network.")
            if routers.isEmpty {
                Text("No router detected. Connect to your home network and try again.")
                    .foregroundStyle(.secondary)
                Button("Retry") { Task { await detect() } }
            } else {
                Picker("Router", selection: $router) {
                    ForEach(routers, id: \.self) { Text($0).tag($0) }
                }.disabled(model.busy != nil)
                macEditor
            }
            domainEditor
            targetEditor
            Text("Administrator approval installs a local DNS helper for all users. It runs even after you quit.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Enable Home/Away DNS…") {
                guard let mac, let rule, let away else { return }
                var args = ["install", router, home, away, rule]
                if mac != savedMAC { args.append(mac) }
                model.perform("Setting up DNS…") { try await HomeDNS.configure(args) }
            }
            .disabled(!canSave)
            .task { if routers.isEmpty { await detect() } }
        }
    }

    private func detect() async {
        do {
            routers = try await HomeDNS.routers()
            router = routers.first ?? ""
        } catch {
            model.message = error.localizedDescription
        }
    }
}
