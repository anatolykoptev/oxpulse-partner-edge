#!/usr/bin/env bats
# tests/test_coturn_deputy_guard.sh — the coturn guard's REMOTE half (confused-deputy
# targets), driven by the host-local data file coturn-deputy.conf.
#
# What a silent break looks like here: coturn relays UDP to the control plane's VPN
# port, or to this edge's own public address, and nothing errors. So the assertions
# pin the rendered rule ORDER (r2 before r1: a spoofed packet from the target's port
# must not turn the relay flow into a "ct reply" that r1 waves through), the exact
# match text, the all-or-nothing load, and that `status` goes red on any drift.
#
# Oracles are hand-written literals (RFC 5737 documentation addresses), not values
# computed by the guard. Every host seam is stubbed: nothing here touches nft,
# sysctl, ufw/firewalld, docker or /etc.

setup() {
	REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
	GUARD="$REPO_ROOT/oxpulse-partner-edge-coturn-guard.sh"
	T="$(mktemp -d)"
	ETC="$T/etc/oxpulse-partner-edge"
	DEPUTY="$ETC/coturn-deputy.conf"
	mkdir -p "$ETC" "$T/bin"
	: > "$T/nft.log" ; : > "$T/rules.nft" ; : > "$T/sysctl.log" ; : > "$T/reserved"
	export T

	# nft stub: log argv; capture the ruleset fed on stdin by `-f -`; serve `list chain`
	# from $T/chain and `list table inet coturn_deputy_guard` from $T/legacy.
	cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
echo "nft $*" >> "$T/nft.log"
case "$*" in
	*"-c -f -"*) cat > /dev/null ;;
	*"-f -"*) cat >> "$T/rules.nft" ;;
	*"list chain"*) [[ -f "$T/chain" ]] && cat "$T/chain" || exit 1 ;;
	*"list table inet coturn_deputy_guard"*) [[ -f "$T/legacy" ]] || exit 1 ;;
esac
exit 0
EOF
	printf '#!/bin/bash\necho "sysctl $*" >> "$T/sysctl.log"\n' > "$T/bin/sysctl"
	# `ip -o addr show`: this fake host owns 10.0.1.44 (its relay address) and 203.0.113.5.
	cat > "$T/bin/ip" <<'EOF'
#!/bin/bash
[[ "$*" == *"addr show"* ]] || exit 0
printf '%s\n' \
 '1: lo    inet 127.0.0.1/8 scope host lo' \
 '2: ens3    inet 10.0.1.44/24 brd 10.0.1.255 scope global ens3'
EOF
	chmod +x "$T/bin/nft" "$T/bin/sysctl" "$T/bin/ip"
	printf 'min-port=49152\nmax-port=49999\nstatic-auth-secret=x\n' > "$T/coturn.conf"
	printf '49152-49999\n' > "$T/reserved"
}

teardown() { rm -rf "$T"; }

# guard ARGS... - the real script, every host seam pointed at the fixture tree.
guard() {
	ETC_DIR="$T/etc" NFT="$T/bin/nft" SYSCTL_BIN="$T/bin/sysctl" IP_BIN="$T/bin/ip" \
	SS_BIN=/nonexistent PGREP_BIN=/nonexistent DOCKER_BIN=/nonexistent \
	FIREWALL_CMD=/nonexistent UFW_BIN=/nonexistent PROC_DIR="$T/noproc" \
	RESERVED_PORTS_FILE="$T/reserved" COTURN_CONF="$T/coturn.conf" \
	SFU_UDP_PORT=9100 "$GUARD" "$@"
}

write_deputy() {
	cat > "$DEPUTY" <<'EOF'
# control plane: AmneziaWG / tuic ports that allowlist this edge
DENY_V4=198.51.100.10 198.51.100.11
DENY_UDP_PORTS=443,51823
SELF_PUBLIC_V4="203.0.113.5, 203.0.113.6"
EOF
}

# comments_of TEXT - the sequence of rule comments, content hash removed.
comments_of() { grep -oE 'comment "[^"]*"' <<<"$1" | sed -E 's/ [0-9a-f]{12}"$/"/'; }

# --- the data file is optional: absent = unchanged behaviour ----------------------

@test "absent data file: render is the three shipped rules only, no remote rule, no legacy table" {
	run guard render
	[ "$status" -eq 0 ]
	[[ "$output" != *coturn-deputy* ]]
	[[ "$output" != *coturn_deputy_guard* ]]
	[ "$(comments_of "$output")" = 'comment "replies to a TURN client on this host"
comment "relay to co-located SFU media port"
comment "coturn self-relay guard"' ]
}

@test "absent data file: apply is one nft -f with no remote rule and does not touch the legacy table" {
	run guard apply
	[ "$status" -eq 0 ]
	[ "$(grep -c 'nft -f -' "$T/nft.log")" -eq 1 ]
	[[ "$(cat "$T/rules.nft")" != *coturn-deputy* ]]
	[[ "$(cat "$T/rules.nft")" != *coturn_deputy_guard* ]]
}

@test "absent data file: status says the remote half is off and stays green" {
	guard render > "$T/chain"
	run guard status
	[ "$status" -eq 0 ]
	[[ "$output" == *"remote half: off"* ]]
}

# --- rule order and content --------------------------------------------------------

@test "rule order: r2 (deny control-plane targets) is rendered BEFORE r1 (ct reply accept)" {
	write_deputy
	run guard render
	[ "$status" -eq 0 ]
	r2=$(grep -n 'comment "coturn-deputy r2 ' <<<"$output" | cut -d: -f1)
	r1=$(grep -n 'ct direction reply' <<<"$output" | cut -d: -f1)
	[ -n "$r2" ]
	[ -n "$r1" ]
	[ "$r2" -lt "$r1" ] || { echo "r2 is on line $r2, r1 on line $r1: a spoofed reply from the target's port would be accepted by r1"; return 1; }
}

@test "rule order: r2, r1, r3, r4, r5, then the shipped SFU accept and local drop" {
	write_deputy
	run guard render
	[ "$status" -eq 0 ]
	[ "$(comments_of "$output")" = 'comment "coturn-deputy r2"
comment "replies to a TURN client on this host"
comment "coturn-deputy r3"
comment "coturn-deputy r4"
comment "coturn-deputy r5"
comment "relay to co-located SFU media port"
comment "coturn self-relay guard"' ]
}

@test "rule content: r2..r5 match the documented text for the sample data file" {
	write_deputy
	printf 'min-port=49152\nmax-port=49999\nexternal-ip=203.0.113.5/10.0.1.44\n' > "$T/coturn.conf"
	run guard render
	[ "$status" -eq 0 ]
	[[ "$output" == *"meta skuid 58731 ip daddr { 198.51.100.10, 198.51.100.11 } meta l4proto udp udp dport { 443, 51823 } counter drop comment \"coturn-deputy r2 "* ]]
	[[ "$output" == *"meta skuid 58731 ip daddr { 203.0.113.5, 203.0.113.6 } meta l4proto udp udp dport 49152-49999 counter accept comment \"coturn-deputy r3 "* ]]
	[[ "$output" == *"meta skuid 58731 ip daddr { 203.0.113.5, 203.0.113.6 } counter drop comment \"coturn-deputy r4 "* ]]
	[[ "$output" == *"meta skuid 58731 ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } ip daddr != 10.0.1.44 counter drop"* ]] \
		|| { echo "$output"; return 1; }
}

@test "r5 exception: only this host's own relay address, and only when it is local" {
	write_deputy
	printf 'min-port=49152\nmax-port=49999\nexternal-ip=203.0.113.5/10.0.1.44\n' > "$T/coturn.conf"
	run guard render
	[[ "$output" == *"ip daddr != 10.0.1.44 counter drop"* ]]
	# a stale, non-local relay address must not exempt a remote host
	printf 'min-port=49152\nmax-port=49999\nexternal-ip=203.0.113.5/10.9.9.9\n' > "$T/coturn.conf"
	run guard render
	[[ "$output" != *"ip daddr != "* ]]
	# public-NIC edge: no private relay address, no exception
	printf 'min-port=49152\nmax-port=49999\nexternal-ip=203.0.113.5\n' > "$T/coturn.conf"
	run guard render
	[[ "$output" != *"ip daddr != "* ]]
}

@test "only SELF_PUBLIC_V4 or only DENY set: the other rules are omitted, r5 stays" {
	printf 'SELF_PUBLIC_V4=203.0.113.5\n' > "$DEPUTY"
	run guard render
	[ "$(comments_of "$output")" = 'comment "replies to a TURN client on this host"
comment "coturn-deputy r3"
comment "coturn-deputy r4"
comment "coturn-deputy r5"
comment "relay to co-located SFU media port"
comment "coturn self-relay guard"' ]
	printf 'DENY_V4=198.51.100.10\nDENY_UDP_PORTS=51000-51010\n' > "$DEPUTY"
	run guard render
	[[ "$output" == *"udp dport { 51000-51010 } counter drop comment \"coturn-deputy r2 "* ]]
	[[ "$output" != *"coturn-deputy r3"* ]]
}

# --- atomic load, legacy table ------------------------------------------------------

@test "apply loads local + remote rules in ONE nft -f and removes the legacy table in that transaction" {
	write_deputy
	run guard apply
	[ "$status" -eq 0 ]
	[ "$(grep -c 'nft -f -' "$T/nft.log")" -eq 1 ]
	rules=$(cat "$T/rules.nft")
	[[ "$rules" == *"coturn-deputy r2"* ]]
	create=$(grep -n '^table inet coturn_deputy_guard$' "$T/rules.nft" | cut -d: -f1)
	del=$(grep -n '^delete table inet coturn_deputy_guard$' "$T/rules.nft" | cut -d: -f1)
	main=$(grep -n '^table inet coturn_self_relay_guard {$' "$T/rules.nft" | cut -d: -f1)
	[ -n "$create" ] && [ -n "$del" ] && [ -n "$main" ]
	[ "$create" -lt "$del" ]
	# nft -c validated the same text first
	[ "$(grep -c 'nft -c -f -' "$T/nft.log")" -eq 1 ]
}

# --- strict validation: refuse with FILE:LINE, load nothing --------------------------

refuses() { # refuses 'file content' 'expected substring'
	printf '%b' "$1" > "$DEPUTY"
	run guard apply
	[ "$status" -ne 0 ]
	[[ "$output" == *"$2"* ]] || { echo "wanted '$2' in: $output"; return 1; }
	[ ! -s "$T/rules.nft" ]
	[ ! -s "$T/sysctl.log" ]
	[ "$(grep -c -e '-f -' "$T/nft.log")" -eq 0 ]
}

@test "invalid data file: bad octet is refused with its line number, nothing loaded" {
	refuses 'DENY_V4=198.51.100.10\nDENY_UDP_PORTS=443\nSELF_PUBLIC_V4=203.0.113.300\n' 'coturn-deputy.conf:3: SELF_PUBLIC_V4: not an IPv4 literal'
}
@test "invalid data file: leading zero (octal trap) is refused" {
	refuses 'DENY_V4=198.051.100.10\nDENY_UDP_PORTS=443\n' 'coturn-deputy.conf:1: DENY_V4'
}
@test "invalid data file: port out of range is refused" {
	refuses '# c\nDENY_V4=198.51.100.10\nDENY_UDP_PORTS=443,70000\n' 'coturn-deputy.conf:3: DENY_UDP_PORTS'
}
@test "invalid data file: reversed port range is refused" {
	refuses 'DENY_V4=198.51.100.10\nDENY_UDP_PORTS=500-400\n' 'coturn-deputy.conf:2: DENY_UDP_PORTS'
}
@test "invalid data file: unknown key is refused" {
	refuses 'DENY_V4=198.51.100.10\nDENY_UDP_PORTS=443\nDENY_V6=::1\n' 'coturn-deputy.conf:3: unknown key'
}
@test "invalid data file: repeated key is refused" {
	refuses 'SELF_PUBLIC_V4=203.0.113.5\nSELF_PUBLIC_V4=203.0.113.6\n' 'coturn-deputy.conf:2: SELF_PUBLIC_V4 given twice'
}
@test "invalid data file: not KEY=value is refused" {
	refuses 'DENY_V4 198.51.100.10\n' 'coturn-deputy.conf:1: expected KEY=value'
}
@test "invalid data file: empty value is refused" {
	refuses 'SELF_PUBLIC_V4=\n' 'coturn-deputy.conf:1: SELF_PUBLIC_V4 has an empty value'
}
@test "invalid data file: a glob or injected nft text in a value is refused, never rendered" {
	refuses 'DENY_V4=198.51.100.10; accept\nDENY_UDP_PORTS=443\n' 'coturn-deputy.conf:1: DENY_V4'
}
@test "invalid data file: DENY_V4 without DENY_UDP_PORTS is refused" {
	refuses 'DENY_V4=198.51.100.10\n' 'must be set together'
}

# --- status: in force / off / drifted ------------------------------------------------

in_force_chain() { write_deputy; guard render > "$T/chain"; }

@test "status: remote half in force when the loaded rules are the rendered ones" {
	in_force_chain
	run guard status
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"remote half: in force"* ]]
}

@test "status DRIFTED: a remote rule is missing from the loaded chain" {
	in_force_chain
	grep -v 'coturn-deputy r4' "$T/chain" > "$T/chain.new" && mv "$T/chain.new" "$T/chain"
	run guard status
	[ "$status" -ne 0 ]
	[[ "$output" == *"remote half DRIFTED"* ]]
}

@test "status DRIFTED: r2 sits below r1 in the loaded chain" {
	in_force_chain
	r2line=$(grep 'coturn-deputy r2' "$T/chain")
	grep -v 'coturn-deputy r2' "$T/chain" > "$T/chain.new"
	# re-insert r2 right after the ct-reply rule
	awk -v r="$r2line" '{ print } /ct direction reply/ { print r }' "$T/chain.new" > "$T/chain"
	run guard status
	[ "$status" -ne 0 ]
	[[ "$output" == *"remote half DRIFTED"* ]]
}

@test "status DRIFTED: the data file changed after the rules were loaded" {
	in_force_chain
	printf 'DENY_V4=198.51.100.10\nDENY_UDP_PORTS=443\nSELF_PUBLIC_V4=203.0.113.5\n' > "$DEPUTY"
	run guard status
	[ "$status" -ne 0 ]
	[[ "$output" == *"remote half DRIFTED"* ]]
}

@test "status DRIFTED: rules are loaded but the data file is gone" {
	in_force_chain
	rm -f "$DEPUTY"
	run guard status
	[ "$status" -ne 0 ]
	[[ "$output" == *"DRIFTED"* ]]
}

@test "status DRIFTED: the legacy table is still loaded next to the shipped one" {
	in_force_chain
	: > "$T/legacy"
	run guard status
	[ "$status" -ne 0 ]
	[[ "$output" == *"legacy table inet coturn_deputy_guard"* ]]
}

@test "status: an invalid data file is red (the half cannot be in force)" {
	in_force_chain
	printf 'DENY_V4=nope\n' > "$DEPUTY"
	run guard status
	[ "$status" -ne 0 ]
	[[ "$output" == *"coturn-deputy.conf:1:"* ]]
}
