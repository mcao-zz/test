#!/bin/bash
# Update ibmveth from git and rebuild - with branch selection

set -e

# Shared tree resolver — another LPAR may keep its tree elsewhere, or nowhere.
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$SCRIPT_DIR/kernel-tree.sh"

# Kernel tree: taken from --tree / KERNEL_TREE / KERNEL_SRC, else auto-detected
# below (see kernel-tree.sh for the probe list). No hardcoded default path.
KERNEL_TREE="${KERNEL_TREE:-${KERNEL_SRC:-}}"

# Available branches
BRANCHES=(
    "veth-mq-s1"
    "ibmveth-net-fixes"
    "veth-mq-s2"
    "veth-mq-for-testing"
)

# Parse command line arguments
FULL_KERNEL=false
BRANCH=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --full-kernel|-f)
            FULL_KERNEL=true
            shift
            ;;
        --tree|-t)
            KERNEL_TREE="$2"
            shift 2
            ;;
        *)
            BRANCH="$1"
            shift
            ;;
    esac
done

# If branch not provided, show menu
if [ -z "$BRANCH" ]; then
    echo "=== IBM veth Multi-Queue Git Update & Build ==="
    echo ""
    echo "Available branches:"
    for i in "${!BRANCHES[@]}"; do
        printf "%d) %s\n" $((i+1)) "${BRANCHES[$i]}"
    done
    echo ""
    read -p "Select branch number (or press Enter for default '${BRANCHES[0]}'): " BRANCH_NUM

    if [ -z "$BRANCH_NUM" ]; then
        BRANCH="${BRANCHES[0]}"
        echo "Using default: $BRANCH"
    elif [ "$BRANCH_NUM" -ge 1 ] && [ "$BRANCH_NUM" -le "${#BRANCHES[@]}" ]; then
        BRANCH="${BRANCHES[$((BRANCH_NUM-1))]}"
        echo "Selected: $BRANCH"
    else
        echo "Invalid selection. Exiting."
        exit 1
    fi
else
    echo "=== Using branch: $BRANCH ==="
fi

# Verify kernel tree exists
if [ -z "$KERNEL_TREE" ]; then
    KERNEL_TREE=$(find_kernel_tree) || { kernel_tree_die; exit 1; }
elif ! kernel_tree_valid "$KERNEL_TREE"; then
    echo "Error: '$KERNEL_TREE' is not a kernel tree (no Makefile or no ibmveth.c)"
    kernel_tree_die
    exit 1
fi

echo ""
echo "=== Kernel tree: $KERNEL_TREE ==="
if ! kernel_tree_has_mingupstream "$KERNEL_TREE"; then
    echo "WARNING: no 'mingupstream' git remote in $KERNEL_TREE — 'git fetch mingupstream' will fail."
    echo "         Add it:  git -C $KERNEL_TREE remote add mingupstream <url>"
fi
cd "$KERNEL_TREE"

echo ""
echo "=== Setup SSH key for GitHub ==="
eval "$(ssh-agent -s)"
ssh-add ~/.ssh/mcaozz_github

echo ""
echo "=== Fetch latest code ==="
git fetch mingupstream

echo ""
echo "=== Switching to branch: $BRANCH ==="
git checkout mingupstream/$BRANCH --detach

echo ""
echo "=== Top 5 commits ==="
git log --oneline -5

if [ "$FULL_KERNEL" = true ]; then
    echo ""
    echo "=== Building full kernel ==="
    make -j$(nproc)

    echo ""
    echo "=== Installing modules ==="
    make modules_install

    echo ""
    echo "=== Installing kernel ==="
    make install

    echo ""
    echo "=== Full kernel update complete! ==="
    echo "Kernel tree: $KERNEL_TREE"
    echo "Branch: $BRANCH"
    echo "Kernel version: $(make kernelversion)"
    echo ""
    echo "Reboot to use the new kernel."
else
    echo ""
    echo "=== Building ibmveth module only ==="
    make M=drivers/net/ethernet/ibm -j$(nproc)

    echo ""
    echo "=== Installing ibmveth module ==="
    make M=drivers/net/ethernet/ibm modules_install

    echo ""
    echo "=== Module update complete! ==="
    echo "Kernel tree: $KERNEL_TREE"
    echo "Branch: $BRANCH"
    echo "Module: drivers/net/ethernet/ibm/ibmveth.ko"
    echo ""
    echo "To reload the module:"
    echo "  # Without debug"
    echo "  sudo rmmod ibmveth"
    echo "  sudo modprobe ibmveth"
    echo ""
    echo "  # With dynamic debug enabled"
    echo "  sudo rmmod ibmveth"
    echo "  sudo modprobe ibmveth dyndbg=+pflmt"
    echo ""
    echo "  # Or enable debug after loading"
    echo "  echo 'module ibmveth +pflmt' | sudo tee /sys/kernel/debug/dynamic_debug/control"
    echo ""
    echo "Or reboot to use the new module."
fi

# Made with Bob
