#!/usr/bin/env bash
# Secure Boot signing for the aorus-laptop module.
#
#   sudo ./secureboot.sh status     everything below in one report, for an issue
#   sudo ./secureboot.sh diagnose   whether the module's signature will be accepted,
#                                   and if not, why and what to run
#   sudo ./secureboot.sh setup      make the DKMS key if needed, sign, offer to enroll
#   sudo ./secureboot.sh sign       re-sign the module with the key DKMS signs with
#   sudo ./secureboot.sh enroll     queue the DKMS signing key for the next boot
#   sudo ./secureboot.sh key        create the DKMS signing key if it does not exist
#   sudo ./secureboot.sh use-key KEY CERT
#                                   make DKMS sign with a key pair you choose
#
# Signing a module you built yourself is the supported way to run out-of-tree
# drivers with Secure Boot on. It does not weaken Secure Boot: the key lives on
# this machine, you enroll it by hand at the firmware prompt, and it only ever
# signs modules you build here.
#
# This script never changes which key DKMS signs with unless you run use-key.

set -uo pipefail
R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'
ok()   { echo "${G}  ok${N}   $*"; }
warn() { echo "${Y}  warn${N} $*"; }
bad()  { echo "${R}  fail${N} $*"; }
step() { echo; echo "${B}$*${N}"; }
say()  { echo "  $*"; }

MODNAME=aorus-laptop
MODNAME_=aorus_laptop
KVER=${AORUS_KVER:-$(uname -r)}
# Tests point this at a fake filesystem. Unset, everything is read from /.
ROOT=${AORUS_ROOT:-}
DKMS_ETC="$ROOT/etc/dkms"
KEY=""; CRT=""; KEY_FROM=""

# See the note in install.sh: grep -q under pipefail reports SIGPIPE, not the
# match. Everything below matches against captured output instead.
contains() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# ---------------------------------------------------------------------------
# Which key DKMS signs with
# ---------------------------------------------------------------------------

# Last value given to NAME in a DKMS config file, quotes and `export` removed.
# The files are read, never sourced.
conf_value() {
  sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$2=[\"']?([^\"'#]*)[\"']?[[:space:]]*(#.*)?\$/\\2/p" \
    "$1" 2>/dev/null | tail -n1 | sed -E 's/[[:space:]]+$//'
}

# DKMS lets these paths name the kernel being built for.
expand_path() {
  local p=$1 src="/lib/modules/$KVER/build"
  p=${p//'${kernelver}'/$KVER}; p=${p//'$kernelver'/$KVER}
  p=${p//'${kernel_source_dir}'/$src}; p=${p//'$kernel_source_dir'/$src}
  printf '%s' "$p"
}

# The default compiled into the dkms script, used when no config file sets
# one. Upstream DKMS uses /var/lib/dkms; a distro may patch that.
dkms_default() {
  local d k="" c=""
  d=$(command -v dkms 2>/dev/null) || d=""
  if [ -n "$d" ] && [ -f "$d" ]; then
    k=$(sed -nE "s#.*mok_signing_key[:=-]+[\"']?(/[^\"' }]+).*#\\1#p" "$d" | head -n1)
    c=$(sed -nE "s#.*mok_certificate[:=-]+[\"']?(/[^\"' }]+).*#\\1#p" "$d" | head -n1)
  fi
  printf '%s\n%s\n' "${k:-/var/lib/dkms/mok.key}" "${c:-/var/lib/dkms/mok.pub}"
}

# Sets KEY, CRT and KEY_FROM. DKMS reads framework.conf, then every
# framework.conf.d/*.conf in order, so the last setting wins. A per-module
# /etc/dkms/<module>.conf is read last of all.
dkms_key_config() {
  KEY=""; CRT=""; KEY_FROM=""
  local f v files=("$DKMS_ETC/framework.conf")
  for f in "$DKMS_ETC"/framework.conf.d/*.conf; do [ -f "$f" ] && files+=("$f"); done
  files+=("$DKMS_ETC/$MODNAME.conf")
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    v=$(conf_value "$f" mok_signing_key); [ -n "$v" ] && { KEY=$v; KEY_FROM=$f; }
    v=$(conf_value "$f" mok_certificate); [ -n "$v" ] && { CRT=$v; KEY_FROM=$f; }
  done
  if [ -z "$KEY" ] || [ -z "$CRT" ]; then
    local defs; mapfile -t defs < <(dkms_default)
    [ -n "$KEY" ] || KEY="$ROOT${defs[0]}"
    [ -n "$CRT" ] || CRT="$ROOT${defs[1]}"
    [ -n "$KEY_FROM" ] || KEY_FROM="the DKMS default"
  fi
  KEY=$(expand_path "$KEY"); CRT=$(expand_path "$CRT")
}

find_key() { dkms_key_config; [ -f "$KEY" ] && [ -f "$CRT" ]; }

# Key pairs that commonly exist on a machine, whether or not DKMS uses them.
# Prints "key<TAB>cert" for every pair whose files both exist.
key_pairs() {
  local p k c seen=""
  local pairs=(
    "$ROOT/var/lib/dkms/mok.key:$ROOT/var/lib/dkms/mok.pub"
    "$ROOT/var/lib/shim-signed/mok/MOK.priv:$ROOT/var/lib/shim-signed/mok/MOK.der"
    "$ROOT/var/lib/shim-signed/mok.priv:$ROOT/var/lib/shim-signed/mok.der"
    "$ROOT/etc/pki/akmods/private/private_key.priv:$ROOT/etc/pki/akmods/certs/public_key.der"
    "$ROOT/root/.mok/client.priv:$ROOT/root/.mok/client.der"
  )
  # Any pair named in a DKMS config file, including per-module ones such as
  # /etc/dkms/nvidia.conf, which is how one module can end up signed with a
  # different key from the rest.
  local f
  for f in "$DKMS_ETC"/*.conf "$DKMS_ETC"/framework.conf.d/*.conf; do
    [ -f "$f" ] || continue
    k=$(conf_value "$f" mok_signing_key); c=$(conf_value "$f" mok_certificate)
    [ -n "$k" ] && [ -n "$c" ] && pairs+=("$(expand_path "$k"):$(expand_path "$c")")
  done
  for p in "${pairs[@]}"; do
    k=${p%%:*}; c=${p#*:}
    contains "|$c|" "$seen" && continue
    seen="$seen|$c|"
    [ -f "$k" ] && [ -f "$c" ] && printf '%s\t%s\n' "$k" "$c"
  done
}

# ---------------------------------------------------------------------------
# Certificates, enrolled keys and module signatures
# ---------------------------------------------------------------------------

# Upper-case hex with no separators or leading zeros, so serial numbers from
# openssl, mokutil and modinfo compare equal.
norm_hex() { tr -d ': \t\r' | tr '[:lower:]' '[:upper:]' | sed -E 's/^0+([0-9A-F])/\1/'; }

# cert_field CERT serial|cn|skid. The certificate may be DER or PEM.
cert_field() {
  local fmt out=""
  for fmt in DER PEM; do
    openssl x509 -inform "$fmt" -in "$1" -noout >/dev/null 2>&1 && break
    fmt=""
  done
  [ -n "$fmt" ] || return 1
  case "$2" in
    serial) openssl x509 -inform "$fmt" -in "$1" -noout -serial 2>/dev/null |
              sed -n 's/^serial=//p' | norm_hex ;;
    cn)     openssl x509 -inform "$fmt" -in "$1" -noout -subject -nameopt RFC2253 2>/dev/null |
              sed -nE 's/^subject=.*CN=([^,]*).*/\1/p' ;;
    skid)   out=$(openssl x509 -inform "$fmt" -in "$1" -noout -text 2>/dev/null)
            printf '%s\n' "$out" | grep -A1 'Subject Key Identifier' | tail -n1 | norm_hex ;;
  esac
}

# `mokutil --list-enrolled`, one "serial<TAB>skid<TAB>CN" line per key.
# mokutil prints each key the way `openssl x509 -text` does: the serial on
# the next line as hex, or on the same line as "4660 (0x1234)" when short.
parse_enrolled() {
  awk '
    function emit() { if (n) print serial "\t" skid "\t" cn; serial = ""; skid = ""; cn = "" }
    /^\[key [0-9]+\]/ { emit(); n = 1; want = ""; next }
    want == "serial" { serial = $1; want = ""; next }
    want == "skid"   { skid = $1; want = ""; next }
    /Serial Number:/ {
      s = $0; sub(/.*Serial Number:[ \t]*/, "", s)
      if (s == "") want = "serial"
      else if (match(s, /\(0x[0-9a-fA-F]+\)/)) serial = substr(s, RSTART + 3, RLENGTH - 4)
      else serial = s
      next
    }
    /X509v3 Subject Key Identifier:/ { want = "skid"; next }
    /^[ \t]*Subject:/ {
      if (match($0, /CN *= *[^,\/]*/)) { c = substr($0, RSTART, RLENGTH); sub(/CN *= */, "", c); sub(/[ \t]+$/, "", c); cn = c }
      next
    }
    END { emit() }
  ' | while IFS=$'\t' read -r s k c; do
    printf '%s\t%s\t%s\n' "$(printf '%s' "$s" | norm_hex)" "$(printf '%s' "$k" | norm_hex)" "$c"
  done
}

ENROLLED=""
load_enrolled() { ENROLLED=$(mokutil --list-enrolled 2>/dev/null | parse_enrolled); }

# enrolled_line SERIAL: the enrolled key with that serial, if there is one.
enrolled_line() {
  [ -n "$1" ] || return 1
  local s k c
  while IFS=$'\t' read -r s k c; do
    [ "$s" = "$1" ] && { printf '%s\t%s\t%s\n' "$s" "$k" "$c"; return 0; }
  done <<< "$ENROLLED"
  return 1
}

is_enrolled() {
  local out; out=$(mokutil --test-key "$1" 2>/dev/null)
  contains "already enrolled" "$out"
}

# Installed module file for the running kernel.
find_module() {
  local p d ext
  p=$(modinfo -k "$KVER" -n "$MODNAME_" 2>/dev/null)
  [ -n "$p" ] && [ -f "$ROOT$p" ] && { echo "$ROOT$p"; return 0; }
  # Ubuntu and Debian DKMS install under updates/dkms, Fedora under extra.
  for d in updates/dkms updates extra kernel/drivers/misc; do
    for ext in ko ko.zst ko.xz ko.gz; do
      [ -f "$ROOT/lib/modules/$KVER/$d/$MODNAME.$ext" ] && {
        echo "$ROOT/lib/modules/$KVER/$d/$MODNAME.$ext"; return 0; }
    done
  done
  return 1
}

# Sets SIGNER, SIGKEY (the signing certificate's serial number, which is what
# modinfo reports for the PKCS#7 signatures sign-file makes) and SIGHASH.
module_sig() {
  SIGNER=$(modinfo -F signer "$1" 2>/dev/null)
  SIGKEY=$(modinfo -F sig_key "$1" 2>/dev/null | norm_hex)
  SIGHASH=$(modinfo -F sig_hashalgo "$1" 2>/dev/null)
}

# Whether the running kernel loaded a key, matched by its subject key
# identifier, which is how /proc/keys names asymmetric keys. Prints which
# keyring when keyctl can say. Returns 2 when it cannot tell.
kernel_has_key() {
  local skid lower kr out keys
  skid=$1; [ -n "$skid" ] || return 2
  lower=$(printf '%s' "$skid" | tr '[:upper:]' '[:lower:]')
  if command -v keyctl >/dev/null; then
    for kr in .builtin_trusted_keys .secondary_trusted_keys .machine .platform; do
      out=$(keyctl list "%:$kr" 2>/dev/null) || continue
      contains "$lower" "$(printf '%s' "$out" | tr '[:upper:]' '[:lower:]')" && { echo "$kr"; return 0; }
    done
  fi
  keys=$(cat "$ROOT/proc/keys" 2>/dev/null) || return 2
  [ -n "$keys" ] || return 2
  contains "$lower" "$(printf '%s' "$keys" | tr '[:upper:]' '[:lower:]')" && { echo "a kernel keyring"; return 0; }
  return 1
}

# Loaded out-of-tree modules that carry a signature, one
# "name<TAB>signer<TAB>serial" line each. A module that loads under Secure Boot
# shows which keys this kernel accepts.
loaded_signed_modules() {
  local mod signer sk
  while read -r mod _; do
    [ -n "$mod" ] && [ "$mod" != "$MODNAME_" ] || continue
    [ "$(modinfo -F intree "$mod" 2>/dev/null)" = Y ] && continue
    signer=$(modinfo -F signer "$mod" 2>/dev/null); [ -n "$signer" ] || continue
    sk=$(modinfo -F sig_key "$mod" 2>/dev/null | norm_hex)
    printf '%s\t%s\t%s\n' "$mod" "$signer" "$sk"
  done < <(cat "$ROOT/proc/modules" 2>/dev/null)
}

sb_state() { mokutil --sb-state 2>/dev/null | head -1; }

sig_enforced() {
  case "$(sb_state)" in *enabled*) return 0 ;; esac
  [ "$(cat "$ROOT/sys/module/module/parameters/sig_enforce" 2>/dev/null)" = Y ]
}

is_loaded() {
  local mods; mods=$(cat "$ROOT/proc/modules" 2>/dev/null)
  contains "$MODNAME_ " "$mods"
}

dkms_version() {
  local v
  v=$(dkms status -m "$MODNAME" 2>/dev/null | sed -nE 's#^aorus-laptop[/,] *([^,: ]+).*#\1#p' | head -n1)
  printf '%s' "${v:-<version>}"
}

# ---------------------------------------------------------------------------
# Diagnosis
# ---------------------------------------------------------------------------

# Prints what will happen to the module's signature and what to do about it.
# With --rejected, modprobe already refused the module.
#   0  the signature should be, or was, accepted (or is not checked)
#   10 signed with the DKMS key, which is not enrolled; enrolling it fixes it
#   11 signed with a key that is not enrolled, and there is more than one way out
#   12 not signed
#   13 signed with an enrolled key that this kernel did not load
#   14 signed with a key this kernel trusts, and rejected anyway
#   20 not installed for this kernel
cmd_diagnose() {
  local rejected=0; [ "${1:-}" = --rejected ] && rejected=1
  local self="sudo ${SB_SELF:-$0}" rebuild

  if ! sig_enforced; then
    say "Secure Boot is off and signatures are not enforced, so the module loads"
    say "whether or not it is signed."
    return 0
  fi
  local m; m=$(find_module) || {
    say "$MODNAME is not installed for kernel $KVER, so there is nothing to check."
    say "Build it first: sudo dkms install $MODNAME/$(dkms_version) -k $KVER"
    return 20
  }
  find_key; load_enrolled; module_sig "$m"
  rebuild="sudo dkms install $MODNAME/$(dkms_version) -k $KVER --force"
  local dkms_serial="" dkms_enrolled=0
  if [ -f "$CRT" ]; then
    dkms_serial=$(cert_field "$CRT" serial)
    is_enrolled "$CRT" && dkms_enrolled=1
  fi

  say "module:      $m"
  say "DKMS key:    $KEY ($KEY_FROM)"
  if [ ! -f "$KEY" ] || [ ! -f "$CRT" ]; then
    warn "that key does not exist. DKMS creates a new one there on its next build,"
    warn "and a new key is never enrolled, so modules built after that will be rejected."
  fi

  if [ -z "$SIGNER" ] && [ -z "$SIGKEY" ]; then
    bad "the module is not signed"
    say "DKMS did not sign it, usually because it had no key or no sign-file when"
    say "it built. To sign it with the DKMS key now:"
    say "  $self sign"
    if [ "$dkms_enrolled" = 0 ]; then
      say "That key is not enrolled either, so then:"
      say "  $self enroll      # then reboot and approve it on the blue screen"
    fi
    return 12
  fi

  local hit s skid cn
  say "signed by:   ${SIGNER:-?} (certificate serial ${SIGKEY:-unknown}, ${SIGHASH:-?})"
  if hit=$(enrolled_line "$SIGKEY"); then
    IFS=$'\t' read -r s skid cn <<< "$hit"
    ok "that key is enrolled ($cn)"
    local where rc
    where=$(kernel_has_key "$skid"); rc=$?
    if [ "$rc" = 1 ]; then
      bad "but this kernel did not load it, so it cannot check signatures made with it"
      say "Enrolled keys reach the kernel at boot. Distro kernels load them so"
      say "that modules can be checked against them; a kernel built elsewhere may"
      say "not. Boot your distro's own kernel and try again. If this kernel was"
      say "built with a .machine keyring, \`sudo mokutil --trust-mok\` and a reboot"
      say "may let it use the key."
      return 13
    fi
    [ "$rc" = 0 ] && ok "the kernel has it loaded ($where)"
    if [ "$rejected" = 1 ] && [ "$rc" = 2 ]; then
      bad "and the kernel rejected the module anyway"
      say "The kernel keyrings could not be read, so there are two possible causes:"
      say "this kernel did not load the enrolled key (boot your distro's own"
      say "kernel to rule that out), or the module changed after it was signed:"
      say "  $rebuild"
      say "  $self sign"
      return 14
    fi
    if [ "$rejected" = 1 ] && [ "$rc" = 0 ]; then
      bad "and the kernel rejected the module anyway"
      say "That means the signature does not match the file, usually because the"
      say "module changed after it was signed. Rebuild it and sign it again:"
      say "  $rebuild"
      say "  $self sign"
      return 14
    fi
    return 0
  fi

  bad "that key is not enrolled, so the kernel rejects the module"
  local signer_is_dkms=0 signer_crt="" k c alt=() alt_serials=""
  [ -n "$dkms_serial" ] && [ "$dkms_serial" = "$SIGKEY" ] && signer_is_dkms=1
  while IFS=$'\t' read -r k c; do
    [ -n "$c" ] || continue
    s=$(cert_field "$c" serial)
    [ "$s" = "$SIGKEY" ] && signer_crt=$c
    enrolled_line "$s" >/dev/null && { alt+=("$k"$'\t'"$c"); alt_serials="$alt_serials|$s|"; }
  done < <(key_pairs)

  if [ "$signer_is_dkms" = 1 ]; then
    say "It was signed with the key DKMS is set up to use, $CRT."
  elif [ -n "$signer_crt" ]; then
    say "It was signed with $signer_crt, which is not the key DKMS uses now ($CRT)."
  else
    say "None of the keys on this machine match the signature. DKMS may have"
    say "replaced its key since the module was built."
  fi

  local n=1
  say ""
  say "Option $n: enroll the key, then reboot and approve it on the blue screen."
  if [ "$signer_is_dkms" = 1 ]; then
    say "  $self enroll"
  elif [ -n "$signer_crt" ]; then
    say "  sudo mokutil --import $signer_crt"
  else
    say "  $self enroll"
    say "  $rebuild      # after the reboot, so the module is signed with it"
  fi
  local a
  for a in "${alt[@]}"; do
    n=$((n + 1))
    k=${a%%$'\t'*}; c=${a#*$'\t'}
    say ""
    say "Option $n: sign with $c instead, which is already enrolled ($(cert_field "$c" cn))."
    say "  $self use-key $k $c"
    say "  $rebuild"
    say "  That makes DKMS sign every module it builds from now on with that key."
  done
  # A module that loads signed with an enrolled key whose private half is not
  # anywhere this script knows to look: worth naming, since it proves the
  # kernel accepts MOK keys and the user may know where that key lives.
  local mod signer sk others=0
  while IFS=$'\t' read -r mod signer sk; do
    [ -n "$mod" ] || continue
    enrolled_line "$sk" >/dev/null || continue
    contains "|$sk|" "$alt_serials" && continue
    n=$((n + 1)); others=1
    say ""
    say "Option $n: $mod is loaded and signed with an enrolled key ($signer, serial $sk),"
    say "  so this kernel does accept enrolled keys. Its private key is not in any of"
    say "  the usual places. If you know where it is, sign with it instead:"
    say "  $self use-key <its private key> <its certificate>"
    say "  $rebuild"
  done < <(loaded_signed_modules)
  if [ "$signer_is_dkms" = 1 ] && [ ${#alt[@]} -eq 0 ] && [ "$others" = 0 ]; then return 10; fi
  return 11
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

cmd_status() {
  step "Secure Boot"
  local s; s=$(sb_state)
  say "${s:-mokutil not available}"
  say "sig_enforce: $(cat "$ROOT/sys/module/module/parameters/sig_enforce" 2>/dev/null || echo unknown)"
  say "lockdown:    $(cat "$ROOT/sys/kernel/security/lockdown" 2>/dev/null || echo unknown)"
  say "kernel:      $KVER"

  step "Key DKMS signs with"
  find_key
  say "set by:      $KEY_FROM"
  say "private key: $KEY $( [ -f "$KEY" ] && echo '(exists)' || echo '(MISSING)')"
  say "certificate: $CRT $( [ -f "$CRT" ] && echo '(exists)' || echo '(MISSING)')"
  if [ -f "$CRT" ]; then
    say "CN:          $(cert_field "$CRT" cn)"
    say "serial:      $(cert_field "$CRT" serial)"
    if is_enrolled "$CRT"; then ok "enrolled (mokutil --test-key)"; else warn "NOT enrolled (mokutil --test-key)"; fi
  fi

  step "Enrolled machine owner keys"
  load_enrolled
  if [ -z "$ENROLLED" ]; then
    say "none, or mokutil could not list them"
  else
    local skid cn
    while IFS=$'\t' read -r s skid cn; do
      say "$cn  serial $s  skid ${skid:-?}"
    done <<< "$ENROLLED"
  fi

  step "Key pairs on this machine"
  local k c any=0
  while IFS=$'\t' read -r k c; do
    [ -n "$c" ] || continue; any=1
    s=$(cert_field "$c" serial)
    say "$c  serial $s  $(enrolled_line "$s" >/dev/null && echo enrolled || echo 'not enrolled')"
    say "  key $k"
  done < <(key_pairs)
  [ "$any" = 1 ] || say "none found in the usual places"

  step "Other signed modules that are loaded"
  local mod signer sk shown=0
  while IFS=$'\t' read -r mod signer sk; do
    [ -n "$mod" ] || continue
    say "$mod: $signer, serial $sk, $(enrolled_line "$sk" >/dev/null && echo 'enrolled key' || echo 'key not in the MOK list')"
    shown=1
  done < <(loaded_signed_modules)
  [ "$shown" = 1 ] || say "no out-of-tree signed modules loaded"

  step "This module"
  cmd_diagnose
  local rc=$?

  step "Loaded?"
  if is_loaded; then
    ok "$MODNAME_ is loaded"
  else
    say "not loaded. modprobe says:"
    modprobe "$MODNAME" 2>&1 | sed 's/^/       /' || true
  fi
  return "$rc"
}

# Where to get sign-file for this kernel. DKMS can be told explicitly.
headers_hint() {
  if command -v apt-get >/dev/null; then echo "sudo apt-get install linux-headers-$KVER"
  elif command -v dnf >/dev/null; then echo "sudo dnf install \"kernel-devel-uname-r == $KVER\""
  elif command -v pacman >/dev/null; then
    echo "sudo pacman -S $(cat "$ROOT/usr/lib/modules/$KVER/pkgbase" 2>/dev/null || echo linux)-headers"
  else echo "install the kernel headers for $KVER"
  fi
}

find_signfile() {
  local f v p
  for f in "$DKMS_ETC/framework.conf" "$DKMS_ETC"/framework.conf.d/*.conf; do
    [ -f "$f" ] || continue
    v=$(conf_value "$f" sign_file); [ -n "$v" ] && p=$(expand_path "$v")
  done
  for p in ${p:+"$p"} "$ROOT/lib/modules/$KVER/build/scripts/sign-file" \
           "$ROOT/usr/src/kernels/$KVER/scripts/sign-file" \
           "$ROOT/usr/src/linux-headers-$KVER/scripts/sign-file" \
           "$ROOT"/usr/lib/linux-kbuild-*/scripts/sign-file; do
    [ -x "$p" ] && { echo "$p"; return 0; }
  done
  return 1
}

cmd_makekey() {
  if find_key; then ok "reusing the DKMS signing key $KEY"; return 0; fi
  step "Creating the DKMS signing key"
  say "DKMS signs with $KEY ($KEY_FROM). Creating it there, so DKMS and this"
  say "script use the same key."
  mkdir -p "$(dirname "$KEY")" "$(dirname "$CRT")"
  local cfg; cfg=$(mktemp)
  cat > "$cfg" <<'CFG'
[ req ]
default_bits = 2048
distinguished_name = req_dn
prompt = no
string_mask = utf8only
x509_extensions = v3_mod
[ req_dn ]
CN = aorusctl local module signing key
[ v3_mod ]
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
basicConstraints = critical,CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = codeSigning,1.3.6.1.4.1.2312.16.1.2
CFG
  if ! openssl req -new -x509 -nodes -days 36500 -config "$cfg" \
       -outform DER -keyout "$KEY" -out "$CRT" 2>/tmp/aorus-openssl.err; then
    bad "openssl failed:"; sed 's/^/       /' /tmp/aorus-openssl.err; rm -f "$cfg"; return 1
  fi
  rm -f "$cfg"
  chmod 600 "$KEY"
  ok "key  $KEY"
  ok "cert $CRT"
}

cmd_sign() {
  find_key || { bad "DKMS has no signing key at $KEY; run: sudo $0 key"; return 1; }
  local mod sf
  mod=$(find_module) || { bad "$MODNAME not installed for $KVER; run install.sh first"; return 1; }
  sf=$(find_signfile) || { bad "sign-file not found for $KVER. It comes with the kernel headers: $(headers_hint)"; return 1; }

  step "Signing $mod"
  say "with $CRT ($KEY_FROM)"
  local ko="$mod" packed=""
  case "$mod" in
    *.zst) command -v zstd >/dev/null || { bad "zstd needed to unpack $mod"; return 1; }
           zstd -q -d -f "$mod" -o "${mod%.zst}" && ko="${mod%.zst}" && packed=zst ;;
    *.xz)  xz -d -k -f "$mod" && ko="${mod%.xz}" && packed=xz ;;
    *.gz)  gzip -d -k -f "$mod" && ko="${mod%.gz}" && packed=gz ;;
  esac

  if "$sf" sha256 "$KEY" "$CRT" "$ko"; then
    ok "signed"
  else
    bad "sign-file failed"; [ -n "$packed" ] && rm -f "$ko"; return 1
  fi

  case "$packed" in
    zst) zstd -q -19 -f "$ko" -o "$mod" && rm -f "$ko" ;;
    xz)  xz -f -c "$ko" > "$mod" && rm -f "$ko" ;;
    gz)  gzip -f -c "$ko" > "$mod" && rm -f "$ko" ;;
  esac
  depmod -a "$KVER"
  module_sig "$mod"
  if [ -n "$SIGNER" ]; then ok "modinfo signer: $SIGNER (serial $SIGKEY)"
  else warn "modinfo shows no signer, the signature may not have stuck"; fi
}

cmd_enroll() {
  find_key || { bad "DKMS has no signing key at $KEY; run: sudo $0 key"; return 1; }
  if is_enrolled "$CRT"; then
    ok "$CRT is already enrolled, nothing to do. No reboot needed."
    return 0
  fi
  step "Enrolling $CRT"
  cat <<'TXT'
  mokutil will ask you to choose a one-time password now. It is not your login
  password and you only need it once, at the next boot.

  Then reboot. Before Linux starts you get a blue "MOK management" screen:

    1. Enroll MOK
    2. Continue
    3. Yes
    4. type the one-time password you are about to set
    5. Reboot

  If you miss the prompt it times out and boots normally; just run
  `sudo mokutil --import` again.

TXT
  mokutil --import "$CRT"
  echo
  ok "queued. Reboot and follow the blue screen, then run: aorusctl status"
}

# Point DKMS at a key pair the user picked. Only ever run by hand.
cmd_use_key() {
  local k=${1:-} c=${2:-} f
  if [ -z "$k" ] || [ -z "$c" ] || [ ! -f "$k" ] || [ ! -f "$c" ]; then
    bad "usage: sudo $0 use-key <private key> <certificate>, and both files must exist"
    return 2
  fi
  load_enrolled
  local s; s=$(cert_field "$c" serial)
  [ -n "$s" ] || { bad "$c is not a certificate openssl can read"; return 2; }
  if enrolled_line "$s" >/dev/null; then ok "$c is enrolled"
  else warn "$c is not enrolled; modules signed with it will be rejected until it is"; fi
  f="$DKMS_ETC/framework.conf.d/zz-aorusctl-signing.conf"
  mkdir -p "$(dirname "$f")"
  cat > "$f" <<CONF
# Written by \`secureboot.sh use-key\` on $(date -I). DKMS signs every module it
# builds with this pair. Delete this file to go back to the previous key.
mok_signing_key="$k"
mok_certificate="$c"
CONF
  ok "DKMS will sign with $c from now on ($f)"
  say "This applies to every module DKMS builds, not only $MODNAME."
  say "Rebuild $MODNAME so it is signed with it:"
  say "  sudo dkms install $MODNAME/$(dkms_version) -k $KVER --force"
}

cmd_framework() {
  find_key
  say "DKMS signs with $CRT ($KEY_FROM)."
  say "This script no longer changes that on its own. To use another key pair:"
  say "  sudo $0 use-key <private key> <certificate>"
}

cmd_setup() {
  local s; s=$(sb_state)
  echo "Secure Boot: ${s:-unknown}"
  case "$s" in
    *disabled*) ok "Secure Boot is off, no signing needed"; return 0 ;;
  esac
  cmd_makekey || return 1
  if find_module >/dev/null; then
    cmd_sign || return 1
  else
    warn "module not installed yet - run install.sh, then: sudo $0 sign"
  fi
  cmd_enroll
}

main() {
  [ "$EUID" -eq 0 ] || { echo "run this with sudo"; exit 1; }
  case "${1:-status}" in
    status)    cmd_status ;;
    diagnose)  shift; cmd_diagnose "$@" ;;
    setup)     cmd_setup ;;
    framework) cmd_framework ;;
    sign)      cmd_sign ;;
    enroll)    cmd_makekey && cmd_enroll ;;
    key)       cmd_makekey ;;
    use-key)   shift; cmd_use_key "$@" ;;
    *) sed -n '2,20p' "$0"; exit 2 ;;
  esac
}

# Sourcing this file (as the tests do) defines the functions without running.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
