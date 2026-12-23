#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Copy the build results into the prebuilt kernel in stock/.
#
#   modules   : bazel-bin/kernel_device_modules-6.6/mgk_64_k66_modules.user
#   Image.lz4 : bazel-bin/kernel_device_modules-6.6/mgk_64_k66_kernel_aarch64.user
#   dtb       : out/dist/mt6991.dtb -> stock/dtb/01_dtbdump_MT6991.dtb
#   dtbo.img  : out/dist/dtbo.img -> stock/dtbo.img
#
# The number of the files and their names in stock/modules/ do not change. Every
# module of stock/modules/ is overwritten with the module of the build that
# carries the same name, no file is added and no file is removed. A module
# of stock that the build does not produce is left alone and reported.
#
# The modules of a partition come from the build that owns it:
#
#   system_dlkm    the GKI modules, the staging of the customer install
#                  (kernel/) and the GKI build
#   vendor_dlkm    the platform modules, mgk_64_k66_modules.user (extra/)
#   vendor_ramdisk the platform modules and the customer modules
#
# Run build.sh before it, it builds the modules and the kernel image. The
# device tree and the dtbo image come from the build results in out/dist/.
#
# Usage: sync-stock.sh [--dry-run]

set -euo pipefail

DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        *) echo "usage: $0 [--dry-run]" >&2; exit 1 ;;
    esac
done

# The script sits at the root of the kernel tree. A checkout that keeps it
# one level deeper is one level up.
SCRIPT_DIR="$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")"
TREE="$SCRIPT_DIR"
if [[ ! -d "$TREE/stock" && -d "$SCRIPT_DIR/../stock" ]]; then
    TREE="$(cd -- "$SCRIPT_DIR/.." && pwd)"
fi

STOCK="$TREE/stock"
BAZEL="$TREE/bazel-bin/kernel_device_modules-6.6"
MGK="$BAZEL/mgk_64_k66_modules.user"
CUST="$BAZEL/mgk_64_k66_customer_modules_install.user"
GKI="$BAZEL/mgk_64_k66_kernel_aarch64.user"
GKI_ALT="$BAZEL/mgk_64_k66.user"
DTB="$TREE/out/dist/mt6991.dtb"
DTBO="$TREE/out/dist/dtbo.img"

die() { echo "ERROR: $*" >&2; exit 1; }
note() { echo "   $*"; }

[[ -d "$STOCK/modules" ]] || die "no stock/modules in $STOCK"
[[ -d "$MGK" ]] || die "no build output: $MGK (run build.sh first)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------------
# The index of the build outputs
#
# One index per source, the name of the module and the file that carries
# it. The install output (staging) comes first, it is the one the device
# gets, the rest of the tree of the target is the fallback.
# ---------------------------------------------------------------------------
declare -A MAP

index_source() {
    local tag="$1" src="$2"
    [[ -d "$src" ]] || return 0
    {
        find -L "$src" -type f -path '*/staging/*' -name '*.ko' -printf '%f\t%p\n' 2>/dev/null || true
        find -L "$src" -type f -name '*.ko' ! -path '*/staging/*' -printf '%f\t%p\n' 2>/dev/null || true
    } | awk -F'\t' 'length($1) && !seen[$1]++ { print }' > "$TMP/idx.$tag"
    note "$(wc -l < "$TMP/idx.$tag") modul dari $(basename "$src")"
}

echo "== indeks build output =="
index_source mgk "$MGK"
index_source cust "$CUST"
index_source gki "$GKI"
index_source gki2 "$GKI_ALT"

lookup() {
    local name="$1" tag
    shift
    for tag in "$@"; do
        local p
        p="$(awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' "$TMP/idx.$tag" 2>/dev/null || true)"
        if [[ -n "$p" && -f "$p" ]]; then
            printf '%s\t%s\n' "$tag" "$p"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# The modules
#
# Only the files that are in stock are touched. The partition decides which
# build is asked first.
# ---------------------------------------------------------------------------
echo
echo "== modul =="
# The state before, the check at the end compares it with the state after.
KO_BEFORE="$(find "$STOCK/modules" -type f -name '*.ko' | wc -l)"
ALL_BEFORE="$(find "$STOCK/modules" -type f | wc -l)"
(cd "$STOCK/modules" && find . -type f | sort) > "$TMP/names.before"

COPIED=0
SAME=0
MISSING=0
declare -A PER_SOURCE

while IFS= read -r rel; do
    part="${rel%%/*}"
    name="${rel##*/}"
    case "$part" in
        system_dlkm)    order=(gki gki2 cust mgk) ;;
        vendor_dlkm)    order=(mgk cust gki gki2) ;;
        vendor_ramdisk) order=(mgk cust gki gki2) ;;
        *)              order=(mgk cust gki gki2) ;;
    esac
    if ! entry="$(lookup "$name" "${order[@]}")"; then
        echo "   TIDAK ADA di build, dibiarkan: $rel" >&2
        MISSING=$((MISSING + 1))
        continue
    fi
    src="${entry#*$'\t'}"
    tag="${entry%%$'\t'*}"
    dst="$STOCK/modules/$rel"
    if cmp -s -- "$src" "$dst"; then
        SAME=$((SAME + 1))
        continue
    fi
    if [[ "$DRY_RUN" == "0" ]]; then
        cp -- "$src" "$dst"
    fi
    PER_SOURCE[$tag]=$(( ${PER_SOURCE[$tag]:-0} + 1 ))
    COPIED=$((COPIED + 1))
done < <(cd "$STOCK/modules" && find . -mindepth 2 -maxdepth 2 -type f -name '*.ko' -printf '%P\n' | sort)

note "diperbarui : $COPIED"
note "sama       : $SAME"
note "tidak ada  : $MISSING (dibiarkan, jumlah file tetap)"
for tag in mgk cust gki gki2; do
    [[ -n "${PER_SOURCE[$tag]:-}" ]] && note "  dari $tag : ${PER_SOURCE[$tag]}"
done

# ---------------------------------------------------------------------------
# The kernel image
# ---------------------------------------------------------------------------
echo
echo "== Image.lz4 =="
IMG=""
for cand in "$GKI/Image.lz4" "$BAZEL/mgk_64_k66.user_kbuild_mixed_tree/Image.lz4" "$GKI_ALT/Image.lz4"; do
    if [[ -f "$cand" ]]; then IMG="$cand"; break; fi
done
[[ -n "$IMG" ]] || die "no Image.lz4 in the build output"
if cmp -s -- "$IMG" "$STOCK/Image.lz4"; then
    note "sama, $IMG"
else
    [[ "$DRY_RUN" == "0" ]] && cp -- "$IMG" "$STOCK/Image.lz4"
    note "diperbarui <- $IMG ($(stat -c %s "$IMG") byte)"
fi

# ---------------------------------------------------------------------------
# The device tree
#
# The tree the kernel build emits in out/dist/, the name of the stock one
# stays.
# ---------------------------------------------------------------------------
echo
echo "== dtb =="
[[ -f "$DTB" ]] || die "no device tree: $DTB (run build.sh first)"
DTB_DST="$STOCK/dtb/01_dtbdump_MT6991.dtb"
if cmp -s -- "$DTB" "$DTB_DST"; then
    note "sama, $DTB"
else
    [[ "$DRY_RUN" == "0" ]] && cp -- "$DTB" "$DTB_DST"
    note "diperbarui <- $DTB ($(stat -c %s "$DTB") byte)"
fi

# ---------------------------------------------------------------------------
# The dtbo image
#
# The raw overlay image the kernel build emits in out/dist/, the name of
# the stock one stays.
# ---------------------------------------------------------------------------
echo
echo "== dtbo.img =="
[[ -f "$DTBO" ]] || die "no dtbo image: $DTBO (run build.sh first)"
DTBO_DST="$STOCK/dtbo.img"
if cmp -s -- "$DTBO" "$DTBO_DST"; then
    note "sama, $DTBO"
else
    [[ "$DRY_RUN" == "0" ]] && cp -- "$DTBO" "$DTBO_DST"
    note "diperbarui <- $DTBO ($(stat -c %s "$DTBO") byte)"
fi

# ---------------------------------------------------------------------------
# The check: the number of the files and their names do not change
# ---------------------------------------------------------------------------
echo
echo "== verifikasi =="
KO_NOW="$(find "$STOCK/modules" -type f -name '*.ko' | wc -l)"
ALL_NOW="$(find "$STOCK/modules" -type f | wc -l)"
(cd "$STOCK/modules" && find . -type f | sort) > "$TMP/names.after"
note "stock/modules : $KO_NOW .ko, $ALL_NOW file (sebelumnya $KO_BEFORE .ko, $ALL_BEFORE file)"
if [[ "$KO_NOW" != "$KO_BEFORE" || "$ALL_NOW" != "$ALL_BEFORE" ]]; then
    die "the number of the files in stock changed"
fi
if ! diff -q "$TMP/names.before" "$TMP/names.after" >/dev/null; then
    diff "$TMP/names.before" "$TMP/names.after" >&2
    die "the names of the files in stock changed"
fi
note "the number and name of modules in stock does not change"
