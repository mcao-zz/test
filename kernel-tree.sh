# Shared kernel-tree resolver. Source from build/install helpers:
#   . "$(dirname "$0")/kernel-tree.sh"
#
# Why: no LPAR is guaranteed to have a kernel tree at the same path. A lab box
# may have /data/net-next, a developer box /home/<user>/linux, a build host
# only /usr/src/kernels/<ver>, and a pure test LPAR none at all (it just uses
# IBMVETH_KO=<prebuilt ibmveth.ko>). So never hardcode one default.
#
# Resolution order (first hit wins):
#   1. KERNEL_TREE / KERNEL_SRC / SOURCE_TREE — authoritative, see find_kernel_tree
#   2. $PWD (already inside a tree)
#   3. /lib/modules/$(uname -r)/{build,source}   (installed tree for this kernel)
#   4. lab conventions: /data/net-next, /data/linux, /data/wt-*, /root/linux,
#      /root/ming/net-next, /home/*/linux*
#   5. /usr/src/kernels/*
#
# A candidate is only accepted if it has both the kernel top Makefile and the
# ibmveth driver source, so a headers-only tree is rejected.

kernel_tree_valid() {
	[[ -n "${1:-}" && -f "$1/Makefile" &&
	   -f "$1/drivers/net/ethernet/ibm/ibmveth.c" ]]
}

kernel_tree_has_mingupstream() {
	git -C "$1" remote 2>/dev/null | grep -qx mingupstream
}

# Every existing candidate directory, deduplicated, in probe order.
_kernel_tree_candidate_dirs() {
	local c real seen=""
	local -a cands=(
		"$PWD"
		"/lib/modules/$(uname -r)/build"
		"/lib/modules/$(uname -r)/source"
		"/data/net-next"
		"/data/linux"
		/data/wt-*
		"/root/linux"
		"/root/ming/net-next"
		/home/*/linux*
		/usr/src/kernels/*
	)

	for c in "${cands[@]}"; do
		[[ -n "$c" && -d "$c" ]] || continue
		real=$(readlink -f "$c") || continue
		case " $seen " in *" $real "*) continue ;; esac
		seen+=" $real"
		printf '%s\n' "$real"
	done
}

# Print the absolute path of a usable kernel tree; return 1 if none found.
# An explicitly set KERNEL_TREE / KERNEL_SRC / SOURCE_TREE is authoritative: if
# it is not a kernel tree we fail rather than silently building somewhere else.
find_kernel_tree() {
	local c explicit

	explicit="${KERNEL_TREE:-${KERNEL_SRC:-${SOURCE_TREE:-}}}"
	if [[ -n "$explicit" ]]; then
		if kernel_tree_valid "$explicit"; then
			readlink -f "$explicit"
			return 0
		fi
		echo "ERROR: KERNEL_TREE/KERNEL_SRC/SOURCE_TREE='$explicit' is not a kernel tree" >&2
		echo "       (needs Makefile + drivers/net/ethernet/ibm/ibmveth.c)" >&2
		return 1
	fi

	while IFS= read -r c; do
		kernel_tree_valid "$c" || continue
		printf '%s\n' "$c"
		return 0
	done < <(_kernel_tree_candidate_dirs)
	return 1
}

# Candidate trees that already contain a built ibmveth.ko (install helpers want
# a built module, not just sources). Prints all of them, best-effort.
kernel_trees_with_ko() {
	local c
	while IFS= read -r c; do
		[[ -f "$c/drivers/net/ethernet/ibm/ibmveth.ko" ]] || continue
		printf '%s\n' "$c"
	done < <(_kernel_tree_candidate_dirs)
}

kernel_tree_probes() {
	printf '%s\n' \
		"KERNEL_TREE/KERNEL_SRC/SOURCE_TREE (if set)" \
		"$PWD" \
		"/lib/modules/$(uname -r)/build" \
		"/lib/modules/$(uname -r)/source" \
		"/data/net-next" \
		"/data/linux" \
		"/data/wt-*" \
		"/root/linux" \
		"/root/ming/net-next" \
		"/home/*/linux*" \
		"/usr/src/kernels/*"
}

# Fail loudly (caller exits) with the probe list, so the message is actionable.
kernel_tree_die() {
	{
		echo "ERROR: no usable kernel tree found."
		echo "A tree needs Makefile + drivers/net/ethernet/ibm/ibmveth.c (headers-only trees are rejected)."
		echo "Searched:"
		kernel_tree_probes | sed 's/^/  /'
		echo "Set one explicitly:  KERNEL_TREE=/path/to/linux $0 ..."
	} >&2
	return 1
}
