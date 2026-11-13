#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Build the device tree of the dash, the one the bootloader can read.
#
#   kernel   : kernel-6.6
#   modules  : kernel_device_modules-6.6
#   output   : out/dtb/dash.dtb
#              stock/dtb/01_dtbdump_MT6991.dtb
#
# This script does not touch the kernel and the module build, that is
# build/build.sh (build.sh in the root of the tree). It only builds the
# device tree, it can be run after it or on its own.
#
# The device tree is not taken from the kleaf build. Kleaf compiles
# dash.dts as a plugin: an dtb with fragments and __symbols__, an overlay,
# not a tree the bootloader can read. The device boots the base tree of the
# platform with the dash overlay applied on top of it, and the bootloader
# reads that tree through the MTK LK wrapper, a 64-byte header followed by
# the plain FDT.
#
# The flow is the one of the plain-kbuild entry point of the device tree
# (kernel/build-kernel.sh, section 6) and the one of the ROM build
# (kernel/dtb.mk):
#
#   xiaomi_mt6991_common.dts  -> base.dtb   (compiled with symbols)
#   dash.dts                 -> dash.dtbo  (compiled with symbols)
#   base.dtb + dash.dtbo     -> dash.dtb   (fdtoverlay)
#   dash.dtb                 -> dash.dtb   (MTK LK header, 64 bytes)
#
# The stock tree carries mbox-attr on four mailbox users. Without it the mtk
# mailbox driver keeps IRQF_NO_SUSPEND and enable_irq_wake() fires the
# "misconfigured IRQ" detector. The ROM build applies the same four
# properties to the merged tree (kernel/dtb.mk), this script does the same.
# MBOX_ATTR_FIX=0 skips it, the tree is then the one the plain-kbuild
# entry point of the device tree builds.
#
# The tools can be picked with FDTOVERLAY=/path/to/fdtoverlay and
# FDTPUT=/path/to/fdtput.

set -euo pipefail

# The script sits at the root of the kernel tree. A checkout that keeps it
# one level deeper (the tree of the device, kernel/build-dtb.sh) is one
# level up.
SCRIPT_DIR="$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")"
TREE="$SCRIPT_DIR"
if [[ ! -d "$TREE/kernel_device_modules-6.6" && -d "$SCRIPT_DIR/../kernel_device_modules-6.6" ]]; then
    TREE="$(cd -- "$SCRIPT_DIR/.." && pwd)"
fi

DEVMOD_SRC="$TREE/kernel_device_modules-6.6"
KERNEL_SRC="$TREE/kernel-6.6"
DTS_DIR="$DEVMOD_SRC/arch/arm64/boot/dts"
DTB_DIR="$TREE/out/dtb"
DTB_WRAPPER="$DEVMOD_SRC/scripts/mtk_dtb_header.py"

die() { echo "ERROR: $*" >&2; exit 1; }

# The dtc of the kernel build tools knows the checks of the device tree.
DTC="$TREE/prebuilts/kernel-build-tools/linux-x86/bin/dtc"
[[ -x "$DTC" ]] || DTC="$(command -v dtc || true)"
[[ -n "$DTC" ]] || die "no dtc found"

# fdtoverlay merges the overlay into the base. The ROM build uses the one of
# the AOSP host tools (out/host/linux-x86/bin/fdtoverlay), the kernel build
# tools ship the libufdt variant of it, it takes the three files as
# arguments.
FDTOVERLAY=""
for cand in "${FDTOVERLAY:-}" \
            "${AOSP_OUT:+$AOSP_OUT/host/linux-x86/bin/fdtoverlay}" \
            "$(command -v fdtoverlay || true)" \
            "/usr/bin/fdtoverlay"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
        FDTOVERLAY="$cand"
        break
    fi
done
UFDT_OVERLAY="$TREE/prebuilts/kernel-build-tools/linux-x86/bin/ufdt_apply_overlay"
[[ -x "$UFDT_OVERLAY" ]] || UFDT_OVERLAY=""

# fdtput patches a property into the merged tree, the ROM build uses it
# (kernel/dtb.mk).
FDTPUT=""
for cand in "${FDTPUT:-}" \
            "${AOSP_OUT:+$AOSP_OUT/host/linux-x86/bin/fdtput}" \
            "$(command -v fdtput || true)" \
            "/usr/bin/fdtput"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
        FDTPUT="$cand"
        break
    fi
done

# The ROM build preprocesses the device tree with the clang of the kernel
# (kernel/dtb.mk), the cpp of the system gives the same output.
CLANG_BIN="$(ls -d "$TREE"/prebuilts/clang/host/linux-x86/clang-r*/bin/clang 2>/dev/null | sort -V | tail -1 || true)"
if [[ -n "$CLANG_BIN" && -x "$CLANG_BIN" ]]; then
    CPP_CMD=("$CLANG_BIN" -E)
else
    CPP_CMD=("$(command -v cpp || true)")
    [[ -n "${CPP_CMD[0]}" ]] || die "no preprocessor found"
fi
CPP_FLAGS=(-nostdinc -undef -D__DTS__ -x assembler-with-cpp)
CPP_INC=(-I"$DTS_DIR" -I"$DTS_DIR/mediatek" -I"$DEVMOD_SRC/include" -I"$KERNEL_SRC/include")
DTC_FLAGS=(-I dts -O dtb -@ -Wno-unit_address_vs_reg)

build_dtb() {
    local base="$DTB_DIR/base.dtb"
    local overlay="$DTB_DIR/dash.dtbo"
    local merged="$DTB_DIR/dash-merged.dtb"
    local out="$DTB_DIR/dash.dtb"

    mkdir -p "$DTB_DIR"
    [[ -f "$DTB_WRAPPER" ]] || die "the LK header wrapper is missing: $DTB_WRAPPER"

    # The base, compiled with symbols so the overlay can resolve its labels.
    if ! "${CPP_CMD[@]}" "${CPP_FLAGS[@]}" "${CPP_INC[@]}" \
            "$DTS_DIR/mediatek/xiaomi_mt6991_common.dts" 2>"$DTB_DIR/cpp-base.log" \
            | "$DTC" "${DTC_FLAGS[@]}" -o "$base" - 2>"$DTB_DIR/dtc-base.log"; then
        echo "   the preprocessor said:" >&2
        head -10 "$DTB_DIR/cpp-base.log" >&2
        echo "   the compiler said:" >&2
        head -10 "$DTB_DIR/dtc-base.log" >&2
        die "the xiaomi base device tree did not build"
    fi
    # The dash overlay with the board data of dash/cust.dtsi.
    if ! "${CPP_CMD[@]}" "${CPP_FLAGS[@]}" "${CPP_INC[@]}" \
            "$DTS_DIR/mediatek/dash.dts" 2>"$DTB_DIR/cpp-overlay.log" \
            | "$DTC" "${DTC_FLAGS[@]}" -o "$overlay" - 2>"$DTB_DIR/dtc-overlay.log"; then
        echo "   the preprocessor said:" >&2
        head -10 "$DTB_DIR/cpp-overlay.log" >&2
        echo "   the compiler said:" >&2
        head -10 "$DTB_DIR/dtc-overlay.log" >&2
        die "the dash overlay did not build"
    fi
    # The overlay onto the base, one tree the bootloader reads as a whole.
    if [[ -n "$FDTOVERLAY" ]]; then
        "$FDTOVERLAY" -i "$base" -o "$merged" "$overlay" 2>"$DTB_DIR/fdtoverlay.log" || {
            head -10 "$DTB_DIR/fdtoverlay.log" >&2
            die "the dash overlay did not apply onto the base"
        }
    elif [[ -n "$UFDT_OVERLAY" ]]; then
        "$UFDT_OVERLAY" "$base" "$overlay" "$merged" 2>"$DTB_DIR/fdtoverlay.log" || {
            head -10 "$DTB_DIR/fdtoverlay.log" >&2
            die "the dash overlay did not apply onto the base"
        }
    else
        die "no fdtoverlay found"
    fi
    # The stock tree carries mbox-attr on four mailbox users, the ROM build
    # applies the same four properties to the merged tree (kernel/dtb.mk).
    if [[ "${MBOX_ATTR_FIX:-1}" != "0" ]]; then
        if [[ -n "$FDTPUT" ]]; then
            "$FDTPUT" -t x "$merged" /soc/gpueb@4b000000 mbox-attr 0 || die "fdtput failed on /soc/gpueb@4b000000"
            "$FDTPUT" -t x "$merged" /scp@1c800000      mbox-attr 0 0 0 0 0 0 || die "fdtput failed on /scp@1c800000"
            "$FDTPUT" -t x "$merged" /vcp@31800000      mbox-attr 0 0 0 || die "fdtput failed on /vcp@31800000"
            "$FDTPUT" -t x "$merged" /mmup@31a00000     mbox-attr 0 0 || die "fdtput failed on /mmup@31a00000"
        else
            echo "   WARNING: no fdtput found, the mbox-attr properties are not applied" >&2
        fi
    fi
    # The bootloader reads the dtb section through the MTK LK wrapper: a
    # 64-byte header followed by the plain FDT.
    cp -f "$merged" "$out"
    python3 "$DTB_WRAPPER" "$out"

    # The header has to be there, a plain FDT is not read by the bootloader.
    local magic
    magic="$(dd if="$out" bs=1 skip=64 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    [[ "$magic" == "d00dfeed" ]] || die "the wrapped dtb has no FDT at offset 64"
    echo "   tools          : ${DTC##*/}, ${FDTOVERLAY:-ufdt_apply_overlay}, ${FDTPUT:-none}, ${CPP_CMD[0]##*/}"
    echo "   dash.dtb         <- xiaomi_mt6991_common.dts + dash.dts ($(stat -c %s "$out") bytes, LK header wrapped)"
    echo "   dash-merged.dtb  <- the same tree without the LK header ($(stat -c %s "$merged") bytes)"
}

echo
echo "== device tree =="
build_dtb

# The prebuilt kernel keeps the name of the stock dtb, the content is the
# tree the bootloader reads.
if [[ -d "$TREE/stock/dtb" ]]; then
    cp -f "$DTB_DIR/dash.dtb" "$TREE/stock/dtb/01_dtbdump_MT6991.dtb"
    echo "   stock/dtb/01_dtbdump_MT6991.dtb <- $DTB_DIR/dash.dtb"
fi
