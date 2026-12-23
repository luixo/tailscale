# Run Tailscale alongside Cloudflare WARP on macOS

This installs `tailscaled` as a system service that starts at boot and keeps
your Tailscale login across restarts. The `macos/route-service` branch includes
both the installer and a fix for [issue #23383](https://github.com/tailscale/tailscale/issues/23383).
The fix lets Tailscale identify its own tunnel when WARP also uses `100.64.0.0/10`.

You need administrator access. Leave WARP connected. The official Tailscale
app can stay installed, but it controls a separate tunnel. Manage this
service with the `ts` command or the optional [Route Menu app](#menu-bar-app).
If you already installed the service, [skip to the upgrade](#existing-service).

## 1. Prepare the binaries

Choose **one** of the following options. Both end in a directory containing
`tailscale`, `tailscaled` and `macos-route-service.sh`.

### Build from this fork

On the Mac, install Git if needed (`xcode-select --install`), then run:

```sh
git clone --single-branch --branch macos/route-service https://github.com/luixo/tailscale.git
cd tailscale
./tool/go test ./net/netns -run '^TestTailscaleInterface$'
CGO_ENABLED=0 TS_USE_TOOLCHAIN=1 ./build_dist.sh --strip -o ./bin/ ./cmd/tailscale ./cmd/tailscaled
cp scripts/macos-route-service.sh bin/
cd bin
```

`./tool/go` downloads the Go toolchain automatically. The build targets the
Mac you're using. Continue to step 2 or [test in the foreground](macos-route-test.md)
before installing.

### Use existing binaries

In Terminal, go to the directory containing your trusted macOS `tailscale`
and `tailscaled` executables. To download the installer or replace an older
copy that checked for a specific commit, run:

```sh
curl -fLO https://raw.githubusercontent.com/luixo/tailscale/macos/route-service/scripts/macos-route-service.sh
```

The installer accepts any compatible pair, regardless of version or commit.
It does not add the WARP fix to an unpatched daemon. Use binaries from the
same release when possible.

## 2. Install and sign in

Disconnect and quit the Tailscale app. Disable its automatic startup and
VPN on-demand rules. Stop any Homebrew `tailscaled` service or foreground
test daemon (Ctrl-C). Leave WARP running.

Review the [installer](../scripts/macos-route-service.sh) and verify you
trust both executables before running them as root. From the directory
prepared in step 1, choose one installation mode:

- **Menu bar:** `sudo /bin/sh ./macos-route-service.sh install --menu`
  grants your Mac account access to the service. Read [how access works](#menu-bar-app)
  and build the app below.
- **CLI only:** `sudo /bin/sh ./macos-route-service.sh install` keeps the socket
  root-only.

For either mode, sign in with:

```sh
sudo /Library/TailscaleRoute/ts up --accept-dns=false --accept-routes=false --shields-up
```

The installer checks that the CLI can reach the daemon on its private
socket. If startup fails, it removes the service and keeps existing state.
Open the login URL privately. The first sign-in creates a persistent device
separate from the app and any temporary `--state=mem:` test. The flags keep
your current DNS, decline advertised subnet routes and block incoming
tailnet connections.

If your network policy permits tailnet DNS, enable it with
`sudo /Library/TailscaleRoute/ts set --accept-dns=true` and verify WARP is
still connected. [Home/Away DNS](#homeaway-dns) works with either setting.

## 3. Verify now and after a reboot

Replace `PEER_IP` with an online peer's Tailscale IP from `status`:

```sh
sudo /Library/TailscaleRoute/ts status
sudo /Library/TailscaleRoute/ts ping PEER_IP
```

Record this Mac's Tailscale IP. A pong via DERP confirms relayed connectivity;
an IP and port indicate a direct connection. Restart the Mac, confirm WARP
is connected and repeat both commands. Expect the same IP and no new login.

## Menu bar app

**Route Menu** is a separate SwiftUI app for macOS 13 or later. It uses the
installed `ts` wrapper. Keep the official Tailscale app disconnected.

`install --menu` places the socket in `/Library/TailscaleRoute/run` and
grants the user who ran `sudo` permission to traverse that directory.
The daemon checks the caller's identity. **Any process running as that
Mac user can access the service**, including changing Tailscale settings
if the user is a local administrator or a configured Tailscale operator.
The state directory stays root-only. No `sudoers` changes are needed.

### Existing service

If you installed without `--menu`, run the following from the root of a
fresh `macos/route-service` checkout (see step 1). This reuses your
installed binaries, briefly disconnects Tailscale and preserves the login.
Do this locally, since an SSH connection over Tailscale will drop. Skip
this block if you already installed with `--menu`.

```sh
mkdir -p bin
cp /Library/TailscaleRoute/tailscale /Library/TailscaleRoute/tailscaled bin/
sudo /Library/TailscaleRoute/service uninstall
(cd bin && sudo /bin/sh ../scripts/macos-route-service.sh install --menu)
```

### Download or build Route Menu

First check access as your login user, without `sudo`:

```sh
/Library/TailscaleRoute/ts status --json >/dev/null
```

**Download:** Sign in to GitHub, open the latest successful
[Route Menu run](https://github.com/luixo/tailscale/actions/workflows/route-menu.yml?query=is%3Asuccess)
and download `Route Menu.app.zip` under **Artifacts**. Unzip it, move
`Route Menu.app` to `~/Applications` and open it. The same app runs on
Intel and Apple Silicon. The ZIP contains only the GUI; install the service
with `--menu` separately.

Builds are manual. With write access, open
[Actions → Route Menu](https://github.com/luixo/tailscale/actions/workflows/route-menu.yml),
click **Run workflow**, leave `main` selected and confirm. The workflow
builds the latest `macos/route-service` source. GitHub retains the ZIP
for 90 days.

**Build locally:** The download is ad hoc signed and isn't notarized.
If macOS blocks it, build from source on your Mac. Install the Xcode Command
Line Tools with `xcode-select --install` if needed. From the repository root
(`cd ..` if you're in `bin`), run:

```sh
./cmd/route-menu/build.sh install
```

This builds and opens `~/Applications/Route Menu.app`.

### Use Route Menu

Click the network icon (dashed circle when disconnected). You can connect,
disconnect, copy IP addresses, search devices and ping them. A result
showing `DERP` is relayed. Settings lets you switch saved accounts,
sign out or enable **Launch at login**. Switching accounts loads that
profile's saved preferences. Quit only closes the app.

To remove the app, remove Home/Away DNS if enabled, turn off Launch at
login, quit it and move it to the Trash. To revoke socket access, uninstall
the service and reinstall in CLI-only mode. When updating the app, quit it
before rebuilding.

### Home/Away DNS

Route Menu maps one or more domains and all their subdomains to the same
server's current LAN IPv4 address at home and its Tailscale IPv4 address
elsewhere. This optional setting affects **all users of this Mac**.
Enable it only if your network
policy permits local DNS overrides. Other domains keep their existing DNS
configuration, including WARP and MagicDNS.

**Upgrading:** You can edit an existing wildcard rule in place. Older
exact-name rules keep their original `/etc/hosts` entries. To switch those
to wildcard domains, note your settings and choose **Remove Home/Away DNS**
before setting up the domains. The Tailscale service and login stay in place.

1. Connect to your home network and Tailscale. Check for conflicting entries
   in `/etc/hosts` and `/etc/resolver`. If you previously created a manual
   resolver for any listed domain, move it outside `/etc/resolver` first. Leave
   managed settings alone.
2. Open **Settings → Home/Away DNS**. Check the router IP and MAC. In
   **Domains**, enter one domain per line or separate them with commas,
   for example `*.example.test, *.other.test`. The `*.` prefix is optional.
   Both `example.test` and `*.example.test` include `example.test` itself
   and every subdomain at any depth, such as `new.app.example.test`.
   **Public names under each domain also point to your server.** The helper
   answers IPv4 queries locally. Other records, including AAAA, HTTPS,
   MX and TXT, are hidden for these domains.
3. In **Away**, type a Tailscale device name or choose it from the menu.
   For a device named `server`,
   Route Menu suggests `server.home.arpa` for **Home**. Check that your
   router resolves it, or enter another `home.arpa` name or private IPv4.
   If the peer has no MagicDNS name, Route Menu uses its current IPv4 as a
   fixed address.
4. Click **Enable Home/Away DNS** and approve the administrator prompt.
   Check the address in Route Menu, then try a phone hotspot with WARP
   and Tailscale connected. Give macOS about 30 seconds to notice changes.
   On each network, replace the example below and check the actual destination:

   ```sh
   dscacheutil -q host -a name example.test
   dscacheutil -q host -a name new.app.example.test
   curl -sS -o /dev/null -w '%{remote_ip} HTTP %{http_code}\n' https://one.example.test/
   ```

The [helper](../cmd/route-menu/home-dns.sh) runs under `launchd` at boot,
including when the app is closed. It matches the router's IP **and** MAC
on an active IPv4 service. A different or missing signature selects Away.
On network changes and about every 30 seconds, the helper looks up only
the active target:

- **Home:** query the matched router for the `home.arpa` name. Only a
  private LAN IPv4 address is accepted.
- **Away:** query Tailscale MagicDNS (`100.100.100.100`) for the selected
  peer's full `*.ts.net` name. This works independently of DNS search
  suffixes. Only a Tailscale-range IPv4 address is accepted.

The menu shows the current result. If the lookup fails, the helper returns
`SERVFAIL` for all configured domains and retries on its next check. Legacy
exact-name rules temporarily map the names to `0.0.0.0` to avoid stale addresses.

Router identification is a convenience, not authentication. Keep HTTPS
certificate checks enabled. DNS only selects an address. Your server still
needs a matching route and TLS certificate for each service.

Route Menu creates one file per domain, such as `/etc/resolver/example.test`.
All files direct their queries to the same
[bundled DNS helper](../cmd/route-menu/domain-dns.pl). It runs as `nobody`
on `127.0.0.1:15353` (UDP and TCP), uses a five-second TTL, refuses other
domains and never forwards queries. It uses macOS's `/usr/bin/perl` and
`/usr/bin/dig`; no Homebrew service is required. The installer checks for
port and resolver conflicts and verifies the listener before enabling it.
Check the helper directly with `dig @127.0.0.1 -p 15353 example.test A`.
Plain `dig` skips macOS split DNS and `/etc/hosts`. Apps with their own DNS
or cached connections may behave differently.

**Change domains:** Edit **Domains** and click **Save changes**. The helper
checks for conflicts across the list before applying changes. Removed domains
return to normal DNS unless another entry still covers them. To remove the
last domain, use **Remove Home/Away DNS**.

**Change servers:** Open **Settings → Home/Away DNS** and edit **Away**,
**Home** or both. A short name must match exactly one device on the
connected tailnet. For ambiguous names, pick the device from the menu.
Changing **Away** updates the suggested `server.home.arpa` name while
preserving a custom Home target. Check both fields, click **Save changes**
and approve the prompt. All listed domains use the updated targets.

**Change the router MAC:** Enabling Home/Away DNS saves the detected MAC
unless you edit it. To change it later, open **Settings → Home/Away DNS**,
enter the new MAC or click **Read current MAC** while at home, then click
**Save changes** and approve the prompt. Reading only fills the field. It
looks for the saved router IP, which other networks may also use. If the new MAC
doesn't match the current router, the job selects Away.

Keep the right tailnet connected when away. Changes to either target's
IPv4 address are picked up automatically when using names. If the router
IP changes, remove the settings and set up again at home.
On a new Mac, repeat setup and check that the server permits the new
device's source IP.

**Undo:** Choose **Settings → Home/Away DNS → Remove Home/Away DNS**.
If the app is gone, run the installed helper directly:

```sh
sudo /bin/bash /Library/PrivilegedHelperTools/io.github.luixo.route-menu.home-dns remove
```

This removes the managed resolver files or tagged entries, helper and launch
job, independently of the Tailscale service. If a resolver was edited,
review it and move it outside `/etc/resolver` before retrying removal.
Updating the app alone leaves an installed helper unchanged. Saving edited
settings or removing and re-enabling the feature updates the helper.

## Troubleshooting

The system LaunchDaemon `io.github.luixo.tailscaled-route` starts at boot and
restarts on exit. It sets `TS_BIND_TO_INTERFACE_BY_ROUTE=true` and follows
macOS routes. It can start before WARP and does not enforce a WARP-only path.
Check `/etc/tailscale/tailscaled-env.txt` for conflicting settings if needed.

For live logs, run `sudo /Library/TailscaleRoute/ts debug daemon-logs`.
For service details, run `sudo launchctl print system/io.github.luixo.tailscaled-route`.
Normal tailnet key expiry and device approval rules still apply.

## Update or uninstall

Updates are manual. If updating, prepare the replacement binaries first (step 1).
To keep your login, skip logout. Only run `sudo /Library/TailscaleRoute/ts logout`
if you want to retire this device. Then remove the current service:

```sh
sudo /Library/TailscaleRoute/service uninstall
```

This unloads the job and removes the service files. The root-only directory
`/var/db/io.github.luixo.tailscaled-route` retains the state and may contain
private keys. Keep it private. To update, repeat steps 2 and 3 with the new
binaries. To switch back to the official app, reopen it after uninstalling.
