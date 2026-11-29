#!/usr/bin/env bash
# relay/relay-lib.sh — helpers for the relay-only node profile (install-relay.sh).
#
# A relay-only node runs coturn and nothing else. It holds exactly one TURN
# credential, its own per-node secret, and never registers with the backend.
#
# Requires (caller): log warn die. Sourced, not executed.
# Test seams: PREFIX_ETC (default /etc/oxpulse-partner-edge).

RELAY_PREFIX_ETC="${PREFIX_ETC:-/etc/oxpulse-partner-edge}"
RELAY_PREFIX_LIB="${PREFIX_LIB:-/var/lib/oxpulse-partner-edge}"

# Environment variables that carry material a relay-only node must never hold.
RELAY_FORBIDDEN_ENV=(
	SIGNALING_SFU_SECRET signaling_sfu_secret
	TURN_PARTNER_LEGACY TURN_CENTRAL_SECRET TURN_SECRET
	ROOM_HMAC_KEY
	OXPULSE_SERVICE_TOKEN
)
# Files the full register/install path leaves behind. Any of them present means
# this host is (or was) a full partner edge, not a relay-only node.
RELAY_FORBIDDEN_FILES=(
	node-config.json token .env reality.priv awg-private.key sfu-signing-key
	xray.env ghcr.token docker-compose.yml Caddyfile cross-probe-token
)
# Text that must not appear in any file under the prefix.
RELAY_FORBIDDEN_TEXT='signaling_sfu_secret|SIGNALING_SFU_SECRET|TURN_PARTNER_LEGACY|TURN_CENTRAL_SECRET|ROOM_HMAC_KEY|REALITY_[A-Z_]+'

# relay_assert_no_registration_material — fail closed. Prints names only, never values.
relay_assert_no_registration_material() {
	local v f hit=()
	for v in "${RELAY_FORBIDDEN_ENV[@]}"; do
		[[ -z "${!v:-}" ]] || hit+=("env ${v}")
	done
	while IFS= read -r v; do
		[[ -n "$v" ]] && hit+=("env ${v%%=*}")
	done < <(env | grep -E '^REALITY_[A-Z_]*=.' || true)
	for f in "${RELAY_FORBIDDEN_FILES[@]}"; do
		[[ ! -e "${RELAY_PREFIX_ETC}/${f}" ]] || hit+=("file ${RELAY_PREFIX_ETC}/${f}")
	done
	[[ ! -e "${RELAY_PREFIX_LIB}" ]] || hit+=("dir ${RELAY_PREFIX_LIB} (full-edge state)")
	if [[ -d "${RELAY_PREFIX_ETC}" ]]; then
		# -D skip: a FIFO or device inside the prefix must never block this gate (a blocking open() would hang it)
		while IFS= read -r f; do
			[[ -n "$f" ]] && hit+=("secret name inside ${f}")
		done < <(grep -rIlE -D skip "${RELAY_FORBIDDEN_TEXT}" "${RELAY_PREFIX_ETC}" 2>/dev/null || true)
	fi
	if ((${#hit[@]})); then
		printf '  - %s\n' "${hit[@]}" >&2
		die "relay-only refused: registration/partner material present (listed above). A relay-only node must hold only its own node-secret. Use a clean host, or remove the items if this host is being repurposed."
	fi
}

# Public inbound ports of a relay-only node (SSH is handled separately, from
# the live sshd config), "<proto> <port-or-range>".
# 80/tcp is for ACME HTTP-01 only: nothing listens on it between renewals.
# TURNS is TCP 443; DTLS is disabled, so there is no udp 443 rule.
# The UDP relay range is opened explicitly: without it cross-TURN cascade
# packets and RFC 7675 consent traffic die at INPUT (silent mid-call drops).
relay_firewall_rules() {
	cat <<'RULES'
tcp 80
tcp 443
tcp 3478
udp 3478
udp 49152:65535
RULES
}

# relay_ssh_port — the port sshd actually listens on (first `port` of sshd -T).
relay_ssh_port() {
	local p
	p=$("${SSHD:-sshd}" -T 2>/dev/null | awk '$1=="port"{print $2; exit}')
	[[ "$p" =~ ^[0-9]+$ ]] || die "cannot determine the sshd port from 'sshd -T'; refusing to touch the firewall"
	printf '%s' "$p"
}

# relay_ufw_ssh_rule_exists <port> — a pre-existing source-restricted rule for
# the ssh port is kept as is; only if there is no rule at all do we open it.
relay_ufw_ssh_rule_exists() {
	ufw status 2>/dev/null | awk -v p="$1" '
		$1 == p || $1 == p "/tcp" { found=1 }
		END { exit(found ? 0 : 1) }'
}

# relay_firewall_apply — ufw (Debian family) or firewalld, detected by the
# shared lib/firewall-lib.sh. Default deny + the relay rule set; no SFU/AWG/mesh
# rules. ufw is NOT reset: existing rules (notably a source-restricted ssh rule)
# are preserved, and anything else already allowed is reported.
relay_firewall_apply() {
	local tool proto port ssh
	ssh=$(relay_ssh_port)
	tool=$(_firewall_detect_tool)
	case "$tool" in
		ufw|ufw-install)
			if [[ "$tool" == ufw-install ]]; then
				DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ufw
			fi
			grep -qE '^IPV6=yes' "${UFW_DEFAULT:-/etc/default/ufw}" 2>/dev/null \
				|| die "ufw: IPV6=yes is required in ${UFW_DEFAULT:-/etc/default/ufw} (otherwise IPv6 stays unfiltered)"
			ufw default deny incoming >/dev/null
			ufw default allow outgoing >/dev/null
			ufw default deny routed >/dev/null
			if relay_ufw_ssh_rule_exists "$ssh"; then
				log "[relay] ufw: keeping the existing rule for ssh port ${ssh}"
			else
				ufw allow "${ssh}/tcp" comment 'oxpulse-relay ssh' >/dev/null
			fi
			while read -r proto port; do
				ufw allow "${port}/${proto}" comment 'oxpulse-relay' >/dev/null
			done < <(relay_firewall_rules)
			ufw --force enable >/dev/null
			;;
		firewalld)
			firewall-cmd --permanent --add-port="${ssh}/tcp" >/dev/null
			while read -r proto port; do
				firewall-cmd --permanent --add-port="${port/:/-}/${proto}" >/dev/null
			done < <(relay_firewall_rules)
			firewall-cmd --reload >/dev/null
			;;
		*) die "relay firewall: no supported tool (ufw/firewalld). Apply manually: ssh ${ssh}/tcp; $(relay_firewall_rules | tr '\n' ';')" ;;
	esac
	log "[relay] firewall applied via ${tool} (ssh ${ssh}/tcp)"
}

# relay_assert_relay_range_clean — after the sysctl reservation, long-running
# daemons that already hold a port in the relay range (chrony, resolved) are
# restarted, then any non-turnserver UDP listener still in 49152-65535 fails the
# install (the guard only concerns UDP; a TCP daemon such as sshd on 50022 is fine): the guard's "inside the range means a relay" argument needs it empty.
relay_assert_relay_range_clean() {
	local stray
	systemctl try-restart chrony.service systemd-resolved.service >/dev/null 2>&1 || true
	stray="$(
		"${SS:-ss}" -H -ulnp 2>/dev/null \
			| awk '{n=split($4,a,":"); p=a[n]+0; if (p>=49152 && p<=65535 && $0 !~ /"turnserver"/) print}'
	)"
	if [[ -n "$stray" ]]; then
		printf '%s\n' "$stray" >&2
		die "sockets inside the relay range 49152-65535 are not owned by turnserver (listed above); restart or reconfigure their owners and re-run"
	fi
}

# ---- optional extra TURN secrets (host-local turn-extra-secrets) -----------------
# One more `static-auth-secret=` line per secret, appended to coturn.conf AFTER opec has rendered it
# (the same pattern as relay_append_legacy_directives). Deliberately implemented here and not in opec:
# the upgrader keeps an installed opec that "supports the relay subcommands", so a feature that needed
# a newer opec would take coturn down on the first upgrade that ships it. Bash has no such dependency.
RELAY_EXTRA_SECRETS=() # set by relay_extra_secrets_load

# relay_extra_secrets_load <extra-file> <node-secret-file> — validate the OPTIONAL extra secret file and
# fill RELAY_EXTRA_SECRETS (die on any violation; messages carry the rule and the line NUMBER, never a
# secret). Absent file, an empty file, or a file of only blank/# comment lines = no extra secrets, valid.
# Contract (the node-secret contract): regular file (a symlink or FIFO is refused WITHOUT being opened, so
# nothing can hang), mode exactly 600, one hard link, owned by the user running this, each secret line
# exactly 43 chars of [A-Za-z0-9_-], at most 2 secrets, distinct, and none equal to a node secret.
relay_extra_secrets_load() {
	local f="$1" node="$2" mode uid nlink line n=0 s
	local -a nodelines=()
	RELAY_EXTRA_SECRETS=()
	[[ -e "$f" || -L "$f" ]] || return 0
	[[ ! -L "$f" ]] || die "turn-extra-secrets ${f}: is a symlink (refused)"
	[[ -f "$f" ]] || die "turn-extra-secrets ${f}: not a regular file (refused)"
	read -r mode uid nlink < <(stat -c '%a %u %h' -- "$f") || die "turn-extra-secrets ${f}: cannot stat"
	[[ "$mode" == 600 ]] || die "turn-extra-secrets ${f}: mode ${mode}, want 600"
	[[ "$nlink" == 1 ]] || die "turn-extra-secrets ${f}: ${nlink} hard links, want 1"
	[[ "$uid" == "$(id -u)" ]] || die "turn-extra-secrets ${f}: owner uid ${uid}, want $(id -u)"
	mapfile -t nodelines < "$node"
	while IFS= read -r line || [[ -n "$line" ]]; do
		n=$((n + 1))
		[[ -z "$line" || "$line" == \#* ]] && continue
		[[ "$line" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "turn-extra-secrets ${f}: line ${n} is not exactly 43 chars of [A-Za-z0-9_-]"
		for s in "${nodelines[@]+"${nodelines[@]}"}" "${RELAY_EXTRA_SECRETS[@]+"${RELAY_EXTRA_SECRETS[@]}"}"; do
			[[ "$line" != "$s" ]] || die "turn-extra-secrets ${f}: line ${n} duplicates a node secret or an earlier line"
		done
		RELAY_EXTRA_SECRETS+=("$line")
	done < "$f"
	((${#RELAY_EXTRA_SECRETS[@]} <= 2)) || die "turn-extra-secrets ${f}: ${#RELAY_EXTRA_SECRETS[@]} secrets, at most 2 allowed"
}

# relay_append_extra_secrets <coturn.conf> — one static-auth-secret line per RELAY_EXTRA_SECRETS entry.
# printf is a shell builtin: the secrets never enter argv.
relay_append_extra_secrets() {
	local s
	for s in "${RELAY_EXTRA_SECRETS[@]+"${RELAY_EXTRA_SECRETS[@]}"}"; do
		printf 'static-auth-secret=%s\n' "$s" >> "$1"
	done
}

# relay_extra_secret_fingerprints — "extra secret N: sha256 xxxxxxxx" per RELAY_EXTRA_SECRETS entry
# (comment and blank lines of the file are not secrets). Builtin printf into a pipe, never argv.
relay_extra_secret_fingerprints() {
	local n=0 s
	for s in "${RELAY_EXTRA_SECRETS[@]+"${RELAY_EXTRA_SECRETS[@]}"}"; do
		n=$((n + 1))
		printf 'extra secret %d: sha256 %s\n' "$n" "$(printf '%s' "$s" | sha256sum | cut -c1-8)"
	done
}

# relay_secret_fingerprints <file> — "line N: sha256 xxxxxxxx" per secret line.
# The secret moves through the shell builtin printf into a pipe, never argv.
relay_secret_fingerprints() {
	local n=0 line
	while IFS= read -r line || [[ -n "$line" ]]; do
		n=$((n + 1))
		printf 'secret line %d: sha256 %s\n' "$n" "$(printf '%s' "$line" | sha256sum | cut -c1-8)"
	done < "$1"
}

# ---- coturn generation vs template -----------------------------------------------
# The shipped template is the coturn 4.18 form: 4.18 REJECTS no-dtls / no-tlsv1 /
# no-tlsv1_1 ("Bad configuration format"), while on coturn < 4.18 their absence
# switches DTLS (udp on the TLS port) and TLS 1.0/1.1 ON. So the directives follow
# the binary that will actually run, decided at render time on every start.
RELAY_LEGACY_DIRECTIVES=(no-dtls no-tlsv1 no-tlsv1_1)

# relay_coturn_is_legacy <turnserver> — 0 (legacy) when its --version is below
# 4.18 OR cannot be parsed (fail safe: the extra lines are harmless on <4.18 and
# an unparsable binary is not known to be 4.18).
relay_coturn_is_legacy() {
	local out maj min
	out=$("$1" --version 2>&1) || return 0
	[[ "$out" =~ ([0-9]+)\.([0-9]+)\.[0-9]+ ]] || return 0
	maj="${BASH_REMATCH[1]}"; min="${BASH_REMATCH[2]}"
	if ((maj > 4 || (maj == 4 && min >= 18))); then return 1; fi
	return 0
}

# relay_append_legacy_directives <rendered conf>
relay_append_legacy_directives() {
	local d
	{
		printf '# legacy coturn (< 4.18): DTLS and TLS 1.0/1.1 stay off (added by oxpulse-relay-prestart)\n'
		for d in "${RELAY_LEGACY_DIRECTIVES[@]}"; do printf '%s\n' "$d"; done
	} >> "$1"
}
