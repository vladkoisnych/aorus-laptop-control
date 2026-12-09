#!/usr/bin/env bash
# aorusctl installer.
#
#   sudo ./install.sh                   full install (driver + tool + config + units)
#   sudo ./install.sh --check           report what would happen, change nothing
#   sudo ./install.sh --no-driver       skip the kernel module, install the tool only
#   sudo ./install.sh --driver-dir DIR  build the module from a local checkout instead
#                                       of downloading it (offline installs)
#   sudo ./install.sh --driver-ref REF  build a different upstream commit/branch/tag
#                                       (skips checksum verification, prints a warning)
#
# Everything it installs is listed in uninstall.sh, which removes all of it.

set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DRV_VER="0.2.0"

# The kernel module is not part of this repository. It is Albert Tang's
# gigabyte-laptop-wmi (GPL-2.0-or-later), fetched from upstream at a pinned
# commit and checked against known hashes before anything is built.
DRV_REPO="tangalbert919/gigabyte-laptop-wmi"
DRV_REF="8abb6655109726bca1d4fd869909d2cb0252e380"   # 2026-08-08
SHA_C="1a36ac4c7a61070ac1b3b4e440004fc6c55f2181483cea887b67c14aafd8ede4"
SHA_MK="d56950c5ebefd94358b3f90f3bd2250b9c1d659e796345a1c79af9533ba1be72"
SHA_DK="4eb85714de16092b1a44f0f68ff914505cb82cc1d7fb790e2c037aa5f51011f6"

CHECK=0; NO_DRIVER=0; DRIVER_DIR=""; PINNED=1
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=1 ;;
    --no-driver) NO_DRIVER=1 ;;
    --driver-dir) DRIVER_DIR="${2:-}"; shift ;;
    --driver-ref) DRV_REF="${2:-}"; PINNED=0; shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "unknown option: $1"; exit 2 ;;
  esac
  shift
done

# `cmd | grep -q PATTERN` is a trap under `set -o pipefail`: grep -q exits on the
# first match, the writer dies of SIGPIPE, and the pipeline reports 141 even
# though the pattern matched. Capture the output first and match against that.
contains() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'
ok()   { echo "${G}  ok${N}   $*"; }
warn() { echo "${Y}  warn${N} $*"; }
die()  { echo "${R}  fail${N} $*"; exit 1; }
step() { echo; echo "${B}$*${N}"; }
do_() { if [ "$CHECK" = 1 ]; then echo "  would run: $*"; else "$@"; fi; }

# Why the kernel module was not installed, for the block at the very end.
# Empty when it was, or when --no-driver skipped it on purpose.
MOD_FAIL=""; MOD_WHY=""; MOD_NEXT=()
module_failed() { MOD_FAIL=$1; MOD_WHY=$2; shift 2; MOD_NEXT=("$@"); }
module_summary() {
  [ -n "$MOD_FAIL" ] || return 0
  echo
  echo "${R}${B}Kernel module: NOT installed${N}"
  echo "  what failed: $MOD_FAIL"
  echo "  why:         $MOD_WHY"
  echo "  next:"
  local c
  for c in "${MOD_NEXT[@]}"; do echo "    $c"; done
  echo "  Without the module there are no fan modes, fan curves or charge limit."
  echo "  CPU power limits, governor, EPP, platform profile and GPU control do not"
  echo "  need it; aorusctl is installed and those work now."
}
# Kernels under /lib/modules that DKMS could build against, space separated.
kernels_with_headers() {
  local d out=""
  for d in /lib/modules/*/build; do
    [ -d "$d" ] && out="$out $(basename "$(dirname "$d")")"
  done
  printf '%s' "${out# }"
}

[ "$CHECK" = 1 ] || [ "$EUID" -eq 0 ] || die "run this with sudo"

step "1. Checking the machine"
VENDOR=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)
PRODUCT=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
FAMILY=$(cat /sys/class/dmi/id/product_family 2>/dev/null)
echo "  vendor:  $VENDOR"
echo "  product: $PRODUCT"
echo "  family:  $FAMILY"
echo "  kernel:  $(uname -r)"
case "$VENDOR" in
  *GIGABYTE*|*Gigabyte*) ok "Gigabyte hardware" ;;
  *) warn "this does not look like a Gigabyte laptop - the fan driver will refuse to bind, the rest still works" ;;
esac

SB=$(mokutil --sb-state 2>/dev/null | head -1)
if [ -n "$SB" ]; then
  echo "  secure boot: $SB"
  case "$SB" in
    *enabled*) warn "Secure Boot is on - step 4 sets up module signing for it" ;;
    *) ok "Secure Boot off, unsigned modules load fine" ;;
  esac
fi

step "2. Checking WMI interface"
# The kernel names a WMI device after its GUID and adds -<instance> when the
# GUID appears more than once. Some kernels add the suffix to every device, so
# the bare name cannot be relied on. Case varies by firmware.
wmi_has() {
  local want d n
  want=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')
  for d in /sys/bus/wmi/devices/*; do
    n=$(basename "$d" | tr '[:lower:]' '[:upper:]')
    case "$n" in "$want"|"$want"-*) return 0 ;; esac
  done
  return 1
}
if [ ! -d /sys/bus/wmi/devices ]; then
  warn "no WMI bus at /sys/bus/wmi/devices - this kernel has no wmi driver,"
  warn "so the fan driver cannot load. CPU and GPU control do not need it."
else
  WMI_MISSING=""
  for g in WMBC:ABBC0F6F-8EA1-11D1-00A0-C90629100000 \
           WMBD:ABBC0F75-8EA1-11D1-00A0-C90629100000 \
           event:ABBC0F72-8EA1-11D1-00A0-C90629100000; do
    name=${g%%:*}; guid=${g#*:}
    if wmi_has "$guid"; then
      echo "  $name $guid present"
    else
      echo "  $name $guid absent"
      [ "$name" = event ] || WMI_MISSING="$WMI_MISSING $name"
    fi
  done
  if [ -z "$WMI_MISSING" ]; then
    ok "WMBC and WMBD present - the fan driver should bind"
  else
    warn "missing:$WMI_MISSING. The fan driver needs both WMBC and WMBD and"
    warn "will refuse to load without them. CPU and GPU control do not use WMI"
    warn "and still work. Run ./probe.sh for the full list of WMI devices."
  fi
fi

step "3. Dependencies"
KREL=$(uname -r)
PM=""
for c in apt-get dnf pacman; do
  command -v "$c" >/dev/null && { PM=$c; break; }
done

# This distro's package name for something the installer needs. The kernel
# headers are the odd one out: they have to match the running kernel exactly,
# and each family names that differently.
pkg_name() {
  case "$PM:$1" in
    apt-get:build)   echo build-essential ;;
    dnf:build)       echo "make gcc" ;;
    pacman:build)    echo base-devel ;;
    apt-get:sensors) echo lm-sensors ;;
    *:sensors)       echo lm_sensors ;;
    pacman:iasl)     echo acpica ;;
    *:iasl)          echo acpica-tools ;;
    pacman:python3)  echo python ;;
    apt-get:headers) echo "linux-headers-$KREL" ;;
    # kernel-devel without the version pulls the newest build, which is no use
    # if you are running an older or third-party kernel.
    dnf:headers)     echo "kernel-devel-uname-r == $KREL" ;;
    # Arch records which package a kernel came from (linux, linux-lts, ...)
    # next to its modules, and the headers are that name plus -headers.
    pacman:headers)  echo "$(cat "/usr/lib/modules/$KREL/pkgbase" 2>/dev/null || echo linux)-headers" ;;
    *)               echo "$1" ;;
  esac
}

pm_install() {
  case "$PM" in
    apt-get) do_ apt-get install -y "$@" ;;
    dnf)     do_ dnf install -y "$@" ;;
    pacman)  do_ pacman -S --needed --noconfirm "$@" ;;
  esac
}

NEED=()
command -v make      >/dev/null || NEED+=(build)
command -v python3   >/dev/null || NEED+=(python3)
command -v curl      >/dev/null || NEED+=(curl)
command -v sensors   >/dev/null || NEED+=(sensors)
command -v iasl      >/dev/null || NEED+=(iasl)
# Only the kernel module needs these, so --no-driver should not drag them in
WANT_HEADERS=0
if [ "$NO_DRIVER" = 0 ]; then
  command -v dkms >/dev/null || NEED+=(dkms)
  [ -d "/lib/modules/$KREL/build" ] || WANT_HEADERS=1
fi

PKGS=()
for n in "${NEED[@]}"; do
  read -ra names <<< "$(pkg_name "$n")"
  PKGS+=("${names[@]}")
done
[ "$WANT_HEADERS" = 1 ] && [ -z "$PM" ] && PKGS+=("kernel-headers-for-$KREL")
if [ -z "$PM" ] && [ ${#PKGS[@]} -gt 0 ]; then
  warn "no apt-get, dnf or pacman here. Install these yourself and re-run:"
  warn "  ${PKGS[*]}"
  WANT_HEADERS=0
elif [ ${#PKGS[@]} -gt 0 ]; then
  echo "  installing with $PM: ${PKGS[*]}"
  [ "$PM" = apt-get ] && do_ apt-get update -qq
  pm_install "${PKGS[@]}" || warn "$PM could not install everything; continuing"
else
  ok "all dependencies present"
fi

# Headers go in on their own, so a kernel with none published does not stop
# the rest from installing.
if [ "$WANT_HEADERS" = 1 ]; then
  HDR=$(pkg_name headers)
  echo "  installing kernel headers for $KREL: $HDR"
  [ "$PM" = apt-get ] && [ ${#PKGS[@]} -eq 0 ] && do_ apt-get update -qq
  pm_install "$HDR" || true
  if [ "$CHECK" = 0 ] && [ ! -d "/lib/modules/$KREL/build" ]; then
    warn "no kernel headers for the running kernel $KREL"
    warn "  DKMS builds against /lib/modules/$KREL/build, which does not exist, and"
    warn "  $PM found no headers package for this exact kernel."
    HAVE=$(kernels_with_headers)
    if [ -n "$HAVE" ]; then
      warn "  Headers are installed for: $HAVE"
      warn "  Fix: reboot into one of those kernels and run this installer again,"
      warn "  or install headers that match $KREL from wherever that kernel came from."
    else
      warn "  Fix: install headers that match $KREL ($HDR), or boot a kernel that has them."
    fi
  fi
fi
PYV=$(python3 -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null)
case "$PYV" in
  3.1[1-9]|3.[2-9]*) ok "python $PYV" ;;
  *) warn "python $PYV - config.toml parsing needs 3.11+; profiles will be unavailable" ;;
esac

fetch_driver() {
  # Prints the directory holding aorus-laptop.c, Makefile and dkms.conf.
  local dst="$HERE/.driver-cache/$DRV_REF"
  if [ -n "$DRIVER_DIR" ]; then
    [ -f "$DRIVER_DIR/aorus-laptop.c" ] || { warn "no aorus-laptop.c in $DRIVER_DIR"; return 1; }
    echo "$DRIVER_DIR"; return 0
  fi
  mkdir -p "$dst"
  local base="https://raw.githubusercontent.com/$DRV_REPO/$DRV_REF"
  local f
  for f in aorus-laptop.c Makefile dkms.conf; do
    if [ ! -s "$dst/$f" ]; then
      curl -fsSL --retry 2 --connect-timeout 15 "$base/$f" -o "$dst/$f" || {
        warn "could not download $f from $base"; return 1; }
    fi
  done
  if [ "$PINNED" = 1 ]; then
    local got_c got_mk got_dk
    got_c=$(sha256sum  "$dst/aorus-laptop.c" | cut -d' ' -f1)
    got_mk=$(sha256sum "$dst/Makefile"       | cut -d' ' -f1)
    got_dk=$(sha256sum "$dst/dkms.conf"      | cut -d' ' -f1)
    if [ "$got_c" != "$SHA_C" ] || [ "$got_mk" != "$SHA_MK" ] || [ "$got_dk" != "$SHA_DK" ]; then
      warn "checksum mismatch on the downloaded driver source - refusing to build it"
      warn "  expected aorus-laptop.c $SHA_C"
      warn "  got               $got_c"
      rm -rf "$dst"
      return 1
    fi
  else
    warn "building unpinned ref '$DRV_REF' - checksums not verified"
  fi
  echo "$dst"
}

SB_ON=0
case "$(mokutil --sb-state 2>/dev/null | head -1)" in *enabled*) SB_ON=1 ;; esac

if [ "$NO_DRIVER" = 0 ]; then
step "4. Secure Boot signing key"
  if [ "$SB_ON" = 1 ]; then
    echo "  Secure Boot is on, so the module has to be signed with a key you enroll"
    echo "  yourself. This does not weaken Secure Boot: the key stays on this machine,"
    echo "  you approve it by hand at the firmware prompt, and it only signs modules"
    echo "  built here. The alternative is turning Secure Boot off in the BIOS, which"
    echo "  is worth avoiding on a dual-boot machine because BitLocker treats it as"
    echo "  tampering and asks for your recovery key."
    if [ "$CHECK" = 1 ]; then
      echo "  would run: ./secureboot.sh key   (create the key DKMS signs with, if it does not exist)"
    else
      # DKMS signs with whichever key its own config names. The installer
      # makes sure that key exists and leaves the config alone.
      bash "$HERE/secureboot.sh" key ||
        warn "could not prepare a signing key; the module will build but not load"
    fi
  else
    ok "Secure Boot off, no signing needed"
  fi

step "5. Fetching the aorus-laptop driver source"
  if [ -n "$DRIVER_DIR" ]; then
    ok "using local source: $DRIVER_DIR"
    SRC="$DRIVER_DIR"
  elif [ "$CHECK" = 1 ]; then
    echo "  would download $DRV_REPO @ ${DRV_REF:0:12} and verify its sha256"
    SRC=""
  elif SRC=$(fetch_driver); then
    ok "$DRV_REPO @ ${DRV_REF:0:12}"
    [ "$PINNED" = 1 ] && ok "checksums verified"
  else
    SRC=""
    warn "could not obtain the driver source; skipping the kernel module"
    warn "for an offline install, clone it yourself and pass --driver-dir <path>"
    module_failed "fetching the driver source" \
      "the download failed or its checksums did not match (see step 5)" \
      "git clone https://github.com/$DRV_REPO /tmp/gigabyte-laptop-wmi" \
      "sudo ./install.sh --driver-dir /tmp/gigabyte-laptop-wmi"
  fi

step "6. Building the kernel module (DKMS)"
  DKMS_LOG=/tmp/aorus-dkms-build.log
  # Every DKMS step goes to the log with the command that produced it, so a
  # failure anywhere leaves something to read.
  dkms_log() {
    if [ "$CHECK" = 1 ]; then echo "  would run: dkms $*"; return 0; fi
    echo "\$ dkms $*" >> "$DKMS_LOG"
    dkms "$@" >> "$DKMS_LOG" 2>&1
  }
  # Versions of aorus-laptop that DKMS knows about, one per line. dkms 3 prints
  # "aorus-laptop/0.2.0, 6.8.0-49-generic, x86_64: installed", or
  # "aorus-laptop/0.2.0: added" before a build; dkms 2 uses commas throughout.
  dkms_versions() {
    dkms status -m aorus-laptop 2>/dev/null |
      sed -nE 's#^aorus-laptop[/,] *([^,: ]+).*#\1#p' | sort -u
  }
  if [ -z "$SRC" ] && [ "$CHECK" = 0 ]; then
    DRIVER_OK=0
    warn "skipped: no driver source (step 5)"
  elif [ "$CHECK" = 0 ] && ! command -v dkms >/dev/null; then
    DRIVER_OK=0
    warn "skipped: dkms is not installed (step 3)"
    module_failed "dkms" "dkms is not installed, and step 3 could not install it" \
      "install dkms with your package manager, then: sudo ./install.sh"
  elif [ "$CHECK" = 0 ] && [ ! -d "/lib/modules/$KREL/build" ]; then
    DRIVER_OK=0
    warn "skipped: no kernel headers for $KREL (step 3)"
    HAVE=$(kernels_with_headers)
    NEXT=()
    [ -n "$HAVE" ] && NEXT+=("reboot into a kernel that has headers ($HAVE), then: sudo ./install.sh")
    case "$PM" in
      dnf)     NEXT+=("${HAVE:+or }sudo dnf install \"$(pkg_name headers)\" && sudo ./install.sh") ;;
      apt-get) NEXT+=("${HAVE:+or }sudo apt-get install $(pkg_name headers) && sudo ./install.sh") ;;
      pacman)  NEXT+=("${HAVE:+or }sudo pacman -S $(pkg_name headers) && sudo ./install.sh") ;;
      *)       NEXT+=("${HAVE:+or }install the kernel headers for $KREL, then: sudo ./install.sh") ;;
    esac
    module_failed "kernel headers" \
      "DKMS builds against /lib/modules/$KREL/build, and no headers package for this exact kernel is installed or could be found" \
      "${NEXT[@]}"
  else
  if [ "$CHECK" = 0 ]; then
    {
      echo "aorusctl install.sh, $(date -Is)"
      echo "kernel $(uname -r), $(dkms --version 2>&1 | head -1)"
      echo
    } > "$DKMS_LOG"
  fi
  for OLD in $(dkms_versions); do
    echo "  replacing aorus-laptop/$OLD from an earlier install"
    dkms_log remove "aorus-laptop/$OLD" --all
    do_ rm -rf "/usr/src/aorus-laptop-$OLD"
  done
  do_ mkdir -p "/usr/src/aorus-laptop-$DRV_VER"
  if [ "$CHECK" = 0 ]; then
    cp "$SRC/aorus-laptop.c" "$SRC/Makefile" "/usr/src/aorus-laptop-$DRV_VER/"
    sed "s/@PKGVER@/$DRV_VER/" "$SRC/dkms.conf" > "/usr/src/aorus-laptop-$DRV_VER/dkms.conf"
  fi
  DKMS_FAILED=""
  for s in add build install; do
    dkms_log "$s" -m aorus-laptop -v "$DRV_VER" || { DKMS_FAILED=$s; break; }
  done
  if [ "$CHECK" = 1 ]; then
    DRIVER_OK=1
  elif [ -z "$DKMS_FAILED" ]; then
    ok "module built and installed for kernel $(uname -r)"
    DRIVER_OK=1
  else
    warn "dkms $DKMS_FAILED failed - full log: $DKMS_LOG"
    MAKE_LOG="/var/lib/dkms/aorus-laptop/$DRV_VER/build/make.log"
    [ -f "$MAKE_LOG" ] && warn "compiler output: $MAKE_LOG"
    tail -15 "$DKMS_LOG" | sed 's/^/       /'
    warn "the tool will still install; CPU and GPU control work without the module"
    DRIVER_OK=0
    if [ -f "$MAKE_LOG" ]; then
      READ="less $MAKE_LOG"
    else
      READ="less $DKMS_LOG"
    fi
    module_failed "dkms $DKMS_FAILED" \
      "DKMS stopped with an error; the full output is in $DKMS_LOG" \
      "$READ" \
      "fix what it reports, then: sudo ./install.sh" \
      "or open an issue and attach $DKMS_LOG"
  fi
  fi

step "7. Loading the module"
  if [ "${DRIVER_OK:-0}" = 1 ]; then
    if [ "$SB_ON" = 1 ] && [ "$CHECK" = 0 ]; then
      bash "$HERE/secureboot.sh" sign || warn "signing failed; the module will not load under Secure Boot"
    fi
    do_ modprobe aorus-laptop 2>/tmp/aorus-modprobe.err
    if [ "$CHECK" = 0 ]; then
      LOADED=$(lsmod)
      if contains "aorus_laptop" "$LOADED"; then
        ok "aorus_laptop loaded"
        if [ -e /sys/devices/platform/aorus_laptop/fan_mode ]; then
          ok "control nodes present: /sys/devices/platform/aorus_laptop/"
        else
          warn "module loaded but bound to nothing. dmesg says:"
          dmesg | tail -20 | grep -i 'aorus\|wmi' | sed 's/^/       /' || true
        fi
      elif grep -i 'key was rejected\|required key not available' /tmp/aorus-modprobe.err >/dev/null 2>&1; then
        warn "the kernel rejected the module's signature. Checking why:"
        SB_SELF=/usr/local/share/aorusctl/secureboot.sh \
          bash "$HERE/secureboot.sh" diagnose --rejected 2>&1 | sed 's/^/     /'
        SB_VERDICT=${PIPESTATUS[0]}
        if [ "$SB_VERDICT" = 10 ]; then
          warn "enrolling that key fixes it; the end of this installer queues it."
        else
          module_failed "Secure Boot rejected the module's signature" \
            "the reasons and options are printed under step 7" \
            "sudo /usr/local/share/aorusctl/secureboot.sh diagnose --rejected   # shows them again"
        fi
      else
        warn "modprobe failed: $(cat /tmp/aorus-modprobe.err 2>/dev/null)"
        dmesg | tail -20 | grep -i 'aorus\|wmi' | sed 's/^/       /' || true
      fi
    fi
    do_ install -Dm644 /dev/null /etc/modules-load.d/aorus-laptop.conf
    [ "$CHECK" = 0 ] && echo aorus_laptop > /etc/modules-load.d/aorus-laptop.conf
    ok "will load on boot (/etc/modules-load.d/aorus-laptop.conf)"
  else
    warn "skipped: the module was not built (step 6). Details at the end."
  fi
else
  step "4-7. Kernel module skipped (--no-driver)"
fi

step "8. Installing aorusctl"
do_ install -Dm755 "$HERE/aorusctl" /usr/local/bin/aorusctl
do_ install -Dm755 "$HERE/probe.sh" /usr/local/share/aorusctl/probe.sh
do_ install -Dm755 "$HERE/secureboot.sh" /usr/local/share/aorusctl/secureboot.sh
[ "$CHECK" = 0 ] && ln -sf /usr/local/share/aorusctl/probe.sh /usr/local/bin/aorus-probe
ok "/usr/local/bin/aorusctl"
if [ -f /etc/aorusctl/config.toml ]; then
  do_ install -Dm644 "$HERE/config.toml" /etc/aorusctl/config.toml.new
  warn "kept your /etc/aorusctl/config.toml - the new default is at config.toml.new"
else
  do_ install -Dm644 "$HERE/config.toml" /etc/aorusctl/config.toml
  ok "/etc/aorusctl/config.toml"
fi
do_ mkdir -p /var/lib/aorusctl

step "9. systemd units (installed, not enabled)"
# Keep a boot profile picked under 0.1.0, when the README said to edit the name
# into the unit. The new unit only uses it until a profile is applied.
PROFILE_UNIT=/etc/systemd/system/aorusctl-profile.service
KEEP_PROFILE=""
[ -f "$PROFILE_UNIT" ] && KEEP_PROFILE=$(sed -nE \
  's#^ExecStart=.*aorusctl profile (apply|restore) ([A-Za-z0-9_.-]+).*#\2#p' \
  "$PROFILE_UNIT" | head -n1)
for u in aorusctld.service aorusctl-web.service aorusctl-profile.service; do
  do_ install -Dm644 "$HERE/systemd/$u" "/etc/systemd/system/$u"
done
if [ -n "$KEEP_PROFILE" ] && [ "$KEEP_PROFILE" != balanced ]; then
  do_ sed -i "s/profile restore balanced/profile restore $KEEP_PROFILE/" "$PROFILE_UNIT"
  ok "kept $KEEP_PROFILE as the boot profile from the previous install"
fi
do_ systemctl daemon-reload
ok "installed. Nothing starts until you enable it:"
echo "       sudo systemctl enable --now aorusctl-web.service   # dashboard on :8787"
echo "       sudo systemctl enable --now aorusctld.service      # software fan curve"
echo "       sudo systemctl enable --now aorusctl-profile.service  # restore the last profile at boot"

step "10. Verifying"
if [ "$CHECK" = 0 ]; then
  /usr/local/bin/aorusctl version || warn "aorusctl did not run"
  echo
  /usr/local/bin/aorusctl status || true
fi

if [ "$CHECK" = 0 ] && [ "$NO_DRIVER" = 0 ] && [ "$SB_ON" = 1 ] && [ "${DRIVER_OK:-0}" != 1 ]; then
  echo
  echo "  Secure Boot is on, but there is no module to sign yet, so the signing key"
  echo "  is not being queued for enrollment. Re-running the installer once the"
  echo "  module builds will do it, with the one reboot that needs."
elif [ "$CHECK" = 0 ] && [ "$NO_DRIVER" = 0 ] && [ "$SB_ON" = 1 ]; then
  # Whether some key is enrolled says nothing about this module. What counts is
  # whether it loaded, and if not, whose key signed it.
  LOADED=$(lsmod)
  if contains "aorus_laptop" "$LOADED"; then
    ok "aorus_laptop is loaded, so Secure Boot accepted its signature"
  else
    if [ -z "${SB_VERDICT:-}" ]; then
      echo
      SB_SELF=/usr/local/share/aorusctl/secureboot.sh \
        bash "$HERE/secureboot.sh" diagnose 2>&1 | sed 's/^/  /'
      SB_VERDICT=${PIPESTATUS[0]}
    fi
    case "$SB_VERDICT" in
      0) ;;
      10)
        step "11. Enrolling the signing key (one time, needs a reboot)"
        bash "$HERE/secureboot.sh" enroll
        echo
        echo "${B}Reboot, approve the key on the blue screen, then run:${N}"
        echo "  aorusctl status"
        echo "  sudo /usr/local/share/aorusctl/secureboot.sh status   # if anything looks wrong"
        ;;
      *)
        echo
        echo "  Not queuing a key for enrollment: the module's signature needs one of"
        echo "  the fixes above first, and only you can pick between them."
        [ -n "$MOD_FAIL" ] || module_failed "Secure Boot will reject the module's signature" \
          "the reasons and options are printed above" \
          "sudo /usr/local/share/aorusctl/secureboot.sh diagnose   # shows them again"
        ;;
    esac
  fi
fi

if [ -d "$HERE/gnome-extension" ] && command -v gnome-shell >/dev/null; then
  echo
  echo "${B}GNOME top bar${N}"
  echo "  There is a shell extension in gnome-extension/. Install it as your"
  echo "  normal user, not with sudo:"
  echo "     cd gnome-extension && ./install.sh"
fi

echo
echo "${B}Done.${N}"
echo "  aorusctl status          snapshot"
echo "  sudo aorusctl mon        live terminal dashboard"
echo "  sudo aorusctl web        browser dashboard on http://127.0.0.1:8787"
echo "  sudo aorusctl profile apply gaming"
echo "  sudo aorusctl reset      undo everything aorusctl changed"
echo "  sudo ./uninstall.sh      remove all of it"

module_summary
[ -z "$MOD_FAIL" ] || exit 1
