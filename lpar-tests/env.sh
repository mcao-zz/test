# Source from other scripts:  . "$(dirname "$0")/env.sh"
# Prefer lab.conf for IFACE/PEER/…; avoid IFACE=… on the sudo line (CLI wins).
# Optional: LAB_CONF=/path/to/other.conf

# sudo's secure_path often omits /usr/local/bin (where iperf3 commonly lives).
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export PATH

# Apply lab.conf only for variables not already set (sudo IFACE=… wins).
_load_lab_conf() {
	local f conf_dir line key val
	conf_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
	f="${LAB_CONF:-$conf_dir/lab.conf}"
	[[ -f "$f" ]] || return 0
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ "$line" =~ ^[[:space:]]*# ]] && continue
		[[ -z "${line//[[:space:]]/}" ]] && continue
		if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
			key="${BASH_REMATCH[1]}"
			val="${BASH_REMATCH[2]}"
			val="${val#\"}"
			val="${val%\"}"
			val="${val#\'}"
			val="${val%\'}"
			# Skip if already set in the environment (including empty intentional?).
			if [[ -z "${!key+x}" ]]; then
				printf -v "$key" '%s' "$val"
				export "$key"
			fi
		fi
	done <"$f"
	# Visible once per shell that sources env.sh
	if [[ -z "${_LAB_CONF_LOADED:-}" ]]; then
		export _LAB_CONF_LOADED=1
		printf '[%s] lab.conf loaded: %s (prefer file; CLI IFACE/PEER overrides — avoid)\n' \
			"$(date '+%H:%M:%S')" "$f"
	fi
}
_load_lab_conf

: "${IFACE:=env9}"
: "${PEER:=}"                          # required for ping/iperf tests
: "${DUT_IP:=}"                        # this LPAR's test IP (optional)
: "${IPERF3:=}"                        # optional absolute path to iperf3
: "${IBMVETH_KO:=}"                    # optional path to ibmveth.ko (or its directory)
: "${EXTERNAL_IPERF:=0}"               # 1 = lab owns iperf; never start/stop/restart
: "${IPERF_TIME:=60}"
: "${IPERF_PARALLEL:=4}"
: "${IPERF_PORT_FIRST:=5201}"
: "${IPERF_PORT_LAST:=5216}"
: "${CYCLE_SLEEP:=0.5}"
: "${LOGDIR:=/tmp/ibmveth-mq-tests}"

# Typical MQ cycle pattern from cover letter (clamped later)
: "${RX_CYCLE:=16 1 8 11 1 3 16 8 1}"

# Repo root (parent of lpar-tests/) — lab monoliths live here
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# ibmveth module helpers (insmod vs modprobe, IBMVETH_KO=modprobe keyword).
# shellcheck source=../ibmveth-ko-load.sh
. "$ROOT/ibmveth-ko-load.sh"

mkdir -p "$LOGDIR"

# Color when stdout is a TTY (NO_COLOR=1 disables).
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
	_C_RED=$'\033[1;31m'
	_C_YEL=$'\033[1;33m'
	_C_GRN=$'\033[1;32m'
	_C_BOLD=$'\033[1m'
	_C_RST=$'\033[0m'
else
	_C_RED=; _C_YEL=; _C_GRN=; _C_BOLD=; _C_RST=
fi

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { printf '[%s] %sFAIL: %s%s\n' "$(date '+%H:%M:%S')" "$_C_RED" "$*" "$_C_RST" >&2; exit 1; }
ok()  { printf '[%s] %sOK: %s%s\n' "$(date '+%H:%M:%S')" "$_C_GRN" "$*" "$_C_RST"; }
warn() { printf '[%s] %sWARN: %s%s\n' "$(date '+%H:%M:%S')" "$_C_YEL" "$*" "$_C_RST"; }
alert() { printf '[%s] %s*** ALERT: %s ***%s\n' "$(date '+%H:%M:%S')" "$_C_RED" "$*" "$_C_RST"; }

need_root() {
	[[ $(id -u) -eq 0 ]] || die "run as root"
}

# --- mgmt-NIC safety: never reload a module that carries the session ---------
# rmmod ibmveth unloads EVERY ibmveth netdev, including a mgmt interface that
# may be the default route. On such an LPAR the reload drops our own session and
# any jump host, so refuse unless the operator insists (console access present).
mgmt_iface() {
	ip route show default 2>/dev/null | awk '$1 == "default" { print $5; exit }'
}
iface_driver() {
	basename "$(readlink -f "/sys/class/net/$1/device/driver" 2>/dev/null)" 2>/dev/null
}
assert_reload_safe() {
	# Arg: driver about to be reloaded (default ibmveth). Reloading a driver
	# that carries the mgmt/default route kills the box's own session, so refuse
	# -- this applies to ibmvnic too when it is the mgmt NIC (vnic testing).
	local want=${1:-ibmveth} mg drv
	mg=$(mgmt_iface)
	[[ -n "$mg" ]] || return 0
	drv=$(iface_driver "$mg")
	[[ "$drv" = "$want" ]] || return 0
	if [[ "${FORCE_RELOAD:-0}" = 1 ]]; then
		log "WARN: mgmt interface $mg is $want; reloading anyway (FORCE_RELOAD=1)"
		return 0
	fi
	die "refusing to reload $want: management interface $mg (default route) uses $want.
     rmmod unloads it too, which drops this session and any jump host.
     Fix by moving the main IP to another NIC first (verified, with rollback):
       ./mgmt-nic.sh verify <iface>     # is <iface> on the mgmt L2 at all?
       ./mgmt-nic.sh move <iface>
     Or re-run with FORCE_RELOAD=1 from a confirmed serial/HMC console."
}

need_peer() {
	[[ -n "$PEER" ]] || die "set PEER= on the sudo line (sudo clears exports), e.g. sudo IFACE=env9 PEER=192.168.1.153 $0"
	PEER="${PEER%%/*}"
}

# PEER must answer on $IFACE (same L2 / on-link). Bare ping can PASS via
# another NIC (lab: PEER=10.48.36.153 while env9 is 192.168.1.x).
# Retries: under UNDER_RX a single ICMP is often lost even when L2 is fine
# (lab: assert_peer OK then rx_queue_size -c 1 died on the next probe).
peer_reachable_via_iface() {
	local tries=${1:-8}
	local i

	need_peer
	for i in $(seq 1 "$tries"); do
		if ping -I "$IFACE" -c 1 -W 1 "$PEER" >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
	done
	return 1
}

assert_peer_on_iface() {
	local addr

	need_peer
	addr=$(save_iface_ipv4 2>/dev/null || true)
	if ! peer_reachable_via_iface 8; then
		die "PEER=$PEER not reachable via ping -I $IFACE (addr=${addr:-none}). Use a peer on the same L2 as $IFACE (lab env9: PEER=192.168.1.153), not a mgmt/other-NIC address"
	fi
	# Skip the duplicate probe inside rx_queue_size.sh when T14 already checked.
	export PEER_ON_IFACE_OK=1
	ok "PEER=$PEER on-link via -I $IFACE${addr:+ ($addr)}"
}

# Resolve iperf3 into IPERF3 (handles sudo secure_path).
# Returns 0 if found. Override with IPERF3=/full/path/iperf3.
find_iperf3() {
	local c
	if [[ -n "${IPERF3:-}" ]]; then
		[[ -x "$IPERF3" ]] || die "IPERF3=$IPERF3 is not executable"
		return 0
	fi
	IPERF3=$(command -v iperf3 2>/dev/null || true)
	if [[ -n "$IPERF3" && -x "$IPERF3" ]]; then
		return 0
	fi
	for c in /usr/local/bin/iperf3 /usr/bin/iperf3 /bin/iperf3; do
		if [[ -x "$c" ]]; then
			IPERF3=$c
			return 0
		fi
	done
	IPERF3=
	return 1
}

# Optional install when IPERF_AUTO_INSTALL=1 (see lab.conf.example). LPAR/RHEL
# style hosts only; needs root and network to the distro repo.
install_iperf3_pkg() {
	if command -v dnf >/dev/null 2>&1; then
		dnf install -y iperf3
	elif command -v yum >/dev/null 2>&1; then
		yum install -y iperf3
	elif command -v apt-get >/dev/null 2>&1; then
		DEBIAN_FRONTEND=noninteractive apt-get install -y iperf3
	elif command -v zypper >/dev/null 2>&1; then
		zypper -n install iperf3
	else
		log "no supported package manager (dnf/yum/apt/zypper)"
		return 1
	fi
}

ensure_iperf3() {
	find_iperf3 && return 0
	[[ "${IPERF_AUTO_INSTALL:-0}" = 1 ]] || return 1
	need_root
	log "iperf3 not found; IPERF_AUTO_INSTALL=1 — installing package"
	install_iperf3_pkg || return 1
	find_iperf3
}

need_iperf3() {
	ensure_iperf3 || find_iperf3 ||
		die "iperf3 not found (install iperf3, set IPERF3=/path, or IPERF_AUTO_INSTALL=1). PATH=$PATH"
	ok "using iperf3 at $IPERF3"
}

have_iperf3() {
	find_iperf3 || ensure_iperf3
}

iface_up() {
	ip link set "$IFACE" up || die "ip link set $IFACE up"
	sleep 1
}

iface_down() {
	ip link set "$IFACE" down || die "ip link set $IFACE down"
}

# Always bind to IFACE so a working net0/default route cannot fake env9 RX.
ping_ok() {
	need_peer
	ping -I "$IFACE" -c 3 -W 2 "$PEER" >/dev/null 2>&1 || \
		die "ping -I $IFACE $PEER failed (TX-only / wrong iface / RX dead)"
	ok "ping -I $IFACE $PEER"
}

# ndo_get_stats64 via sysfs. v6 does not export rxN_packets on ethtool -S
# (packets/bytes/drops live in netdev_stat_ops; no widely shipped CLI).
link_stat() {
	local field=$1
	local v
	v=$(cat "/sys/class/net/${IFACE}/statistics/${field}" 2>/dev/null || true)
	echo "${v:-0}"
}

sum_rx_packets() {
	link_stat rx_packets
}

sum_tx_packets() {
	link_stat tx_packets
}

# After ifdown/up: ping on IFACE must work AND RX counters must move.
# Catches false PASS where bare `ping $PEER` uses another iface while
# $IFACE RX is wedged. Optional $2 = CIDR to restore (or set RESTORE_IP=).
assert_rx_alive_after_up() {
	local label=${1:-after-up}
	local cidr=${2:-${RESTORE_IP:-}}
	local before after

	need_peer
	iface_up
	[[ -n "$cidr" ]] && restore_iface_ipv4 "$cidr"
	sleep 1

	assert_buffer_pools_up "$label"

	before=$(sum_rx_packets)
	if ! ping -I "$IFACE" -c 5 -W 2 "$PEER" >/dev/null 2>&1; then
		die "$label: ping -I $IFACE $PEER failed"
	fi
	after=$(sum_rx_packets)
	if [[ "$after" -le "$before" ]]; then
		die "$label: RX packets flat ($before → $after) after ping -I $IFACE — RX wedge / wrong .ko?"
	fi
	ok "$label: ping -I $IFACE OK and RX $before → $after"
}

ethtool_rx() {
	local n=$1
	ethtool -L "$IFACE" rx "$n"
}

current_rx() {
	ethtool -l "$IFACE" 2>/dev/null | awk '
		/^Current hardware settings:/ { cur=1; next }
		cur && /^[[:space:]]*RX:/ { print $2; exit }
	'
}

max_rx() {
	local m
	m=$(ethtool -l "$IFACE" 2>/dev/null | awk '
		/^Pre-set maximums:/ { p=1; next }
		/^Current hardware settings:/ { p=0 }
		p && /^[[:space:]]*RX:/ { print $2; exit }
	')
	[[ -n "$m" && "$m" -ge 1 ]] || m=8
	[[ "$m" -gt 16 ]] && m=16
	echo "$m"
}

# VIO unit address hex (IRQ names and debugfs). Empty if the netdev is gone.
iface_vio_id() {
	local p
	p=$(readlink -f "/sys/class/net/${IFACE}/device" 2>/dev/null || true)
	[[ -n "$p" ]] || return 0
	basename "$p"
}

# Live RX geometry. s2 has no per-queue ethtool -S keys (those went to
# netdev_stat_ops / qstats). Callers comparing this to N want the live
# ethtool -l RX count, not leftover v8 rxN_interrupts rows.
count_rx_stat_rows() {
	local n
	n=$(current_rx)
	echo "${n:-0}"
}

# Leftover v8 per-TX -S keys. s2 has none; assert_tx_geometry treats 0 as OK.
count_tx_stat_rows() {
	local n
	n=$(ethtool -S "$IFACE" 2>/dev/null | grep -cE '^[[:space:]]*tx[0-9]+_send_failures:') || true
	echo "${n:-0}"
}

count_iface_irqs() {
	# Queue 0 uses netdev->name (e.g. "env9" / "eth0"); subordinate
	# queues use "ibmveth-<unit_address_hex>-rxN".
	local n vio sub
	n=$(grep -c " ${IFACE}$" /proc/interrupts 2>/dev/null) || true
	n=${n:-0}
	vio=$(iface_vio_id)
	if [[ -n "$vio" ]]; then
		sub=$(grep -c "ibmveth-${vio}-rx" /proc/interrupts 2>/dev/null) || true
		n=$((n + ${sub:-0}))
	fi
	echo "$n"
}

stat_val() {
	local name=$1
	ethtool -S "$IFACE" 2>/dev/null | awk -v n="$name" '$1 == n":" { print $2; exit }'
}

current_tx() {
	ethtool -l "$IFACE" 2>/dev/null | awk '
		/^Current hardware settings:/ { cur=1; next }
		cur && /^[[:space:]]*TX:/ { print $2; exit }
	'
}

# Parse active RSS hash function from `ethtool -x`.
# Prints one of: murmur, additive, toeplitz, xor, crc32, or empty if unparseable.
current_rss_hfunc() {
	ethtool -x "$IFACE" 2>/dev/null | awk '
		BEGIN { IGNORECASE = 1 }
		/RSS hash function:/ { inhf = 1; next }
		inhf && /^[[:space:]]*$/ { exit }
		inhf && /:/ {
			name = $1
			sub(/:$/, "", name)
			on = 0
			if ($0 ~ /\yon\y/) on = 1
			if ($NF == "on" || $NF == "1") on = 1
			if (on) { print name; exit }
		}
	'
}

# Decode noisy `ethtool -x` into a short ibmveth-oriented summary.
# Ethtool always prints indir/key sections and the full hash-function
# menu; for ibmveth those "Operation not supported" / toeplitz:off lines are
# expected (PHYP-managed key/indir; only murmur|additive are used).
explain_rss_rxfh() {
	local out=${1:-}
	local err=${2:-}
	local hfunc rings phyp

	if [[ -z "$out" ]]; then
		out=$(mktemp)
		err=$(mktemp)
		ethtool -x "$IFACE" >"$out" 2>"$err" || true
	fi

	hfunc=$(awk '
		BEGIN { IGNORECASE = 1 }
		/RSS hash function:/ { inhf = 1; next }
		inhf && /^[[:space:]]*$/ { exit }
		inhf && /:/ {
			name = $1
			sub(/:$/, "", name)
			if ($0 ~ /\yon\y/ || $NF == "on" || $NF == "1") {
				print name; exit
			}
		}
	' "$out")
	rings=$(awk '
		/[Ww]ith [0-9]+ RX ring/ {
			for (i = 1; i <= NF; i++)
				if ($(i) ~ /^[0-9]+$/ && $(i+1) ~ /^RX/) {
					print $i; exit
				}
		}
	' "$out")

	case "$hfunc" in
		murmur)    phyp="Murmur3" ;;
		additive)  phyp="Additive" ;;
		crc32|xor) phyp="stale crc32/xor alias (driver should use murmur/additive)" ;;
		*)         phyp="unknown/unset" ;;
	esac

	log "RSS decode ($IFACE):"
	log "  active hfunc: ${hfunc:-?} → PHYP $phyp"
	log "  RX rings reported: ${rings:-?}"
	log "  indir table / hash key: hypervisor-managed (ethtool prints"
	log "    'Operation not supported' — expected, not a failure)"
	log "  toeplitz listed off: ethtool's generic menu; ibmveth only"
	log "    uses murmur|additive — ignore toeplitz/crc32/xor"
}

# Fail unless published RX and live IRQ lines both match N.
# Per-queue packets/bytes/drops are qstats, not ethtool -S.
assert_rx_geometry() {
	local n=$1
	local got irqs
	got=$(current_rx)
	irqs=$(count_iface_irqs)
	[[ "$got" == "$n" ]] || die "ethtool -l RX=$got want $n"
	[[ "$irqs" == "$n" ]] || die "/proc/interrupts $IFACE lines=$irqs want $n"
	ok "geometry RX=$n (ethtool -l / irqs)"
}

# Assert ethtool -l TX matches N; optionally tx*_send_failures row count.
assert_tx_geometry() {
	local n=$1
	local got rows
	got=$(current_tx)
	[[ -n "$got" ]] || die "ethtool -l TX not parseable"
	[[ "$got" == "$n" ]] || die "ethtool -l TX=$got want $n"
	rows=$(count_tx_stat_rows)
	if [[ "${rows:-0}" -gt 0 ]]; then
		[[ "$rows" == "$n" ]] || die "ethtool -S tx*_send_failures rows=$rows want $n"
		ok "geometry TX=$n (ethtool -l / -S)"
	else
		ok "geometry TX=$n (ethtool -l; no tx*_send_failures rows)"
	fi
}

# Path to this iface's debugfs buffer_pools.
# v4/v5 (J11-3): /sys/kernel/debug/ibmveth/<vio-dev-name>/buffer_pools
# (stable vio name, not netdev->name — survives udev eth0→env9 rename).
# Older trees used /sys/kernel/debug/<netdev>/buffer_pools.
iface_buffer_pools() {
	local f base c vio
	local -a candidates=()

	# Preferred: map netdev → vio device name → nested ibmveth/ path.
	if [[ -e "/sys/class/net/${IFACE}/device" ]]; then
		vio=$(basename "$(readlink -f "/sys/class/net/${IFACE}/device")")
		f="/sys/kernel/debug/ibmveth/${vio}/buffer_pools"
		if [[ -r "$f" ]]; then
			echo "$f"
			return 0
		fi
	fi

	# Legacy flat path (pre-nest).
	f="/sys/kernel/debug/${IFACE}/buffer_pools"
	if [[ -r "$f" ]]; then
		echo "$f"
		return 0
	fi

	mapfile -t candidates < <(
		find /sys/kernel/debug -mindepth 2 -maxdepth 4 -type f -name buffer_pools 2>/dev/null
	)
	[[ ${#candidates[@]} -gt 0 ]] || return 1

	# Prefer nested ibmveth/<vio>/buffer_pools.
	for c in "${candidates[@]}"; do
		if [[ "$c" == */ibmveth/*/buffer_pools && -r "$c" ]]; then
			echo "$c"
			return 0
		fi
	done

	# Prefer a debugfs dir whose basename is not a live netdev (rename leftover).
	for c in "${candidates[@]}"; do
		base=$(basename "$(dirname "$c")")
		if [[ ! -e "/sys/class/net/$base" && -r "$c" ]]; then
			echo "$c"
			return 0
		fi
	done

	# Single candidate: use it (common single-MQ-adapter lab).
	if [[ ${#candidates[@]} -eq 1 && -r "${candidates[0]}" ]]; then
		echo "${candidates[0]}"
		return 0
	fi

	return 1
}

# Count distinct Queue IDs in buffer_pools (skip header/separator).
count_debugfs_queue_rows() {
	local f=${1:-}
	[[ -n "$f" && -r "$f" ]] || { echo 0; return; }
	awk '
		BEGIN { n = 0 }
		/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+/ {
			q = $1
			if (!(q in seen)) { seen[q] = 1; n++ }
		}
		END { print n+0 }
	' "$f"
}

# When UP: live pools must have Count>0 and Active=1; at least one Active pool.
# Catches free_buffer_pool() clearing size/active (ifdown/up RX death).
# s1/s2 have no buffer_pools debugfs — skip, same as qemu-run-mq-quiet.
assert_buffer_pools_up() {
	local label=${1:-up}
	local bp active_n bad
	bp=$(iface_buffer_pools) || {
		ok "$label: skip buffer_pools (no debugfs; s1/s2)"
		return 0
	}
	if grep -q '^# down:' "$bp" 2>/dev/null; then
		die "$label: buffer_pools still shows # down: (iface not opened?)"
	fi
	# Cols: Queue Pool Count BuffSize Active Available  ($3 is buffer count)
	bad=$(awk '
		/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+/ {
			size = $3 + 0; active = $5 + 0
			if (active == 1 && size == 0) bad++
			if (active == 1) live++
			# Classic regression: pools 0/1/4 cleared to Count=0 Active=0
			# while inactive 2/3 keep Count=256. Flag Count=0 on small/jumbo
			# buff sizes that should stay configured.
			bs = $4 + 0
			if (size == 0 && (bs == 512 || bs == 2048 || bs == 65536))
				cleared++
		}
		END {
			if (live + 0 < 1) print "no-active-pools"
			else if (bad + 0 > 0) print "active-with-size-0"
			else if (cleared + 0 > 0) print "geometry-cleared-" cleared
			else print ""
		}
	' "$bp")
	if [[ -n "$bad" ]]; then
		head -12 "$bp" | tee "$LOGDIR/buffer_pools-fail-${label}.txt" >&2 || true
		die "$label: buffer_pools unhealthy ($bad) — see $LOGDIR/buffer_pools-fail-${label}.txt"
	fi
	active_n=$(awk '/^[[:space:]]*[0-9]+/ && $5+0==1 { c++ } END { print c+0 }' "$bp")
	ok "$label: buffer_pools live (Active=1 rows=$active_n) at $bp"
}

# When DOWN: Count must remain (probe/sysfs geometry); Active/Available show 0.
# s1/s2 have no buffer_pools debugfs — skip, same as qemu-run-mq-quiet.
assert_buffer_pools_down() {
	local label=${1:-down}
	local bp bad
	bp=$(iface_buffer_pools) || {
		ok "$label: skip buffer_pools (no debugfs; s1/s2)"
		return 0
	}
	bad=$(awk '
		/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+/ {
			size = $3 + 0; bs = $4 + 0; active = $5 + 0
			if (active != 0) live++
			if (size == 0 && (bs == 512 || bs == 2048 || bs == 65536))
				cleared++
		}
		END {
			if (cleared + 0 > 0) print "geometry-cleared-" cleared
			else if (live + 0 > 0) print "still-active-" live
			else print ""
		}
	' "$bp")
	if [[ -n "$bad" ]]; then
		head -12 "$bp" | tee "$LOGDIR/buffer_pools-fail-${label}.txt" >&2 || true
		die "$label: buffer_pools bad while down ($bad)"
	fi
	ok "$label: buffer_pools geometry kept while down"
}

# When IBMVETH_KO is a file/dir, loaded module must match that .ko (modprobe
# often lies). IBMVETH_KO=modprobe (or empty) means "installed module": the
# suite cannot compare against anything, so there is nothing to assert.
assert_ibmveth_ko_loaded() {
	local ko build loaded
	[[ -n "${IBMVETH_KO:-}" ]] || return 0
	# shellcheck source=../ibmveth-ko-load.sh
	. "$ROOT/ibmveth-ko-load.sh"
	ibmveth_ko_is_modprobe && return 0
	ko=$(resolve_ibmveth_ko) || die "IBMVETH_KO set but not resolvable: $IBMVETH_KO"
	build=$(modinfo -F srcversion "$ko" 2>/dev/null || true)
	loaded=$(cat /sys/module/ibmveth/srcversion 2>/dev/null || true)
	[[ -n "$build" ]] || die "modinfo srcversion empty for $ko"
	[[ -n "$loaded" ]] || die "ibmveth not loaded (/sys/module/ibmveth/srcversion)"
	if [[ "$build" != "$loaded" ]]; then
		die "wrong ibmveth loaded: build=$build loaded=$loaded (use insmod $ko; modprobe may pick backup)"
	fi
	ok "ibmveth srcversion matches IBMVETH_KO ($loaded)"
}

# Bounded ping recovery after stress (default 30s). Uses -I IFACE.
ping_recover() {
	local secs=${1:-${PING_RECOVER_SECS:-30}}
	local i
	need_peer
	iface_up
	if [[ -n "${RESTORE_IP:-}" ]]; then
		restore_iface_ipv4 "$RESTORE_IP"
	fi
	for ((i = 1; i <= secs; i++)); do
		if ping -I "$IFACE" -c 1 -W 1 "$PEER" >/dev/null 2>&1; then
			ok "ping -I $IFACE $PEER recovered in ${i}s"
			# One reply is not enough — prove RX counters move.
			assert_rx_alive_after_up "ping_recover"
			return 0
		fi
		sleep 1
	done
	die "ping -I $IFACE $PEER did not recover within ${secs}s"
}

# Snapshot / compare core error counters (absolute Δ since snap).
: "${SNAP_INV:=0}"
: "${SNAP_NOBUF:=0}"
: "${SNAP_REPFAIL:=0}"
: "${MAX_ERR_DELTA:=0}"

snap_core_errors() {
	SNAP_INV=$(stat_val rx_invalid_buffer); SNAP_INV=${SNAP_INV:-0}
	SNAP_NOBUF=$(stat_val rx_no_buffer); SNAP_NOBUF=${SNAP_NOBUF:-0}
	SNAP_REPFAIL=$(stat_val replenish_add_buff_failure); SNAP_REPFAIL=${SNAP_REPFAIL:-0}
}

check_core_error_deltas() {
	local label=${1:-errors}
	local inv nobuf repfail d_inv d_nobuf d_rep
	inv=$(stat_val rx_invalid_buffer); inv=${inv:-0}
	nobuf=$(stat_val rx_no_buffer); nobuf=${nobuf:-0}
	repfail=$(stat_val replenish_add_buff_failure); repfail=${repfail:-0}
	d_inv=$((inv - SNAP_INV))
	d_nobuf=$((nobuf - SNAP_NOBUF))
	d_rep=$((repfail - SNAP_REPFAIL))
	log "$label: error Δ invalid=$d_inv no_buffer=$d_nobuf replenish_fail=$d_rep"
	[[ "$d_inv" -le "$MAX_ERR_DELTA" ]] || die "$label: rx_invalid_buffer Δ=$d_inv > $MAX_ERR_DELTA"
	[[ "$d_nobuf" -le "$MAX_ERR_DELTA" ]] || die "$label: rx_no_buffer Δ=$d_nobuf > $MAX_ERR_DELTA"
	[[ "$d_rep" -le "$MAX_ERR_DELTA" ]] || die "$label: replenish_add_buff_failure Δ=$d_rep > $MAX_ERR_DELTA"
	ok "$label: error deltas within $MAX_ERR_DELTA"
}

# Save/restore IPv4 on IFACE (module reload recreates netdev).
save_iface_ipv4() {
	ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | head -1
}

# Resolve IBMVETH_KO to an absolute .ko path (file, or dir containing ibmveth.ko).
resolve_ibmveth_ko() {
	local p
	# shellcheck source=../ibmveth-ko-load.sh
	. "$ROOT/ibmveth-ko-load.sh"
	p=$(ibmveth_resolve_ko) || return 1
	printf '%s\n' "$p"
}

# Load ibmveth: IBMVETH_KO=... uses insmod; otherwise modprobe.
# Optional arg: dyndbg param string (e.g. +p). Empty = no dyndbg.
load_ibmveth() {
	local dyndbg=${1:-}

	# shellcheck source=../ibmveth-ko-load.sh
	. "$ROOT/ibmveth-ko-load.sh"
	ibmveth_module_load "$dyndbg" || die "ibmveth module load failed (IBMVETH_KO=${IBMVETH_KO:-modprobe})"
}

# Reload ibmveth with dyndbg=+p; save/restore IPv4 on $IFACE.
# Sets IBMVETH_DYNDBG=1 on success.
# Override module: IBMVETH_KO=/path/to/ibmveth.ko (or directory containing it).
ensure_ibmveth_dyndbg() {
	local saved_ip

	need_root
	log "=== ensure ibmveth dyndbg=+p (IFACE=$IFACE IBMVETH_KO=${IBMVETH_KO:-modprobe}) ==="
	saved_ip=$(save_iface_ipv4)
	log "saved IPv4: ${saved_ip:-none}"

	iface_up 2>/dev/null || true
	iface_down 2>/dev/null || true
	sleep 1
	assert_reload_safe
	rmmod ibmveth 2>/dev/null || log "WARN: rmmod ibmveth (may already be unloaded)"
	sleep 2
	load_ibmveth "+p"
	sleep 3

	ip link show "$IFACE" >/dev/null || die "netdev $IFACE missing after dyndbg reload"
	assert_ibmveth_ko_loaded
	iface_up
	restore_iface_ipv4 "$saved_ip"
	sleep 2
	IBMVETH_DYNDBG=1
	export IBMVETH_DYNDBG
	ok "ibmveth loaded with dyndbg=+p${IBMVETH_KO:+ (IBMVETH_KO)}"
	if [[ "$(max_rx)" -ge 2 ]]; then
		log_adapter_devinfo
	elif [[ -d "/sys/class/net/$IFACE" ]]; then
		log "legacy adapter on $IFACE (max_rx=$(max_rx)); MQ devinfo skipped"
	fi
	if [[ -n "${PEER:-}" ]]; then
		RESTORE_IP=$saved_ip assert_rx_alive_after_up "dyndbg-load" "$saved_ip"
	fi
}

restore_iface_ipv4() {
	local cidr=$1
	[[ -n "$cidr" ]] || return 0
	if ! ip -4 -o addr show dev "$IFACE" 2>/dev/null | grep -q "$cidr"; then
		ip addr add "$cidr" dev "$IFACE" 2>/dev/null || \
			log "WARN: could not restore $cidr on $IFACE (configure manually if ping fails)"
	fi
}

clamp_rx_list() {
	local max n
	max=$(max_rx)
	for n in $RX_CYCLE; do
		[[ "$n" -gt "$max" ]] && n=$max
		[[ "$n" -lt 1 ]] && n=1
		echo "$n"
	done
}

save_dmesg_mark() {
	DMESG_MARK=$(dmesg_mark)
	echo "$DMESG_MARK" > "$LOGDIR/dmesg.mark"
}

dmesg_delta() {
	local out=${1:-$LOGDIR/dmesg-delta.txt}
	local cur mark
	mark=$(cat "$LOGDIR/dmesg.mark" 2>/dev/null || echo 0)
	dmesg_since "$mark" "$out"
	cur=$(dmesg_mark)
	echo "$cur" > "$LOGDIR/dmesg.mark"
}

# One banner so testers can confirm kernel + module + MQ geometry before
# the long suite. Call after ibmveth is loaded (dyndbg reload, preflight).
log_adapter_devinfo() {
	local path sv ver magic ko build_sv maxr

	log "===== adapter devinfo ($IFACE) ====="
	log "  kernel:     $(uname -r)"
	if [[ -r /sys/module/ibmveth/srcversion ]]; then
		path=$(modinfo -F filename ibmveth 2>/dev/null || true)
		sv=$(cat /sys/module/ibmveth/srcversion 2>/dev/null)
		ver=$(modinfo -F version ibmveth 2>/dev/null || true)
		magic=$(modinfo -F vermagic ibmveth 2>/dev/null || true)
		log "  ibmveth:    ${path:-built-in}  version=${ver:-?}  srcversion=$sv"
		log "  vermagic:   ${magic:-?}"
	fi
	if [[ -n "${IBMVETH_KO:-}" ]]; then
		if ibmveth_ko_is_modprobe; then
			log "  IBMVETH_KO: ${IBMVETH_KO:-unset} -> installed module via modprobe"
		else
			ko=$(resolve_ibmveth_ko 2>/dev/null) || ko=$IBMVETH_KO
			build_sv=$(modinfo -F srcversion "$ko" 2>/dev/null || true)
			log "  IBMVETH_KO: $ko"
			log "              .ko srcversion=${build_sv:-?}  (must match loaded)"
		fi
	fi
	if [[ -d "/sys/class/net/$IFACE" ]]; then
		log "  ethtool -i:"
		ethtool -i "$IFACE" 2>/dev/null | sed 's/^/    /' || log "    (failed)"
		log "  ethtool -l:"
		ethtool -l "$IFACE" 2>/dev/null | sed 's/^/    /' || log "    (failed)"
		maxr=$(max_rx)
		if [[ "$maxr" -ge 2 ]]; then
			log "  MQ: max_rx=$maxr current_rx=$(current_rx) current_tx=$(current_tx)"
		else
			log "  legacy FW: max_rx=$maxr current_rx=$(current_rx)"
		fi
	fi
	if command -v dmesg >/dev/null 2>&1; then
		dmesg 2>/dev/null | grep -E "ibmveth .* $IFACE:| $IFACE:|Multi-queue LAN" | tail -5 |
			while read -r line; do log "  dmesg: $line"; done
	fi
	log "===================================="
}

# Is IFACE ready for the mq or legacy suite? One line per check; returns
# the number of failed checks so callers can report every adapter before
# stopping. Brings IFACE up if it is down. EXPECT_KERNEL=<substring of
# uname -r> also checks the running kernel (e.g. 9cd8827b0107).
# Module-level preflight (once per run, not per adapter): which ibmveth the
# suite will load, and whether that is actually possible on this LPAR.
#
#   IBMVETH_KO=<file|dir>   insmod that .ko (srcversion must match loaded)
#   IBMVETH_KO=modprobe     installed module for $(uname -r)  (also: unset)
preflight_module() {
	local bad=0 ko build loaded vermagic
	_pfm_fail() { log "${_C_RED}PREFLIGHT FAIL${_C_RST} module: $*"; bad=$((bad + 1)); }

	log "--- preflight ibmveth module (IBMVETH_KO=${IBMVETH_KO:-<unset: modprobe>}) ---"
	if ibmveth_ko_is_modprobe; then
		ko=$(modinfo -F filename ibmveth 2>/dev/null || true)
		if [[ -n "$ko" && -f "$ko" ]]; then
			ok "module: installed $ko (modprobe)"
		else
			_pfm_fail "no installed ibmveth.ko for $(uname -r); set IBMVETH_KO=/path/to/ibmveth.ko"
		fi
		return "$bad"
	fi

	if ! ko=$(resolve_ibmveth_ko); then
		_pfm_fail "IBMVETH_KO=$IBMVETH_KO does not resolve to an ibmveth.ko (file or dir)"
		return "$bad"
	fi
	ok "module: IBMVETH_KO -> $ko"

	build=$(modinfo -F srcversion "$ko" 2>/dev/null || true)
	loaded=$(cat /sys/module/ibmveth/srcversion 2>/dev/null || true)
	vermagic=$(modinfo -F vermagic "$ko" 2>/dev/null || true)
	if [[ -z "$build" ]]; then
		_pfm_fail "$ko: modinfo srcversion empty (vermagic '${vermagic:-?}' vs running $(uname -r))"
	elif [[ -n "$loaded" && "$build" != "$loaded" ]]; then
		_pfm_fail "loaded srcversion $loaded != $ko ($build); the suite reloads via insmod, so this would fail on the first test"
	else
		ok "module: srcversion $build (loaded ${loaded:-not loaded yet})"
	fi
	return "$bad"
}

preflight_adapter() {
	local mode=$1 bad=0 drv maxr cur tx irqs addr ip
	_pf_fail() { log "${_C_RED}PREFLIGHT FAIL${_C_RST} $IFACE: $*"; bad=$((bad + 1)); }

	log "--- preflight $IFACE ($mode suite, PEER=${PEER:-unset}) ---"
	if [[ ! -d "/sys/class/net/$IFACE" ]]; then
		_pf_fail "no such interface"
		return 1
	fi
	drv=$(ethtool -i "$IFACE" 2>/dev/null | awk '/^driver:/ { print $2 }')
	[[ "$drv" = ibmveth ]] && ok "$IFACE: driver ibmveth" ||
		_pf_fail "driver is '${drv:-unknown}', not ibmveth"

	if ! ip -o link show "$IFACE" | grep -q '[<,]UP[,>]'; then
		log "$IFACE is down; bringing it up"
		ip link set "$IFACE" up 2>/dev/null || true
		sleep 2
	fi
	ip -o link show "$IFACE" | grep -q '[<,]UP[,>]' && ok "$IFACE: up" ||
		_pf_fail "will not come up"

	addr=$(save_iface_ipv4)
	ip=${addr%%/*}
	if [[ -z "$addr" ]]; then
		_pf_fail "no IPv4 address"
	elif [[ -n "${DUT_IP:-}" && "$ip" != "$DUT_IP" ]]; then
		_pf_fail "IPv4 is $addr but DUT_IP=$DUT_IP"
	else
		ok "$IFACE: IPv4 $addr"
	fi

	if [[ -z "${PEER:-}" ]]; then
		_pf_fail "PEER not set"
	elif peer_reachable_via_iface 8; then
		ok "$IFACE: PEER ${PEER%%/*} answers ping -I $IFACE"
	else
		_pf_fail "PEER ${PEER%%/*} does not answer ping -I $IFACE (same L2 as $IFACE?)"
	fi

	maxr=$(ethtool -l "$IFACE" 2>/dev/null | awk '
		/^Pre-set maximums:/ { p = 1; next }
		/^Current hardware settings:/ { p = 0 }
		p && /^[[:space:]]*RX:/ { print $2; exit }')
	cur=$(current_rx)
	tx=$(current_tx)
	if [[ ! "$maxr" =~ ^[0-9]+$ ]]; then
		_pf_fail "ethtool -l gives no RX maximum"
	elif [[ "$mode" = mq && "$maxr" -lt 2 ]]; then
		_pf_fail "max RX queues $maxr: firmware without MQ; use run_legacy_all.sh / LEGACY="
	elif [[ "$mode" = legacy && "$maxr" -ne 1 ]]; then
		_pf_fail "max RX queues $maxr: MQ firmware, not legacy; use run_mq_all.sh (or run_rx_1_all.sh)"
	else
		ok "$IFACE: max RX $maxr, current RX ${cur:-?} TX ${tx:-?} (${mode} firmware)"
	fi

	irqs=$(count_iface_irqs)
	if [[ "$cur" =~ ^[0-9]+$ && "$irqs" -eq "$cur" ]]; then
		ok "$IFACE: $irqs RX IRQ line(s) match current RX"
	else
		_pf_fail "$irqs RX IRQ line(s) in /proc/interrupts but current RX ${cur:-?}"
	fi

	[[ -n "$(stat_val rx_no_buffer)" ]] && ok "$IFACE: ethtool -S readable" ||
		_pf_fail "ethtool -S has no rx_no_buffer"

	if [[ "$mode" = mq && "$(max_rx)" -ge 2 && "${ADAPTER_DEVINFO:-1}" = 1 ]]; then
		log_adapter_devinfo
	fi
	if [[ -n "${EXPECT_KERNEL:-}" && "$(uname -r)" != *"$EXPECT_KERNEL"* ]]; then
		_pf_fail "running kernel $(uname -r) does not contain EXPECT_KERNEL=$EXPECT_KERNEL"
	fi

	if [[ "$mode" = mq && "${EXTERNAL_IPERF:-0}" != 1 && "${SKIP_HEAVY:-0}" != 1 ]]; then
		if ensure_iperf3 || find_iperf3; then
			ok "iperf3 present for the heavy phase ($IPERF3)"
		else
			_pf_fail "no iperf3 for the heavy phase (install, IPERF_AUTO_INSTALL=1, SKIP_HEAVY=1, or EXTERNAL_IPERF=1)"
		fi
	fi
	command -v python3 >/dev/null 2>&1 ||
		warn "no python3: t24 and per-queue packet counts in MQ proofs will be missing"
	[[ -e "$KMEMLEAK" ]] && log "kmemleak present: scans off in the heavy phase, report at the end"

	if [[ "$bad" -eq 0 ]]; then
		ok "preflight $IFACE: ready for the $mode suite"
	else
		log "${_C_RED}preflight $IFACE: $bad check(s) failed${_C_RST}"
	fi
	return "$bad"
}

# Kernel tree with netdev.yaml and ynl, for t24. The running kernel's
# /lib/modules links (set by modules_install) come first.
find_kernel_src() {
	# Needs both the netdev spec and ynl.py: t24 drives NETDEV_CMD_QSTATS_GET
	# through the kernel's own ynl library. KERNEL_SRC wins if set.
	local c
	for c in ${KERNEL_SRC:+"$KERNEL_SRC"} \
		"/lib/modules/$(uname -r)/source" "/lib/modules/$(uname -r)/build" \
		"$(dirname "$ROOT")/linux" /data/net-next /data/wt-* /usr/src/kernels/* \
		/usr/src/linux /root/linux /data/linux /home/*/linux*; do
		[[ -f "$c/Documentation/netlink/specs/netdev.yaml" &&
		   -f "$c/tools/testing/selftests/net/lib/py/ynl.py" ]] || continue
		readlink -f "$c"
		return 0
	done
}

# Logged at suite start so a skipped t24 is not a surprise at the end.
note_kernel_src() {
	if [[ -n "${KERNEL_SRC:-}" ]]; then
		log "t24 qstats: KERNEL_SRC=$KERNEL_SRC"
	elif KERNEL_SRC=$(find_kernel_src) && [[ -n "$KERNEL_SRC" ]]; then
		export KERNEL_SRC
		log "t24 qstats: found kernel tree $KERNEL_SRC"
	else
		alert "t24 qstats will SKIP: no kernel tree with netdev.yaml (set KERNEL_SRC=/path/to/linux)"
	fi
}

# Per-step dmesg capture that leaves the test-wide mark alone:
#   mk=$(dmesg_mark); ...; dmesg_since "$mk" "$out"
#
# The mark is a *timestamp*, not a line count. Under dyndbg ibmveth writes
# enough to wrap the ~16k-line ring within a second or two; with a line-count
# mark `dmesg | wc -l` is identical before and after, so the delta reads empty
# and a test concludes "the driver did nothing" when it did (T27 false FAIL).
# Monotonic seconds never go backwards, so wrapping is harmless.
dmesg_mark() {
	dmesg | awk '
		{ if (match($0, /^\[ *[0-9]+\.[0-9]+\]/)) {
			t = substr($0, RSTART, RLENGTH); gsub(/[^0-9.]/, "", t); last = t + 0 } }
		END { printf "%.6f\n", last + 0 }'
}

# New dmesg lines since a dmesg_mark(). Continuation lines (oops / backtrace
# bodies, which carry no timestamp of their own) are kept with their parent.
dmesg_since() {
	local mark=${1:-0} out=${2:?dmesg_since needs an output file}
	dmesg | awk -v m="$mark" '
		{ if (match($0, /^\[ *[0-9]+\.[0-9]+\]/)) {
			t = substr($0, RSTART, RLENGTH); gsub(/[^0-9.]/, "", t); keep = (t + 0 > m + 0) }
		  if (keep) print }' >"$out"
}

# A driver or ethtool function in a stack trace (dyndbg ibmveth lines
# without a +0x offset do not match).
STACK_DRIVER_RE='(ibmveth|ethtool)_[a-z0-9_]+\+0x'
STALL_RE='detected (expedited )?stalls|blocking rcu_node|blocked for more than [0-9]+ seconds'

check_no_lockup() {
	local f="$LOGDIR/dmesg-LOCKUP.txt" mark
	# New lines since the last mark only. dmesg | tail -200 also
	# matches leftover kmemleak RCU stalls from an earlier run.
	# Keep the mark: check_no_oops usually runs next on the same delta.
	mark=$(cat "$LOGDIR/dmesg.mark" 2>/dev/null || echo 0)
	dmesg_delta "$f"
	echo "$mark" >"$LOGDIR/dmesg.mark"
	if grep -Eiq 'soft lockup|hard LOCKUP' "$f"; then
		die "lockup seen in dmesg"
	fi
	if grep -Eiq "$STALL_RE" "$f"; then
		if grep -q 'task:kmemleak' "$f" && ! grep -Eq "$STACK_DRIVER_RE" "$f"; then
			log "NOTE: RCU stall with kmemleak as the stalled task; hung tasks waiting on RCU follow from it — not a driver lockup"
			return 0
		fi
		die "RCU stall / hung task seen in dmesg"
	fi
}

check_no_oops() {
	local f
	f=$(mktemp)
	dmesg_delta "$f"
	# Include WARNING: WARN_ON stacks often have Call Trace, but match
	# ibmveth WARN explicitly (scale-down IRQ race @ ibmveth_interrupt).
	if grep -qiE 'Oops|BUG:|WARNING:|hard LOCKUP|soft lockup' "$f" ||
	   grep -qiE 'ibmveth_interrupt|WARN_ON' "$f"; then
		cp "$f" "$LOGDIR/dmesg-OOPS.txt"
		die "Oops/BUG/WARNING/ibmveth WARN in dmesg delta (see $LOGDIR/dmesg-OOPS.txt)"
	fi
	rm -f "$f"
}

# Optional driver-update health (CHECK_HEALTH=1 by default in run-all).
# After each test + suite-end summary: MemAvailable/Slab Δ, dmesg kmemleak/WARN,
# softnet drops, IRQ vs RX geometry. HEALTH_FAIL=1 makes growth/WARN fatal.
# CHECK_MEM=1 is an alias for CHECK_HEALTH=1; CHECK_HEALTH=0 disables.
: "${CHECK_HEALTH:=1}"
: "${CHECK_MEM:=0}"
: "${MEM_GROW_MB:=64}"            # MemAvailable drop / Slab rise warn threshold (MB)
: "${HEALTH_FAIL:=0}"
: "${MEM_FAIL:=0}"                # alias → HEALTH_FAIL
: "${HEALTH_ERR_DELTA:=100}"      # soft ALERT if adapter error counters grow this much per test
: "${HEALTH_LOAD_MULT:=4}"        # soft ALERT if loadavg1 > nproc * this
: "${HEALTH_STEAL_PCT:=25}"       # soft ALERT if %steal over end-of-suite 1s sample
: "${HEALTH_CPU:=0}"              # 1 = also 1s CPU sample after each test (slower)
HEALTH_LOG="${HEALTH_LOG:-$LOGDIR/health-check.log}"
_MEM_PREV_AVAIL=
_MEM_PREV_SLAB=
_MEM_BASE_AVAIL=
_MEM_BASE_SLAB=
_SOFTNET_BASE=
_HEALTH_IRQ_BASE=
_HEALTH_ALERTS=0
_HEALTH_ALERT_MSGS=()
_HEALTH_ERR_INV=
_HEALTH_ERR_NOBUF=
_HEALTH_ERR_REP=
_HEALTH_REP_OK=

_health_note_alert() {
	_HEALTH_ALERTS=$((_HEALTH_ALERTS + 1))
	_HEALTH_ALERT_MSGS+=("$1")
	alert "$1"
}

_nproc() {
	nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null || echo 1
}

_loadavg1() {
	awk '{ print $1 }' /proc/loadavg 2>/dev/null || echo 0
}

# Print "user nice system idle iowait irq softirq steal" jiffies from /proc/stat cpu line.
_cpu_jiffies() {
	awk '/^cpu / {
		print $2+0, $3+0, $4+0, $5+0, $6+0, $7+0, $8+0, $9+0
		exit
	}' /proc/stat 2>/dev/null || echo "0 0 0 0 0 0 0 0"
}

# 1s sample → sets _CPU_IDLE_PCT _CPU_STEAL_PCT _CPU_SOFTIRQ_PCT (integers).
_cpu_sample_1s() {
	local a b
	local au an as ai aw aq asf ast
	local bu bn bs bi bw bq bsf bst
	local du dn ds di dw dq dsf dst tot

	a=$(_cpu_jiffies)
	sleep 1
	b=$(_cpu_jiffies)
	read -r au an as ai aw aq asf ast <<<"$a"
	read -r bu bn bs bi bw bq bsf bst <<<"$b"
	du=$((bu - au)); dn=$((bn - an)); ds=$((bs - as)); di=$((bi - ai))
	dw=$((bw - aw)); dq=$((bq - aq)); dsf=$((bsf - asf)); dst=$((bst - ast))
	tot=$((du + dn + ds + di + dw + dq + dsf + dst))
	[[ "$tot" -gt 0 ]] || tot=1
	_CPU_IDLE_PCT=$((di * 100 / tot))
	_CPU_STEAL_PCT=$((dst * 100 / tot))
	_CPU_SOFTIRQ_PCT=$((dsf * 100 / tot))
}

_health_snap_adapter_stats() {
	_HEALTH_ERR_INV=$(stat_val rx_invalid_buffer); _HEALTH_ERR_INV=${_HEALTH_ERR_INV:-0}
	_HEALTH_ERR_NOBUF=$(stat_val rx_no_buffer); _HEALTH_ERR_NOBUF=${_HEALTH_ERR_NOBUF:-0}
	_HEALTH_ERR_REP=$(stat_val replenish_add_buff_failure); _HEALTH_ERR_REP=${_HEALTH_ERR_REP:-0}
	_HEALTH_REP_OK=$(stat_val replenish_add_buff_success); _HEALTH_REP_OK=${_HEALTH_REP_OK:-0}
}

_health_enabled() {
	[[ "${CHECK_HEALTH:-0}" = 1 || "${CHECK_MEM:-0}" = 1 ]]
}

_health_fail_mode() {
	[[ "${HEALTH_FAIL:-0}" = 1 || "${MEM_FAIL:-0}" = 1 ]]
}

_mem_read_kb() {
	awk -v k="$1:" '$1 == k { print $2; exit }' /proc/meminfo
}

_mem_slab_approx_kb() {
	[[ -r /proc/slabinfo ]] || { echo 0; return 0; }
	awk '
		/^#/ { next }
		$1 ~ /^(kmalloc|dma-kmalloc)/ {
			sum += $3 * $4
		}
		END { printf "%d\n", sum / 1024 }
	' /proc/slabinfo 2>/dev/null || echo 0
}

_softnet_totals() {
	# sum dropped + time_squeeze across CPUs (hex cols 2 and 3)
	[[ -r /proc/net/softnet_stat ]] || { echo "0 0"; return 0; }
	awk '{
		d += ("0x"$2)+0
		t += ("0x"$3)+0
	}
	END { print d+0, t+0 }' /proc/net/softnet_stat 2>/dev/null || echo "0 0"
}

mem_snapshot() {
	local label=$1
	local avail slab sunr kmal soft
	avail=$(_mem_read_kb MemAvailable)
	slab=$(_mem_read_kb Slab)
	sunr=$(_mem_read_kb SUnreclaim)
	kmal=$(_mem_slab_approx_kb)
	soft=$(_softnet_totals)
	avail=${avail:-0}; slab=${slab:-0}; sunr=${sunr:-0}; kmal=${kmal:-0}
	mkdir -p "$LOGDIR"
	{
		echo "=== health $label $(date '+%F %T') ==="
		echo "MemAvailable_kB=$avail Slab_kB=$slab SUnreclaim_kB=$sunr kmallocish_kB=$kmal"
		echo "softnet_dropped_squeeze=$soft"
		echo "iface_irqs=$(count_iface_irqs) rx_queues=$(current_rx)"
		grep -E '^(MemTotal|MemFree|MemAvailable|Slab|SUnreclaim|SReclaimable):' /proc/meminfo
		echo
	} >>"$HEALTH_LOG"
	printf '%s %s %s %s %s\n' "$avail" "$slab" "$sunr" "$kmal" "${soft// /_}"
}

# Init baselines for CHECK_HEALTH (memory + softnet + IRQs + adapter stats).
health_baseline_init() {
	local v soft irqs load n

	_health_enabled || return 0
	CHECK_HEALTH=1
	export CHECK_HEALTH
	HEALTH_LOG="$LOGDIR/health-check.log"
	: >"$HEALTH_LOG"
	save_dmesg_mark
	v=$(mem_snapshot "baseline")
	_MEM_BASE_AVAIL=$(awk '{print $1}' <<<"$v")
	_MEM_BASE_SLAB=$(awk '{print $2}' <<<"$v")
	_MEM_PREV_AVAIL=$_MEM_BASE_AVAIL
	_MEM_PREV_SLAB=$_MEM_BASE_SLAB
	_SOFTNET_BASE=$(_softnet_totals)
	_HEALTH_IRQ_BASE=$(count_iface_irqs)
	_HEALTH_ALERTS=0
	_HEALTH_ALERT_MSGS=()
	_health_snap_adapter_stats
	load=$(_loadavg1)
	n=$(_nproc)
	ok "CHECK_HEALTH baseline Avail=$((_MEM_BASE_AVAIL / 1024))MB Slab=$((_MEM_BASE_SLAB / 1024))MB softnet=$_SOFTNET_BASE irqs=$_HEALTH_IRQ_BASE load=$load/${n}cpu err(inv/nobuf/rep)=$_HEALTH_ERR_INV/$_HEALTH_ERR_NOBUF/$_HEALTH_ERR_REP (log $HEALTH_LOG)"
}

# Backward-compatible name.
mem_baseline_init() { health_baseline_init; }

# Full health check after a test step.
# kmemleak's automatic scan walks every tracked object in one RCU
# read-side section. Under heavy RX on a debug kernel it does not finish,
# no grace period ends, and the slab grows by gigabytes. The heavy phase
# turns automatic scans off (KMEMLEAK_SCAN=1 keeps them); the suites
# end with kmemleak_report once traffic has stopped.
: "${KMEMLEAK_SCAN:=0}"
KMEMLEAK=/sys/kernel/debug/kmemleak
_KMEMLEAK_PAUSED=0

kmemleak_pause() {
	[[ "$KMEMLEAK_SCAN" != 1 && -w "$KMEMLEAK" ]] || return 0
	echo scan=off >"$KMEMLEAK" 2>/dev/null || return 0
	echo clear >"$KMEMLEAK" 2>/dev/null || true
	_KMEMLEAK_PAUSED=1
	log "kmemleak: automatic scans off and earlier reports cleared for the heavy phase (KMEMLEAK_SCAN=1 keeps them on)"
}

# Run once traffic has stopped. Two scans a few seconds apart, so a
# pointer that only sat in a register or on a stack during the first
# does not count. Fails if a reported object has ibmveth in its
# allocation backtrace; other reports are logged only. Turns automatic
# scans back on if kmemleak_pause turned them off.
kmemleak_report() {
	local f="$LOGDIR/kmemleak.txt" all mine
	[[ -w "$KMEMLEAK" ]] || return 0
	log "kmemleak: two manual scans (each can take a minute)"
	echo scan >"$KMEMLEAK" 2>/dev/null || true
	sleep 5
	echo scan >"$KMEMLEAK" 2>/dev/null || true
	cat "$KMEMLEAK" >"$f" 2>/dev/null || true
	if [[ "$_KMEMLEAK_PAUSED" = 1 ]]; then
		echo scan=on >"$KMEMLEAK" 2>/dev/null || true
		_KMEMLEAK_PAUSED=0
	fi
	all=$(grep -c '^unreferenced object' "$f" || true)
	mine=$(awk '/^unreferenced object/ { n++ } /ibmveth/ && n && !seen[n]++ { m++ }
		END { print m + 0 }' "$f")
	if [[ "$mine" -gt 0 ]]; then
		die "kmemleak: $mine of $all unreferenced object(s) allocated from ibmveth (see $f)"
	fi
	ok "kmemleak: no unreferenced object from ibmveth ($all in total; see $f)"
}

# For the EXIT trap: leave scans off if the suite died mid-heavy, since
# the peer clients may still be sending.
kmemleak_note_paused() {
	[[ "$_KMEMLEAK_PAUSED" = 1 ]] || return 0
	log "NOTE: kmemleak automatic scans are still off; once traffic stops: echo scan > $KMEMLEAK; cat $KMEMLEAK; echo scan=on > $KMEMLEAK"
}

health_check_after() {
	local label=$1
	local v avail slab sunr kmal
	local d_avail d_slab d_base_avail d_base_slab
	local soft soft_d soft_t base_d base_t dd dt
	local irqs rxn leak_count=0 stall_count=0 warn_count=0 cur mark delta
	local fail=0

	_health_enabled || return 0

	v=$(mem_snapshot "after:$label")
	avail=$(awk '{print $1}' <<<"$v")
	slab=$(awk '{print $2}' <<<"$v")
	sunr=$(awk '{print $3}' <<<"$v")
	kmal=$(awk '{print $4}' <<<"$v")

	d_avail=$((_MEM_PREV_AVAIL - avail))
	d_slab=$((slab - _MEM_PREV_SLAB))
	d_base_avail=$((_MEM_BASE_AVAIL - avail))
	d_base_slab=$((slab - _MEM_BASE_SLAB))

	log "health[$label]: Avail $((_MEM_PREV_AVAIL / 1024))→$((avail / 1024))MB (Δ=$((-d_avail / 1024))MB)  Slab $((_MEM_PREV_SLAB / 1024))→$((slab / 1024))MB (Δ=$((d_slab / 1024))MB)  vs base AvailΔ=$((-d_base_avail / 1024))MB SlabΔ=$((d_base_slab / 1024))MB"

	# --- memory growth ---
	if [[ "$d_avail" -gt $((MEM_GROW_MB * 1024)) ]]; then
		_health_note_alert "MemAvailable dropped $((d_avail / 1024))MB after $label (threshold ${MEM_GROW_MB}MB)"
		_health_fail_mode && fail=1
	fi
	if [[ "$d_slab" -gt $((MEM_GROW_MB * 1024)) ]]; then
		_health_note_alert "Slab grew $((d_slab / 1024))MB after $label (threshold ${MEM_GROW_MB}MB)"
		_health_fail_mode && fail=1
	fi

	# --- softnet ---
	soft=$(_softnet_totals)
	soft_d=$(awk '{print $1}' <<<"$soft")
	soft_t=$(awk '{print $2}' <<<"$soft")
	base_d=$(awk '{print $1}' <<<"$_SOFTNET_BASE")
	base_t=$(awk '{print $2}' <<<"$_SOFTNET_BASE")
	dd=$((soft_d - base_d))
	dt=$((soft_t - base_t))
	log "health[$label]: softnet dropped Δ=$dd time_squeeze Δ=$dt (since baseline)"
	if [[ "$dd" -gt 1000 || "$dt" -gt 1000 ]]; then
		_health_note_alert "softnet pressure high after $label (droppedΔ=$dd squeezeΔ=$dt)"
		_health_fail_mode && fail=1
	fi

	# --- IRQ vs RX geometry (when iface present) ---
	if ip link show "$IFACE" &>/dev/null; then
		irqs=$(count_iface_irqs)
		rxn=$(current_rx)
		rxn=${rxn:-0}
		log "health[$label]: irqs=$irqs rx_queues=$rxn"
		if [[ "$rxn" -ge 1 && "$irqs" -gt 0 && "$irqs" -ne "$rxn" ]]; then
			# Allow minor mismatch right after resize; warn only if far off
			if [[ "$irqs" -lt "$rxn" || "$irqs" -gt $((rxn + 2)) ]]; then
				_health_note_alert "IRQ count $irqs vs RX queues $rxn after $label"
				_health_fail_mode && fail=1
			fi
		fi
	fi

	# --- adapter error stats (healthiness) ---
	if ip link show "$IFACE" &>/dev/null; then
		local inv nobuf rep repok
		local d_inv d_nobuf d_rep d_repok
		local load n load_lim

		inv=$(stat_val rx_invalid_buffer); inv=${inv:-0}
		nobuf=$(stat_val rx_no_buffer); nobuf=${nobuf:-0}
		rep=$(stat_val replenish_add_buff_failure); rep=${rep:-0}
		repok=$(stat_val replenish_add_buff_success); repok=${repok:-0}
		d_inv=$((inv - ${_HEALTH_ERR_INV:-0}))
		d_nobuf=$((nobuf - ${_HEALTH_ERR_NOBUF:-0}))
		d_rep=$((rep - ${_HEALTH_ERR_REP:-0}))
		d_repok=$((repok - ${_HEALTH_REP_OK:-0}))
		log "health[$label]: stats Δ invalid=$d_inv no_buffer=$d_nobuf replenish_fail=$d_rep replenish_ok Δ=$d_repok"
		{
			echo "adapter_stats_after_$label inv=$inv nobuf=$nobuf rep=$rep repok=$repok"
			echo "adapter_delta_after_$label d_inv=$d_inv d_nobuf=$d_nobuf d_rep=$d_rep d_repok=$d_repok"
		} >>"$HEALTH_LOG"
		if [[ "$d_inv" -gt "$HEALTH_ERR_DELTA" || "$d_nobuf" -gt "$HEALTH_ERR_DELTA" || \
		      "$d_rep" -gt "$HEALTH_ERR_DELTA" ]]; then
			_health_note_alert "adapter error stats after $label: invalidΔ=$d_inv no_bufferΔ=$d_nobuf replenishΔ=$d_rep (lim $HEALTH_ERR_DELTA)"
			_health_fail_mode && fail=1
		fi
		# replenish_ok growth is expected on resize/open — log only; T16 asserts directionality.
		_HEALTH_ERR_INV=$inv
		_HEALTH_ERR_NOBUF=$nobuf
		_HEALTH_ERR_REP=$rep
		_HEALTH_REP_OK=$repok

		# --- load / optional CPU ---
		load=$(_loadavg1)
		n=$(_nproc)
		# bash arithmetic needs integer load*100
		load_lim=$((n * HEALTH_LOAD_MULT * 100))
		log "health[$label]: loadavg1=$load nproc=$n"
		if awk -v L="$load" -v lim="$load_lim" 'BEGIN { exit !((L * 100) > lim) }'; then
			_health_note_alert "loadavg1=$load high after $label (nproc=$n ×${HEALTH_LOAD_MULT})"
			_health_fail_mode && fail=1
		fi
		if [[ "${HEALTH_CPU:-0}" = 1 ]]; then
			_cpu_sample_1s
			log "health[$label]: CPU 1s idle=${_CPU_IDLE_PCT}% softirq=${_CPU_SOFTIRQ_PCT}% steal=${_CPU_STEAL_PCT}%"
			if [[ "${_CPU_STEAL_PCT:-0}" -gt "$HEALTH_STEAL_PCT" ]]; then
				_health_note_alert "CPU steal=${_CPU_STEAL_PCT}% after $label (lim ${HEALTH_STEAL_PCT}%)"
				_health_fail_mode && fail=1
			fi
		fi
	fi

	# --- dmesg: kmemleak reports, RCU stalls / hung tasks, ibmveth WARN
	#     (since mark; do not advance) ---
	mark=$(cat "$LOGDIR/dmesg.mark" 2>/dev/null || echo 0)
	dmesg_since "$mark" "$LOGDIR/dmesg-health.txt"
	if [[ -s "$LOGDIR/dmesg-health.txt" ]]; then
		leak_count=$(grep -ciE 'unreferenced object|suspected memory leak' "$LOGDIR/dmesg-health.txt" || true)
		stall_count=$(grep -ciE "$STALL_RE" "$LOGDIR/dmesg-health.txt" || true)
		warn_count=$(grep -ciE 'ibmveth.*(WARN|WARNING)|WARNING:.*ibmveth|WARN_ON' "$LOGDIR/dmesg-health.txt" || true)
	fi
	if [[ "${leak_count:-0}" -gt 0 ]]; then
		_health_note_alert "dmesg $leak_count kmemleak report line(s) after $label (see $KMEMLEAK)"
		grep -iE 'unreferenced object|suspected memory leak' "$LOGDIR/dmesg-health.txt" | tail -10 | \
			while read -r line; do log "  $line"; done
		fail=1
	fi
	if [[ "${stall_count:-0}" -gt 0 ]]; then
		if grep -q 'task:kmemleak' "$LOGDIR/dmesg-health.txt" &&
		   ! grep -Eq "$STACK_DRIVER_RE" "$LOGDIR/dmesg-health.txt"; then
			# kmemleak frees its tracking objects through RCU, so a
			# stalled grace period also shows up as slab growth.
			_health_note_alert "dmesg $stall_count RCU stall / hung task line(s) after $label; the stalled task is kmemleak, no driver frame (debug kernel; slab growth and tasks hung on RCU follow from it)"
			_health_fail_mode && fail=1
		else
			_health_note_alert "dmesg $stall_count RCU stall / hung task line(s) after $label"
			fail=1
		fi
		grep -iE "$STALL_RE|^.{0,20}task:" "$LOGDIR/dmesg-health.txt" | tail -8 | \
			while read -r line; do log "  $line"; done
	fi
	if [[ "${warn_count:-0}" -gt 0 ]]; then
		_health_note_alert "dmesg $warn_count ibmveth/WARN-related line(s) after $label"
		dmesg | tail -n "$delta" | grep -iE 'ibmveth.*(WARN|WARNING)|WARNING:.*ibmveth|WARN_ON' | tail -8 | \
			while read -r line; do log "  $line"; done
		_health_fail_mode && fail=1
	fi

	_MEM_PREV_AVAIL=$avail
	_MEM_PREV_SLAB=$slab

	if [[ "$fail" -eq 1 ]]; then
		die "CHECK_HEALTH failed after $label (see $HEALTH_LOG)"
	fi
	ok "health check after $label"
}

# Backward-compatible alias.
mem_check_after() { health_check_after "$@"; }

# End-of-suite summary vs baseline (always when CHECK_HEALTH on).
health_summary() {
	local avail slab soft soft_d soft_t base_d base_t dd dt irqs msg
	local load n inv nobuf rep

	_health_enabled || return 0
	avail=$(_mem_read_kb MemAvailable)
	slab=$(_mem_read_kb Slab)
	avail=${avail:-0}; slab=${slab:-0}
	soft=$(_softnet_totals)
	soft_d=$(awk '{print $1}' <<<"$soft")
	soft_t=$(awk '{print $2}' <<<"$soft")
	base_d=$(awk '{print $1}' <<<"${_SOFTNET_BASE:-0 0}")
	base_t=$(awk '{print $2}' <<<"${_SOFTNET_BASE:-0 0}")
	dd=$((soft_d - base_d))
	dt=$((soft_t - base_t))
	irqs=$(count_iface_irqs 2>/dev/null || echo 0)
	load=$(_loadavg1)
	n=$(_nproc)
	inv=$(stat_val rx_invalid_buffer 2>/dev/null || echo 0); inv=${inv:-0}
	nobuf=$(stat_val rx_no_buffer 2>/dev/null || echo 0); nobuf=${nobuf:-0}
	rep=$(stat_val replenish_add_buff_failure 2>/dev/null || echo 0); rep=${rep:-0}

	log "========== HEALTH SUMMARY (suite vs baseline) =========="
	log "  MemAvailable: $((_MEM_BASE_AVAIL / 1024)) → $((avail / 1024)) MB  (Δ=$(( (avail - _MEM_BASE_AVAIL) / 1024 )) MB)"
	log "  Slab:         $((_MEM_BASE_SLAB / 1024)) → $((slab / 1024)) MB  (Δ=$(( (slab - _MEM_BASE_SLAB) / 1024 )) MB)"
	log "  softnet:      dropped Δ=$dd  time_squeeze Δ=$dt"
	log "  irqs now:     $irqs  (baseline $_HEALTH_IRQ_BASE)  rx=$(current_rx 2>/dev/null || echo ?)"
	log "  loadavg1:     $load  (nproc=$n)"
	log "  adapter err:  invalid=$inv no_buffer=$nobuf replenish_fail=$rep"
	log "  replenish_ok: ${_HEALTH_REP_OK:-?}"
	log "  detail log:   $HEALTH_LOG"

	# End-of-suite 1s CPU sample (cheap once).
	_cpu_sample_1s
	log "  CPU 1s:       idle=${_CPU_IDLE_PCT}% softirq=${_CPU_SOFTIRQ_PCT}% steal=${_CPU_STEAL_PCT}%"
	if [[ "${_CPU_STEAL_PCT:-0}" -gt "$HEALTH_STEAL_PCT" ]]; then
		_health_note_alert "end-suite CPU steal=${_CPU_STEAL_PCT}% (lim ${HEALTH_STEAL_PCT}%)"
	fi

	if [[ "${_HEALTH_ALERTS:-0}" -eq 0 ]]; then
		ok "HEALTH PASS — no alerts this suite"
	else
		alert "HEALTH ALERTS: ${_HEALTH_ALERTS} during suite (soft unless HEALTH_FAIL=1)"
		for msg in "${_HEALTH_ALERT_MSGS[@]+"${_HEALTH_ALERT_MSGS[@]}"}"; do
			log "  • $msg"
		done
	fi

	{
		echo "=== HEALTH SUMMARY $(date '+%F %T') ==="
		echo "Avail_MB ${_MEM_BASE_AVAIL}->${avail} Slab_MB ${_MEM_BASE_SLAB}->${slab}"
		echo "softnet_dropped_delta=$dd softnet_squeeze_delta=$dt irqs=$irqs load=$load"
		echo "err_inv=$inv err_nobuf=$nobuf err_rep=$rep"
		echo "cpu_idle=${_CPU_IDLE_PCT} softirq=${_CPU_SOFTIRQ_PCT} steal=${_CPU_STEAL_PCT}"
		echo "alerts=${_HEALTH_ALERTS:-0}"
		echo
	} >>"$HEALTH_LOG"
}

# End-of-suite: try a clean unload/reload probe only if HEALTH_UNLOAD=1.
# Skipped by default under EXTERNAL_IPERF (would kill lab traffic).
health_unload_probe() {
	local saved_ip

	_health_enabled || return 0
	[[ "${HEALTH_UNLOAD:-0}" = 1 ]] || return 0
	[[ "${EXTERNAL_IPERF:-0}" = 1 ]] && {
		log "HEALTH_UNLOAD skipped under EXTERNAL_IPERF (would kill lab iperf)"
		return 0
	}

	log "=== health unload probe ==="
	saved_ip=$(save_iface_ipv4)
	iface_down 2>/dev/null || true
	sleep 1
	assert_reload_safe
	if ! rmmod ibmveth 2>/dev/null; then
		log "WARN: rmmod ibmveth failed (module busy? holders=$(ls /sys/module/ibmveth/holders 2>/dev/null | tr '\n' ' '))"
		_health_fail_mode && die "CHECK_HEALTH: rmmod failed"
		iface_up 2>/dev/null || true
		return 0
	fi
	ok "rmmod ibmveth succeeded"
	sleep 1
	if [[ "${IBMVETH_DYNDBG:-0}" = 1 || "${DYNDBG:-0}" = 1 ]]; then
		load_ibmveth "+p"
	else
		load_ibmveth
	fi
	sleep 2
	ip link show "$IFACE" >/dev/null || die "netdev $IFACE missing after health reload"
	iface_up
	restore_iface_ipv4 "$saved_ip"
	[[ -n "${PEER:-}" ]] && ping_ok || true
	ok "health unload/reload probe passed"
}


: "${IPERF_PORTS:=5201 5202 5203 5204 5205 5206 5207 5208 5209 5210 5211 5212 5213 5214 5215 5216}"
# Space-separated PIDs of iperf3 -s we started (do not killall — may kill user clients).
: "${IPERF_SERVER_PIDS:=}"

# Proof thresholds for real bulk inbound (not ping/ARP noise).
# Override: MIN_RX_DELTA=5000 RX_SAMPLE_SECS=5 MIN_ACTIVE_RX_QUEUES=2
: "${RX_SAMPLE_SECS:=5}"
: "${MIN_RX_DELTA:=10000}"          # sysfs rx_packets increase over sample
: "${MIN_ACTIVE_RX_QUEUES:=2}"      # distinct queues with IRQ or qstats packet Δ>0
: "${MQ_PROOF_RX:=8}"               # RX queue count used for MQ spread proof

count_rx_queue_rows() {
	count_rx_stat_rows
}

# Print "qid rx_packets" for each RX queue from netdev qstats-get
# (scope queue), over raw generic netlink so no ynl or kernel tree is
# needed. Prints nothing if python3 or qstats is missing.
_qstats_rx_packets() {
	command -v python3 >/dev/null 2>&1 || return 0
	python3 - "$IFACE" 2>/dev/null <<'PYEOF' || true
import socket, struct, sys
s = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 16)
s.bind((0, 0))
seq = 0
def attr(t, data):
    a = struct.pack("HH", 4 + len(data), t) + data
    return a + b"\0" * (-len(a) % 4)
def req(fam, cmd, flags, attrs):
    global seq
    seq += 1
    body = struct.pack("BBH", cmd, 1, 0) + attrs
    s.send(struct.pack("IHHII", 16 + len(body), fam, flags, seq, 0) + body)
    out = []
    while True:
        buf = s.recv(1 << 16)
        off = 0
        while off < len(buf):
            ln, typ = struct.unpack_from("IH", buf, off)
            if typ == 3:
                return out
            if typ == 2:
                err = struct.unpack_from("i", buf, off + 16)[0]
                if err:
                    raise OSError(-err, "netlink")
                return out
            a, p = {}, off + 20
            while p < off + ln:
                al, at = struct.unpack_from("HH", buf, p)
                a[at & 0x3fff] = buf[p + 4:p + al]
                p += (al + 3) & ~3
            out.append(a)
            off += (ln + 3) & ~3
        if not flags & 0x300:
            return out
def uint(b):
    return struct.unpack("Q" if len(b) == 8 else "I", b)[0]
fam = req(0x10, 3, 1, attr(2, b"netdev\0"))[0]
fid = struct.unpack("H", fam[1][:2])[0]
idx = socket.if_nametoindex(sys.argv[1])
# QSTATS_GET = 12 with IFINDEX = 1 and SCOPE = 4 (queue = 1). Replies
# carry QUEUE_TYPE = 2 (RX = 0), QUEUE_ID = 3 and RX_PACKETS = 8.
for q in req(fid, 12, 0x301,
             attr(1, struct.pack("I", idx)) + attr(4, struct.pack("I", 1))):
    if uint(q.get(2, b"\0\0\0\0")) == 0 and 3 in q and 8 in q:
        print(uint(q[3]), uint(q[8]))
PYEOF
}

# Print "qid irq_count rx_packets" for each live RX IRQ. IRQ counts come
# from /proc/interrupts; rx_packets from qstats (0 when unavailable). A
# queue that stays in NAPI polling under load takes no interrupts, so
# callers count a queue as active when either column moves.
snapshot_rx_queue_activity() {
	local vio pk
	vio=$(iface_vio_id)
	pk=$(_qstats_rx_packets | tr '\n' ' ')
	awk -v iface="$IFACE" -v vio="$vio" -v pk="$pk" '
		BEGIN {
			maxq = -1
			n = split(pk, f, " ")
			for (i = 1; i < n; i += 2)
				pkts[f[i]] = f[i + 1]
		}
		$1 ~ /^[0-9]+:/ {
			name = $NF
			sum = 0
			for (i = 2; i < NF; i++) {
				if ($i ~ /^[0-9]+$/)
					sum += $i + 0
				else
					break
			}
			q = -1
			if (name == iface)
				q = 0
			else if (vio != "" && name ~ ("^ibmveth-" vio "-rx[0-9]+$")) {
				q = name
				sub("^ibmveth-" vio "-rx", "", q)
				q = q + 0
			}
			if (q >= 0) {
				irq[q] = sum
				if (q > maxq) maxq = q
				seen[q] = 1
			}
		}
		END {
			for (i = 0; i <= maxq; i++)
				if (i in seen)
					printf "%d %.0f %.0f\n", i, irq[i], pkts[i]
		}
	' /proc/interrupts
}

# "qid rx_packets" per RX queue (qstats); the name older scripts used
# for ethtool -S rxN_packets.
snapshot_rx_queue_packets() {
	_qstats_rx_packets
}

# Print "qid rx_packets rx_hw_drops rx_alloc_fail" per RX queue.
#
# _qstats_rx_packets() only decodes RX_PACKETS (attr 8). The drop/alloc
# counters are what separate the two failure modes of a starved queue:
# rx-alloc-fail = the driver could not post buffers (skb/DMA), rx-hw-drops =
# PHYP discarded frames because no buffer was posted. Attribute ids come from
# Documentation/netlink/specs/netdev.yaml, where rx-packets is pinned at 8 and
# the rest follow in order: rx-bytes 9, tx-packets 10, tx-bytes 11,
# rx-alloc-fail 12, rx-hw-drops 13, rx-hw-drop-overruns 14.
#
# ibmveth samples PHYP's per-queue no-buffer word lazily (in the replenish that
# only a poll runs, plus once before H_FREE_LOGICAL_LAN), so rx_hw_drops on a
# queue that never polls stays frozen at its last value. Sample *after* ifdown
# to recover what a wedged queue actually dropped.
_qstats_rx_q() {
	command -v python3 >/dev/null 2>&1 || return 0
	python3 - "$IFACE" 2>/dev/null <<'PYEOF' || true
import socket, struct, sys
s = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 16)
s.bind((0, 0))
seq = 0
def attr(t, data):
    a = struct.pack("HH", 4 + len(data), t) + data
    return a + b"\0" * (-len(a) % 4)
def req(fam, cmd, flags, attrs):
    global seq
    seq += 1
    body = struct.pack("BBH", cmd, 1, 0) + attrs
    s.send(struct.pack("IHHII", 16 + len(body), fam, flags, seq, 0) + body)
    out = []
    while True:
        buf = s.recv(1 << 16)
        off = 0
        while off < len(buf):
            ln, typ = struct.unpack_from("IH", buf, off)
            if typ == 3:
                return out
            if typ == 2:
                err = struct.unpack_from("i", buf, off + 16)[0]
                if err:
                    raise OSError(-err, "netlink")
                return out
            a, p = {}, off + 20
            while p < off + ln:
                al, at = struct.unpack_from("HH", buf, p)
                a[at & 0x3fff] = buf[p + 4:p + al]
                p += (al + 3) & ~3
            out.append(a)
            off += (ln + 3) & ~3
        if not flags & 0x300:
            return out
def uint(b):
    return struct.unpack("Q" if len(b) == 8 else "I", b)[0]
fam = req(0x10, 3, 1, attr(2, b"netdev\0"))[0]
fid = struct.unpack("H", fam[1][:2])[0]
idx = socket.if_nametoindex(sys.argv[1])
for q in req(fid, 12, 0x301,
             attr(1, struct.pack("I", idx)) + attr(4, struct.pack("I", 1))):
    if uint(q.get(2, b"\0\0\0\0")) == 0 and 3 in q:
        print(uint(q[3]), uint(q.get(8, b"\0" * 8)),
              uint(q.get(13, b"\0" * 8)), uint(q.get(12, b"\0" * 8)))
PYEOF
}

# "qid irq rx_packets rx_hw_drops rx_alloc_fail" per live RX queue.
# irq from /proc/interrupts, the rest from qstats. Empty when qstats is
# unavailable (pre-s2 kernel); callers must then fall back to irq only.
snapshot_rx_queue_stats() {
	local vio qs
	vio=$(iface_vio_id)
	qs=$(_qstats_rx_q | tr '\n' ' ')
	awk -v iface="$IFACE" -v vio="$vio" -v qs="$qs" '
		BEGIN {
			maxq = -1
			n = split(qs, f, " ")
			for (i = 1; i + 3 <= n; i += 4) {
				pk[f[i]] = f[i + 1]
				hd[f[i]] = f[i + 2]
				af[f[i]] = f[i + 3]
				seen[f[i]] = 1
				if (f[i] + 0 > maxq)
					maxq = f[i] + 0
			}
		}
		$1 ~ /^[0-9]+:/ {
			name = $NF
			sum = 0
			for (i = 2; i < NF; i++) {
				if ($i ~ /^[0-9]+$/)
					sum += $i + 0
				else
					break
			}
			q = -1
			if (name == iface)
				q = 0
			else if (vio != "" && name ~ ("^ibmveth-" vio "-rx[0-9]+$")) {
				q = name
				sub("^ibmveth-" vio "-rx", "", q)
				q = q + 0
			}
			if (q >= 0) {
				irq[q] = sum
				seen[q] = 1
				if (q > maxq)
					maxq = q
			}
		}
		END {
			for (i = 0; i <= maxq; i++)
				if (i in seen)
					printf "%d %.0f %.0f %.0f %.0f\n", i, irq[i], pk[i], hd[i], af[i]
		}
	' /proc/interrupts
}

# Per-queue verdict table from four snapshot_rx_queue_stats files:
#   $1,$2 = baseline before/after (which queues are live under this traffic)
#   $3,$4 = window before/after  (is the queue still moving now)
# Prints "qid base_pk_delta now_pk_delta status". Only STARVED is a failure:
#
#   moving    np>0 or ni>0 in the window
#   idle      did not move in the baseline either (RSS never used it: not a bug)
#   STARVED   moved in the baseline, flat now, and at least one other queue is
#             still moving — i.e. the device is delivering, just not on this one
#   flat      moved in the baseline, flat now, but *no* queue is moving at all:
#             no traffic (or every queue dead), so nothing can be concluded
#             about this queue. Without this state a peer-iperf that exited
#             mid-run looks exactly like N starved queues.
#   gone      the queue is absent from the window (ethtool -L shrank the count,
#             or the device is down): it cannot be starved, it does not exist
#   reset     a counter went backwards, so the queue was recreated/reallocated
#             and the delta is meaningless
#
# The idle/gone/flat/reset states exist purely to keep the harness from
# fabricating a wedge: only two flat snapshots of a queue that provably used to
# carry traffic, while other queues still carry it, is evidence.
rx_queue_report() {
	awk -v f1="$1" -v f2="$2" -v f3="$3" -v f4="$4" '
		function load(path, pk, irq,   line, f) {
			while ((getline line < path) > 0) {
				split(line, f, " ")
				pk[f[1]] = f[3]
				irq[f[1]] = f[2]
				seen[f[1]] = 1
			}
			close(path)
		}
		BEGIN {
			# Explicit loads, not FILENAME dispatch: callers legitimately pass
			# the same snapshot twice (baseline == window).
			load(f1, b0, bi0)
			load(f2, b1, bi1)
			load(f3, n0, ni0)
			load(f4, n1, ni1)
			for (q in seen) {
				if ((q in n1) || (q in n0))
					present[q] = 1
				if ((n1[q] - n0[q]) > 0 || (ni1[q] - ni0[q]) > 0)
					nmoving++
			}
			for (q in seen) {
				bp = b1[q] - b0[q]
				bi = bi1[q] - bi0[q]
				np = n1[q] - n0[q]
				ni = ni1[q] - ni0[q]
				if (!(q in present))
					st = "gone"
				else if (np < 0 || ni < 0 || bp < 0 || bi < 0)
					st = "reset"
				else if ((bp > 0 || bi > 0) && np == 0 && ni == 0)
					st = (nmoving > 0) ? "STARVED" : "flat"
				else if (np > 0 || ni > 0)
					st = "moving"
				else
					st = "idle"
				printf "%d %d %d %s\n", q, bp, np, st
			}
		}
	' </dev/null | sort -n
}

# Label the running ibmveth tree for evidence logs. The arm-in-open fix (v3.2)
# adds no symbol; the refill work (v2-refill) does, so it is detectable.
ibmveth_variant() {
	if grep -qw ibmveth_refill_work /proc/kallsyms 2>/dev/null; then
		echo "refill-work"
	elif ! ethtool -S "$IFACE" 2>/dev/null |
		grep -q '^ *replenish_add_buff_success:'; then
		echo "pre-s2"
	else
		echo "s2-v2-or-arm-in-open"
	fi
}

# Snapshot per-queue activity into a file: "qid irq rx_packets hw_drops
# alloc_fail" (hw_drops/alloc_fail are 0 on trees without netdev qstats).
rx_qsnap() { # $1=file
	if snapshot_rx_queue_stats >"$1" 2>/dev/null && [[ -s "$1" ]]; then
		return 0
	fi
	snapshot_rx_queue_activity 2>/dev/null |
		awk '{ printf "%d %.0f %.0f 0 0\n", $1, $2, $3 }' >"$1"
	return 0
}

# Total per-queue rx_packets recorded in a snapshot file ($1)
rx_snap_sum() { awk '{ s += $3 } END { print s + 0 }' "$1"; }

# Number of RX queues present in a snapshot file ($1)
rx_snap_n() { awk 'END { print NR + 0 }' "$1"; }

# Is this end's generator for the peer traffic still running? If the peer iperf
# exited mid-round every queue goes flat, which without this check would read as
# "N starved queues". Callers must treat a dead generator as inconclusive
# instead of a wedge.
peer_traffic_alive() {
	[[ -n "${PEER_IPERF_PID:-}" ]] || return 1
	kill -0 "$PEER_IPERF_PID" 2>/dev/null
}

# Read a line from the controlling terminal (works under sudo).
tty_read() {
	local prompt=$1
	local __var=$2
	local line
	if [[ ! -r /dev/tty ]]; then
		die "no /dev/tty — run from an interactive shell (or NONINTERACTIVE=1)"
	fi
	# Print prompt to stderr so it shows even if stdout is redirected
	printf '%s' "$prompt" >/dev/tty
	IFS= read -r line </dev/tty || die "failed reading from /dev/tty"
	printf '\n' >/dev/tty
	printf -v "$__var" '%s' "$line"
}

# Start iperf3 -s on DUT (RX sink). Tracks only PIDs we spawn.
# If RESTART_IPERF=1 (default for heavy gate), kill existing listeners on
# IPERF_PORTS first — stale -s after module reload often looks "up" but
# clients never produce RX Δ.
# EXTERNAL_IPERF=1: lab already runs server+client — do not touch iperf.
# ---- suite-owned peer traffic (AUTO_PEER_IPERF=1) --------------------------
# Inbound RX testing needs the PEER to send. Instead of logging into lp7 by hand,
# the suite can drive it over ssh once a key is installed there:
#   ssh-copy-id -i ${PEER_SSH_KEY}.pub root@<peer>
: "${AUTO_PEER_IPERF:=0}"          # 1 = suite starts/stops peer iperf itself
: "${PEER_SSH:=root@$PEER}"        # user@host for the peer
: "${PEER_SSH_KEY:=/root/.ssh/lpar_tests_ed25519}"
: "${PEER_SSH_OPTS:=-o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR -o StrictHostKeyChecking=accept-new}"
: "${PEER_SSH_MUX:=1}"             # 1 = reuse one ssh connection to the peer
: "${PEER_SSH_CTL:=/tmp/lpar-tests-ssh-%C}"
: "${PEER_IPERF3:=iperf3}"
: "${PEER_IPERF_PARALLEL:=4}"
: "${PEER_IPERF_TIME:=0}"          # 0 = run until stopped
: "${PEER_IPERF_UDP:=0}"           # 1 = UDP (-u -b 0): no TCP state to recover
                                   #     after a link flap, so rx liveness
                                   #     measures the NIC and not RTO backoff
PEER_IPERF_PID=""

peer_ssh() {
	local args=()
	[[ -r "$PEER_SSH_KEY" ]] && args=(-i "$PEER_SSH_KEY" -o IdentitiesOnly=yes)
	# One multiplexed connection for the whole run. With AUTO_PEER_IPERF the
	# peer sits under a UDP flood during the test, and a *fresh* handshake then
	# takes 90 s or more: KEX competes with the flood for the peer's TX queue.
	# A master opened before the flood turns every later call into a few bytes.
	[[ "${PEER_SSH_MUX:-1}" = 1 ]] && args+=(-o ControlMaster=auto \
		-o "ControlPath=${PEER_SSH_CTL}" -o ControlPersist=120)
	# shellcheck disable=SC2086
	ssh "${args[@]}" $PEER_SSH_OPTS "$PEER_SSH" "$@"
}

# Drop the multiplexed connection (no-op when muxing is off).
peer_ssh_close() {
	[[ "${PEER_SSH_MUX:-1}" = 1 ]] || return 0
	local args=()
	[[ -r "$PEER_SSH_KEY" ]] && args=(-i "$PEER_SSH_KEY" -o IdentitiesOnly=yes)
	timeout 5 ssh "${args[@]}" -o "ControlPath=${PEER_SSH_CTL}" -O exit \
		"$PEER_SSH" >/dev/null 2>&1 || true
	return 0
}

peer_ssh_ready() {
	[[ "${AUTO_PEER_IPERF:-0}" = 1 ]] || return 1
	# EXTERNAL_IPERF=1 suppresses start_iperf_servers(), so peer clients would
	# have nothing to connect to and exit immediately. That combination is a
	# silent misconfiguration; refuse it loudly.
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		warn "AUTO_PEER_IPERF=1 has no effect while EXTERNAL_IPERF=1"
		warn "  (the suite suppresses its local iperf3 servers, so peer clients fail)"
		warn "  set EXTERNAL_IPERF=0 to let the suite own both ends"
		return 1
	fi
	command -v ssh >/dev/null 2>&1 || { warn "AUTO_PEER_IPERF: no ssh client on DUT"; return 1; }
	if ! peer_ssh true >/dev/null 2>&1; then
		warn "AUTO_PEER_IPERF: cannot ssh $PEER_SSH"
		warn "  install ${PEER_SSH_KEY}.pub in root@$PEER:/root/.ssh/authorized_keys"
		warn "  or set PEER_SSH=user@host / PEER_SSH_KEY=/path/to/key"
		return 1
	fi
	if ! peer_ssh "command -v $PEER_IPERF3" >/dev/null 2>&1; then
		warn "AUTO_PEER_IPERF: $PEER_IPERF3 not installed on $PEER_SSH"
		return 1
	fi
	return 0
}

# Start inbound traffic: peer runs one iperf3 client per port against DUT_IP.
start_peer_iperf() {
	local ip=${DUT_IP:-} ports=${IPERF_PORTS:-${IPERF_PORT_FIRST:-5201}} p cmd=""

	[[ -n "$ip" ]] || ip=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
	[[ -n "$ip" ]] || { warn "start_peer_iperf: no DUT address on $IFACE (set DUT_IP)"; return 1; }

	for p in $ports; do
		local udp=""
		[[ "${PEER_IPERF_UDP:-0}" = 1 ]] && udp="-u -b 0"
		cmd+="$PEER_IPERF3 -c $ip -t $PEER_IPERF_TIME -P $PEER_IPERF_PARALLEL $udp -p $p >/dev/null 2>&1 & "
	done
	cmd+="wait"
	stop_peer_clients
	log "peer iperf: $PEER_SSH -> $ip ports [$ports] P=$PEER_IPERF_PARALLEL t=$PEER_IPERF_TIME"
	# shellcheck disable=SC2086
	peer_ssh "$cmd" >"$LOGDIR/peer-iperf.log" 2>&1 &
	PEER_IPERF_PID=$!
	sleep 3
	if ! kill -0 "$PEER_IPERF_PID" 2>/dev/null; then
		warn "peer iperf exited immediately (see $LOGDIR/peer-iperf.log)"
		PEER_IPERF_PID=""
		return 1
	fi
	return 0
}

# Remote iperf3 server on the peer, for outbound/RX-large-send tests that need
# a receiver (t31 active mode). Port defaults to IPERF_PORT_FIRST.
#
# IMPORTANT: never blanket-kill iperf3 on the peer. With AUTO_PEER_IPERF=1 the
# suite runs its own inbound *clients* there (start_peer_iperf), and a
# `pkill -x iperf3` (what this used to do) silently killed them, so every later
# MQ-RX proof failed with 'bulk RX not proven (Δ=0)' until the run ended.
peer_port_listening() {
	peer_ssh "ss -ltn 2>/dev/null | grep -q ':$1 '" >/dev/null 2>&1
}

start_peer_server() {
	local port=${IPERF_PORT_FIRST:-5201}
	if peer_port_listening "$port"; then
		log "peer server: $PEER_SSH already listening on $port (reusing it)"
		PEER_SERVER_STARTED=0
		return 0
	fi
	# No "iperf3 -s" text in a command we also pkill on — that used to match
	# the remote shell's own cmdline and kill the session before it started.
	if peer_ssh "setsid $PEER_IPERF3 -s -p $port </dev/null >/tmp/peer-iperf-s.log 2>&1 & sleep 2; ss -ltn | grep -q ':$port'" >/dev/null 2>&1; then
		log "peer server: $PEER_SSH listening on $port"
		PEER_SERVER_STARTED=1
		PEER_SERVER_PORT=$port
		return 0
	fi
	warn "peer server: $PEER_IPERF3 -s on $PEER_SSH:$port did not come up"
	return 1
}

# Kill only the listener we started, and only by port (fuser), so nothing else
# on the peer is touched.
stop_peer_server() {
	if [[ "${PEER_SERVER_STARTED:-0}" = 1 && -n "${PEER_SERVER_PORT:-}" ]]; then
		peer_ssh "fuser -k ${PEER_SERVER_PORT}/tcp >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
	fi
	PEER_SERVER_STARTED=0
	return 0
}

# Suite-owned inbound load should still be flowing before an MQ-RX proof. Any
# step that touched the peer's iperf3 (or a DUT server that died) leaves the
# proof to fail for the wrong reason, so re-establish it when it is flat.
ensure_auto_peer_iperf() {
	[[ "${AUTO_PEER_IPERF:-0}" = 1 && "${EXTERNAL_IPERF:-0}" != 1 ]] || return 0
	local before after
	before=$(sum_rx_packets)
	sleep 2
	after=$(sum_rx_packets)
	if (( after - before >= 1000 )); then
		return 0
	fi
	warn "suite-owned inbound traffic is flat (Δ=$((after - before)) in 2s) — restarting DUT servers + peer clients"
	peer_ssh_ready || { warn "cannot reach $PEER_SSH to restart peer clients"; return 1; }
	RESTART_IPERF=0 start_iperf_servers || warn "restarting DUT iperf servers failed"
	start_peer_iperf || { warn "restarting peer iperf clients failed"; return 1; }
	sleep 3
	before=$(sum_rx_packets); sleep 2; after=$(sum_rx_packets)
	log "inbound after restart: Δ=$((after - before)) in 2s"
	return 0
}

# Peer-side clients only: nothing local is touched, so this is safe to call
# while the DUT's own iperf3 listeners are already running (start_peer_iperf
# uses it to clear stragglers from a previous, possibly killed, run).
stop_peer_clients() {
	timeout 8 peer_ssh "pkill -x iperf3" >/dev/null 2>&1 || true
	return 0
}

# Stop everything the suite started for peer traffic. ORDER MATTERS: the peer's
# UDP clients exit on ICMP port-unreachable, so dropping the local listeners
# stops the flood in milliseconds, while a peer_ssh pkill needs a handshake over
# the very queue the flood is filling (measured: 90 s+ sobbing cleanup, and
# cleanup is exactly when a killed run has no time). Local first, always.
stop_peer_iperf() {
	local pid
	[[ -n "${PEER_IPERF_PID:-}" ]] && { kill "$PEER_IPERF_PID" 2>/dev/null || true; PEER_IPERF_PID=""; }
	if [[ "${EXTERNAL_IPERF:-0}" != 1 ]]; then
		# shellcheck disable=SC2046
		for pid in $(ss -ltnp 2>/dev/null | awk '/iperf3/ {
				while (match($0, /pid=[0-9]+/)) {
					print substr($0, RSTART+4, RLENGTH-4)
					$0 = substr($0, RSTART+RLENGTH)
				}
			}'); do
			kill "$pid" 2>/dev/null || true
		done
	fi
	stop_peer_clients
	peer_ssh_close
	return 0
}

start_iperf_servers() {
	local p n=0 pid

	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		log "EXTERNAL_IPERF=1 — not starting/restarting iperf3 (lab-owned)"
		n=$(ss -ltnp 2>/dev/null | grep -c iperf3) || true
		n=${n:-0}
		log "iperf3 listeners currently: $n (left untouched)"
		return 0
	fi

	need_iperf3

	if [[ "${RESTART_IPERF:-1}" = 1 ]]; then
		log "RESTART_IPERF=1 — clearing listeners on: $IPERF_PORTS"
		for p in $IPERF_PORTS; do
			while read -r pid; do
				[[ -n "$pid" ]] || continue
				kill "$pid" 2>/dev/null || true
			done < <(ss -ltnp 2>/dev/null | awk -v p=":$p" '
				$0 ~ p {
					while (match($0, /pid=[0-9]+/)) {
						print substr($0, RSTART+4, RLENGTH-4)
						$0 = substr($0, RSTART+RLENGTH)
					}
				}')
		done
		sleep 1
		IPERF_SERVER_PIDS=
	fi

	for p in $IPERF_PORTS; do
		if ss -ltn 2>/dev/null | grep -qE ":${p}([[:space:]]|$)"; then
			log "iperf3 still listening on :$p (left in place)"
			pid=$(ss -ltnp 2>/dev/null | awk -v p=":$p" '
				$0 ~ p {
					if (match($0, /pid=[0-9]+/)) {
						print substr($0, RSTART+4, RLENGTH-4)
						exit
					}
				}')
			[[ -n "$pid" ]] && IPERF_SERVER_PIDS+=" $pid"
		else
			"$IPERF3" -s -p "$p" -D || die "failed to start $IPERF3 -s -p $p"
			n=$((n + 1))
			pid=$(ss -ltnp 2>/dev/null | awk -v p=":$p" '
				$0 ~ p {
					if (match($0, /pid=[0-9]+/)) {
						print substr($0, RSTART+4, RLENGTH-4)
						exit
					}
				}')
			[[ -n "$pid" ]] && IPERF_SERVER_PIDS+=" $pid"
		fi
	done
	sleep 1
	n=$(ss -ltnp 2>/dev/null | grep -c iperf3) || true
	n=${n:-0}
	[[ "$n" -ge 1 ]] || die "no iperf3 listeners after start"
	ok "iperf3 servers: $n listener(s) on DUT ($IPERF3)"
	ss -ltnp 2>/dev/null | grep iperf3 | head -5 | while read -r line; do log "  $line"; done
}

stop_iperf_servers() {
	local pid

	[[ "${AUTO_PEER_IPERF:-0}" = 1 ]] && stop_peer_iperf
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		log "EXTERNAL_IPERF=1 — not stopping local iperf3 (lab-owned)"
		IPERF_SERVER_PIDS=
		return 0
	fi

	if [[ -z "${IPERF_SERVER_PIDS:-}" ]]; then
		return 0
	fi
	log "stopping iperf3 servers we started:$IPERF_SERVER_PIDS"
	for pid in $IPERF_SERVER_PIDS; do
		kill "$pid" 2>/dev/null || true
	done
	IPERF_SERVER_PIDS=
	sleep 1
}

# Print DUT-side clues when inbound gate fails (Δ=0 or below threshold).
diagnose_inbound_fail() {
	local a b link_rx
	log "=== inbound gate diagnostics ==="
	log "IFACE=$IFACE PEER=$PEER current_rx=$(current_rx) addr=$(save_iface_ipv4)"
	log "thresholds: MIN_RX_DELTA=$MIN_RX_DELTA RX_SAMPLE_SECS=$RX_SAMPLE_SECS EXTERNAL_IPERF=${EXTERNAL_IPERF:-0}"
	if ping -I "$IFACE" -c 2 -W 1 "$PEER" >/dev/null 2>&1; then
		ok "ping -I $IFACE $PEER OK"
	else
		log "WARN: ping -I $IFACE $PEER failed — wrong PEER/L2 or RX dead (bare ping can lie via another NIC)"
	fi
	a=$(sum_rx_packets)
	sleep 2
	b=$(sum_rx_packets)
	log "sysfs rx_packets: $a → $b (Δ=$((b - a)) over 2s)"
	link_rx=$(ip -s link show "$IFACE" 2>/dev/null | awk '/RX:/{getline; print $2; exit}')
	log "ip -s link $IFACE RX packets field≈${link_rx:-?}"
	log "iperf3 listeners: $(ss -ltnp 2>/dev/null | grep -c iperf3 || echo 0)"
	grep -E " ${IFACE}$|ibmveth-.*-rx" /proc/interrupts 2>/dev/null | \
		while read -r line; do log "  irq $line"; done

	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		cat >/dev/tty <<EOF

----------------------------------------------------------------------
EXTERNAL_IPERF=1: harness will not start/stop iperf.
Gate needs total Δ>=$MIN_RX_DELTA over ${RX_SAMPLE_SECS}s on $IFACE.
If Δ is low, raise lab traffic or override: MIN_RX_DELTA=50 RX_SAMPLE_SECS=10
----------------------------------------------------------------------
EOF
		return 0
	fi

	cat >/dev/tty <<EOF

----------------------------------------------------------------------
Low/zero RX Δ on $IFACE. Do this on peer BEFORE typing R:

  pkill iperf3 2>/dev/null
  export DUT_IP=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
  ping -c 3 \$DUT_IP
  # ONE port — must print Mbits/sec (if this fails, paste the error):
  iperf3 -c \$DUT_IP -t 15 -p 5201 -P 1
  # then full:
  for p in $IPERF_PORTS; do iperf3 -c \$DUT_IP -t 3600 -P 4 -p \$p & done

On DUT, watch all queues:
  watch -n2 'grep -E " ${IFACE}$|ibmveth-.*-rx" /proc/interrupts'
Only type R when IRQ counts are climbing across multiple queues.
----------------------------------------------------------------------
EOF
}

# Soft check: any RX counter increase (legacy / ping-level). Prefer prove_*.
inbound_rx_flowing() {
	local wait=${1:-5}
	local a b
	a=$(sum_rx_packets)
	sleep "$wait"
	b=$(sum_rx_packets)
	log "RX packets: $a → $b (Δ=$((b - a)) over ${wait}s)"
	[[ "$b" -gt "$a" ]]
}

# Hard proof: bulk inbound RX (rejects ping/ARP-sized Δ).
# Returns 0 on success. Packet total is ndo_get_stats64 (sysfs); per-queue
# activity is /proc/interrupts plus qstats rx_packets.
prove_bulk_inbound_rx() {
	local label=${1:-bulk-rx}
	local wait=${2:-$RX_SAMPLE_SECS}
	local min_delta=${3:-$MIN_RX_DELTA}
	local q irq pol before_file after_file total=0 active=0 nq
	local b_irq b_pol d_irq d_pol a_pkts b_pkts

	before_file=$(mktemp)
	after_file=$(mktemp)
	snapshot_rx_queue_activity >"$before_file"
	nq=$(wc -l <"$before_file" | tr -d ' ')
	a_pkts=$(sum_rx_packets)
	sleep "$wait"
	snapshot_rx_queue_activity >"$after_file"
	b_pkts=$(sum_rx_packets)
	total=$((b_pkts - a_pkts))

	log "=== $label: ${wait}s sample on $IFACE (need total Δ>=$min_delta; queues=$nq) ==="
	while read -r q irq pol; do
		b_irq=$(awk -v q="$q" '$1 == q { print $2; exit }' "$before_file")
		b_pol=$(awk -v q="$q" '$1 == q { print $3; exit }' "$before_file")
		b_irq=${b_irq:-0}; b_pol=${b_pol:-0}
		d_irq=$((irq - b_irq))
		d_pol=$((pol - b_pol))
		if [[ "$d_irq" -gt 0 || "$d_pol" -gt 0 ]]; then
			active=$((active + 1))
			log "  rx${q} interrupts Δ=$d_irq packets Δ=$d_pol"
		fi
	done <"$after_file"
	rm -f "$before_file" "$after_file"

	log "$label: sysfs rx_packets Δ=$total over ${wait}s across $active queue(s)"
	[[ "$total" -ge "$min_delta" ]] || return 1
	ok "$label: bulk inbound proven (Δ=$total >= $min_delta)"
	return 0
}

# Hard proof: MQ RX under load — bulk + activity on multiple queues.
# Sets RX to MQ_PROOF_RX first (unless SKIP_SET_RX=1).
prove_mq_rx_under_load() {
	local label=${1:-mq-rx-under-load}
	local wait=${RX_SAMPLE_SECS}
	local min_delta=${MIN_RX_DELTA}
	local min_q=${MIN_ACTIVE_RX_QUEUES}
	local q irq pol before_file after_file total=0 active=0 nq want_rx
	local b_irq b_pol d_irq d_pol a_pkts b_pkts

	want_rx=${MQ_PROOF_RX}
	if [[ "${SKIP_SET_RX:-0}" != 1 ]]; then
		iface_up
		ethtool_rx "$want_rx" || die "$label: ethtool -L rx $want_rx failed"
		sleep 1
		nq=$(count_rx_queue_rows)
		[[ "$nq" -eq "$want_rx" ]] || die "$label: expected $want_rx RX queues (ethtool -l), got $nq"
	fi

	before_file=$(mktemp)
	after_file=$(mktemp)
	snapshot_rx_queue_activity >"$before_file"
	nq=$(wc -l <"$before_file" | tr -d ' ')
	a_pkts=$(sum_rx_packets)
	sleep "$wait"
	snapshot_rx_queue_activity >"$after_file"
	b_pkts=$(sum_rx_packets)
	total=$((b_pkts - a_pkts))

	log "=== $label: ${wait}s MQ sample (need Δ>=$min_delta AND >=$min_q active queues; nq=$nq) ==="
	log "  Queue  irq-Δ   pkt-Δ   status"
	log "  -----  ------  ------  ------"
	while read -r q irq pol; do
		b_irq=$(awk -v q="$q" '$1 == q { print $2; exit }' "$before_file")
		b_pol=$(awk -v q="$q" '$1 == q { print $3; exit }' "$before_file")
		b_irq=${b_irq:-0}; b_pol=${b_pol:-0}
		d_irq=$((irq - b_irq))
		d_pol=$((pol - b_pol))
		if [[ "$d_irq" -gt 0 || "$d_pol" -gt 0 ]]; then
			active=$((active + 1))
			log "  rx${q}    $(printf '%6d' $d_irq)  $(printf '%6d' $d_pol)  ACTIVE"
		else
			log "  rx${q}    $(printf '%6d' $d_irq)  $(printf '%6d' $d_pol)  idle"
		fi
	done <"$after_file"
	log "  -----  ------  ------  ------"
	log "  total rx_packets Δ=$total  active=$active/$nq  (need Δ>=$min_delta, queues>=$min_q)"
	rm -f "$before_file" "$after_file"

	[[ "$total" -ge "$min_delta" ]] || \
		die "$label FAIL: bulk RX not proven (Δ=$total < $min_delta) — keep lp7 iperf running"
	if [[ "$nq" -ge 4 ]]; then
		[[ "$active" -ge "$min_q" ]] || \
			die "$label FAIL: MQ spread not proven (only $active/$nq queue(s) active, need >=$min_q). Check lp7 multi-port/-P clients."
	fi
	ok "$label: MQ RX under load proven (Δ=$total, $active/$nq queues active)"
}

# Interactive: print lp7 commands, wait for "yes", prove bulk + MQ RX.
# NONINTERACTIVE=1 skips prompts (still requires traffic already running).
# EXTERNAL_IPERF=1: lab owns iperf — no start/stop/restart, no peer recipe prompt.
# ALLOW_WEAK_RX=1 restores old "continue anyway" escape hatch (not for evidence).
prompt_start_inbound_iperf() {
	local dut_ip tries=0 ans=

	dut_ip=${DUT_IP:-}
	if [[ -z "$dut_ip" ]]; then
		dut_ip=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null \
			| awk '{print $4}' | cut -d/ -f1 | head -1)
	fi
	[[ -n "$dut_ip" ]] || die "set DUT_IP= (this LPAR address on $IFACE)"

	# Suite-owned traffic: log into the peer and run the clients ourselves.
	if [[ "${AUTO_PEER_IPERF:-0}" = 1 ]]; then
		log "AUTO_PEER_IPERF=1 — driving inbound traffic from $PEER_SSH"
		peer_ssh_ready || die "AUTO_PEER_IPERF=1 but the peer is not reachable/usable (see warnings)"
		DUT_IP="$dut_ip"
		RESTART_IPERF="${RESTART_IPERF:-1}" start_iperf_servers
		start_peer_iperf || die "AUTO_PEER_IPERF: could not start peer iperf"
		ethtool_rx "$MQ_PROOF_RX" 2>/dev/null || ethtool_rx 4 || true
		sleep 1
		log "pre-gate geometry: RX=$(current_rx) (want $MQ_PROOF_RX)"
		tries=0
		until prove_bulk_inbound_rx "gate-bulk-peer" "$RX_SAMPLE_SECS" "$MIN_RX_DELTA"; do
			tries=$((tries + 1))
			if [[ $tries -ge 6 ]]; then
				diagnose_inbound_fail
				die "AUTO_PEER_IPERF: no inbound RX from $PEER_SSH after $tries tries"
			fi
			log "WAITING: peer clients not flowing yet (try $tries)"
			sleep 2
		done
		prove_mq_rx_under_load "gate-mq-rx-peer"
		return 0
	fi

	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		log "EXTERNAL_IPERF=1 — skip iperf start/stop/prompt; proving existing inbound RX"
		# Never clear lab-owned listeners.
		RESTART_IPERF=0 start_iperf_servers
		ethtool_rx "$MQ_PROOF_RX" 2>/dev/null || ethtool_rx 4 || true
		sleep 1
		log "pre-gate geometry: RX=$(current_rx) (want $MQ_PROOF_RX for later MQ proof)"
		if ! prove_bulk_inbound_rx "gate-bulk-external" "$RX_SAMPLE_SECS" "$MIN_RX_DELTA"; then
			diagnose_inbound_fail
			die "EXTERNAL_IPERF=1: inbound Δ below MIN_RX_DELTA=$MIN_RX_DELTA / ${RX_SAMPLE_SECS}s (raise lab traffic or lower MIN_RX_DELTA)"
		fi
		prove_mq_rx_under_load "gate-mq-rx-external"
		return 0
	fi

	# Fresh servers after quiet-phase reload/ifdown churn.
	RESTART_IPERF="${RESTART_IPERF:-1}" start_iperf_servers

	# Leave RX at MQ proof geometry so gate sample isn't stuck at RX=1.
	ethtool_rx "$MQ_PROOF_RX" 2>/dev/null || ethtool_rx 4 || true
	sleep 1
	log "pre-gate geometry: RX=$(current_rx) (want $MQ_PROOF_RX for later MQ proof)"

	if [[ "${SIMPLE_IPERF:-0}" = 1 ]]; then
		cat >/dev/tty <<EOF

**********************************************************************
*  HEAVY GATE (SIMPLE_IPERF=1) — one long iperf, soft thresholds     *
*  Not valid for MQ/RSS multi-queue spread claims.                   *
*  Δ=0 is NORMAL until the long client below is running.             *
**********************************************************************
On PEER ($PEER):

  pkill iperf3 2>/dev/null
  export DUT_IP=$dut_ip
  ping -c 3 \$DUT_IP
  # KEEP THIS RUNNING (do not use only a 15s test then stop):
  iperf3 -c \$DUT_IP -t 3600 -P 4 -p 5201 &

On DUT, wait until counters move, then type yes:
  watch -n2 'grep -E " ${IFACE}$|ibmveth-.*-rx" /proc/interrupts'

Need Δ>=$MIN_RX_DELTA / ${RX_SAMPLE_SECS}s (queues>=$MIN_ACTIVE_RX_QUEUES).
DUT listening as $dut_ip on: $IPERF_PORTS
**********************************************************************

EOF
	else
		cat >/dev/tty <<EOF

**********************************************************************
*  HEAVY PHASE GATE — lp7 iperf required from here on                *
*  Quiet tests (T20 reload, T21 get/set, etc.) are already done.     *
*  Δ=0 is NORMAL until you start clients below.                      *
**********************************************************************
On PEER ($PEER), run NOW (old clients died during quiet reload/ifdown):

  pkill iperf3 2>/dev/null
  export DUT_IP=$dut_ip
  ping -c 3 \$DUT_IP
  # smoke (optional), then LONG multi-flow — leave running:
  iperf3 -c \$DUT_IP -t 15 -p 5201 -P 1
  for p in $IPERF_PORTS; do
    iperf3 -c \$DUT_IP -t 3600 -P 4 -p \$p &
  done

On DUT, confirm all queues climbing:
  watch -n2 'grep -E " ${IFACE}$|ibmveth-.*-rx" /proc/interrupts'

Then type yes. Need Δ>=$MIN_RX_DELTA / ${RX_SAMPLE_SECS}s and
>=$MIN_ACTIVE_RX_QUEUES queues at RX=$MQ_PROOF_RX.
DUT listening as $dut_ip on: $IPERF_PORTS
**********************************************************************

EOF
	fi

	if [[ "${NONINTERACTIVE:-0}" = 1 ]]; then
		log "NONINTERACTIVE=1 — checking for existing inbound RX (no prompt)"
	else
		while true; do
			if [[ "${SIMPLE_IPERF:-0}" = 1 ]]; then
				tty_read "Type 'yes' AFTER long iperf (-t 3600) is running and RX moves: " ans
			else
				tty_read "Type 'yes' ONLY after lp7 long multi-flow iperf is running: " ans
			fi
			case "$ans" in
				yes|YES|y|Y) break ;;
				*) printf 'Please type yes (or Ctrl-C to abort).\n' >/dev/tty ;;
			esac
		done
	fi

	while true; do
		if prove_bulk_inbound_rx "gate-bulk" "$RX_SAMPLE_SECS" "$MIN_RX_DELTA"; then
			break
		fi
		tries=$((tries + 1))
		log "WAITING: no bulk RX yet (try $tries) — Δ=0 means lp7 clients not flowing"
		log "         (expected if you have not finished the one-port smoke test)"
		diagnose_inbound_fail
		if [[ "${NONINTERACTIVE:-0}" = 1 ]]; then
			die "inbound bulk RX not detected (start lp7 clients first)"
		fi
		if [[ "${ALLOW_WEAK_RX:-0}" = 1 ]]; then
			tty_read "[R]etry, [A]bort, [C]ontinue weak (ALLOW_WEAK_RX)? " ans
			case "${ans:-R}" in
				A|a) die "aborted: inbound iperf not confirmed" ;;
				C|c) log "WARN: weak RX — not valid MQ-under-load evidence"; return 0 ;;
				*) ;;
			esac
		else
			tty_read "[R]etry after fixing lp7, or [A]bort? " ans
			case "${ans:-R}" in
				A|a) die "aborted: inbound iperf not confirmed" ;;
				*) ;;
			esac
		fi
	done

	# Geometry for MQ spread, then prove multi-queue receive.
	prove_mq_rx_under_load "gate-mq-rx"
}

# --- harness state restore --------------------------------------------------
# Tests mutate channel counts, MTU and link state. With `set -e` + die(), a
# mid-test failure would otherwise leave the adapter at RX=1 or down, and the
# next test runs against a box in an unknown state. Baseline is captured when
# this file is sourced; restore_state() puts it back, and the EXIT trap runs it
# even when the test fails. Replaces nothing: it chains any pre-existing trap.
_HB_RESTORE=${HARNESS_RESTORE:-1}
_HB_ARMED=0
_HB_CAPTURED=0

harness_baseline_capture() {
	[[ -e "/sys/class/net/${IFACE:-}" ]] || return 0
	_HB_MTU=$(cat "/sys/class/net/$IFACE/mtu" 2>/dev/null)
	_HB_RX=$(current_rx 2>/dev/null)
	_HB_TX=$(current_tx 2>/dev/null)
	_HB_CAPTURED=1
	return 0
}

restore_state() {
	[[ "$_HB_RESTORE" = 1 && "$_HB_CAPTURED" = 1 ]] || return 0
	# NB: bare /sys/class/net/ exists, so IFACE must be non-empty.
	[[ -n "${IFACE:-}" && -e "/sys/class/net/$IFACE" ]] || return 0
	local changed="" mtu rx tx

	# MTU first: a jumbo MTU left behind distorts every later measurement.
	mtu=$(cat "/sys/class/net/$IFACE/mtu" 2>/dev/null)
	if [[ -n "${_HB_MTU:-}" && "$mtu" != "$_HB_MTU" ]]; then
		ip link set dev "$IFACE" mtu "$_HB_MTU" 2>/dev/null && changed+=" mtu=$_HB_MTU"
	fi
	# Channels cannot be changed while down, so bring the link up first.
	if ! ip link show "$IFACE" 2>/dev/null | grep -qE '(^|,|<)UP(,|>)'; then
		ip link set "$IFACE" up 2>/dev/null && changed+=" up"
	fi
	rx=$(current_rx 2>/dev/null)
	if [[ -n "${_HB_RX:-}" && "$rx" != "$_HB_RX" ]]; then
		if ethtool -L "$IFACE" rx "$_HB_RX" >/dev/null 2>&1; then
			changed+=" rx=$_HB_RX"
		else
			log "WARN: could not restore rx=$_HB_RX (current $rx) on $IFACE"
		fi
	fi
	tx=$(current_tx 2>/dev/null)
	if [[ -n "${_HB_TX:-}" && "$tx" != "$_HB_TX" ]]; then
		ethtool -L "$IFACE" tx "$_HB_TX" >/dev/null 2>&1 && changed+=" tx=$_HB_TX"
	fi
	[[ -n "$changed" ]] && log "restored $IFACE:$changed"
	return 0
}

_harness_on_exit() {
	local rc=$?
	restore_state 2>/dev/null || true
	[[ -n "${_HB_PREV_TRAP:-}" ]] && eval "$_HB_PREV_TRAP" || true
	return $rc
}

harness_arm_restore() {
	[[ "$_HB_ARMED" = 1 ]] && return 0
	local prev
	prev=$(trap -p EXIT 2>/dev/null)
	if [[ -n "$prev" ]]; then
		prev=${prev#trap -- }
		prev=${prev% EXIT}
		eval "_HB_PREV_TRAP=$prev"
	fi
	harness_baseline_capture
	trap '_harness_on_exit' EXIT
	_HB_ARMED=1
}

harness_arm_restore
