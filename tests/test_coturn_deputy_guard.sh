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
# Real nft: tests/fixtures/coturn-deputy-nft-list-chain-<nft version>.txt are verbatim
# `nft list chain` captures (nft 1.0.6 and 1.1.6, taken in a throwaway container netns
# after loading `guard render` of the sample file below; only the content hash was
# normalised by the test), so `status` is tested against what nft really prints, not
# against its own renderer. To refresh: render the sample, `nft -f` it in
# `docker run --rm --cap-add NET_ADMIN <alpine|debian> ...` (own netns, never the host),
# `nft list chain inet coturn_self_relay_guard output`.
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
	*"-c -f -"*)
		# $T/reject_remote makes nft reject any ruleset that carries remote rules
		rules=$(cat)
		[[ ! -f "$T/reject_remote" || "$rules" != *coturn-deputy\ r* ]] || { echo "Error: stub rejects the remote half" >&2; exit 1; } ;;
	*"-f -"*) cat >> "$T/rules.nft"; : > "$T/loaded" ;;
	*"list chain"*) [[ -f "$T/chain" ]] && cat "$T/chain" || exit 1 ;;
	*"list table inet coturn_deputy_guard"*) [[ -f "$T/legacy" ]] || exit 1 ;;
	*"list table inet coturn_self_relay_guard"*) [[ -f "$T/loaded" ]] || exit 1 ;;
	*"delete table inet coturn_self_relay_guard"*) rm -f "$T/loaded" ;;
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
	[[ "$output" == *"meta skuid 58731 ip daddr { 203.0.113.5, 203.0.113.6 } fib daddr type != local meta l4proto udp udp dport 49152-49999 counter accept comment \"coturn-deputy r3 "* ]]
	[[ "$output" == *"meta skuid 58731 ip daddr { 203.0.113.5, 203.0.113.6 } fib daddr type != local counter drop comment \"coturn-deputy r4 "* ]]
	[[ "$output" == *"meta skuid 58731 ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4 } ip daddr != 10.0.1.44 counter drop"* ]] \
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

# --- strict validation: FILE:LINE, remote half NOT applied, local half still loaded ----

# refuses 'file content' 'expected substring': apply exits non-zero and says why, loads NO
# remote rule and never touches the legacy table, but the LOCAL guard is loaded anyway.
refuses() {
	printf '%b' "$1" > "$DEPUTY"
	run guard apply
	[ "$status" -ne 0 ]
	[[ "$output" == *"$2"* ]] || { echo "wanted '$2' in: $output"; return 1; }
	rules=$(cat "$T/rules.nft")
	[[ "$rules" != *coturn-deputy* ]]
	[[ "$rules" != *coturn_deputy_guard* ]]
	[[ "$rules" == *'comment "coturn self-relay guard"'* ]]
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
@test "invalid data file: FOO= is an unknown key, not an empty value" {
	refuses 'DENY_V4=198.51.100.10\nDENY_UDP_PORTS=443\nFOO=\n' 'coturn-deputy.conf:3: unknown key'
}
@test "invalid data file: a file with no keys is refused (it would delete the legacy table and guard nothing)" {
	refuses '# nothing here\n\n' 'no DENY_V4 / DENY_UDP_PORTS / SELF_PUBLIC_V4 line'
}
@test "invalid data file: DENY_UDP_PORTS without DENY_V4 is refused" {
	refuses 'DENY_UDP_PORTS=443\n' 'must be set together'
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
	[[ "$output" == *"remote half: in force (rules r2 r3 r4 r5;"* ]]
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

# --- the remote half never costs the local half (selfheal restart = remove + apply) ---

local_only_loaded() { # the last load carried the local rules and nothing remote
	rules=$(cat "$T/rules.nft")
	[[ "$rules" == *'comment "coturn self-relay guard"'* ]]
	[[ "$rules" == *"ct direction reply"* ]]
	[[ "$rules" != *coturn-deputy* ]]
	[[ "$rules" != *coturn_deputy_guard* ]]
}

@test "invalid data file + restart (remove, then apply): the LOCAL guard is loaded, the unit fails" {
	write_deputy
	run guard apply
	[ "$status" -eq 0 ]
	[ -f "$T/loaded" ]
	: > "$T/rules.nft"; : > "$T/nft.log"
	printf 'DENY_V4=nope\n' > "$DEPUTY"
	run guard remove            # ExecStop of the restart
	[ ! -f "$T/loaded" ]
	run guard apply             # ExecStart of the restart
	[ "$status" -ne 0 ]
	[[ "$output" == *"coturn-deputy.conf:1:"* ]]
	[ -f "$T/loaded" ] || { echo "no table loaded after the restart: coturn would run unguarded"; return 1; }
	local_only_loaded
}

@test "invalid data file on a reload: the loaded table (last good remote rules) is left untouched" {
	write_deputy
	run guard apply
	[ "$status" -eq 0 ]
	: > "$T/rules.nft"; : > "$T/nft.log"
	printf 'DENY_V4=nope\n' > "$DEPUTY"
	run guard apply
	[ "$status" -ne 0 ]
	[ ! -s "$T/rules.nft" ]
	[ "$(grep -c 'nft -f -' "$T/nft.log")" -eq 0 ]
}

@test "nft rejects the remote half (parser accepted it): local-only is loaded, legacy table kept, unit fails" {
	write_deputy
	: > "$T/legacy"; : > "$T/reject_remote"
	run guard apply
	[ "$status" -ne 0 ]
	[[ "$output" == *"nft rejected the ruleset with the remote half"* ]]
	[ -f "$T/loaded" ]
	local_only_loaded
	[ "$(grep -c 'nft -c -f -' "$T/nft.log")" -eq 2 ]
}

@test "nft rejects the remote half on a reload: the loaded table is left untouched" {
	write_deputy
	run guard apply
	[ "$status" -eq 0 ]
	: > "$T/rules.nft"; : > "$T/nft.log"; : > "$T/reject_remote"
	run guard apply
	[ "$status" -ne 0 ]
	[ ! -s "$T/rules.nft" ]
}

@test "apply logs the active rule ids and whether the legacy table existed" {
	write_deputy
	run guard apply
	[[ "$output" == *"rules r2 r3 r4 r5;"* ]]
	[[ "$output" == *"legacy table inet coturn_deputy_guard not present"* ]]
	: > "$T/legacy"
	run guard apply
	[[ "$output" == *"legacy table inet coturn_deputy_guard removed"* ]]
}

# --- public-NIC edges: the SFU hairpin to PUBLIC:sfu_port must still reach the shipped accept ---

@test "public-NIC edge: r3/r4 only match NON-local public addresses, so PUBLIC:sfu_port falls through to the SFU accept" {
	printf 'SELF_PUBLIC_V4=203.0.113.5\n' > "$DEPUTY"
	run guard render
	[ "$status" -eq 0 ]
	r3=$(grep 'coturn-deputy r3 ' <<<"$output")
	r4=$(grep 'coturn-deputy r4 ' <<<"$output")
	[[ "$r3" == *"fib daddr type != local"* ]]
	[[ "$r4" == *"fib daddr type != local"* ]]
	sfu=$(grep 'relay to co-located SFU media port' <<<"$output")
	[[ "$sfu" == *"fib daddr type local"*"udp dport 9100 counter accept"* ]]
	[[ "$sfu" != *"ip daddr"* ]]
	l4=$(grep -n 'coturn-deputy r4 ' <<<"$output" | cut -d: -f1)
	ls=$(grep -n 'relay to co-located SFU media port' <<<"$output" | cut -d: -f1)
	[ "$l4" -lt "$ls" ]
}

# --- one source of truth: r5 == coturn.conf.tpl denied-peer-ip (IPv4) ---------------

@test "r5 ranges are exactly the IPv4 denied-peer-ip ranges of coturn.conf.tpl" {
	to_range() { awk 'function n(s,  a){split(s,a,"."); return ((a[1]*256+a[2])*256+a[3])*256+a[4]}
		{ gsub(/ /, ""); if (index($0, "/")) { split($0, c, "/"); lo = n(c[1]); hi = lo + 2^(32-c[2]) - 1 }
		  else { split($0, r, "-"); lo = n(r[1]); hi = n(r[2]) }
		  printf "%.0f-%.0f\n", lo, hi }'; }
	guard_ranges=$(sed -n 's/^readonly DEPUTY_PRIVATE_V4="\(.*\)"$/\1/p' "$GUARD" | tr ',' '\n' | to_range | sort)
	tpl_ranges=$(sed -n 's/^denied-peer-ip=\([0-9.]*-[0-9.]*\)$/\1/p' "$REPO_ROOT/coturn.conf.tpl" | to_range | sort)
	[ -n "$guard_ranges" ]
	[ "$guard_ranges" = "$tpl_ranges" ] || { echo "guard: $guard_ranges"; echo "tpl: $tpl_ranges"; return 1; }
}

# --- status against what a REAL nft prints (captured, not rendered by the guard) ------

fixture_chain() { # fixture_chain FILE [HASH] -> $T/chain with the content hash set to HASH (default: the guard's)
	local h="${2:-}"
	if [[ -z "$h" ]]; then h=$(guard render | grep -oE 'coturn-deputy r2 [0-9a-f]{12}'); h=${h##* }; fi
	sed -E "s/(coturn-deputy r[0-9]+) [0-9a-f]{12}/\1 $h/" "$1" > "$T/chain"
}
real_setup() {
	write_deputy
	printf 'min-port=49152\nmax-port=49999\nexternal-ip=203.0.113.5/10.0.1.44\nallowed-peer-ip=10.0.1.44\n' > "$T/coturn.conf"
}

@test "status: in force against real nft list chain output (nft 1.0.6 and 1.1.6)" {
	real_setup
	for f in "$REPO_ROOT"/tests/fixtures/coturn-deputy-nft-list-chain-*.txt; do
		fixture_chain "$f"
		run guard status
		[ "$status" -eq 0 ] || { echo "$f: $output"; return 1; }
		[[ "$output" == *"remote half: in force"* ]]
	done
}

@test "status DRIFTED against real nft list chain output: a rule deleted, and a stale hash" {
	real_setup
	for f in "$REPO_ROOT"/tests/fixtures/coturn-deputy-nft-list-chain-*.txt; do
		fixture_chain "$f"
		grep -v 'coturn-deputy r4' "$T/chain" > "$T/chain.new" && mv "$T/chain.new" "$T/chain"
		run guard status
		[ "$status" -ne 0 ]
		[[ "$output" == *"remote half DRIFTED"* ]]
		fixture_chain "$f" 000000000000
		run guard status
		[ "$status" -ne 0 ]
		[[ "$output" == *"remote half DRIFTED"* ]]
	done
}
