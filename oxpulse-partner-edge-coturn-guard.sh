#!/usr/bin/env bash
# oxpulse-partner-edge-coturn-guard — stop the edge's coturn relaying UDP to the
# host's own services.
#
#   oxpulse-partner-edge-coturn-guard [apply|remove|status]
#
# THE FLAW. coturn (network_mode: host) relays a TURN client's UDP to any peer
# address the client names, and TURN credentials are minted by a public endpoint
# (POST /api/turn-credentials), so anyone can hold one. A relay packet addressed
# to an address that is local to the host is delivered by the kernel locally, via
# `-i lo ACCEPT`-style paths that INPUT allowlists (ufw) never see. Net effect: a
# credential holder can send UDP to every non-loopback UDP listener on the edge
# (rpcbind, hysteria client sockets, amneziawg, QUIC listeners, the SFU...).
# coturn.conf's denied-peer-ip does not stop it: coturn maps its own external IP
# to the private one only when sending, after the deny check ran on the public
# address. The pre-fix template additionally re-permitted the whole private IP
# (allowed-peer-ip=PRIVATE_IP) on NAT'd edges — which is the ONE allowance that must
# stay (this host's OWN relay address, else coturn's own 10/8 deny blocks same-edge
# relaying); the nft guard below is what makes it safe.
#
# THE GUARD. One nft table, `inet coturn_self_relay_guard`, OUTPUT hook, matching
# the numeric uid the coturn container runs as (COTURN_UID, baked into
# images/Dockerfile.coturn — numeric because the host has no such user):
#
#   1. ct direction reply            -> accept   (replies to a client ON this host:
#                                                 healthcheck / cross-probe turn
#                                                 clients; see "hook" below)
#   2. local addr, udp dport = SFU   -> accept   (client -> relay -> co-located SFU,
#                                                 the legitimate hairpin; on NAT'd
#                                                 edges the destination is the
#                                                 private IP, on public-NIC edges
#                                                 the public IP — both are local)
#   3. local addr, udp dport outside
#      RELAY_MIN-RELAY_MAX           -> drop     (everything else coturn sends to
#                                                 this host)
#
# One `inet` table covers IPv4 and IPv6. Packets to remote peers (the normal relay
# path) and replies to remote clients are not `fib daddr type local`: untouched.
# The relay range is reserved from the kernel's ephemeral pool
# (net.ipv4.ip_local_reserved_ports) so the only sockets listening inside it are
# coturn's own relay sockets: "local + inside the range" means "relay-to-relay".
#
# Hook choice: priority `mangle` (-150). After conntrack (-200), which rule 1
# needs; before the nat OUTPUT chain at dstnat (-100), because Docker's nat OUTPUT
# rewrites local-destined published ports to container addresses, and a later hook
# would see the rewritten address (not "local") and miss exactly the docker-
# published UDP services. Rule 1 deliberately differs from the central-host canon
# (priority raw, no state): partner edges run a TURN client on the host itself
# (lib/channel-health-lib.sh ch4, lib/cross-probe-lib.sh) and, on public-NIC edges,
# coturn's replies to it go to a LOCAL address on an ephemeral port that rule 3
# would otherwise drop, blinding the probe. A reply-direction packet can only match
# a flow some local socket opened toward coturn first; a TURN credential holder
# cannot make rpcbind (etc.) do that, and cannot forge it.
#
# REMOTE HALF (optional, host-local data file). The rules above only see LOCAL
# destinations. A credential holder can also make coturn relay UDP to (a) the control
# plane's AmneziaWG/tuic ports, which allowlist this edge's IP, (b) this edge's own
# public addresses (not "local" behind NAT) and (c) private/CGNAT/loopback/link-local
# ranges. When /etc/oxpulse-partner-edge/coturn-deputy.conf exists (DENY_V4,
# DENY_UDP_PORTS, SELF_PUBLIC_V4 - see docs/coturn-deputy-guard.md) the SAME table also
# carries, in this order, the rules below (ORDER MATTERS):
#
#   r2 ip daddr DENY_V4, udp dport DENY_UDP_PORTS -> drop   FIRST: must precede r1, else
#                                                   a packet spoofed from the target's
#                                                   port makes the relay flow a "ct
#                                                   reply" and r1 would wave it out
#   r1 ct direction reply                         -> accept  (the rule 1 above)
#   r3 ip daddr SELF_PUBLIC_V4, fib daddr type != local, udp dport = relay range -> accept
#   r4 ip daddr SELF_PUBLIC_V4, fib daddr type != local -> drop (own public addr, other ports)
#      r3/r4 are for a NAT'd edge, where the public address is not local. On a public-NIC
#      edge it IS local, and those packets fall through to the shipped local rules
#      (so the co-located SFU hairpin to PUBLIC:sfu_port keeps working).
#   r5 ip daddr private/reserved ranges, except this host's own relay address -> drop
#
# They sit BEFORE the SFU accept on purpose: an accept in an earlier rule of the same
# chain ends evaluation, so r4/r5 must be reached first to stay effective. Absent file =
# the remote half is off and the table is exactly the three rules above. `apply` loads
# both halves in one `nft -f` transaction and, in that same transaction, removes the
# hand-installed legacy table (inet coturn_deputy_guard) so two guards never coexist.
# A data file that is invalid, or that nft rejects, never costs the local half: apply
# loads the local rules anyway (or leaves a loaded table untouched), does NOT remove the
# legacy table, and exits non-zero so the unit fails and check_22 stays red.
# Every remote rule carries a comment `coturn-deputy <rule> <hash>`; the hash covers the
# rendered rule set, so `status` detects a missing, reordered or stale rule.
#
# Not coupled to coturn.service/compose (no Requires=/BindsTo=): a coupling either
# way breaks restarts and rollback. A missing table is made visible instead:
# healthcheck.sh check_22_coturn_self_relay_guard calls `status`.
#
# `apply` is idempotent; the nft load is one atomic transaction (delete+create
# preamble). Besides the table it:
#   * migrates the LIVE coturn.conf (min-port/max-port -> the guard range, allowed-peer-ip
#     limited to this host's own relay address, mode 0600), BEFORE the table loads, so a plain upgrade — which never
#     reaches reconcile_all — leaves no edge running the old 49152-65535 range or
#     the old allowed-peer-ip under a guard that would drop its relays; coturn is
#     restarted only if the file actually changed;
#   * reserves the relay range (merged into whatever is already reserved) and
#     writes the sysctl.d file (our range only, plus the host's own service ports
#     when HOST PORTS below is in use);
#   * makes the firewall (firewalld / ufw) allow exactly the conf's relay range and
#     retires the legacy 49152-65535/udp allowance - removing it FIRST under firewalld
#     (which coalesces, see fw_converge_firewalld) and restoring it if the narrow
#     range does not end up in force. `firewall-sync` runs just this step.
#
# HOST PORTS (optional, host-local data file). net.ipv4.ip_local_reserved_ports is ONE
# kernel value per host, and this script's sysctl.d file sets it, so a host that also
# runs its own fixed-port services (a reverse proxy on 127.0.0.1:8080, a database
# publish, ...) cannot reserve them with a second sysctl.d file: whichever file sorts
# last wins at boot. Instead it lists them in /etc/oxpulse-partner-edge/host-reserved-ports.conf
# and this script reserves them together with the relay range, in the same sysctl.d
# line and the same live `sysctl -w`. The file is DATA, never sourced: ports or LO-HI
# ranges separated by spaces or commas, any number per line, `#` starts a comment
# (whole line or trailing, e.g. `8080  # reverse proxy`). Strict: a malformed token or
# a port inside the relay range is an error naming FILE:LINE. An invalid file never
# costs the relay reservation: apply reserves the relay range alone, exits non-zero,
# and `status` stays red until the file is fixed. Absent file = exactly the behaviour
# without this feature (the sysctl.d file carries the relay range only).
#
# `status` is the single definition of "in force" (healthcheck + selfheal): the
# rule set, the reservation (relay range and host ports), the RUNNING turnserver's uid,
# the deployed conf's range, and no foreign UDP socket inside the relay range.
#
# Env (tests / operator overrides): SFU_UDP_PORT, ETC_DIR, SYSCTL_DIR, NFT,
# SYSCTL_BIN, SS_BIN, IP_BIN, COMPOSE_FILE, COTURN_CONF, PROC_DIR, RESERVED_PORTS_FILE, PGREP_BIN, DOCKER_BIN,
# FIREWALL_CMD, UFW_BIN, DEPUTY_CONF, HOST_PORTS_CONF, NFT_INSTALL=0 (do not try to install nftables).
set -euo pipefail

# --- constants: single source of truth for the guard side ---------------------
# COTURN_UID  == `ARG COTURN_UID` / `USER` in images/Dockerfile.coturn
# RELAY_MIN/MAX == min-port/max-port in coturn.conf.tpl == _PE_FW_PUB_UDP_RANGES
#                  in lib/firewall-lib.sh (and its frozen twin install-firewall.sh)
# tests/test_coturn_guard.sh fails if any of them drifts.
readonly COTURN_UID=58731
readonly RELAY_MIN=49152
readonly RELAY_MAX=49999
readonly DEFAULT_SFU_UDP_PORT=7878
readonly TABLE="coturn_self_relay_guard"
# The hand-installed predecessor of the remote half (separate table). Removed by `apply`
# in the same transaction that loads the remote rules.
readonly LEGACY_DEPUTY_TABLE="coturn_deputy_guard"
# Ranges coturn must never relay to (r5): the IPv4 ranges of denied-peer-ip in
# coturn.conf.tpl, as CIDRs. This is the kernel-level backstop for coturn's own deny
# check being bypassed (the way the own public address is: coturn denies after mapping).
# tests/test_coturn_deputy_guard.sh fails if the two lists diverge.
readonly DEPUTY_PRIVATE_V4="0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4"
readonly COMMENT_R1="replies to a TURN client on this host"
# nf_conntrack_udp_timeout_stream 120 -> 180: the kernel default can lapse on the
# low-rate edge<->edge cascade leg (2026-06-05 partner-edge relay-disconnect
# research, fix #2). Shipped here because this is the file that owns the relay
# ports' kernel tuning.
readonly CONNTRACK_UDP_STREAM_TIMEOUT=180
# The range every pre-fix edge has in coturn.conf, ufw and firewalld (it overlaps
# the kernel ephemeral range 32768-60999). Referenced only to retire it.
readonly LEGACY_RELAY_RANGE="49152-65535"

ETC_DIR="${ETC_DIR:-/etc}"
SYSCTL_DIR="${SYSCTL_DIR:-${ETC_DIR}/sysctl.d}"
NFT="${NFT:-nft}"
SYSCTL_BIN="${SYSCTL_BIN:-sysctl}"
SS_BIN="${SS_BIN:-ss}"
COMPOSE_FILE="${COMPOSE_FILE:-${ETC_DIR}/oxpulse-partner-edge/docker-compose.yml}"
SYSCTL_FILE="${SYSCTL_DIR}/99-oxpulse-coturn-relay-ports.conf"
COTURN_CONF="${COTURN_CONF:-${ETC_DIR}/oxpulse-partner-edge/coturn.conf}"
DEPUTY_CONF="${DEPUTY_CONF:-${ETC_DIR}/oxpulse-partner-edge/coturn-deputy.conf}"
HOST_PORTS_CONF="${HOST_PORTS_CONF:-${ETC_DIR}/oxpulse-partner-edge/host-reserved-ports.conf}"
# Parsed host service ports (parse_host_ports): "a,b-c,..." or empty.
HOST_PORTS=""
# Parsed remote-half inputs (parse_deputy_conf / deputy_finalize). DEPUTY_ON=0 = off.
DEPUTY_ON=0 DEPUTY_DENY_V4="" DEPUTY_DENY_PORTS="" DEPUTY_SELF_V4="" DEPUTY_OWN="" DEPUTY_HASH=0
PROC_DIR="${PROC_DIR:-/proc}"
RESERVED_PORTS_FILE="${RESERVED_PORTS_FILE:-/proc/sys/net/ipv4/ip_local_reserved_ports}"
PGREP_BIN="${PGREP_BIN:-pgrep}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
IP_BIN="${IP_BIN:-ip}"
FIREWALL_CMD="${FIREWALL_CMD:-firewall-cmd}"
UFW_BIN="${UFW_BIN:-ufw}"
CONF_CHANGED=0

log()  { printf '%s coturn-guard: %s\n' "$(date -u +%FT%TZ)" "$*"; }
warn() { printf '%s coturn-guard: WARN: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die()  { printf '%s coturn-guard: ERROR: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; exit 1; }

# The SFU's media port: the port the co-located SFU binds, from the node's own
# compose file (authoritative, persisted; install.env does not carry it).
resolve_sfu_port() {
	local p="${SFU_UDP_PORT:-}"
	if [[ -z "$p" && -r "$COMPOSE_FILE" ]]; then
		p=$(sed -n 's/^[[:space:]]*SFU_UDP_PORT:[[:space:]]*"\{0,1\}\([0-9]\{1,5\}\).*/\1/p' "$COMPOSE_FILE" | head -n1)
	fi
	p="${p:-$DEFAULT_SFU_UDP_PORT}"
	[[ "$p" =~ ^[0-9]{1,5}$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 )) \
		|| die "SFU media port '$p' is not a valid UDP port"
	printf '%s' "$((10#$p))"
}

# --- remote half -------------------------------------------------------------------
# valid_ipv4 ADDR - dotted quad, each octet 0-255, no leading zeros (inet_aton reads
# 010 as octal; nft would not).
valid_ipv4() {
	local o
	[[ "$1" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
	for o in ${1//./ }; do (( o <= 255 )) || return 1; done
}
# valid_port_spec SPEC - "N" or "LO-HI", 1..65535, LO <= HI.
valid_port_spec() {
	local lo hi
	[[ "$1" =~ ^[1-9][0-9]{0,4}(-[1-9][0-9]{0,4})?$ ]] || return 1
	lo=${1%-*} hi=${1#*-}
	(( lo <= 65535 && hi <= 65535 && lo <= hi ))
}
# parse_host_ports - read HOST_PORTS_CONF into HOST_PORTS ("a,b-c,..."). DATA, never
# sourced: ports / LO-HI ranges separated by spaces or commas, `#` starts a comment.
# A malformed token, or one that overlaps the relay range (a service there would be
# reachable through the guard's relay allowance), is an error naming FILE:LINE, rc 1,
# HOST_PORTS left empty. Absent file = no host ports (rc 0).
parse_host_ports() {
	HOST_PORTS=""
	[[ -e "$HOST_PORTS_CONF" ]] || return 0
	if [[ ! -f "$HOST_PORTS_CONF" || ! -r "$HOST_PORTS_CONF" ]]; then
		echo "${HOST_PORTS_CONF}: not a readable regular file" >&2; return 1
	fi
	local n=0 line tok list=""
	local -a toks
	while IFS= read -r line || [[ -n "$line" ]]; do
		n=$((n + 1))
		line="${line%%#*}"; line="${line//,/ }"
		read -ra toks <<<"$line"   # not `for tok in $line`: a stray * must not glob
		for tok in "${toks[@]}"; do
			valid_port_spec "$tok" \
				|| { echo "${HOST_PORTS_CONF}:${n}: not a port (1-65535) or LO-HI range: '${tok}'" >&2; return 1; }
			(( ${tok#*-} < RELAY_MIN || ${tok%-*} > RELAY_MAX )) \
				|| { echo "${HOST_PORTS_CONF}:${n}: '${tok}' overlaps the relay range ${RELAY_MIN}-${RELAY_MAX}" >&2; return 1; }
			list+="${list:+,}${tok}"
		done
	done < "$HOST_PORTS_CONF"
	HOST_PORTS="$list"
}
# parse_deputy_conf - read DEPUTY_CONF into the DEPUTY_* globals. The file is DATA:
# never sourced. One `KEY=value` per line; blank lines and whole-line `#` comments are
# ok; value = IPv4 literals / ports separated by spaces or commas (optionally in double
# quotes). Strict: an unknown or repeated key, an empty value, a malformed token, or
# DENY_V4 without DENY_UDP_PORTS (or the reverse) is an error naming FILE:LINE, rc 1,
# and nothing is loaded. Absent file = off (rc 0).
parse_deputy_conf() {
	DEPUTY_ON=0 DEPUTY_DENY_V4="" DEPUTY_DENY_PORTS="" DEPUTY_SELF_V4=""
	[[ -e "$DEPUTY_CONF" ]] || return 0
	if [[ ! -f "$DEPUTY_CONF" || ! -r "$DEPUTY_CONF" ]]; then
		echo "${DEPUTY_CONF}: not a readable regular file" >&2; return 1
	fi
	local n=0 line key val tok list bad
	local -a toks
	local seen_deny=0 seen_ports=0 seen_self=0
	while IFS= read -r line || [[ -n "$line" ]]; do
		n=$((n + 1))
		line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
		[[ -z "$line" || "$line" == \#* ]] && continue
		if [[ ! "$line" =~ ^([A-Z0-9_]+)=(.*)$ ]]; then
			echo "${DEPUTY_CONF}:${n}: expected KEY=value, got '${line}'" >&2; return 1
		fi
		key="${BASH_REMATCH[1]}" val="${BASH_REMATCH[2]}"
		case "$key" in
			DENY_V4|DENY_UDP_PORTS|SELF_PUBLIC_V4) ;;
			*) echo "${DEPUTY_CONF}:${n}: unknown key '${key}' (known: DENY_V4, DENY_UDP_PORTS, SELF_PUBLIC_V4)" >&2; return 1 ;;
		esac
		if [[ "$val" =~ ^\"(.*)\"$ ]]; then val="${BASH_REMATCH[1]}"; fi
		val="${val//,/ }"
		list="" bad=""
		read -ra toks <<<"$val"   # not `for tok in $val`: a stray * must not glob
		for tok in "${toks[@]}"; do
			case "$key" in
				DENY_V4|SELF_PUBLIC_V4) valid_ipv4 "$tok" || bad="not an IPv4 literal: '${tok}'" ;;
				DENY_UDP_PORTS) valid_port_spec "$tok" || bad="not a port (1-65535) or LO-HI range: '${tok}'" ;;
			esac
			[[ -z "$bad" ]] || { echo "${DEPUTY_CONF}:${n}: ${key}: ${bad}" >&2; return 1; }
			list+="${list:+, }${tok}"
		done
		[[ -n "$list" ]] || { echo "${DEPUTY_CONF}:${n}: ${key} has an empty value (remove the line instead)" >&2; return 1; }
		case "$key" in
			DENY_V4)        (( seen_deny++ ))  && { echo "${DEPUTY_CONF}:${n}: DENY_V4 given twice" >&2; return 1; };        DEPUTY_DENY_V4="$list" ;;
			DENY_UDP_PORTS) (( seen_ports++ )) && { echo "${DEPUTY_CONF}:${n}: DENY_UDP_PORTS given twice" >&2; return 1; }; DEPUTY_DENY_PORTS="$list" ;;
			SELF_PUBLIC_V4) (( seen_self++ ))  && { echo "${DEPUTY_CONF}:${n}: SELF_PUBLIC_V4 given twice" >&2; return 1; };  DEPUTY_SELF_V4="$list" ;;
		esac
	done < "$DEPUTY_CONF"
	if [[ -n "$DEPUTY_DENY_V4" && -z "$DEPUTY_DENY_PORTS" ]] || [[ -z "$DEPUTY_DENY_V4" && -n "$DEPUTY_DENY_PORTS" ]]; then
		echo "${DEPUTY_CONF}: DENY_V4 and DENY_UDP_PORTS must be set together (r2 needs both)" >&2; return 1
	fi
	if (( seen_deny + seen_ports + seen_self == 0 )); then
		echo "${DEPUTY_CONF}: no DENY_V4 / DENY_UDP_PORTS / SELF_PUBLIC_V4 line - an empty file would load the remote half with nothing to guard (remove the file to turn it off)" >&2; return 1
	fi
	DEPUTY_ON=1
}
# This host's own relay address for the r5 exception: the one allowed-peer-ip address,
# derived exactly as migrate_conf/status derive it (conf_own_addr), and only if it is an
# IPv4 configured on a local interface (a stale one would exempt a REMOTE host).
deputy_own_addr() {
	local own; own=$(conf_own_addr "$COTURN_CONF")
	if [[ -n "$own" ]] && valid_ipv4 "$own" && addr_is_local "$own"; then printf '%s' "$own"; fi
}
# One remote rule line: _deputy_rule ID MATCH VERDICT.
_deputy_rule() {
	printf '    meta skuid %s %s counter %s comment "coturn-deputy %s %s"\n' \
		"$COTURN_UID" "$2" "$3" "$1" "$DEPUTY_HASH"
}
# r2: must be rendered BEFORE the reply-accept rule (see the header).
deputy_head_rules() {
	[[ -n "$DEPUTY_DENY_V4" ]] || return 0
	_deputy_rule r2 "ip daddr { ${DEPUTY_DENY_V4} } meta l4proto udp udp dport { ${DEPUTY_DENY_PORTS} }" drop
}
deputy_tail_rules() {
	local exc=""
	if [[ -n "$DEPUTY_SELF_V4" ]]; then
		# `fib daddr type != local`: on a public-NIC edge the public address IS local, and
		# those packets belong to the shipped local rules (relay range, the SFU hairpin).
		# r3/r4 only act where the public address is NOT local (a NAT'd edge).
		_deputy_rule r3 "ip daddr { ${DEPUTY_SELF_V4} } fib daddr type != local meta l4proto udp udp dport ${RELAY_MIN}-${RELAY_MAX}" accept
		_deputy_rule r4 "ip daddr { ${DEPUTY_SELF_V4} } fib daddr type != local" drop
	fi
	[[ -z "$DEPUTY_OWN" ]] || exc=" ip daddr != ${DEPUTY_OWN}"
	_deputy_rule r5 "ip daddr { ${DEPUTY_PRIVATE_V4} }${exc}" drop
}
# deputy_rule_ids - the remote rule ids this data file renders, e.g. "r2 r3 r4 r5".
deputy_rule_ids() {
	{ deputy_head_rules; deputy_tail_rules; } | sed -nE 's/.*comment "coturn-deputy (r[0-9]+) .*/\1/p' | tr '\n' ' ' | sed 's/ $//'
}
# deputy_finalize - after the conf is migrated: own address + the content hash that the
# rule comments carry (sha256 of the rules rendered with hash 0, first 12 hex).
deputy_finalize() {
	(( DEPUTY_ON )) || return 0
	DEPUTY_OWN=$(deputy_own_addr) DEPUTY_HASH=0
	DEPUTY_HASH=$(printf '%s\n%s\n' "$(deputy_head_rules)" "$(deputy_tail_rules)" | sha256sum | cut -c1-12)
}

# The ruleset. One `nft -f` transaction: the delete+create preamble makes a
# reload replace the table atomically, with no window where it is absent. With the
# remote half on, the legacy table is created-if-absent and deleted in the SAME
# transaction (no window with neither guard, never both).
render_ruleset() {
	local sfu_port="$1"
	cat <<EOF
table inet ${TABLE}
delete table inet ${TABLE}
EOF
	if (( DEPUTY_ON )); then
		cat <<EOF
table inet ${LEGACY_DEPUTY_TABLE}
delete table inet ${LEGACY_DEPUTY_TABLE}
EOF
	fi
	cat <<EOF
table inet ${TABLE} {
  chain output {
    type filter hook output priority mangle; policy accept;
EOF
	if (( DEPUTY_ON )); then deputy_head_rules; fi
	cat <<EOF
    meta skuid ${COTURN_UID} ct direction reply counter accept comment "${COMMENT_R1}"
EOF
	if (( DEPUTY_ON )); then deputy_tail_rules; fi
	cat <<EOF
    meta skuid ${COTURN_UID} fib daddr type local meta l4proto udp udp dport ${sfu_port} counter accept comment "relay to co-located SFU media port"
    meta skuid ${COTURN_UID} fib daddr type local meta l4proto udp udp dport != ${RELAY_MIN}-${RELAY_MAX} counter drop comment "coturn self-relay guard"
  }
}
EOF
}
render_sysctl() {
	local host_note=""
	[[ -z "$HOST_PORTS" ]] || host_note=$'\n'"# Also reserves this host's own service ports, listed in ${HOST_PORTS_CONF}"$'\n'"# (the kernel holds one value per host, so they share this one line)."
	cat <<EOF
# Managed by oxpulse-partner-edge-coturn-guard — do not edit.
# Keeps coturn's relay range (min-port/max-port in coturn.conf) out of the kernel's
# ephemeral pool. Without it any outbound or port-0 UDP socket on the host can land
# inside ${RELAY_MIN}-${RELAY_MAX}, and a TURN credential holder could then relay to it.
# Pairs with the nft table ${TABLE}, which lets coturn send to local addresses only
# inside this range (plus the SFU port): the reservation is what makes "inside this
# range" mean "a relay socket". An explicit bind() to a reserved port still works,
# which is how coturn takes its relay ports.${host_note}
net.ipv4.ip_local_reserved_ports = $(merge_ports "")
# Edge<->edge cascade relay can idle past the 120s default (see the script header).
net.netfilter.nf_conntrack_udp_timeout_stream = ${CONNTRACK_UDP_STREAM_TIMEOUT}
EOF
}

ensure_nft() {
	command -v "$NFT" >/dev/null 2>&1 && return 0
	[[ "${NFT_INSTALL:-1}" = 1 ]] || die "nft not found and NFT_INSTALL=0"
	warn "nft not found — trying to install nftables"
	if command -v apt-get >/dev/null 2>&1; then
		DEBIAN_FRONTEND=noninteractive apt-get install -y -q nftables >/dev/null 2>&1 || true
	elif command -v dnf >/dev/null 2>&1; then
		dnf install -y nftables >/dev/null 2>&1 || true
	fi
	command -v "$NFT" >/dev/null 2>&1 || die "nft not found and nftables could not be installed — guard NOT applied"
}

# Sockets already bound inside the relay range that coturn does not own stay
# reachable through rule 3's allow-range (the reservation only affects sockets
# opened afterwards). Tell the operator; restarting that process moves it.
stray_sockets() {
	command -v "$SS_BIN" >/dev/null 2>&1 || return 0
	# UDP only: the guard governs UDP relays (coturn runs no-tcp-relay), and a TCP
	# connection that predates the reservation must not turn `status` red.
	"$SS_BIN" -H -uanp 2>/dev/null \
		| awk -v lo="$RELAY_MIN" -v hi="$RELAY_MAX" \
			'{n=split($4,a,":"); p=a[n]+0; if (p>=lo && p<=hi && $0 !~ /"turnserver"/) print}'
}

warn_stray_sockets() {
	local stray
	stray=$(stray_sockets)
	if [[ -n "$stray" ]]; then
		warn "sockets in ${RELAY_MIN}-${RELAY_MAX} not owned by turnserver (restart their process to move it out of the relay range):"
		printf '%s\n' "$stray" >&2
	fi
}

# Union of CURRENT (kernel format: "a-b,c ..."), our relay range and the host ports
# (HOST_PORTS, empty unless parse_host_ports ran), as the sorted, merged "a-b,c-d" list
# the kernel accepts. Pure: the sysctl is never clobbered with just our range when
# something else already reserved ports.
merge_ports() { _ports_awk merge "$1" "${RELAY_MIN}-${RELAY_MAX}${HOST_PORTS:+,${HOST_PORTS}}" 0 0; }

# reserved_covers CURRENT LO HI: does the reserved list CURRENT cover all of LO..HI?
reserved_covers() { [[ $(_ports_awk covers "$1" "" "$2" "$3") == yes ]]; }
reserved_covers_relay() { reserved_covers "$1" "$RELAY_MIN" "$RELAY_MAX"; }

# One interval engine for both: mode "merge" prints the union of CURRENT and EXTRA;
# mode "covers" prints yes|no for "CURRENT alone covers LO..HI".
_ports_awk() {
	local mode="$1" cur="$2" extra="$3"
	printf '%s,%s\n' "$cur" "$extra" | awk -v mode="$mode" -v rlo="$4" -v rhi="$5" '
		{ n = split($0, tok, /[ ,\t]+/); c = 0
		  for (i = 1; i <= n; i++) {
			if (tok[i] == "") continue
			if (split(tok[i], ab, "-") == 2) { lo = ab[1] + 0; hi = ab[2] + 0 } else { lo = tok[i] + 0; hi = lo }
			c++; L[c] = lo; H[c] = hi
		  }
		  if (c == 0) { print (mode == "covers" ? "no" : ""); exit }
		  for (i = 2; i <= c; i++) { l = L[i]; h = H[i]; j = i - 1
			while (j >= 1 && L[j] > l) { L[j+1] = L[j]; H[j+1] = H[j]; j-- }
			L[j+1] = l; H[j+1] = h }
		  out = ""; cl = L[1]; ch = H[1]; cov = 0
		  for (i = 2; i <= c; i++) {
			if (L[i] <= ch + 1) { if (H[i] > ch) ch = H[i] }
			else { if (cl <= rlo && ch >= rhi) cov = 1
				out = out (out == "" ? "" : ",") (cl == ch ? cl : cl "-" ch); cl = L[i]; ch = H[i] }
		  }
		  if (cl <= rlo && ch >= rhi) cov = 1
		  out = out (out == "" ? "" : ",") (cl == ch ? cl : cl "-" ch)
		  print (mode == "covers" ? (cov ? "yes" : "no") : out) }'
}

# This host's OWN relay address as coturn.conf declares it: `relay-ip=` if set, else
# the private half of `external-ip=PUBLIC/PRIVATE` (NAT'd edge). Empty on a
# public-NIC edge. It is the ONE address coturn may be allowed to relay to.
conf_own_addr() {
	awk -F= '
		$1 == "relay-ip" { r = $2 }
		$1 == "external-ip" { if (split($2, a, "/") == 2) e = a[2] }
		END { print (r != "" ? r : e) }' "$1" 2>/dev/null || true
}

# Is ADDR configured on a local interface right now? The "own relay address" comes
# from the conf (or STATE), which can be stale (re-IP, a carried-over value, the wrong
# NIC picked). Allowing coturn to relay to a NON-local address is not covered by the
# nft guard (it only matches `fib daddr type local`): it would be SSRF to every UDP
# port on that host, reported green. Fails closed: no `ip`, or no match -> not local.
addr_is_local() {
	command -v "$IP_BIN" >/dev/null 2>&1 || return 1
	"$IP_BIN" -o addr show 2>/dev/null | awk -v a="$1" '
		{ for (i = 1; i <= NF; i++) if ($i == "inet" || $i == "inet6") { x = $(i + 1); sub(/\/.*/, "", x); if (x == a) f = 1 } }
		END { exit !f }'
}

# Candidate own addresses the conf declares: relay-ip= and the private half of
# external-ip= (one per line). Every one of them must be a local address.
conf_candidate_addrs() {
	awk -F= '
		$1 == "relay-ip" && $2 != "" { print $2 }
		$1 == "external-ip" { if (split($2, a, "/") == 2 && a[2] != "") print a[2] }' "$1" 2>/dev/null || true
}

# Rewrite the LIVE coturn.conf to the guard's contract:
#   * min-port/max-port = RELAY_MIN/RELAY_MAX (appended if absent — coturn's default
#     is 49152-65535);
#   * allowed-peer-ip: EXACTLY ONE line, this host's own relay address (conf_own_addr),
#     kept in place if already there, else emitted after relay-ip=/external-ip=; every
#     other allowed-peer-ip is dropped (a second local address such as a secondary
#     private IP is not a relay address and is not needed; a non-local one would be
#     SSRF the nft guard, which only covers local addresses, cannot stop). Deleting the own address too
#     was the v0.16.29 regression: denied-peer-ip 10.0.0.0/8 then blocks coturn's own
#     relay address and same-edge relaying fails with 403 Forbidden IP. No own address
#     (public-NIC edge) -> none; an own address that is NOT configured on a local
#     interface is stale: no allowed-peer-ip at all, loudly (fail closed);
#   * mode 0600 (the file carries static-auth-secret).
# Every other line (static-auth-secret x1..2, cert paths, ...) passes through
# untouched; no content is ever printed. Atomic (temp file in the same dir cloned
# with cp -p so ownership survives, then rename) and idempotent (an unchanged result
# is not renamed in). Sets CONF_CHANGED=1 only on a CONTENT change (a mode fix alone
# needs no coturn restart).
migrate_conf() {
	CONF_CHANGED=0
	[[ -f "$COTURN_CONF" ]] || return 0
	local tmp own anchor haveown mode
	own=$(conf_own_addr "$COTURN_CONF")
	if [[ -n "$own" ]] && ! addr_is_local "$own"; then
		warn "${COTURN_CONF}: relay address '${own}' is NOT a local address on this host (stale conf/STATE, re-IP?) - allowed-peer-ip dropped, same-edge relaying stays broken until the conf is corrected (guard status goes red)"
		own=""
	fi
	anchor=external-ip
	if awk -F= '$1 == "relay-ip" { f = 1 } END { exit !f }' "$COTURN_CONF"; then anchor=relay-ip; fi
	haveown=0
	if [[ -n "$own" ]] && awk -v o="allowed-peer-ip=$own" '$0 == o { f = 1 } END { exit !f }' "$COTURN_CONF"; then haveown=1; fi
	tmp=$(mktemp "${COTURN_CONF}.XXXXXX") || { warn "cannot create a temp file next to ${COTURN_CONF}; conf not migrated"; return 1; }
	if ! cp -p "$COTURN_CONF" "$tmp" 2>/dev/null; then rm -f "$tmp"; warn "cannot clone ${COTURN_CONF} attributes; conf not migrated"; return 1; fi
	if ! awk -v lo="$RELAY_MIN" -v hi="$RELAY_MAX" -v own="$own" -v anchor="$anchor" -v haveown="$haveown" '
		/^allowed-peer-ip=/ {
			if (own != "" && !kept && $0 == "allowed-peer-ip=" own) { kept = 1; print }
			next }
		/^min-port=/ { if (!m) print "min-port=" lo; m = 1; next }
		/^max-port=/ { if (!x) print "max-port=" hi; x = 1; next }
		{ print
		  if (own != "" && !haveown && !emitted && index($0, anchor "=") == 1) { print "allowed-peer-ip=" own; emitted = 1 } }
		END { if (!m) print "min-port=" lo; if (!x) print "max-port=" hi
		      if (own != "" && !haveown && !emitted) print "allowed-peer-ip=" own }' "$COTURN_CONF" > "$tmp"; then
		rm -f "$tmp"; warn "awk failed migrating ${COTURN_CONF}; conf not migrated"; return 1
	fi
	mode=$(stat -c %a "$COTURN_CONF" 2>/dev/null || stat -f %Lp "$COTURN_CONF" 2>/dev/null || true)
	if cmp -s "$COTURN_CONF" "$tmp"; then
		rm -f "$tmp"
		if [[ "$mode" != 600 ]]; then chmod 0600 "$COTURN_CONF" && log "set ${COTURN_CONF} mode 0600 (was ${mode:-unknown}; it carries static-auth-secret)"; fi
		return 0
	fi
	chmod 0600 "$tmp"
	mv -f "$tmp" "$COTURN_CONF" || { rm -f "$tmp"; warn "could not replace ${COTURN_CONF}"; return 1; }
	CONF_CHANGED=1
	log "migrated ${COTURN_CONF}: relay range ${RELAY_MIN}-${RELAY_MAX}, allowed-peer-ip limited to this host's own address${own:+ (${own})}, mode 0600 (secrets untouched)"
}

# The bind-mounted coturn.conf is a single-file mount: a rename gives it a new
# inode that a RUNNING container never sees, so a changed conf needs a restart.
# Best effort and only when docker is up with the container present (at boot the
# guard runs before docker and there is nothing to restart).
restart_coturn() {
	command -v "$DOCKER_BIN" >/dev/null 2>&1 || return 0
	local id
	id=$(tmo 15 "$DOCKER_BIN" ps -q --filter 'name=^oxpulse-partner-coturn$' 2>/dev/null || true)
	[[ -n "$id" ]] || return 0
	if tmo 90 "$DOCKER_BIN" restart oxpulse-partner-coturn >/dev/null 2>&1; then
		log "restarted oxpulse-partner-coturn to load the migrated coturn.conf"
	else
		warn "could not restart oxpulse-partner-coturn — it keeps the old config until recreated (docker compose up -d --force-recreate coturn)"
	fi
}

tmo() { # tmo SECONDS CMD... — timeout(1) where it exists (absent on macOS test hosts)
	if command -v timeout >/dev/null 2>&1; then timeout "$@"; else shift; "$@"; fi
}

# --- firewall: relay range must equal the conf, always ----------------------------
# firewalld 1.x COALESCES: add-port of a range already covered by an existing entry is
# a no-op (WARNING ALREADY_ENABLED, nothing added) and remove-port removes only an
# EXACT entry. So "add the narrow range first, then remove 49152-65535" - the order
# this function used to have - adds nothing and then deletes the only entry: the box
# is left with NO relay range, exit 0, and a log line that claims the opposite
# (node-a, 2026-10-12 09:30:48 UTC). Therefore: remove the legacy entry FIRST, add the
# narrow one, VERIFY it is in force in BOTH scopes, and put the legacy entry back if
# it is not. A relay range that is too wide beats one that is absent.

# fw_ports SCOPE - allowed port entries of zone public, one per line. SCOPE is
# "--permanent" or "" (runtime).
fw_ports() { # shellcheck disable=SC2086
	"$FIREWALL_CMD" $1 --zone=public --list-ports 2>/dev/null | tr ' ' '\n' | awk 'NF'
}

# fw_range_in_force SCOPE LO-HI - yes if some udp entry in SCOPE covers LO-HI.
fw_range_in_force() {
	fw_ports "$1" | awk -v want="$2" '
		BEGIN { split(want, w, "-"); wl = w[1] + 0; wh = w[2] + 0 }
		$0 ~ /\/udp$/ { e = $0; sub(/\/udp$/, "", e)
			if (split(e, r, "-") == 2) { l = r[1] + 0; h = r[2] + 0 } else { l = e + 0; h = l }
			if (l <= wl && h >= wh) f = 1 }
		END { exit !f }'
}

# fw_has_exact SCOPE LO-HI - the entry itself (not just coverage) exists.
fw_has_exact() { fw_ports "$1" | grep -qx -- "$2/udp"; }

# fw_set SCOPE ACTION LO-HI - ACTION is add|remove. Failures are not fatal here
# (an absent/ALREADY_ENABLED entry is normal); the caller verifies the END STATE.
fw_set() { # shellcheck disable=SC2086
	"$FIREWALL_CMD" $1 --zone=public "--$2-port=$3/udp" >/dev/null 2>&1 || true
}

# The relay range coturn.conf declares (what coturn will actually bind). No conf on
# this host -> the guard's own range; a conf WITHOUT the directive -> coturn's own
# default (the legacy range), which is what it will really use.
conf_relay_range() {
	local lo="" hi=""
	[[ -f "$COTURN_CONF" ]] || { printf '%s-%s' "$RELAY_MIN" "$RELAY_MAX"; return 0; }
	lo=$(awk -F= '$1 == "min-port" {v = $2} END {print v}' "$COTURN_CONF" 2>/dev/null || true)
	hi=$(awk -F= '$1 == "max-port" {v = $2} END {print v}' "$COTURN_CONF" 2>/dev/null || true)
	[[ "$lo" =~ ^[0-9]+$ ]] || lo=${LEGACY_RELAY_RANGE%-*}
	[[ "$hi" =~ ^[0-9]+$ ]] || hi=${LEGACY_RELAY_RANGE#*-}
	printf '%s-%s' "$lo" "$hi"
}

# firewalld: make WANT (LO-HI) allowed in both scopes. When WANT is narrower than the
# legacy range, the legacy entry is retired - and only kept retired if WANT is then
# verifiably in force. Returns 1 (loudly) when the end state is not WANT.
fw_converge_firewalld() {
	local want="$1" scope retired=0
	# Per scope, remove-legacy + add-want are ONE firewall-cmd call (options apply in
	# order), so the window with no entry is as short as firewalld allows. Verified after
	# BOTH scopes: a half-applied state (permanent ok, runtime not) is a failure too.
	for scope in --permanent ""; do
		if [[ "$want" != "$LEGACY_RELAY_RANGE" ]] && fw_has_exact "$scope" "$LEGACY_RELAY_RANGE"; then
			retired=1
			# shellcheck disable=SC2086
			"$FIREWALL_CMD" $scope --zone=public "--remove-port=${LEGACY_RELAY_RANGE}/udp" "--add-port=${want}/udp" >/dev/null 2>&1 || true
		fi
		fw_range_in_force "$scope" "$want" || fw_set "$scope" add "$want"
	done
	if fw_range_in_force --permanent "$want" && fw_range_in_force "" "$want"; then
		[[ "$retired" = 1 ]] && log "firewalld: legacy ${LEGACY_RELAY_RANGE}/udp retired, ${want}/udp in force (permanent + runtime)"
		return 0
	fi
	if [[ "$retired" = 1 ]]; then
		for scope in --permanent ""; do fw_set "$scope" add "$LEGACY_RELAY_RANGE"; done
		# Verify, do not assume: the restore is the same kind of call that just failed.
		if ! { fw_range_in_force --permanent "$LEGACY_RELAY_RANGE" && fw_range_in_force "" "$LEGACY_RELAY_RANGE"; }; then
			warn "firewalld: restore FAILED - neither ${want}/udp nor legacy ${LEGACY_RELAY_RANGE}/udp is in force in both scopes; inbound relay media is BLOCKED - fix zone public and re-run 'coturn-guard apply'"
			return 1
		fi
		warn "firewalld: could not put ${want}/udp in force in both scopes - legacy ${LEGACY_RELAY_RANGE}/udp RESTORED (too wide beats closed); fix the zone and re-run 'coturn-guard apply'"
	else
		warn "firewalld: ${want}/udp is NOT allowed in zone public (permanent or runtime) - inbound relay media is blocked"
	fi
	return 1
}

# ufw_active: ufw is installed AND enabled. An inactive ufw stores rules it does not
# enforce and `ufw status` lists none, so there is nothing to converge or verify.
ufw_active() {
	command -v "$UFW_BIN" >/dev/null 2>&1 || return 1
	local first; first=$("$UFW_BIN" status 2>/dev/null | head -n1 || true)
	[[ "$first" == "Status: active"* ]]
}

# ufw does not coalesce (rules are textual), so the narrow rule is added first and
# the legacy one is deleted only once the narrow one is listed.
# ufw_allows_in STATUS RULE - exit 0 iff `ufw status` text STATUS lists an inbound ALLOW
# of RULE (e.g. 49152:49999/udp) from Anywhere. A line that merely CONTAINS the rule does
# not count: `DENY`, `REJECT`, `LIMIT`, `ALLOW OUT` and source-restricted ALLOWs do not
# open the range for relay media. Real `ufw status` lines:
#   49152:49999/udp            ALLOW       Anywhere
#   49152:49999/udp            ALLOW IN    Anywhere
#   49152:49999/udp (v6)       ALLOW       Anywhere (v6)
#   49152:49999/udp            ALLOW OUT   Anywhere on eth0     <- not inbound
ufw_allows_in() {
	awk -v rule="$2" '
		$1 == rule { i = 2; if ($i == "(v6)") i++
			if ($i == "ALLOW") { i++; if ($i == "IN") i++
				if ($i == "Anywhere") f = 1 } }
		END { exit !f }' <<<"$1"
}

fw_converge_ufw() {
	local want="$1" ufw_want="${1/-/:}" ufw_legacy="${LEGACY_RELAY_RANGE/-/:}" st
	st=$("$UFW_BIN" status 2>/dev/null || true)
	if ! ufw_allows_in "$st" "${ufw_want}/udp"; then
		"$UFW_BIN" allow "${ufw_want}/udp" >/dev/null 2>&1 || true
		st=$("$UFW_BIN" status 2>/dev/null || true)
	fi
	ufw_allows_in "$st" "${ufw_want}/udp" \
		|| { warn "ufw: ${ufw_want}/udp is NOT allowed (inbound) - inbound relay media is blocked"; return 1; }
	if [[ "$want" != "$LEGACY_RELAY_RANGE" ]] && ufw_allows_in "$st" "${ufw_legacy}/udp"; then
		"$UFW_BIN" --force delete allow "${ufw_legacy}/udp" >/dev/null 2>&1 \
			&& log "ufw: legacy ${ufw_legacy}/udp removed, ${ufw_want}/udp allowed"
	fi
	return 0
}

# firewall-sync: the firewall's relay range = the range coturn.conf declares.
# Idempotent; silent on a node with no active firewall. Run by `apply` (after the
# conf migration) and by upgrade.sh after ANY rollback, because a rollback leaves the
# migrated conf in place and restores an older guard that may not do this itself.
cmd_firewall_sync() {
	local want rc=0; want=$(conf_relay_range)
	if command -v "$FIREWALL_CMD" >/dev/null 2>&1 && "$FIREWALL_CMD" --state >/dev/null 2>&1; then
		fw_converge_firewalld "$want" || rc=1
	fi
	if ufw_active; then
		fw_converge_ufw "$want" || rc=1
	elif command -v "$UFW_BIN" >/dev/null 2>&1; then
		log "ufw is installed but inactive: no host firewall to manage for ${want}/udp"
	fi
	return "$rc"
}

cmd_apply() {
	local sfu_port; sfu_port=$(resolve_sfu_port)
	# The remote half is optional and must never cost the local half. A data file that
	# fails validation (FILE:LINE on stderr) or that nft rejects makes the remote half
	# UNUSABLE, not the whole apply: the local rules still load (restart = ExecStop
	# deletes the table, so a dying apply would leave coturn with no guard at all), the
	# loaded table is left untouched on a reload (last good remote rules stay), the
	# legacy table is NOT removed, and apply exits non-zero at the end so the unit
	# fails and check_22 stays red until the file is fixed.
	local remote_failed=0 host_failed=0
	# Host ports, same rule: an invalid file never costs the relay reservation.
	if ! parse_host_ports; then
		host_failed=1
		warn "invalid ${HOST_PORTS_CONF}: host service ports NOT reserved (relay range still reserved)"
	fi
	if ! parse_deputy_conf; then
		remote_failed=1
		warn "invalid ${DEPUTY_CONF}: remote half NOT applied (local guard still loaded)"
	fi
	ensure_nft
	# conf first: a guard that already drops relays outside the range must never
	# meet a coturn still allocating in the old 49152-65535.
	migrate_conf || true
	deputy_finalize   # own relay address is read from the (just migrated) conf
	local rules; rules=$(render_ruleset "$sfu_port")
	# Validate first so a bad ruleset fails the unit without touching a loaded table.
	if ! printf '%s\n' "$rules" | "$NFT" -c -f -; then
		(( DEPUTY_ON )) || die "nft rejected the generated ruleset; nothing changed"
		remote_failed=1
		warn "nft rejected the ruleset with the remote half (${DEPUTY_CONF}): remote half NOT applied (local guard still loaded)"
		DEPUTY_ON=0
		rules=$(render_ruleset "$sfu_port")
		printf '%s\n' "$rules" | "$NFT" -c -f - || die "nft rejected the generated ruleset; nothing changed"
	fi
	local legacy_present=0
	if (( DEPUTY_ON )) && "$NFT" list table inet "${LEGACY_DEPUTY_TABLE}" >/dev/null 2>&1; then legacy_present=1; fi
	if (( remote_failed )) && "$NFT" list table inet "${TABLE}" >/dev/null 2>&1; then
		warn "table inet ${TABLE} is already loaded: leaving it untouched (last good rules stay)"
	else
		printf '%s\n' "$rules" | "$NFT" -f - || die "nft failed to load the ruleset"
	fi

	install -d -m 0755 "$SYSCTL_DIR"
	local tmp; tmp=$(mktemp "${SYSCTL_FILE}.XXXXXX")
	render_sysctl > "$tmp"
	chmod 0644 "$tmp"
	mv -f "$tmp" "$SYSCTL_FILE"
	# -w per key (not -p): the conntrack key exists only once nf_conntrack is
	# loaded (the nft ct rule above loads it), and one absent key must not skip
	# the reservation.
	local cur merged
	cur=$(cat "$RESERVED_PORTS_FILE" 2>/dev/null || true)
	merged=$(merge_ports "$cur")
	"$SYSCTL_BIN" -q -w "net.ipv4.ip_local_reserved_ports=${merged}" \
		|| die "could not reserve ${RELAY_MIN}-${RELAY_MAX}${HOST_PORTS:+ and ${HOST_PORTS}} from the ephemeral pool"
	"$SYSCTL_BIN" -q -w "net.netfilter.nf_conntrack_udp_timeout_stream=${CONNTRACK_UDP_STREAM_TIMEOUT}" \
		|| warn "could not set nf_conntrack_udp_timeout_stream (nf_conntrack not loaded?); sysctl.d applies it at next boot"
	warn_stray_sockets
	# The nft table above is already loaded: the guard's security function does not
	# depend on the inbound firewall, so a firewall-sync failure never fails `apply`
	# (it stays visible: warn above + `status` / check_22 (d) while the range is missing).
	cmd_firewall_sync || warn "relay firewall range not in force (see above); guard status (check_22) reports it until fixed"
	[[ "$CONF_CHANGED" = 1 ]] && restart_coturn
	local remote="off (no ${DEPUTY_CONF})"
	if (( remote_failed )); then
		remote="FAILED (${DEPUTY_CONF} unusable)"
	elif (( DEPUTY_ON )); then
		remote="on (rules $(deputy_rule_ids); hash ${DEPUTY_HASH}; legacy table inet ${LEGACY_DEPUTY_TABLE} $( (( legacy_present )) && echo removed || echo "not present"))"
	fi
	local host="${HOST_PORTS:-none}"
	(( host_failed )) && host="FAILED (${HOST_PORTS_CONF} unusable)"
	log "applied: table inet ${TABLE} (uid ${COTURN_UID}, sfu udp ${sfu_port}, relay ${RELAY_MIN}-${RELAY_MAX}, host ports ${host}, remote half ${remote})"
	(( remote_failed || host_failed )) && return 1
	return 0
}

cmd_remove() {
	"$NFT" delete table inet "${TABLE}" 2>/dev/null || true
	log "removed table inet ${TABLE} (sysctl.d file left in place)"
}

# relay_firewall_in_force: exit 0 when the active firewall allows the conf's relay range
# (or none is active); otherwise say what is missing on stderr and exit 1.
relay_firewall_in_force() {
	local want; want=$(conf_relay_range)
	if command -v "$FIREWALL_CMD" >/dev/null 2>&1 && "$FIREWALL_CMD" --state >/dev/null 2>&1; then
		fw_range_in_force --permanent "$want" || { echo "firewalld zone public: ${want}/udp not allowed (permanent) - inbound relay media is blocked" >&2; return 1; }
		fw_range_in_force "" "$want" || { echo "firewalld zone public: ${want}/udp not allowed (runtime) - inbound relay media is blocked" >&2; return 1; }
	fi
	if ufw_active; then
		local st; st=$("$UFW_BIN" status 2>/dev/null || true)
		{ ufw_allows_in "$st" "${want/-/:}/udp" || ufw_allows_in "$st" "${LEGACY_RELAY_RANGE/-/:}/udp"; } \
			|| { echo "ufw: ${want/-/:}/udp not allowed - inbound relay media is blocked" >&2; return 1; }
	fi
	return 0
}

# deputy_status CHAIN - CHAIN is `nft list chain` output. Prints one line on stdout.
# off     : no data file and no remote rule loaded (rc 0)
# in force: the loaded remote rules are exactly the ones the data file renders to, in
#           order (r2 before r1), and the legacy table is gone (rc 0)
# drifted : anything else - file present but a rule missing/stale/reordered, rules
#           loaded with the file gone, legacy table still loaded, or an invalid file (rc 1)
deputy_status() {
	local chain="$1" want have
	parse_deputy_conf || return 1
	have=$(grep -oE 'comment "(coturn-deputy [^"]*|'"${COMMENT_R1}"')"' <<<"$chain" || true)
	if (( ! DEPUTY_ON )); then
		if grep -qF 'comment "coturn-deputy ' <<<"$chain"; then
			echo "remote half DRIFTED: deputy rules are loaded but ${DEPUTY_CONF} is absent (apply removes them)" >&2; return 1
		fi
		echo "remote half: off (no ${DEPUTY_CONF})"; return 0
	fi
	deputy_finalize
	want=$(render_ruleset "$(resolve_sfu_port)" | grep -oE 'comment "(coturn-deputy [^"]*|'"${COMMENT_R1}"')"' || true)
	if [[ "$have" != "$want" ]]; then
		echo "remote half DRIFTED: loaded rule comments differ from what ${DEPUTY_CONF} renders to (rule missing, stale, or r2 not before r1); loaded: $(tr '\n' ' ' <<<"$have") expected: $(tr '\n' ' ' <<<"$want")" >&2
		return 1
	fi
	if "$NFT" list table inet "${LEGACY_DEPUTY_TABLE}" >/dev/null 2>&1; then
		echo "remote half DRIFTED: legacy table inet ${LEGACY_DEPUTY_TABLE} is still loaded next to inet ${TABLE} (apply removes it)" >&2; return 1
	fi
	echo "remote half: in force (rules $(deputy_rule_ids); hash ${DEPUTY_HASH})"
}

# Exit 0 iff the guard is in force: table loaded with the drop rule for the
# fixed uid, and the relay range reserved. Failures are explained on stderr; success
# prints one line about the remote half on stdout (the healthcheck probes discard it).
cmd_status() {
	local chain reserved pid uid_line f
	command -v "$NFT" >/dev/null 2>&1 || { echo "nft missing" >&2; return 1; }
	chain=$("$NFT" list chain inet "${TABLE}" output 2>/dev/null) \
		|| { echo "table inet ${TABLE} not loaded" >&2; return 1; }
	grep -q "meta skuid ${COTURN_UID} .*drop" <<<"$chain" \
		|| { echo "table inet ${TABLE} has no drop rule for uid ${COTURN_UID}" >&2; return 1; }
	# (e) the remote half (coturn-deputy.conf): in force / off / drifted.
	deputy_status "$chain" || return 1
	reserved=$(cat "$RESERVED_PORTS_FILE" 2>/dev/null || true)
	reserved_covers_relay "$reserved" \
		|| { echo "relay range ${RELAY_MIN}-${RELAY_MAX} not reserved (got '${reserved}')" >&2; return 1; }
	# (e2) the host's own service ports (host-reserved-ports.conf), each one reserved.
	parse_host_ports || return 1
	local spec
	for spec in ${HOST_PORTS//,/ }; do
		reserved_covers "$reserved" "${spec%-*}" "${spec#*-}" \
			|| { echo "host port ${spec} (${HOST_PORTS_CONF}) not reserved (got '${reserved}')" >&2; return 1; }
	done

	# (a) the RUNNING turnserver must be the uid the table matches: a guard keyed on
	# 58731 protects nothing while coturn still runs as root (old image) or as any
	# other uid. Read /proc directly (host pid namespace sees container processes);
	# no docker exec. No turnserver running = nothing to be wrong about.
	for pid in $("$PGREP_BIN" -x turnserver 2>/dev/null || true); do
		uid_line=$(awk '/^Uid:/ {print $2 " " $3}' "${PROC_DIR}/${pid}/status" 2>/dev/null || true)
		[[ "$uid_line" == "${COTURN_UID} ${COTURN_UID}" ]] \
			|| { echo "turnserver pid ${pid} runs as uid '${uid_line:-unknown}', the table matches ${COTURN_UID}" >&2; return 1; }
	done

	# (b) the deployed conf's relay range must be the one the guard allows and the
	# kernel reserves. Absent directive = coturn's default 49152-65535 = a mismatch.
	if [[ -f "$COTURN_CONF" ]]; then
		for f in min max; do
			local want have
			[[ $f == min ]] && want=$RELAY_MIN || want=$RELAY_MAX
			have=$(awk -F= -v k="${f}-port" '$1 == k {v = $2} END {print v}' "$COTURN_CONF" 2>/dev/null || true)
			[[ "$have" == "$want" ]] \
				|| { echo "${COTURN_CONF}: ${f}-port='${have:-<default>}', the guard range needs ${want}" >&2; return 1; }
		done
	fi

	# (b2) allowed-peer-ip must be exactly this host's own relay address when it has one
	# (missing -> coturn's 10/8 deny blocks same-edge relaying, 403 Forbidden IP) and
	# nothing else (any other address is an unneeded allowance; a non-local one is SSRF
	# the nft guard does not cover), and that address must be LOCAL (a stale one is SSRF).
	if [[ -f "$COTURN_CONF" ]]; then
		local own allowed cand
		for cand in $(conf_candidate_addrs "$COTURN_CONF"); do
			addr_is_local "$cand" \
				|| { echo "${COTURN_CONF}: relay address '${cand}' is not a local address on this host (stale conf/STATE?) - allowing it would be SSRF to that host" >&2; return 1; }
		done
		own=$(conf_own_addr "$COTURN_CONF")
		allowed=$(awk '/^allowed-peer-ip=/' "$COTURN_CONF" 2>/dev/null || true)
		if [[ -n "$own" ]]; then
			[[ "$allowed" == "allowed-peer-ip=${own}" ]] \
				|| { echo "${COTURN_CONF}: allowed-peer-ip must be exactly 'allowed-peer-ip=${own}' (this host's relay address); same-edge relaying is broken otherwise" >&2; return 1; }
		else
			[[ -z "$allowed" ]] || { echo "${COTURN_CONF}: allowed-peer-ip present but this edge has no private relay address" >&2; return 1; }
		fi
	fi

	# (d) the ACTIVE host firewall must let the conf's relay range in, or inbound relay
	# media is dropped while everything else reads green (node-a 2026-10-12). Skipped when
	# neither firewalld nor ufw is active.
	relay_firewall_in_force || return 1

	# (c) a foreign socket inside the relay range is reachable through the allow-range.
	local stray; stray=$(stray_sockets)
	[[ -z "$stray" ]] || { echo "non-turnserver socket(s) inside ${RELAY_MIN}-${RELAY_MAX}" >&2; return 1; }
}

case "${1:-apply}" in
	apply)  cmd_apply ;;
	remove) cmd_remove ;;
	status) cmd_status ;;
	firewall-sync) cmd_firewall_sync ;;
	migrate-conf) migrate_conf ;;                     # test seam: conf migration only
	merge-ports) merge_ports "${2:-}" ;;                # test seam: pure
	render) parse_deputy_conf || exit 1; deputy_finalize; render_ruleset "$(resolve_sfu_port)" ;;   # test / review seam: no side effects
	*) echo "usage: ${0##*/} [apply|remove|status|render|firewall-sync|migrate-conf|merge-ports LIST]" >&2; exit 2 ;;
esac
