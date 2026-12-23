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

To remove the app, turn off Launch at login, quit it and move it to the
Trash. To revoke socket access, uninstall the service and reinstall in
CLI-only mode. When updating the app, quit it before rebuilding.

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
