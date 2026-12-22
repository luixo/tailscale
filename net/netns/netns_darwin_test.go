// Copyright (c) Tailscale Inc & contributors
// SPDX-License-Identifier: BSD-3-Clause

package netns

import (
	"net"
	"testing"

	"tailscale.com/net/netmon"
)

func TestTailscaleInterface(t *testing.T) {
	oldName, _ := netmon.TailscaleInterfaceName()
	oldIndex, _ := netmon.TailscaleInterfaceIndex()
	t.Cleanup(func() {
		netmon.SetTailscaleInterfaceProps(oldName, oldIndex)
		netmon.RegisterInterfaceGetter(nil)
	})

	other := &net.Interface{Name: "utun2", Index: 12}
	ours := &net.Interface{Name: "utun3", Index: 13}
	cgnat := []net.Addr{&net.IPNet{IP: net.IPv4(100, 96, 0, 1), Mask: net.CIDRMask(32, 32)}}
	ifaces := []netmon.Interface{
		{Interface: other, AltAddrs: cgnat},
		{Interface: ours, AltAddrs: []net.Addr{}},
	}
	netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) { return ifaces, nil })

	check := func(want *net.Interface) {
		t.Helper()
		got, err := tailscaleInterface()
		if err != nil || got != want {
			t.Fatalf("tailscaleInterface() = (%v, %v), want (%v, nil)", got, err, want)
		}
	}
	netmon.SetTailscaleInterfaceProps(ours.Name, ours.Index)
	check(ours) // Before login, only the other VPN has an address.
	ifaces[1].AltAddrs = cgnat
	check(ours)
	ifaces = ifaces[:1]
	check(nil) // Our device disappeared; don't switch to the other VPN.
	netmon.SetTailscaleInterfaceProps("", 0)
	check(other) // Preserve address detection for callers without a known device.
}

func TestGetInterfaceIndex(t *testing.T) {
	oldVal := bindToInterfaceByRoute.Load()
	t.Cleanup(func() { bindToInterfaceByRoute.Store(oldVal) })
	bindToInterfaceByRoute.Store(true)

	tests := []struct {
		name string
		addr string
		err  string
	}{
		{
			name: "IP_and_port",
			addr: "8.8.8.8:53",
		},
		{
			name: "bare_ip",
			addr: "8.8.8.8",
		},
		{
			name: "invalid",
			addr: "!!!!!",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			idx, err := getInterfaceIndex(t.Logf, nil, tc.addr)
			if err != nil {
				if tc.err == "" {
					t.Fatalf("got unexpected error: %v", err)
				}
				if errstr := err.Error(); errstr != tc.err {
					t.Errorf("expected error %q, got %q", errstr, tc.err)
				}
			} else {
				t.Logf("getInterfaceIndex(%q) = %d", tc.addr, idx)
				if tc.err != "" {
					t.Fatalf("wanted error %q", tc.err)
				}
				if idx < 0 {
					t.Fatalf("got invalid index %d", idx)
				}
			}
		})
	}

	t.Run("NoTailscale", func(t *testing.T) {
		tsif, err := tailscaleInterface()
		if err != nil {
			t.Fatal(err)
		}
		if tsif == nil {
			t.Skip("no tailscale interface on this machine")
		}

		defaultIdx, err := netmon.DefaultRouteInterfaceIndex()
		if err != nil {
			t.Fatal(err)
		}

		idx, err := getInterfaceIndex(t.Logf, nil, "100.100.100.100:53")
		if err != nil {
			t.Fatal(err)
		}

		t.Logf("tailscaleIdx=%d defaultIdx=%d idx=%d", tsif.Index, defaultIdx, idx)

		if idx == tsif.Index {
			t.Fatalf("got idx=%d; wanted not Tailscale interface", idx)
		} else if idx != defaultIdx {
			t.Fatalf("got idx=%d, want %d", idx, defaultIdx)
		}
	})
}
