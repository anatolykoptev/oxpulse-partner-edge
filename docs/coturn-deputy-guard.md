# coturn deputy guard (remote half of the coturn guard)

The coturn guard (`oxpulse-partner-edge-coturn-guard`, nft table
`inet coturn_self_relay_guard`) stops coturn relaying UDP to this host's own services. That
covers *local* destinations only. TURN credentials are minted by a public endpoint, so a
credential holder can also make coturn act as a confused deputy toward:

- the control plane's AmneziaWG / tuic ports, which allowlist this edge's address;
- this edge's own public addresses (not "local" behind NAT, so the local rules never see them);
- private, CGNAT, loopback, link-local and reserved ranges.

The remote half closes these. It is **off unless you create a host-local data file**, so an
edge without the file behaves exactly as before.

## The data file

`/etc/oxpulse-partner-edge/coturn-deputy.conf` (root, mode 0600 or 0644). One `KEY=value` per
line, `#` comment lines and blank lines allowed. Values are IPv4 literals or ports separated by
spaces or commas, optionally in double quotes. The file is parsed as data, never sourced.

| Key | Meaning |
|---|---|
| `DENY_V4` | IPv4 addresses coturn must never send the listed UDP ports to (the control plane's public IPs). |
| `DENY_UDP_PORTS` | UDP ports or `LO-HI` ranges for the rule above. `DENY_V4` and `DENY_UDP_PORTS` are set together or not at all. |
| `SELF_PUBLIC_V4` | This edge's own public IPv4 addresses. Optional. |

```
# /etc/oxpulse-partner-edge/coturn-deputy.conf  (documentation addresses)
DENY_V4=198.51.100.10 198.51.100.11
DENY_UDP_PORTS=443,51823
SELF_PUBLIC_V4=203.0.113.5, 203.0.113.6
```

The relay port range and this host's own relay (private) address are **not** typed here: they
are the ones the guard already uses (`RELAY_MIN`-`RELAY_MAX`, and the address
`coturn.conf` declares via `relay-ip=` or the private half of `external-ip=`, only if it is
configured on a local interface).

Validation is strict: an unknown or repeated key, an empty value, a malformed address (including
leading zeros), an out-of-range or reversed port range, or one of `DENY_V4` / `DENY_UDP_PORTS`
without the other makes `apply` stop with `FILE:LINE: reason` before touching anything, so the
ruleset in the kernel is never half-loaded.

## What gets loaded

Same table, same `meta skuid <coturn uid>` match, one atomic `nft -f` together with the local
rules. For the sample file above (abbreviated from `oxpulse-partner-edge-coturn-guard render`, with the
relay address `10.0.1.44`, SFU port 7878):

```
r2  ip daddr { 198.51.100.10, 198.51.100.11 } udp dport { 443, 51823 }            drop
r1  ct direction reply                                                            accept
r3  ip daddr { 203.0.113.5, 203.0.113.6 } udp dport 49152-49999                   accept
r4  ip daddr { 203.0.113.5, 203.0.113.6 }                                         drop
r5  ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
               172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15,
               224.0.0.0/4, 240.0.0.0/4 } ip daddr != 10.0.1.44                   drop
    (then the shipped rules: SFU port accept, other local UDP drop)
```

**Why r2 is first.** r1 accepts any packet that conntrack calls a reply. A relay flow to a
control-plane port is a flow coturn opened; an attacker who sends a packet *from* that port back
to the relay makes conntrack see a reply on the same flow, and r1 would then accept coturn's
packets toward the target. r2 drops them before r1 can. The order is asserted by
`tests/test_coturn_deputy_guard.sh`.

The remote rules sit before the SFU accept so that r4/r5 stay effective: the first terminal
verdict in the chain wins. r5 exempts only this host's own relay address, which coturn's
`allowed-peer-ip` also allows (same-edge relaying), and nothing else.

## Operating it

- `oxpulse-partner-edge-coturn-guard status` (health check 22) reports the remote half: `in
  force`, `off (no data file)`, or `DRIFTED` (non-zero) when the file is present but a rule is
  missing, reordered or stale (every remote rule carries a `coturn-deputy <rule> <hash>`
  comment, the hash covering the rendered rules), when rules are loaded but the file is gone,
  when the legacy table is still loaded, or when the file is invalid.
- `selfheal` restarts the guard unit when `status` fails, which re-applies both halves.
- Edit the file, then `systemctl reload oxpulse-coturn-self-relay-guard.service` (or wait for
  selfheal). Remove the file and reload to turn the remote half off.

## Migrating an edge that has the hand-installed table

An edge that already runs a separate table `inet coturn_deputy_guard` (with its own unit):

1. Write `coturn-deputy.conf` from that table's sets (control-plane IPs and ports, own public
   IPs).
2. Stop and disable the hand-installed unit so it does not recreate its table at boot.
3. `systemctl reload oxpulse-coturn-self-relay-guard.service`. The first `apply` loads the remote
   rules and deletes `inet coturn_deputy_guard` in the same transaction: there is no moment
   with neither guard, and the two never coexist.
4. `oxpulse-partner-edge-coturn-guard status` must print `remote half: in force`.
