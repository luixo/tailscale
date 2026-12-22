# Run the patched macOS daemon at boot

This installer uses the [tested v1.106.7 patch](https://github.com/luixo/tailscale/commit/87697454128b9cec857b2b119bae72dce6b3b93d)
for [tailscale/tailscale#23383](https://github.com/tailscale/tailscale/issues/23383).
It checks both binaries for that commit. Use trusted binaries and review the
[installer](../scripts/macos-route-service.sh) before running it as root.

## Install and sign in

1. Stop the foreground test daemon with **Ctrl-C**. Disconnect and quit the
   Tailscale app and turn off its automatic startup and VPN on-demand rules.
   Stop any Homebrew `tailscaled` service. Leave Cloudflare WARP connected.
2. Put `macos-route-service.sh` alongside the patched `tailscale` and
   `tailscaled`. From that directory, run:

   ```sh
   sudo /bin/sh ./macos-route-service.sh install
   sudo /Library/TailscaleRoute/ts up --accept-dns=false --accept-routes=false --shields-up
   ```

3. Open the login URL privately. The earlier `--state=mem:` login was
   temporary. This sign-in creates a persistent device, separate from the
   app. The flags keep your current DNS, decline advertised subnet routes
   and block incoming tailnet connections.

## Verify and manage

Use the `ts` wrapper to target this daemon's private socket. After restarting
the Mac, check that WARP is connected and the same Tailscale IP appears
without another login. Replace `PEER_IP` with a peer's Tailscale address.

```sh
sudo /Library/TailscaleRoute/ts status
sudo /Library/TailscaleRoute/ts ping PEER_IP
```

The system LaunchDaemon `io.github.luixo.tailscaled-route` starts at boot and
restarts on exit. It sets `TS_BIND_TO_INTERFACE_BY_ROUTE=true` and follows
macOS routes. It can start before WARP and does not enforce a WARP-only path.
Check `/etc/tailscale/tailscaled-env.txt` for conflicting settings if needed.

For live logs, run `sudo /Library/TailscaleRoute/ts debug daemon-logs`.
For service details, run `sudo launchctl print system/io.github.luixo.tailscaled-route`.
This custom build needs manual security updates. Normal tailnet key expiry
and device approval rules still apply.

## Return to the app

To retire this device, run `sudo /Library/TailscaleRoute/ts logout` first.
Skip logout to keep the login for a later reinstall. Then run:

```sh
sudo /Library/TailscaleRoute/service uninstall
```

This unloads the job and removes the service files. The root-only directory
`/var/db/io.github.luixo.tailscaled-route` retains the state and may contain
private keys. Keep it private. You can now reopen the Tailscale app.
