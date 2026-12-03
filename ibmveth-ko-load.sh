# Shared ibmveth load helper. Source from env.sh / lab monoliths.
#
# IBMVETH_KO=<path>   load exactly that .ko via insmod
#                     (file, or directory containing ibmveth.ko)
# IBMVETH_KO=modprobe|installed|builtin|auto|""   use the installed module
#                     (modprobe) — the default
#
# The keyword form exists so a lab.conf profile can state the intent explicitly
# ("use the installed module here") and still be overridden on the command line:
#   sudo IBMVETH_KO=/data/wt-104/drivers/net/ethernet/ibm/ibmveth.ko ./run_mq_all.sh
# env.sh loads lab.conf only for variables that are not already set, so the
# command line always wins.
#
# Usage:
#   ibmveth_module_load [dyndbg]   # e.g. ibmveth_module_load "+p"
# Returns 0 on success, 1 on failure (prints to stderr).

# True when IBMVETH_KO asks for the installed module instead of a file.
ibmveth_ko_is_modprobe() {
	case "${IBMVETH_KO:-}" in
		""|modprobe|installed|builtin|auto) return 0 ;;
	esac
	return 1
}

ibmveth_resolve_ko() {
	local p=${IBMVETH_KO:-}

	ibmveth_ko_is_modprobe && return 1
	if [[ -d "$p" ]]; then
		p="$p/ibmveth.ko"
	fi
	[[ -f "$p" ]] || {
		echo "IBMVETH_KO not found: $IBMVETH_KO" >&2
		return 1
	}
	( cd "$(dirname "$p")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$p")" )
}

ibmveth_module_load() {
	local dyndbg=${1:-}
	local ko
	local -a cmd=()

	if [[ $(id -u) -ne 0 ]]; then
		cmd=(sudo)
	fi

	if ibmveth_ko_is_modprobe; then
		echo "loading ibmveth via modprobe${dyndbg:+ dyndbg=$dyndbg}" >&2
		if [[ -n "$dyndbg" ]]; then
			"${cmd[@]}" modprobe ibmveth "dyndbg=$dyndbg"
		else
			"${cmd[@]}" modprobe ibmveth
		fi
		return
	fi

	ko=$(ibmveth_resolve_ko) || return 1
	echo "loading ibmveth from IBMVETH_KO=$ko${dyndbg:+ dyndbg=$dyndbg}" >&2
	if [[ -n "$dyndbg" ]]; then
		"${cmd[@]}" insmod "$ko" "dyndbg=$dyndbg"
	else
		"${cmd[@]}" insmod "$ko"
	fi
}
