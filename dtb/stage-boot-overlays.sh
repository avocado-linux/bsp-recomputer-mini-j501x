#!/usr/bin/env bash
# devtool-debt: one stripped copy of the BSP's dynamic overlay. Ceiling: the 2026 feed's L4T 39.2.x BSP, whose
# dynamic overlay hash is pinned below. Upgrade trigger: the BSP stops applying the NVIDIA reference-camera
# fragments unconditionally, or this board needs a second carrier layout.
#
# Keep UEFI from resetting the J5012 camera device tree.
#
# The flash hands UEFI's plugin manager a list of overlays (flashvars BOOTCONTROL_OVERLAYS, then
# PLUGIN_MANAGER_OVERLAYS) that it applies on top of the DTB in the kernel-dtb partition. The first one,
# tegra234-p3737-0000+p3701-0000-dynamic.dtbo, carries six NVIDIA reference-camera fragments
# (fragment-camera*) with no board_config ids, so they apply on every board. On a J5012 they cut
# tegra-capture-vi and nvcsi from 24 channels to 2 and add the devkit camera muxes and sensors, and no ZED X
# gets a video device ("No v4l2_dev found", probe error -2). Everything else in the dynamic overlay and
# in the four tegra234-p3737-camera-* overlays is gated on devkit board ids and does not apply here.
#
# This script
#   1. refuses a BSP whose dynamic overlay is not the pinned one,
#   2. writes a copy of that overlay without the fragment-camera* fragments (and every reference into them),
#   3. derives the trimmed overlay list for CARRIER_FV_PLUGIN_MANAGER_OVERLAYS,
#   4. replays the boot chain with fdtoverlay on the shipped DTB and checks that the camera tree survives
#      (and that the stock chain really does break it), and only then
#   5. writes the stripped overlay next to the DTB, where it shadows the BSP's file of the same name.
#
# Usage:
#   stage-boot-overlays.sh --bsp <tegraflash-bsp dir>            write the stripped overlay
#   stage-boot-overlays.sh --bsp <tegraflash-bsp dir> --verify   rebuild and compare with the committed files
#
# <tegraflash-bsp dir> is the runtime's BSP directory in the SDK volume, after `avocado install`:
#   /opt/_avocado/<target>/runtimes/<runtime>/tegraflash-bsp   (copy it out, or point at it inside the SDK)
#
# fdtoverlay applies every fragment and ignores board_config ids, while UEFI skips the gated ones, so the
# replay drops gated fragments first. That models UEFI for a board whose ids match none of them, which is
# the J5012: its carrier is not a P3737 devkit.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXT_DIR="$(dirname "$SCRIPT_DIR")"
SLOT="${SLOT:-$EXT_DIR/stone/carrier-bsp}"
DTB_NAME="tegra234-j501x-0000+p3701-0005-recomputer-mini.dtb"
SHIPPED_DTB="${SHIPPED_DTB:-$SLOT/$DTB_NAME}"
DYNAMIC="tegra234-p3737-0000+p3701-0000-dynamic.dtbo"
SHIPPED_DYNAMIC="${SHIPPED_DYNAMIC:-$SLOT/$DYNAMIC}"
CARRIER_ENV="${CARRIER_ENV:-$SLOT/carrier.env}"

# sha256 of the BSP's stock dynamic overlay this script was written against (feed snapshot 740, L4T 39.2.1).
DYNAMIC_SHA256="${DYNAMIC_SHA256:-7ae32202346c2e16032f6478354e84a04b6081af5df75841c7c5021647d87ce8}"

MODE=build
BSP=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --bsp)
      BSP="${2:?--bsp needs a directory}"
      shift 2
      ;;
    --verify)
      MODE=verify
      shift
      ;;
    *)
      echo "usage: $0 --bsp <tegraflash-bsp dir> [--verify]" >&2
      exit 2
      ;;
  esac
done
[ -n "$BSP" ] || {
  echo "usage: $0 --bsp <tegraflash-bsp dir> [--verify]" >&2
  exit 2
}

die() {
  echo "stage-boot-overlays: REFUSED: $*" >&2
  exit 1
}
note() { echo "stage-boot-overlays: $*" >&2; }

for tool in fdtoverlay fdtget fdtput sha256sum; do
  command -v "$tool" >/dev/null || die "required tool missing: $tool"
done
[ -f "$BSP/flashvars" ] || die "$BSP/flashvars not found"
[ -f "$BSP/$DYNAMIC" ] || die "$BSP/$DYNAMIC not found"
[ -f "$SHIPPED_DTB" ] || die "shipped DTB not found: $SHIPPED_DTB"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 1. the BSP must be the one this was written for --------------------------------------------------
got="$(sha256sum "$BSP/$DYNAMIC" | cut -d' ' -f1)"
[ "$got" = "$DYNAMIC_SHA256" ] \
  || die "the BSP's $DYNAMIC has sha256 $got, pinned $DYNAMIC_SHA256. The BSP changed: re-check which fragments apply on a J5012 before staging anything"

# Read one double-quoted assignment from flashvars without sourcing it.
flashvar() { sed -n "s/^$2=\"\([^\"]*\)\"\$/\1/p" "$1" | head -n 1; }

# does fragment $2 of overlay $1 carry a board_config (ids) gate?
gated() { fdtget -l "$1" "/$2" 2>/dev/null | grep -qx board_config; }

# Drop the __fixups__ entries of property $2 that point into any removed fragment ($3 and on, as
# "/<fragment>/" prefixes); drop the property when none are left.
prune_fixup() {
  local ov="$1" prop="$2" e p drop all
  shift 2
  local keep=()
  all="$(fdtget -t s "$ov" /__fixups__ "$prop")"
  for e in $all; do
    drop=0
    for p in "$@"; do
      case "$e" in "$p"*) drop=1 ;; esac
    done
    [ "$drop" -eq 1 ] || keep+=("$e")
  done
  if [ "${#keep[@]}" -eq 0 ]; then
    fdtput -d "$ov" /__fixups__ "$prop"
  else
    fdtput -t s "$ov" /__fixups__ "$prop" "${keep[@]}"
  fi
}

# drop_fragments <in> <out> <fragment names...>: copy an overlay without those fragments and every
# reference into them. A dangling __symbols__, __fixups__ or __local_fixups__ entry makes the whole
# overlay fail to apply (FDT_ERR_BADOVERLAY), and a failed overlay must never reach the bootloader.
drop_fragments() {
  local in="$1" out="$2" f s p target
  shift 2
  cp "$in" "$out"
  for f in "$@"; do
    fdtput -r "$out" "/$f"
    if fdtget -l "$out" /__local_fixups__ 2>/dev/null | grep -qx "$f"; then
      fdtput -r "$out" "/__local_fixups__/$f"
    fi
  done
  for s in $(fdtget -p "$out" /__symbols__ 2>/dev/null || true); do
    target="$(fdtget "$out" /__symbols__ "$s")"
    for f in "$@"; do
      [ "$target" = "/$f" ] || [ "${target#/"$f"/}" != "$target" ] && fdtput -d "$out" /__symbols__ "$s" && break
    done
  done
  # An entry names a path inside the fragment ("/f/__overlay__/x:prop:0") or the fragment's own
  # property ("/f:target:0", the label-targeted form), so match both separators.
  local prefixes=()
  for f in "$@"; do prefixes+=("/$f/" "/$f:"); done
  for p in $(fdtget -p "$out" /__fixups__ 2>/dev/null || true); do
    prune_fixup "$out" "$p" "${prefixes[@]}"
  done
}

# 2. the stripped dynamic overlay ----------------------------------------------------------------
CAM_FRAGMENTS=()
for f in $(fdtget -l "$BSP/$DYNAMIC" /); do
  case "$f" in
    fragment-camera*)
      gated "$BSP/$DYNAMIC" "$f" && die "$f carries board ids, so it is not the unconditional reset this script removes"
      CAM_FRAGMENTS+=("$f")
      ;;
  esac
done
[ "${#CAM_FRAGMENTS[@]}" -gt 0 ] || die "$DYNAMIC has no fragment-camera* fragments: the BSP changed shape, re-check before flashing"
STRIPPED="$TMP/$DYNAMIC"
drop_fragments "$BSP/$DYNAMIC" "$STRIPPED" "${CAM_FRAGMENTS[@]}"
note "stripped from $DYNAMIC: ${CAM_FRAGMENTS[*]}"

# 3. the trimmed overlay list --------------------------------------------------------------------
BOOT="$(flashvar "$BSP/flashvars" BOOTCONTROL_OVERLAYS)"
PLUGIN="$(flashvar "$BSP/flashvars" PLUGIN_MANAGER_OVERLAYS)"
[ -n "$PLUGIN" ] || die "no PLUGIN_MANAGER_OVERLAYS in $BSP/flashvars"
KEEP=""
IFS=',' read -r -a plugin_list <<<"$PLUGIN"
for o in "${plugin_list[@]}"; do
  case "$o" in
    tegra234-p3737-camera-*) note "dropping $o from the boot overlays" ;;
    *) KEEP="${KEEP:+$KEEP,}$o" ;;
  esac
done
# Never ship a list that lost the memory carveouts or OP-TEE: the board would not boot.
for need in "$DYNAMIC" tegra234-carveouts.dtbo tegra-optee.dtbo; do
  case ",$KEEP," in
    *",$need,"*) ;;
    *) die "$need is missing from the trimmed overlay list '$KEEP'" ;;
  esac
done

# 4. replay the chain as UEFI applies it ---------------------------------------------------------
# replay <dynamic overlay> <comma list>: print the path of the resulting DTB
replay() {
  local dyn="$1" list="$2" chain="$TMP/chain.$$.dtb" o ov gatedfrags f
  cp "$SHIPPED_DTB" "$chain"
  local all=()
  IFS=',' read -r -a all <<<"$BOOT,$list"
  for o in "${all[@]}"; do
    [ -n "$o" ] || continue
    if [ "$o" = "$DYNAMIC" ]; then ov="$dyn"; else ov="$BSP/$o"; fi
    [ -f "$ov" ] || die "boot overlay $o not found in $BSP"
    gatedfrags=()
    for f in $(fdtget -l "$ov" /); do
      case "$f" in fragment*) gated "$ov" "$f" && gatedfrags+=("$f") ;; esac
    done
    if [ "${#gatedfrags[@]}" -gt 0 ]; then
      drop_fragments "$ov" "$TMP/ungated.dtbo" "${gatedfrags[@]}"
      ov="$TMP/ungated.dtbo"
    fi
    fdtoverlay -i "$chain" -o "$TMP/next.dtb" "$ov" 2>"$TMP/err" || die "fdtoverlay failed applying $o: $(cat "$TMP/err")"
    mv "$TMP/next.dtb" "$chain"
  done
  echo "$chain"
}

value() { fdtget "$1" "$2" "$3" 2>/dev/null || echo ""; }
present() { fdtget -l "$1" "$2" 2>/dev/null | grep -qx "$3"; }

# camera_tree_ok <dtb>: print each failed assertion, return 1 if any failed.
# The channel counts must equal the shipped DTB's own, so the check holds for a DTB that sets
# them (24 with a ZED X overlay merged in) and for one that leaves them to the kernel default.
camera_tree_ok() {
  local dtb="$1" bad=0 want got p
  for p in /tegra-capture-vi /bus@0/host1x@13e00000/nvcsi@15a00000; do
    want="$(value "$SHIPPED_DTB" "$p" num-channels)"
    got="$(value "$dtb" "$p" num-channels)"
    [ "$got" = "$want" ] || { echo "  $p num-channels is '$got', the shipped DTB has '$want'"; bad=1; }
  done
  present "$dtb" /bus@0/i2c@3180000 tca9548@77 && { echo "  devkit mux tca9548@77 is present under i2c@3180000"; bad=1; }
  present "$dtb" /bus@0/i2c@3180000 tca9546@70 && { echo "  devkit mux tca9546@70 is present under i2c@3180000"; bad=1; }
  present "$dtb" /tegra-camera-platform/modules module0 && { echo "  devkit camera module0 is present in tegra-camera-platform"; bad=1; }
  return "$bad"
}

# The premise: the stock chain on this DTB must break the tree, or this whole script has no job.
stock="$(replay "$BSP/$DYNAMIC" "$PLUGIN")"
if camera_tree_ok "$stock" >/dev/null; then
  note "NOTE: the stock chain no longer breaks the camera tree on this BSP; stripping may be unnecessary"
else
  note "confirmed: the stock chain breaks the camera tree:"
  camera_tree_ok "$stock" >&2 || true
fi

fixed="$(replay "$STRIPPED" "$KEEP")"
if ! problems="$(camera_tree_ok "$fixed")"; then
  echo "$problems" >&2
  die "the camera tree does not survive the trimmed boot chain; nothing staged"
fi
note "verified: the trimmed boot chain leaves the camera tree intact"

# 5. write or compare ----------------------------------------------------------------------------
if [ "$MODE" = verify ]; then
  [ -f "$SHIPPED_DYNAMIC" ] || die "no committed overlay at $SHIPPED_DYNAMIC"
  have="$(sha256sum "$SHIPPED_DYNAMIC" | cut -d' ' -f1)"
  want="$(sha256sum "$STRIPPED" | cut -d' ' -f1)"
  [ "$have" = "$want" ] || die "rebuilt overlay sha256 $want differs from committed $have ($SHIPPED_DYNAMIC)"
  line="$(sed -n 's/^CARRIER_FV_PLUGIN_MANAGER_OVERLAYS="\(.*\)"$/\1/p' "$CARRIER_ENV" | head -n 1)"
  [ "$line" = "$KEEP" ] || die "the carrier env sets CARRIER_FV_PLUGIN_MANAGER_OVERLAYS to '$line', expected '$KEEP'"
  note "VERIFIED: the committed overlay ($have) and the overlay list match the rebuild"
else
  mkdir -p "$(dirname "$SHIPPED_DYNAMIC")"
  cp "$STRIPPED" "$SHIPPED_DYNAMIC.part.$$"
  mv "$SHIPPED_DYNAMIC.part.$$" "$SHIPPED_DYNAMIC"
  note "wrote $SHIPPED_DYNAMIC (sha256 $(sha256sum "$SHIPPED_DYNAMIC" | cut -d' ' -f1))"
  note "set in the carrier env: CARRIER_FV_PLUGIN_MANAGER_OVERLAYS=\"$KEEP\""
fi
