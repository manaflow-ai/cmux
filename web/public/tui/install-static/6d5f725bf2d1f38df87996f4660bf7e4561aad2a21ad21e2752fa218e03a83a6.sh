#!/bin/sh
# The whole script is one `{ ... }` group: sh reads it to the closing brace
# before it runs any line, so a download cut short (curl | sh, or ssh's
# stdin) is a syntax error that runs nothing, never half an install.
{
set -eu

# Pairing (acpmux src/pairing): a ticket minted on another machine
# (`cmux host ticket new`) joins this one to it once cmux is installed. The
# line that command prints installs (this script from its immutable
# https://cmux.com/tui/install-static/<sha256>.sh, saved in a `mktemp -d`
# directory and run only after `sha256sum -c` against the sha256 the command
# pins), then hands the ticket to `cmux host join` on stdin, so no process has
# it in its argv (`ps`, /proc/PID/cmdline):
#   (<the pinned install>) && printf '%s\n' <ticket> | ~/.cmux/bin/cmux host join --serve
# This script also takes CMUX_JOIN_TICKET=<ticket>, and still takes
# `sh -s -- <ticket>` and `--join <ticket>` with a warning: those put the ticket
# in this shell's argv. A daemon-role ticket (the other machine drives this
# one) also needs `--advertise <wss://...>` or CMUX_JOIN_ADVERTISE: the address
# the other machine reaches this one at. The ticket reaches `cmux host join`
# on stdin only, and no child inherits CMUX_JOIN_TICKET.
#
# cmux server (https://cmux.com/docs/server): `--server` also runs
# `cmux server install`, which keeps this machine's cmux session running as a
# service (systemd user unit with linger on Linux, a LaunchAgent on macOS), so
# your cmux reaches it over SSH after logouts and reboots: the pinned command
# in the repository's README.md, with `sh "$d/install.sh" --server`.
# `--server` installs the current cmux NIGHTLY build unless `--commit <sha>` (a
# published cmux build) or CMUX_DOWNLOAD_BASE_URL picks another. `--nightly`
# picks that build without the service; `--channel nightly` is the same, and
# `--channel stable` picks the latest stable build. `--user` runs
# `cmux server install --user`: the service starts at login and stops at
# logout, and linger is left as it is. `--dry-run` prints what would happen
# and changes nothing.
#
# `--with-acpmux` also installs the same build's acpmux beside cmux. Pairing
# joins this machine to the team with it, so the lines cmux shows for a new
# device (Add Device, a pairing invite) pass it.
#
# `--system` (Linux) stages the signed apt/yum source and archive keyring, then
# installs the build's exact .deb with `apt-get`, or its exact .rpm with `dnf`,
# through sudo: /usr/bin/cmux and the other cmux binaries are owned by the
# package manager. A build whose signed release file names no package is refused.
want_server=""
want_nightly=""
want_stable=""
server_user=""
dry_run=""
want_system=""
want_acpmux=""
pinned_commit=""
join_ticket="${CMUX_JOIN_TICKET:-}"
unset CMUX_JOIN_TICKET
join_ticket_in_argv=""
join_advertise="${CMUX_JOIN_ADVERTISE:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --advertise)
      if [ "$#" -lt 2 ]; then
        echo "cmux: --advertise needs a URL" >&2
        exit 2
      fi
      join_advertise="$2"
      shift 2
      ;;
    --advertise=*) join_advertise="${1#--advertise=}"; shift ;;
    --join)
      if [ "$#" -lt 2 ]; then
        echo "cmux: --join needs a ticket" >&2
        exit 2
      fi
      join_ticket="$2"
      join_ticket_in_argv=1
      shift 2
      ;;
    --join=*) join_ticket="${1#--join=}"; join_ticket_in_argv=1; shift ;;
    --server) want_server=1; shift ;;
    --nightly) want_nightly=1; shift ;;
    --user) want_server=1; server_user=1; shift ;;
    --channel | --channel=*)
      if [ "$1" = "--channel" ]; then
        if [ "$#" -lt 2 ]; then
          echo "cmux: --channel needs stable or nightly" >&2
          exit 2
        fi
        channel="$2"
        shift 2
      else
        channel="${1#--channel=}"
        shift
      fi
      case "$channel" in
        stable) want_stable=1 ;;
        nightly) want_nightly=1 ;;
        *)
          echo "cmux: --channel takes stable or nightly" >&2
          exit 2
          ;;
      esac
      ;;
    --dry-run) dry_run=1; shift ;;
    --system) want_system=1; shift ;;
    --with-acpmux) want_acpmux=1; shift ;;
    --commit)
      if [ "$#" -lt 2 ]; then
        echo "cmux: --commit needs a 40-character commit" >&2
        exit 2
      fi
      pinned_commit="$2"
      shift 2
      ;;
    --commit=*) pinned_commit="${1#--commit=}"; shift ;;
    cmxt1.*) join_ticket="$1"; join_ticket_in_argv=1; shift ;;
    *)
      echo "cmux: unknown argument $1 (pass --server, --user, --system, --channel stable|nightly, --nightly, --commit <sha>, --with-acpmux, --dry-run or a pairing ticket, cmxt1.…)" >&2
      exit 2
      ;;
  esac
done
if [ -n "$want_stable" ] && { [ -n "$want_nightly" ] || [ -n "$pinned_commit" ]; }; then
  echo "cmux: --channel stable does not go with --nightly or --commit" >&2
  exit 2
fi
if [ -n "$want_acpmux" ] && [ -n "$want_system" ]; then
  echo "cmux: --with-acpmux does not go with --system" >&2
  exit 2
fi
if [ -n "$join_ticket_in_argv" ]; then
  echo "cmux: a ticket on the command line is readable by other users of this machine (ps); next time paste the line \`cmux host ticket new\` prints, which passes it on stdin" >&2
fi

case "$pinned_commit" in
  "") ;;
  *[!0-9a-f]*)
    echo "cmux: --commit takes a 40-character lowercase hex commit" >&2
    exit 2
    ;;
esac
if [ -n "$pinned_commit" ] && [ "${#pinned_commit}" -ne 40 ]; then
  echo "cmux: --commit takes a 40-character lowercase hex commit" >&2
  exit 2
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "cmux: curl is required" >&2
  echo "next: install curl, then run this again" >&2
  exit 1
fi

# BEGIN linux-release-verify: generated by cmux-tui/scripts/linux-release-verify-gen.py from cmux-tui/scripts/linux-release-verify.sh and web-update-keys.json; edit those, not this
# The signed Linux release file, read by the Linux installers (cmuxterm-hq
# docs/design/linux-signed-packages.md, sections 2 and 4).
#
# The one source of the function set web/public/tui/install-static.sh and
# cmux-tui/scripts/machine-join.sh carry inline: edit it here, then run
#   python3 cmux-tui/scripts/linux-release-verify-gen.py
# which writes it, and the public keys from
# Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json,
# between the "linux-release-verify" markers of both scripts.
# cmux-tui/scripts/linux-release-verify.test.sh fails when a copy differs.
#
# The caller sets clr_dir (a private directory, umask 077) and clr_state (the
# installed.json path), then:
#   clr_tools                        OpenSSL 3 and a sha256 tool, or refuse
#   clr_release pointer CHANNEL      channels/linux-CHANNEL.json, verified
#   clr_release commit SHA [pinned]  <SHA>/release.json, verified; pinned: an
#                                    explicit version, so a lower sequence is allowed
#                                    (either sets clr_fetched once the file downloaded)
#   clr_has TARGET NAME              whether the verified file names that binary
#   clr_download TARGET NAME OUT     that binary, capped at its signed size, checked
#   clr_record                       the installed version and sequence to clr_state
# Each returns 1 after setting clr_why (what failed) and clr_next (what to do);
# clr_report prints both, `next:` last. Nothing here trusts a byte it did not
# verify: the envelope's signature is checked by an embedded key before any
# payload field is read.
clr_files="https://files.cmux.com/cmux-tui"
# Whatever the release file says, no download is larger than this.
clr_cap=536870912
clr_why=""
clr_next=""

clr_refuse() { # WHY NEXT
  clr_why="$1"
  clr_next="$2"
  return 1
}

clr_report() {
  printf '%s: %s\n' "${clr_who:-cmux}" "$clr_why" >&2
  printf 'next: %s\n' "$clr_next" >&2
}

# FILE (JSON with no escapes) to one "path<TAB>value" line per scalar,
# path the keys joined by "." (array items by index). Fails on a key with a
# "." or a tab in it, an escape, or anything it cannot read.
clr_flatten() {
  if grep -q '[\\	]' "$1"; then
    return 1
  fi
  awk 'BEGIN { RS = "\001" }
function path(  p, j) { p = ""; for (j = 1; j <= d; j++) p = p (j > 1 ? "." : "") nm[j]; return p }
{
  s = $0; n = length(s); d = 0; ek = 0; i = 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == " " || c == "\n" || c == "\r" || c == ":") { i++; continue }
    if (c == "{") { d++; ty[d] = "o"; ek = 1; i++; continue }
    if (c == "[") { d++; ty[d] = "a"; nm[d] = 0; ek = 0; i++; continue }
    if (c == "}" || c == "]") { if (d < 1) exit 2; d--; ek = 0; i++; continue }
    if (c == ",") { if (d < 1) exit 2; if (ty[d] == "o") ek = 1; else nm[d]++; i++; continue }
    if (d < 1) exit 2
    if (c == "\"") {
      j = index(substr(s, i + 1), "\"")
      if (j == 0) exit 2
      v = substr(s, i + 1, j - 1); i += j + 1
      if (ek) { if (index(v, ".")) exit 2; nm[d] = v; ek = 0; continue }
      print path() "\t" v; continue
    }
    if (ek) exit 2
    if (!match(substr(s, i), /^[-+.0-9A-Za-z]+/)) exit 2
    print path() "\t" substr(s, i, RLENGTH); i += RLENGTH
  }
  if (d != 0) exit 2
}' "$1"
}

clr_get() { # FLAT PATH: the value at PATH, or nothing
  awk -F '	' -v k="$2" '$1 == k { print $2; exit }' "$1"
}

clr_sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    openssl dgst -sha256 "$1" | sed 's/.*= *//'
  fi
}

clr_size() { wc -c <"$1" | tr -d ' '; }

clr_tools() {
  clr_v="$(openssl version 2>/dev/null || true)"
  case "$clr_v" in
    "OpenSSL "[3-9].* | "OpenSSL "[1-9][0-9].*) ;;
    *)
      clr_refuse "the signed release file needs OpenSSL 3 to check its Ed25519 signature, and this host has ${clr_v:-no openssl}; nothing was installed" \
        "install OpenSSL 3 (the openssl package: Ubuntu 22.04, Debian 12, RHEL 9 and newer ship it), then run this again"
      return 1
      ;;
  esac
  command -v awk >/dev/null 2>&1 || {
    clr_refuse "awk is required to read the signed release file" "install awk, then run this again"
    return 1
  }
}

# URL OUT CAP: at most CAP bytes at URL into OUT. 0 on success; 3 when the
# response runs past CAP (cut off at CAP + 1 bytes); else curl's exit. A
# dropped connection is retried, 4 tries with waits of 2, 8 and 20 s; an
# HTTP status (curl's 22) is an answer.
clr_curl() {
  for clr_wait in 2 8 20 ''; do
    rm -f "$2.rc"
    { curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-filesize "$3" "$1" ||
      echo "$?" >"$2.rc"; } | head -c "$(($3 + 1))" >"$2"
    if [ "$(clr_size "$2")" -gt "$3" ]; then
      return 3
    fi
    clr_rc=0
    [ ! -f "$2.rc" ] || clr_rc="$(cat "$2.rc")"
    case "$clr_rc" in
      0) return 0 ;;
      63) return 3 ;;
      5 | 6 | 7 | 18 | 28 | 35 | 52 | 55 | 56) [ -n "$clr_wait" ] || return "$clr_rc" ;;
      *) return "$clr_rc" ;;
    esac
    printf '%s: the network dropped %s (curl exit %s); retrying in %s s\n' "${clr_who:-cmux}" "$1" "$clr_rc" "$clr_wait" >&2
    sleep "$clr_wait"
  done
}

# Canonical standard base64 decode: VALUE OUT. Fails if non-canonical or invalid.
clr_b64_decode() {
  case "$1" in
    '' | *[!A-Za-z0-9+/=]*) return 1 ;;
  esac
  [ "$((${#1} % 4))" -eq 0 ] || return 1
  printf '%s' "$1" | openssl base64 -d -A >"$2" 2>/dev/null || return 1
  [ "$(openssl base64 -A -in "$2" 2>/dev/null)" = "$1" ] || return 1
}

clr_has_ml_dsa() {
  case "$(openssl version 2>/dev/null || true)" in
    "OpenSSL 3."[5-9].* | "OpenSSL 3."[1-9][0-9].* | "OpenSSL "[4-9].* | "OpenSSL "[1-9][0-9].*) return 0 ;;
    *) return 1 ;;
  esac
}

# FILE: the payload of the envelope in FILE, to $clr_dir/payload, when a
# signature by an embedded key covers it (plus ML-DSA-87 when a partner is
# required or the one-way ratchet has armed).
clr_verify_envelope() {
  clr_flatten "$1" >"$clr_dir/envelope.flat" || {
    clr_refuse "$2 is not a signed release envelope" "$3"
    return 1
  }
  if [ -n "$(cut -f 1 "$clr_dir/envelope.flat" | sort | uniq -d)" ]; then
    clr_refuse "$2 has duplicate envelope fields" "$3"
    return 1
  fi
  [ "$(clr_get "$clr_dir/envelope.flat" schema)" = 1 ] || {
    clr_refuse "$2 has an unknown envelope schema" "$3"
    return 1
  }
  clr_b64="$(clr_get "$clr_dir/envelope.flat" payload)"
  clr_b64_decode "$clr_b64" "$clr_dir/payload" || {
    clr_refuse "$2 has a payload that is not canonical base64" "$3"
    return 1
  }
  awk -F '	' '$1 ~ /^signatures\.[0-9]+\.key_id$/ { sub(/\.key_id$/, "", $1); print $1 "\t" $2 }' \
    "$clr_dir/envelope.flat" >"$clr_dir/sigs"
  if [ "$(wc -l <"$clr_dir/sigs" | tr -d ' ')" -gt 32 ]; then
    clr_refuse "$2 carries too many signatures; nothing was installed" "$3"
    return 1
  fi
  if [ -n "$(cut -f 2 "$clr_dir/sigs" | sort | uniq -d)" ]; then
    clr_refuse "$2 carries duplicate signature key ids; nothing was installed" "$3"
    return 1
  fi
  clr_pq_keys >"$clr_dir/pq_keys"
  : >"$clr_dir/pq_good"
  clr_pq_unchecked=0
  # Upfront pass: every present ML-DSA-87 signature for a trusted partner must verify (fail closed, no fall-through).
  while IFS='	' read -r clr_at clr_key_id; do
    clr_pq_row="$(awk -v k="$clr_key_id" '$2 == k { print $1 "\t" $3 "\t" $4; exit }' "$clr_dir/pq_keys")"
    [ -n "$clr_pq_row" ] || continue
    clr_cid="${clr_pq_row%%	*}"
    clr_rest_row="${clr_pq_row#*	}"
    clr_pq_pub="${clr_rest_row#*	}"
    # An OpenSSL before 3.5 (Ubuntu 24.04, Debian 12) cannot check ML-DSA-87. Such a host reads the file
    # classically, as before the partner existed, while no partner is required and its ratchet is not
    # armed (both refuse below); it never arms its ratchet on a signature it could not check.
    clr_has_ml_dsa || {
      clr_pq_unchecked=1
      continue
    }
    [ "$(clr_get "$clr_dir/envelope.flat" "$clr_at.alg")" = "ml-dsa-87" ] || {
      clr_refuse "$2 has a malformed ML-DSA-87 signature entry ($clr_key_id); nothing was installed" "$3"
      return 1
    }
    clr_sig="$(clr_get "$clr_dir/envelope.flat" "$clr_at.sig")"
    clr_b64_decode "$clr_sig" "$clr_dir/pq_sig" || {
      clr_refuse "$2 has an invalid ML-DSA-87 signature ($clr_key_id); nothing was installed" "$3"
      return 1
    }
    [ "$(clr_size "$clr_dir/pq_sig")" -eq 4627 ] || {
      clr_refuse "$2 has an ML-DSA-87 signature of wrong length ($clr_key_id); nothing was installed" "$3"
      return 1
    }
    printf '%s\n%s\n%s\n' '-----BEGIN PUBLIC KEY-----' "$clr_pq_pub" '-----END PUBLIC KEY-----' >"$clr_dir/pq_key.pem"
    if ! openssl pkeyutl -verify -pubin -inkey "$clr_dir/pq_key.pem" -rawin -in "$clr_dir/payload" \
      -sigfile "$clr_dir/pq_sig" >/dev/null 2>&1; then
      clr_refuse "$2 failed ML-DSA-87 post-quantum signature verification ($clr_key_id); nothing was installed" \
        "do not install from this file; report it at https://github.com/manaflow-ai/cmux/issues"
      return 1
    fi
    printf '%s\n' "$clr_cid" >>"$clr_dir/pq_good"
  done <"$clr_dir/sigs"
  # Classical Ed25519 pass: alg must be absent and decoded signature must be 64 bytes.
  : >"$clr_dir/ed_good"
  while IFS='	' read -r clr_at clr_key_id; do
    [ -z "$(clr_get "$clr_dir/envelope.flat" "$clr_at.alg")" ] || continue
    clr_pub="$(clr_keys | awk -v k="$clr_key_id" '$1 == k { print $2; exit }')"
    [ -n "$clr_pub" ] || continue
    clr_sig="$(clr_get "$clr_dir/envelope.flat" "$clr_at.sig")"
    clr_b64_decode "$clr_sig" "$clr_dir/sig" || continue
    [ "$(clr_size "$clr_dir/sig")" -eq 64 ] || continue
    printf '%s\n%s\n%s\n' '-----BEGIN PUBLIC KEY-----' "$clr_pub" '-----END PUBLIC KEY-----' >"$clr_dir/key.pem"
    if openssl pkeyutl -verify -pubin -inkey "$clr_dir/key.pem" -rawin -in "$clr_dir/payload" \
      -sigfile "$clr_dir/sig" >/dev/null 2>&1; then
      printf '%s\n' "$clr_key_id" >>"$clr_dir/ed_good"
    fi
  done <"$clr_dir/sigs"
  [ -s "$clr_dir/ed_good" ] || {
    clr_refuse "$2 is not signed by a cmux release key this installer trusts; nothing was installed" \
      "do not install from this file; report it at https://github.com/manaflow-ai/cmux/issues (or get a newer installer if cmux rotated its keys)"
    return 1
  }
  # Enforce persistent one-way ML-DSA-87 ratchet and trust-domain-wide required partners.
  clr_ratchet=""
  if [ -n "${clr_state:-}" ]; then
    clr_ratchet="$(dirname "$clr_state")/pq-ratchet"
    if [ -L "$clr_ratchet" ] || [ -e "$clr_ratchet" ]; then
      if [ -L "$clr_ratchet" ] || [ ! -f "$clr_ratchet" ] || [ ! -r "$clr_ratchet" ]; then
        clr_refuse "$2 refused: ML-DSA-87 ratchet file $clr_ratchet is unreadable or a symlink; nothing was installed" \
          "inspect $clr_ratchet; do not delete it unless you intentionally reset post-quantum enforcement"
        return 1
      fi
      if [ ! -s "$clr_ratchet" ] || grep -Evq '^[0-9a-f]{16}$' "$clr_ratchet" 2>/dev/null; then
        clr_refuse "$2 refused: ML-DSA-87 ratchet file $clr_ratchet is corrupt; nothing was installed" \
          "inspect $clr_ratchet; do not delete it unless you intentionally reset post-quantum enforcement"
        return 1
      fi
    fi
  fi
  : >"$clr_dir/armed_now"
  while IFS= read -r clr_ed_id; do
    if grep -Fxq "$clr_ed_id" "$clr_dir/pq_good" 2>/dev/null; then
      printf '%s\n' "$clr_ed_id" >>"$clr_dir/armed_now"
    fi
  done <"$clr_dir/ed_good"
  if [ -s "$clr_dir/armed_now" ]; then
    if [ -n "$clr_ratchet" ]; then
      mkdir -p "$(dirname "$clr_ratchet")" &&
        (
          umask 077
          {
            [ ! -f "$clr_ratchet" ] || cat "$clr_ratchet"
            cat "$clr_dir/armed_now"
          } | sort -u >"$clr_ratchet.new.$$" &&
            mv -f "$clr_ratchet.new.$$" "$clr_ratchet"
        ) || {
          clr_refuse "cannot persist ML-DSA-87 ratchet to $clr_ratchet; nothing was installed" "$3"
          return 1
        }
    fi
  else
    clr_any_req="$(awk '$3 == 1 { print $1; exit }' "$clr_dir/pq_keys")"
    if [ -n "$clr_any_req" ] && [ "$clr_pq_unchecked" = 1 ]; then
      clr_refuse "$2 carries an ML-DSA-87 signature that requires OpenSSL 3.5+; nothing was installed" \
        "upgrade OpenSSL to 3.5 or newer, then run this again"
      return 1
    fi
    if [ -n "$clr_any_req" ]; then
      clr_refuse "$2 requires an ML-DSA-87 post-quantum signature; nothing was installed" \
        "do not install from this file; report it at https://github.com/manaflow-ai/cmux/issues"
      return 1
    fi
    if [ -n "$clr_ratchet" ] && [ -f "$clr_ratchet" ]; then
      clr_keys | awk '{ print $1 }' >"$clr_dir/trusted_ids"
      if grep -Fxf "$clr_dir/trusted_ids" "$clr_ratchet" >/dev/null 2>&1; then
        clr_refuse "$2 is missing the ML-DSA-87 post-quantum signature required by the one-way ratchet ($clr_ratchet); nothing was installed" \
          "do not install a classical-only release after a hybrid ML-DSA-87 release; report it at https://github.com/manaflow-ai/cmux/issues"
        return 1
      fi
    fi
  fi
}

# pointer CHANNEL | commit SHA [pinned]
clr_release() {
  clr_pinned=""
  clr_fetched=""
  if [ "$1" = pointer ]; then
    case "$2" in
      stable | nightly | feat-cmux-next) ;;
      *)
        clr_refuse "no signed release channel $2" "pick stable, nightly or feat-cmux-next"
        return 1
        ;;
    esac
    clr_url="$clr_files/channels/linux-$2.json"
    clr_what="the $2 channel's signed release file ($clr_url)"
    clr_again="run this again in a few minutes; if it keeps failing, report it at https://github.com/manaflow-ai/cmux/issues"
  else
    case "$2" in
      *[!0-9a-f]* | '') clr_refuse "$2 is not a 40-character lowercase hex commit" "pass the full commit"; return 1 ;;
    esac
    [ "${#2}" -eq 40 ] || { clr_refuse "$2 is not a 40-character lowercase hex commit" "pass the full commit"; return 1; }
    [ "${3:-}" != pinned ] || clr_pinned=1
    clr_url="$clr_files/$2/release.json"
    clr_what="the signed release file of $2 ($clr_url)"
    clr_again="pick a commit published with a signed release file, or install the default channel without one"
  fi
  clr_rc=0
  clr_curl "$clr_url" "$clr_dir/release.json" 65536 || clr_rc=$?
  case "$clr_rc" in
    0) ;;
    3) clr_refuse "$clr_what is larger than 64 KiB; nothing was installed" "$clr_again"; return 1 ;;
    22) clr_refuse "$clr_what is not published" "$clr_again"; return 1 ;;
    *) clr_refuse "cannot download $clr_what (curl exit $clr_rc)" "check this machine's outbound HTTPS to files.cmux.com, then run this again"; return 1 ;;
  esac
  clr_fetched=1
  clr_verify_envelope "$clr_dir/release.json" "$clr_what" "$clr_again" || return 1
  clr_p="$clr_dir/release.flat"
  clr_flatten "$clr_dir/payload" >"$clr_p" || {
    clr_refuse "$clr_what has a payload this installer cannot read" "get a newer installer, then run it again"
    return 1
  }
  if [ -n "$(cut -f 1 "$clr_p" | sort | uniq -d)" ]; then
    clr_refuse "$clr_what names a field twice" "$clr_again"
    return 1
  fi
  [ "$(clr_get "$clr_p" schema)" = 1 ] || { clr_refuse "$clr_what has an unknown payload schema" "get a newer installer, then run it again"; return 1; }
  [ "$(clr_get "$clr_p" purpose)" = cmux-linux-release ] || {
    clr_refuse "$clr_what is not a Linux release file (purpose $(clr_get "$clr_p" purpose))" "$clr_again"
    return 1
  }
  clr_channel="$(clr_get "$clr_p" channel)"
  clr_commit="$(clr_get "$clr_p" commit)"
  clr_version="$(clr_get "$clr_p" version)"
  clr_tree_key="$(clr_get "$clr_p" tree_key)"
  if [ "$1" = pointer ]; then
    [ "$clr_channel" = "$2" ] || { clr_refuse "$clr_what is for the channel $clr_channel" "$clr_again"; return 1; }
    clr_exp="$(clr_get "$clr_p" expires_at)"
    case "$clr_exp" in '' | *[!0-9]*) clr_refuse "$clr_what has no expiry" "$clr_again"; return 1 ;; esac
    if [ "$clr_exp" -le "$(date +%s)" ]; then
      clr_refuse "$clr_what expired at $clr_exp (a stale copy, or the channel stopped publishing); nothing was installed" \
        "check this machine's clock; if it is right, report it at https://github.com/manaflow-ai/cmux/issues"
      return 1
    fi
  else
    [ "$clr_commit" = "$2" ] || { clr_refuse "$clr_what is for the commit $clr_commit" "$clr_again"; return 1; }
    case "$clr_channel" in
      stable | nightly | feat-cmux-next) ;;
      *) clr_refuse "$clr_what names the unknown channel $clr_channel" "$clr_again"; return 1 ;;
    esac
  fi
  case "$clr_commit" in *[!0-9a-f]* | '') clr_refuse "$clr_what has a bad commit" "$clr_again"; return 1 ;; esac
  [ "${#clr_commit}" -eq 40 ] || { clr_refuse "$clr_what has a bad commit" "$clr_again"; return 1; }
  if [ -n "$clr_tree_key" ]; then
    case "$clr_tree_key" in *[!0-9a-f]*) clr_refuse "$clr_what has a bad tree_key" "$clr_again"; return 1 ;; esac
    [ "${#clr_tree_key}" -eq 40 ] || { clr_refuse "$clr_what has a bad tree_key" "$clr_again"; return 1; }
  fi
  # The order of publication: `sequence`, or for a file from before it (phase 1)
  # the 14-digit stamp in `version`, which every later sequence is at least.
  clr_sequence="$(clr_get "$clr_p" sequence)"
  if [ -z "$clr_sequence" ]; then
    clr_sequence="$(printf '%s\n' "$clr_version" |
      sed -n 's/^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*+\([0-9]\{14\}\)\.[0-9a-f]\{12\}$/\1/p')"
  fi
  case "$clr_sequence" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) clr_refuse "$clr_what has no sequence" "$clr_again"; return 1 ;;
  esac
  # Every URL under the file's own prefix, one plain file name below it.
  while IFS='	' read -r clr_at clr_u; do
    clr_rest=""
    case "$clr_u" in
      "$clr_files/$clr_commit/"*) clr_rest="${clr_u#"$clr_files/$clr_commit/"}" ;;
      "$clr_files/tree/"*)
        [ -z "$clr_tree_key" ] || case "$clr_u" in "$clr_files/tree/$clr_tree_key/"*) clr_rest="${clr_u#"$clr_files/tree/$clr_tree_key/"}" ;; esac
        ;;
    esac
    case "$clr_rest" in
      '' | [!A-Za-z0-9]* | *[!A-Za-z0-9._+-]*)
        clr_refuse "$clr_what: $clr_at points off its own prefix ($clr_u); nothing was installed" \
          "do not install from this file; report it at https://github.com/manaflow-ai/cmux/issues"
        return 1
        ;;
    esac
  done <<EOF
$(awk -F '	' '$1 ~ /(^|\.)url$/ { print $1 "\t" $2 }' "$clr_p")
EOF
  # A build older than the one installed, unless asked for by version.
  if [ -z "$clr_pinned" ] && [ -f "$clr_state" ]; then
    clr_have=""
    if clr_flatten "$clr_state" >"$clr_dir/state.flat" 2>/dev/null; then
      clr_have="$(clr_get "$clr_dir/state.flat" sequence)"
    fi
    case "$clr_have" in
      [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
        if [ "$clr_sequence" -lt "$clr_have" ]; then
          clr_refuse "$clr_what is older (sequence $clr_sequence) than the build installed here ($clr_have, $clr_state); nothing was installed" \
            "keep the installed build; to go back on purpose, pass --commit with the commit you want"
          return 1
        fi
        ;;
    esac
  fi
}

clr_has() { # TARGET NAME
  [ -n "$(clr_get "$clr_dir/release.flat" "targets.$1.$2.url")" ]
}

clr_download() { # TARGET NAME OUT
  clr_p="$clr_dir/release.flat"
  clr_u="$(clr_get "$clr_p" "targets.$1.$2.url")"
  clr_want="$(clr_get "$clr_p" "targets.$1.$2.sha256")"
  clr_size="$(clr_get "$clr_p" "targets.$1.$2.size")"
  [ -n "$clr_u" ] || { clr_refuse "the signed release file of $clr_commit has no $2 for $1" "pick another build, or report it at https://github.com/manaflow-ai/cmux/issues"; return 1; }
  # A binary is the file NAME-TARGET; a package (deb, rpm) one cmux-*.deb or cmux-*.rpm.
  case "$2:$clr_u" in
    deb:*/cmux-*.deb | rpm:*/cmux-*.rpm | *:*/"$2-$1") ;;
    deb:* | rpm:*) clr_refuse "the signed release file names $clr_u for the $2 of $1, not a cmux .$2" "report it at https://github.com/manaflow-ai/cmux/issues"; return 1 ;;
    *) clr_refuse "the signed release file names $clr_u for $2 $1, not a file called $2-$1" "report it at https://github.com/manaflow-ai/cmux/issues"; return 1 ;;
  esac
  case "$clr_want" in *[!0-9a-f]* | '') clr_want="" ;; esac
  [ "${#clr_want}" -eq 64 ] || { clr_refuse "the signed release file has no sha256 for $2 $1" "report it at https://github.com/manaflow-ai/cmux/issues"; return 1; }
  case "$clr_size" in *[!0-9]* | '' | 0) clr_size="" ;; esac
  if [ -z "$clr_size" ] || [ "${#clr_size}" -gt 10 ] || [ "$clr_size" -gt "$clr_cap" ]; then
    clr_refuse "the signed release file gives $2 $1 a size of ${clr_size:-nothing}, over the 512 MiB cap" "report it at https://github.com/manaflow-ai/cmux/issues"
    return 1
  fi
  clr_rc=0
  clr_curl "$clr_u" "$3" "$clr_size" || clr_rc=$?
  case "$clr_rc" in
    0) ;;
    3)
      rm -f "$3"
      clr_refuse "$clr_u is larger than its signed size of $clr_size bytes; it was cut off and nothing was installed" \
        "run this again later; if it repeats, report it at https://github.com/manaflow-ai/cmux/issues"
      return 1
      ;;
    *) clr_refuse "cannot download $clr_u (curl exit $clr_rc)" "check this machine's outbound HTTPS to files.cmux.com, then run this again"; return 1 ;;
  esac
  clr_got="$(clr_size "$3")"
  [ "$clr_got" = "$clr_size" ] || {
    rm -f "$3"
    clr_refuse "$clr_u is $clr_got bytes, not its signed $clr_size; nothing was installed" "run this again; if it repeats, report it at https://github.com/manaflow-ai/cmux/issues"
    return 1
  }
  clr_got="$(clr_sha "$3")"
  [ "$clr_got" = "$clr_want" ] || {
    rm -f "$3"
    clr_refuse "$clr_u has sha256 $clr_got, not the signed $clr_want; nothing was installed" \
      "do not install it; run this again later, and report it at https://github.com/manaflow-ai/cmux/issues if it repeats"
    return 1
  }
}

clr_record() {
  mkdir -p "$(dirname "$clr_state")" &&
    printf '{"commit":"%s","sequence":%s,"version":"%s"}\n' "$clr_commit" "$clr_sequence" "$clr_version" \
      >"$clr_state.new" &&
    mv -f "$clr_state.new" "$clr_state"
}
clr_keys() { # The trusted release keys: id, then the PEM body of the Ed25519 public key.
  printf '%s\n' 'e5d7bbcacc70703d MCowBQYDK2VwAyEAuroy2ajE6JWnMjkx3FNdn88SJN4DCMfLpqZjkwx45WY='
}
clr_pq_keys() { # The trusted ML-DSA-87 partners: classical_id, pq_id, required (1|0), PEM body.
  printf '%s\n' 'e5d7bbcacc70703d 09a7c4b112228a78 0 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'
}
# END linux-release-verify
clr_who=cmux

install_root="${CMUX_INSTALL:-$HOME/.cmux}"
bin_dir="$install_root/bin"
os="$(uname -s)"
arch="$(uname -m)"

# Linux installs only what the signed release file names (cmuxterm-hq
# docs/design/linux-signed-packages.md): its Ed25519 signature is checked
# against the keys above before any field is read, then the binary's size and
# sha256. macOS is outside that file (no darwin target in it, and macOS ships
# LibreSSL, not OpenSSL 3): it still reads the unsigned manifest.
case "$os-$arch" in
  Darwin-arm64) artifact="cmux-tui-aarch64-apple-darwin" ;;
  Darwin-x86_64) artifact="cmux-tui-x86_64-apple-darwin" ;;
  Linux-x86_64 | Linux-amd64) target="x86_64-unknown-linux-gnu" ;;
  Linux-aarch64 | Linux-arm64) target="aarch64-unknown-linux-gnu" ;;
  *)
    echo "cmux: unsupported platform $os-$arch" >&2
    echo "next: run cmux on macOS or Linux, arm64 or x86_64" >&2
    exit 1
    ;;
esac

# --system: the package this machine's package manager installs.
if [ -n "$want_system" ]; then
  if [ "$os" != Linux ]; then
    echo "cmux: --system installs a Linux .deb or .rpm; there is none for $os" >&2
    echo "next: run this again without --system" >&2
    exit 2
  fi
  if command -v apt-get >/dev/null 2>&1 && command -v dpkg >/dev/null 2>&1; then
    package=deb
    package_install="apt-get install -y"
  elif command -v dnf >/dev/null 2>&1; then
    package=rpm
    package_install="dnf --disablerepo=cmux install -y"
  else
    echo "cmux: --system needs apt-get or dnf, and this machine has neither" >&2
    echo "next: run this again without --system, which installs cmux to ~/.cmux/bin" >&2
    exit 1
  fi
  if [ "$(id -u)" = 0 ]; then
    as_root=""
  elif command -v sudo >/dev/null 2>&1; then
    as_root="sudo"
  else
    echo "cmux: --system installs a package as root, and this is not root and has no sudo" >&2
    echo "next: run this again as root, or without --system" >&2
    exit 1
  fi
fi

files_base="https://files.cmux.com/cmux-tui"
archive_keyring_url="https://files.cmux.com/linux/cmux-archive-keyring.gpg"
apt_source_path="/etc/apt/sources.list.d/cmux.list"
apt_keyring_path="/usr/share/keyrings/cmux-archive-keyring.gpg"
rpm_repo_path="/etc/yum.repos.d/cmux.repo"
rpm_key_path="/etc/pki/rpm-gpg/RPM-GPG-KEY-cmux"
rpm_cache_path="/var/lib/cmux/rpm"
nightly_commit() {
  # The cmux server verbs ship in cmux NIGHTLY builds: the build the current
  # NIGHTLY app runs (the first cmux:sourceCommit of its update feed).
  feed_url="${CMUX_NIGHTLY_FEED_URL:-https://files-next.cmux.com/nightly-next/appcast-arm64.xml}"
  nightly="$(
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-filesize 4194304 "$feed_url" |
      sed -n 's/.*<cmux:sourceCommit[^>]*>\([0-9a-f]\{40\}\)<.*/\1/p' | head -n 1
  )" || nightly=""
  if [ "${#nightly}" -ne 40 ]; then
    echo "cmux: could not read the current cmux NIGHTLY build from $feed_url" >&2
    echo "next: pass --commit <sha>, or run this again later" >&2
    exit 1
  fi
  printf '%s\n' "$nightly"
}

if [ "$os" = Linux ]; then
  if [ -n "${CMUX_DOWNLOAD_BASE_URL:-}" ]; then
    echo "cmux: CMUX_DOWNLOAD_BASE_URL is not read on Linux: a Linux install takes its binary only from a signed release file on files.cmux.com" >&2
    echo "next: unset CMUX_DOWNLOAD_BASE_URL; pass --commit <sha> for a particular build" >&2
    exit 2
  fi
  if [ -n "$pinned_commit" ]; then
    set -- commit "$pinned_commit" pinned
  elif [ -n "$want_stable" ]; then
    set -- pointer stable
  elif [ -n "$want_server" ] || [ -n "$want_nightly" ]; then
    # The signed nightly channel follows the NIGHTLY app's build; until it is
    # published, the install falls back to that build's own release file.
    set -- pointer nightly
  else
    set -- pointer feat-cmux-next
  fi
else
  if [ -n "${CMUX_DOWNLOAD_BASE_URL:-}" ]; then
    base_url="$CMUX_DOWNLOAD_BASE_URL"
  elif [ -n "$pinned_commit" ]; then
    base_url="$files_base/$pinned_commit"
  elif [ -z "$want_stable" ] && { [ -n "$want_server" ] || [ -n "$want_nightly" ]; }; then
    base_url="$files_base/$(nightly_commit)"
  else
    base_url="$files_base/latest"
  fi
  base_url="${base_url%/}"
  set --
fi

if [ -n "$dry_run" ]; then
  if [ "$os" = Linux ]; then
    if [ "$1" = pointer ]; then
      release_url="$files_base/channels/linux-$2.json"
    else
      release_url="$files_base/$2/release.json"
    fi
    if [ -n "$want_system" ]; then
      echo "Would download $release_url, check its signature, validate $archive_keyring_url, configure the $package source, and install its .$package for $target with: ${as_root:+$as_root }$package_install ./<the .$package>"
      bin_dir=/usr/bin
    else
      echo "Would download $release_url, check its signature, and install its cmux-tui for $target to $bin_dir/cmux"
    fi
    if [ "$1" = pointer ] && [ "$2" = nightly ]; then
      echo "Until that channel is published: the release.json of the cmux NIGHTLY app's build instead"
    fi
  else
    echo "Would download $base_url/manifest.json and $artifact, check its SHA-256, and install it to $bin_dir/cmux"
  fi
  if [ -n "$want_acpmux" ]; then
    echo "Would also install the same build's acpmux to $bin_dir/acpmux"
  fi
  if [ -n "$want_server" ]; then
    echo "Would run: $bin_dir/cmux server install${server_user:+ --user}"
  fi
  exit 0
fi

old_umask="$(umask)"
umask 077
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-install.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM
clr_dir="$tmp_dir"
clr_state="$install_root/installed.json"

# The signed release file; while the nightly channel is not published yet, the
# NIGHTLY app's build by its own signed release file (the same checks; a refusal
# there is reported).
clr_pick() {
  clr_release "$@" && return 0
  if [ "$1" = pointer ] && [ "$2" = nightly ] && [ "$clr_rc" = 22 ] && [ -z "$clr_fetched" ]; then
    nightly="$(nightly_commit)" && clr_release commit "$nightly" && return 0
  fi
  return 1
}

stage_package_resources() {
  package_keyring="$tmp_dir/cmux-archive-keyring.gpg"
  if ! command -v gpg >/dev/null 2>&1; then
    echo "cmux: --system needs gpg to validate the package archive keyring" >&2
    echo "next: install gnupg, then run this again; nothing was installed" >&2
    return 1
  fi
  if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-filesize 1048576 \
      "$archive_keyring_url" -o "$package_keyring"; then
    echo "cmux: could not download the package archive keyring; nothing was installed" >&2
    echo "next: check this machine's outbound HTTPS to files.cmux.com, then run this again" >&2
    return 1
  fi
  package_gnupg="$tmp_dir/gnupg"
  mkdir -m 700 "$package_gnupg"
  if ! GNUPGHOME="$package_gnupg" gpg --batch --no-options --with-colons --import-options show-only --import \
      "$package_keyring" >"$tmp_dir/keyring.info" 2>"$tmp_dir/keyring.error" ||
      ! grep -q '^pub:' "$tmp_dir/keyring.info"; then
    echo "cmux: the downloaded package archive keyring is not a readable OpenPGP keyring; nothing was installed" >&2
    echo "next: report the keyring at $archive_keyring_url, then run this again" >&2
    return 1
  fi
  if [ "$package" = deb ]; then
    printf 'deb [signed-by=%s] https://files.cmux.com/linux/apt %s main\n' "$apt_keyring_path" "$clr_channel" \
      >"$tmp_dir/cmux.list"
    if ! $as_root install -d -m 755 "$(dirname "$apt_source_path")" "$(dirname "$apt_keyring_path")" ||
       ! $as_root install -m 644 "$package_keyring" "$apt_keyring_path" ||
       ! $as_root install -m 644 "$tmp_dir/cmux.list" "$apt_source_path"; then
      echo "cmux: could not stage the apt source or archive keyring; nothing was installed" >&2
      echo "next: fix the root permissions above, then run this again with --system" >&2
      return 1
    fi
  else
    printf '%s\n' \
      '[cmux]' \
      "name=cmux ($clr_channel)" \
      'enabled=1' \
      'baseurl=file:///var/lib/cmux/rpm/' \
      'gpgcheck=1' \
      'repo_gpgcheck=1' \
      "gpgkey=file://$rpm_key_path" \
      'metadata_expire=0' >"$tmp_dir/cmux.repo"
    printf 'channel=%s\n' "$clr_channel" >"$tmp_dir/cmux-cache"
    if ! $as_root install -d -m 755 "$(dirname "$rpm_repo_path")" "$(dirname "$rpm_key_path")" "$rpm_cache_path" ||
       ! $as_root install -m 644 "$package_keyring" "$rpm_key_path" ||
       ! $as_root install -m 644 "$tmp_dir/cmux.repo" "$rpm_repo_path" ||
       ! $as_root install -m 644 "$tmp_dir/cmux-cache" "$rpm_cache_path/.cmux-cache" ||
       ! $as_root rpm --import "$package_keyring"; then
      echo "cmux: could not stage the yum source, cache, or archive keyring; nothing was installed" >&2
      echo "next: fix the root permissions above, then run this again with --system" >&2
      return 1
    fi
  fi
}

if [ -n "$want_system" ]; then
  if ! clr_tools || ! clr_pick "$@"; then
    clr_report
    exit 1
  fi
  if ! clr_has "$target" "$package"; then
    echo "cmux: the signed release file of $clr_commit names no .$package for $target (a build from before cmux published packages); nothing was installed" >&2
    echo "next: run this again without --system, or pass --commit <sha> of a newer build" >&2
    exit 1
  fi
  package_file="$tmp_dir/cmux-$clr_sequence.$package"
  if ! clr_download "$target" "$package" "$package_file"; then
    clr_report
    exit 1
  fi
  if ! stage_package_resources; then
    exit 1
  fi
  # The package manager reads the file as root (apt as its _apt user, which
  # cannot enter this private directory: it says so and reads it as root).
  chmod 755 "$tmp_dir"
  chmod 644 "$package_file"
  umask "$old_umask"
  # shellcheck disable=SC2086 # as_root and package_install are words
  if ! $as_root $package_install "$package_file"; then
    echo "cmux: $package_install did not install cmux $clr_version (its signed .$package was verified; the error above is the package manager's)" >&2
    echo "next: fix the error above, then run this again with --system" >&2
    exit 1
  fi
  bin_dir=/usr/bin
  echo "Installed cmux $clr_version to $bin_dir/cmux ($package_install)"
elif [ "$os" = Linux ]; then
  if ! clr_tools || ! clr_pick "$@" || ! clr_download "$target" cmux-tui "$tmp_dir/cmux" ||
    { [ -n "$want_acpmux" ] && ! clr_download "$target" cmux-tui-acpmux "$tmp_dir/acpmux"; }; then
    clr_report
    exit 1
  fi
else
  # macOS: outside the Linux release file (no darwin target yet).
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL "$base_url/manifest.json" \
    -o "$tmp_dir/manifest.json" # unsigned: macOS only
  checksum="$(
    sed -n "s/.*\"$artifact\"[[:space:]]*:[[:space:]]*\"\\([0-9a-f][0-9a-f]*\\)\".*/\\1/p" \
      "$tmp_dir/manifest.json"
  )"
  if [ "${#checksum}" -ne 64 ]; then
    echo "cmux: $artifact is unavailable for this release" >&2
    echo "next: pick another build with --commit <sha>" >&2
    exit 1
  fi
  commit="$(
    sed -n 's/.*"commit"[[:space:]]*:[[:space:]]*"\([0-9a-f]\{40\}\)".*/\1/p' \
      "$tmp_dir/manifest.json"
  )"
  if [ "${#commit}" -ne 40 ]; then
    echo "cmux: manifest has no commit" >&2
    echo "next: pick another build with --commit <sha>" >&2
    exit 1
  fi
  artifact_base_url="$base_url"
  case "$artifact_base_url" in
    */latest) artifact_base_url="${artifact_base_url%/latest}/$commit" ;;
  esac
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL "$artifact_base_url/$artifact" \
    -o "$tmp_dir/cmux" # unsigned: macOS only
  if [ "$(clr_sha "$tmp_dir/cmux")" != "$checksum" ]; then
    echo "cmux: checksum verification failed" >&2
    echo "next: run this again; if it repeats, report it at https://github.com/manaflow-ai/cmux/issues" >&2
    exit 1
  fi
  if [ -n "$want_acpmux" ]; then
    acpmux_artifact="cmux-tui-acpmux-${artifact#cmux-tui-}"
    checksum="$(
      sed -n "s/.*\"$acpmux_artifact\"[[:space:]]*:[[:space:]]*\"\\([0-9a-f][0-9a-f]*\\)\".*/\\1/p" \
        "$tmp_dir/manifest.json"
    )"
    if [ "${#checksum}" -ne 64 ]; then
      echo "cmux: $acpmux_artifact is unavailable for this release; nothing was installed" >&2
      echo "next: pick another build with --commit <sha>" >&2
      exit 1
    fi
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL "$artifact_base_url/$acpmux_artifact" \
      -o "$tmp_dir/acpmux" # unsigned: macOS only
    if [ "$(clr_sha "$tmp_dir/acpmux")" != "$checksum" ]; then
      echo "cmux: checksum verification failed for $acpmux_artifact; nothing was installed" >&2
      echo "next: run this again; if it repeats, report it at https://github.com/manaflow-ai/cmux/issues" >&2
      exit 1
    fi
  fi
fi
umask "$old_umask"

# --system installed above, through the package manager.
if [ -z "$want_system" ]; then
  mkdir -p "$bin_dir"
  # Staged and renamed into place: a running cmux cannot be written over
  # ("Text file busy"), and a rename never leaves a half-written binary.
  install -m 755 "$tmp_dir/cmux" "$bin_dir/.cmux.new"
  mv -f "$bin_dir/.cmux.new" "$bin_dir/cmux"
  if [ -n "$want_acpmux" ]; then
    install -m 755 "$tmp_dir/acpmux" "$bin_dir/.acpmux.new"
    mv -f "$bin_dir/.acpmux.new" "$bin_dir/acpmux"
  fi
  # The version and sequence installed, so a later run refuses an older build.
  if [ "$os" = Linux ] && ! clr_record; then
    echo "cmux: installed, but could not write $clr_state (a later install cannot refuse an older build)" >&2
    echo "next: make $install_root writable, then run this again" >&2
  fi

  case ":$PATH:" in
    *":$bin_dir:"*) ;;
    *)
      shell_name="$(basename "${SHELL:-sh}")"
      case "$shell_name" in
        zsh) profile="$HOME/.zshrc"; line="export PATH=\"$bin_dir:\$PATH\"" ;;
        bash) profile="$HOME/.bashrc"; line="export PATH=\"$bin_dir:\$PATH\"" ;;
        fish)
          profile="$HOME/.config/fish/config.fish"
          line="fish_add_path \"$bin_dir\""
          mkdir -p "$(dirname "$profile")"
          ;;
        *) profile=""; line="" ;;
      esac
      if [ -n "$profile" ] && ! grep -F "$bin_dir" "$profile" >/dev/null 2>&1; then
        printf '\n# cmux\n%s\n' "$line" >>"$profile"
        echo "Added cmux to PATH in $profile"
      else
        echo "Add $bin_dir to PATH to run cmux from a new shell."
      fi
      ;;
  esac

  echo "Installed cmux to $bin_dir/cmux"
fi

# Remote hosting (plans/cmux-next/remote-hosts.md): with CMUX_HOST=1 this
# machine serves its cmux sessions to its owner's other machines over the
# tailnet. A tagged machine names its owner with CMUX_HOST_OWNER=<login>.
if [ "${CMUX_HOST:-}" = "1" ]; then
  if [ -n "${CMUX_HOST_OWNER:-}" ]; then
    set -- --owner "$CMUX_HOST_OWNER"
  else
    set --
  fi
  if ! "$bin_dir/cmux" host enable "$@"; then
    echo "cmux: installed, but remote hosting is not on; fix the error above, then run: $bin_dir/cmux host enable $*" >&2
    exit 1
  fi
fi

# cmux server: keep this machine's cmux session running as a service.
if [ -n "$want_server" ]; then
  if [ -n "$server_user" ]; then
    set -- --user
  else
    set --
  fi
  if ! "$bin_dir/cmux" server install "$@"; then
    echo "cmux: installed, but the cmux server service is not set up; fix the error above, then run: $bin_dir/cmux server install $*" >&2
    exit 1
  fi
fi

# Join the minting machine. `--serve` also turns remote hosting on when this
# machine is signed in to Tailscale, unless CMUX_HOST already did (or is 0).
if [ -n "$join_ticket" ]; then
  if [ -z "${CMUX_HOST:-}" ]; then
    set -- --serve
  else
    set --
  fi
  if [ -n "$join_advertise" ]; then
    set -- "$@" --advertise "$join_advertise"
  fi
  # `printf` is a builtin: the ticket goes to the join on stdin, never argv.
  if ! printf '%s\n' "$join_ticket" | "$bin_dir/cmux" host join "$@"; then
    printf '%s\n' "cmux: installed, but this machine did not join; fix the error above, then run: printf '%s\\n' <ticket> | $bin_dir/cmux host join (a new ticket if this one expired)" >&2
    exit 1
  fi
fi

curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsS --max-time 2 \
  -H 'content-type: application/json' \
  -d "{\"product\":\"tui\",\"platform\":\"$os-$arch\",\"method\":\"curl\"}" \
  https://cmux.com/api/install-events >/dev/null 2>&1 || true
}
