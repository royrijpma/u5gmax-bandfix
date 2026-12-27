# Imitating a U5G-Max on an SBC

This folder holds the building blocks to imitate a UniFi U5G-Max on a Linux board (a Raspberry Pi, a NanoPi, an OpenWrt router or just a Linux PC). The idea: the Cloud Gateway (UCG) thinks it has a U5G-Max as failover, while the traffic really leaves through the SBC's uplink, for example Starlink.

This is not complete yet. The part where the modem announces itself to the controller and gets adopted (the inform protocol) is still missing. That comes later. What is here now is the data path (the GRE tunnel with NAT) and a fake version of the modem tools that our own scripts talk to.

## How the real modem works

The U5G-Max runs OpenWrt 25.12.2 (kernel 5.4, ipq53xx). The controller sets `mbb.mode`, among other things, in `/tmp/running.cfg`. There are two modes.

### Failover (this is what we imitate)

The modem is connected to the LAN with its LAN port (br0) and gets an address from the UCG through DHCP. The UCG then builds a GRE tunnel to that address. Everything the UCG sends through that tunnel is forwarded by the modem, with NAT, to the mobile network (wwan0).

```
  internet
     |
  [wwan0]  <- on the SBC: UPLINK_IF (e.g. Starlink)
  U5G-Max / SBC
  [br0] ---- LAN ---- [UCG]
    \___ gre1 (L3-GRE) ___/
   tun_local_ip      tun_local_ip + 1
```

What the script on the modem does (`activate_mbb_network_inet_interface.sh`, failover path):

- It reads `mbb.gre.tunnel.ip` and `mbb.gre.tunnel.netmask` from the config. That is its own tunnel address. The UCG always gets the next address (last number plus 1).
- `lan_ip` is the DHCP address on br0, `gw_ip` the default gateway via br0 (the UCG's LAN address).
- `ip tunnel add gre1 mode gre remote $gw_ip local $lan_ip ttl 255`, then it brings the link up and puts the tunnel address on it. This is plain L3 GRE, not gretap.
- The carrier address goes on wwan0.
- iptables: from outside, only reply traffic may reach the modem itself. New traffic from outside to the carrier address is passed on to the UCG (DNAT). Outgoing traffic from the UCG gets the carrier address as its source (SNAT); the rest of the tunnel subnet goes through MASQUERADE. The FORWARD chain only allows tunnel traffic, and its policy is DROP.
- MSS clamping: `MIN_MTU = min(wwan MTU, 1476)`, and the TCP MSS becomes `MIN_MTU - 40` (IPv6: `- 60`).
- After setup, the conntrack table is flushed. When switched off, the tunnel is removed and the rules are cleaned up.

### Primary internet (for information only, not built)

Here the modem is connected to the UCG's WAN port and does a kind of IP passthrough. It puts the ISP's gateway address (from `uiwwand-ctl get-ip-settings`, `ipv4-gateway`) with its prefix on br0, does SNAT to the carrier address, and gives the UCG a fixed /30 lease through dnsmasq (UCG on .165, modem on .166). We do not imitate this for now.

## What is in this folder

| File | What it does |
|---|---|
| `uiwwand-ctl` | Fake version of the modem tool. Reads JSON lines on stdin and returns one JSON line for each. Python 3. |
| `uiconnmon-ctl` | Fake version of the connection monitor (`get-status`). Small sh script that calls `uiwwand-ctl`. |
| `failover.sh` | Sets up or removes the failover data path on the SBC: `start`, `stop`, `status`, `restart`, with `--dry-run`. POSIX sh, so it also works in OpenWrt's ash shell. |
| `failover.env.example` | Example settings for `failover.sh`. |
| `fixtures/state.json` | Initial state for the fake tools. All values are made up (ICCID `8931000000000000001`, addresses from documentation ranges). |
| `test.sh` | Tests for everything above. |

### The fake uiwwand-ctl

Supported methods: `get-sim-state`, `get-radio-status`, `get-radio-pref` (with `iccid`), `set-radio-pref` (with `iccid`, `mode`, `lte_band`, `nr5g_sa_band`, `nr5g_nsa_band`), `get-state`, `get-modem-state`, `get-sim-config`, `get-ip-settings`, `get-ipv6-settings` and `network-reattach`. An unknown method or broken input returns `{"error":-1}`. The exit code is always 0.

```sh
echo '{"method":"get-radio-pref","params":{"iccid":"8931000000000000001"}}' | ./uiwwand-ctl
./uiwwand-ctl get-radio-status          # the method can also be an argument
./uiconnmon-ctl get-status
```

The state is kept in a JSON file, which is created from the fixture on the first call. You configure it with environment variables:

- `U5G_SIM_STATE`: path of the state file (default `/var/lib/u5g-sim/state.json`).
- `U5G_SIM_FIXTURE`: fixture to start from (default `fixtures/state.json` next to the script).
- `SIM_REREG_DELAY`: number of seconds the radio is "re-registering" after `set-radio-pref` or `network-reattach`. During that time, `get-radio-status` reports no coverage and no carriers.
- `SIM_EMPTY=1`: returns nothing at all, like the real modem does while it is still starting up.
- `U5G_SIM_UPLINK_IF`: when set, `get-ip-settings` takes the address, netmask, gateway and MTU from that interface instead of the fixture.

After `set-radio-pref`, `get-radio-pref` follows the new setting immediately, and `get-radio-status` picks new carriers (`ca-lte`, `ca-nr`) from the cells listed under `network` in the fixture, only within the allowed bands. Bands the hardware does not know (see `hardware` in the fixture) return an error.

The answer to `set-radio-pref` is `{"result":{}}`. That is exactly what `band-fix.sh` checks for (`grep '"result":{}'`); `test.sh` replays the calls of `band-fix.sh` against the fake, including the check function, which is taken literally from `band-fix.sh`.

Dependency: Python 3. On OpenWrt, `python3-light` is enough (json, fcntl, subprocess). It takes a few MB of storage; that is no problem on an SBC, but it may be on a small router.

### failover.sh

```sh
cp failover.env.example /etc/u5g-sim/failover.env   # and fill it in
./failover.sh --dry-run start    # only show what would happen
./failover.sh start
./failover.sh status
./failover.sh stop
```

The most important settings (all of them are explained in `failover.env.example`):

- `UPLINK_IF`: the uplink that plays the role of wwan0.
- `LAN_IF`: the LAN side towards the UCG. `LAN_IP` and `GW_IP` are derived from it automatically (first IPv4 address and the default route via that interface), or you fill them in yourself.
- `TUN_LOCAL_IP` and `TUN_NETMASK`: our tunnel address. The UCG side is always this address plus 1. You can also point `MBB_CFG` to a file in the style of `running.cfg`; the script then refuses to start when `mbb.mode` is not `failover`.
- `UPLINK_IP`: the address for DNAT/SNAT. Empty means: the address the uplink already has. The script only puts an address on the uplink itself when you set `UPLINK_IP_ASSIGN=1`.
- `UPLINK_MTU`, `GRE_MAX_MTU`: together they determine `MIN_MTU`.

What it does differently from the modem, so the SBC stays usable for other things:

- All rules are in their own chains (`U5G_IN`, `U5G_FWD`, `U5G_PRE`, `U5G_POST`, `U5G_MSS`). `stop` removes exactly those, and `start` always begins by cleaning up, so starting twice does no harm.
- The modem sets the FORWARD policy to DROP. We put a DROP at the end of our own chain, and that chain only sees traffic to and from the tunnel. If you want it exactly like the modem, set `FORWARD_POLICY_DROP=1` (the old policy is restored on `stop`).
- The script also sets the MTU of gre1 to `MIN_MTU`. The modem does not do that explicitly (on a 1500 underlay the kernel already picks 1476), but it is needed over WireGuard.
- The old MTU of the uplink is restored on `stop`.
- With `UPLINK_INPUT_DROP=0` and `INBOUND_DNAT=0` you switch off the two strictest modem rules, for example if you still want to log in to the SBC through the uplink.

We use iptables, just like the modem. On a modern OpenWrt (fw4/nftables) you install `iptables-nft` for that; the rules then simply end up in nftables, next to those of fw4.

Required packages (unconfirmed, not tested on a real OpenWrt SBC):

- OpenWrt: `ip-full`, `kmod-gre`, `iptables-nft`, `kmod-nft-compat`, `iptables-mod-conntrack-extra` (or similar, for the TCPMSS and conntrack matches), `ip6tables-nft` (optional), `conntrack` (optional), `python3-light` (for the fake tools).
- Debian/Raspberry Pi OS: `iproute2`, `iptables`, `conntrack`, `python3`.

## Note: GRE does not get through Starlink

GRE is IP protocol 47, not TCP or UDP. Starlink is behind CGNAT, which does not let GRE through. So a GRE tunnel straight from the UCG to an SBC behind Starlink does not work. You also run into this when the SBC is on the same LAN as the UCG but you want to move the connection over the internet later.

The solution: first set up a WireGuard tunnel (UDP) between the UCG side and the SBC, and run the GRE tunnel over it. In `failover.env`, `LAN_IF` then becomes the WireGuard interface, and `LAN_IP` and `GW_IP` become the WireGuard addresses (usually filled in by hand, because there is no default route via wg0). Mind the MTU: WireGuard defaults to 1420 and GRE takes another 24 off that, so set `GRE_MAX_MTU=1396`.

We do not know yet whether the UCG accepts a failover tunnel to an address that is not on the LAN.

## What we do not know yet

- The whole adoption/inform part: how the UCG finds the modem, adopts it and pushes `running.cfg`. Without that, the UCG does not build a tunnel to the SBC. This is the next step.
- How the UCG routes on its own side of the tunnel, and when it switches over.
- The exact format of the answer to `set-radio-pref`. We only know that `band-fix.sh` checks for `"result":{}`, so that is what the fake returns.
- How the real `uiwwand-ctl` responds to unknown bands or a wrong ICCID. The fake then returns `{"error":-1}`; that is a guess. The fake also returns that for a `get-radio-pref` without an ICCID, while the real modem returns its live preference (seen on firmware 7.5.3 and 8.0.4).
- What `get-radio-status` looks like with LTE only, with 5G SA or without coverage. We only have an NSA example (LTE plus 5G). The fields `band-class` (`b20` for LTE), `rat-mode-active` (`NONE` without coverage) and `registration-state` (`2` while searching) are made up.
- Whether `uiconnmon-ctl` expects its method on stdin or as an argument. The fake does both.
- Which MTU the modem sets on wwan0 exactly. We read "set the wwan0 MTU" as: wwan0 gets `MIN_MTU`. With `SET_UPLINK_MTU=0` the script leaves the uplink alone.
- Whether the modem uses `-m state` or `-m conntrack`, and whether the MSS rules only work on SYN packets. It makes no difference for the behaviour.

## Testing

```sh
./test.sh             # everything; the netns test only runs as root with a working 'ip netns'
./test.sh --no-netns  # without network namespaces
```

What is tested:

- Syntax: `bash -n`, `sh -n`, Python compilation, valid JSON, and shellcheck when it is available.
- The fake tools: default values, `set-radio-pref` followed by `get-radio-pref` and `get-radio-status`, error cases, the re-registration delay, and the full call sequence of `band-fix.sh`.
- `failover.sh --dry-run`: all iptables and ip rules of the modem are there, in the right order, with the right MTU/MSS, also with input from a `running.cfg`, and wrong input is refused.
- With network namespaces (as root): three namespaces (UCG, SBC, internet) with veth links. We check that outgoing traffic from the UCG gets the uplink address as its source, that traffic from outside to the uplink address reaches the UCG, that the hairpin works (UCG to its own public address), that starting twice does nothing double, and that `stop` removes everything again.

If the kernel has no GRE module (as in some containers), the netns test uses a veth pair named `gre1` and `TUN_CREATE=0`. That does test the NAT and forward rules, but not the GRE encapsulation itself.
