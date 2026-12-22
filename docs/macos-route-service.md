# Run Tailscale alongside Cloudflare WARP on macOS

This installs `tailscaled` as a system service that starts at boot and keeps
your Tailscale login across restarts. The `macos/route-service` branch includes
both the installer and a fix for [issue #23383](https://github.com/tailscale/tailscale/issues/23383).
The fix lets Tailscale identify its own tunnel when WARP also uses `100.64.0.0/10`.

You need administrator access. Leave WARP connected. The official Tailscale
app can stay installed, but it controls a separate tunnel. Use the `ts`
command below to manage this service.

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
prepared in step 1:

```sh
sudo /bin/sh ./macos-route-service.sh install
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
