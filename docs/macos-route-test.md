# Testing macOS route selection with two VPNs

This branch is based on Tailscale v1.106.7. With `TS_BIND_TO_INTERFACE_BY_ROUTE=true`,
the CLI daemon records the `utun` device it creates. The loop check can then
exclude that device even before login, while allowing a route through another
VPN that also uses `100.64.0.0/10`. macOS still chooses the route.

This builds the open-source CLI and daemon. The signed Tailscale app and its
network extension stay installed and unchanged.

## Build on the Mac

Skip this section if you already have the two binaries. The repository's
`tool/go` downloads the pinned Go toolchain.

```sh
git clone --single-branch --branch fix/darwin-warp-interface https://github.com/luixo/tailscale.git
cd tailscale
./tool/go test ./net/netns -run '^TestTailscaleInterface$'
TS_USE_TOOLCHAIN=1 ./build_dist.sh --strip -o ./bin/ ./cmd/tailscale ./cmd/tailscaled
cd bin
```

## Check login without enrolling a device

Leave the other VPN connected. Disconnect and quit the Tailscale app, and
stop any other `tailscaled` instance first. Use two terminals in the directory
containing the test binaries. These commands require administrator access.

In the first terminal, start a foreground daemon with a separate socket and
in-memory state. Pass the setting directly; this daemon uses a different
configuration file from the app.

```sh
sudo env TS_BIND_TO_INTERFACE_BY_ROUTE=true ./tailscaled \
  --state=mem: --socket=/var/run/tailscaled-route-test.sock
```

In the second terminal:

```sh
sudo ./tailscale --socket=/var/run/tailscaled-route-test.sock up \
  --accept-dns=false --accept-routes=false --shields-up --hostname=mac-route-test
```

A fresh authentication URL means the daemon got past fetching the control
key. Keep the URL private. To stop here, press Ctrl-C in the second terminal,
then in the first. If login stalls, check the first terminal for
`interfaceIndexFor`, `bindConnToInterface`, and `fetch control key` messages.

## Optional peer test

Completing login registers a separate ephemeral device and installs tailnet
peer routes. Only do this if permitted. The flags above decline tailnet DNS
and advertised subnet routes and block incoming connections. In the second
terminal, replace `PEER_IP` with a reachable peer's Tailscale IP:

```sh
sudo ./tailscale --socket=/var/run/tailscaled-route-test.sock status
sudo ./tailscale --socket=/var/run/tailscaled-route-test.sock ping PEER_IP
sudo ./tailscale --socket=/var/run/tailscaled-route-test.sock logout
```

A reply via DERP confirms relayed connectivity. Direct UDP can still fail:
wildcard UDP listeners have no destination for the route lookup. Overlapping
address assignments can also affect individual peers.

Press Ctrl-C in the first terminal and wait for the daemon to exit before
reopening the Tailscale app. No background service is installed.
