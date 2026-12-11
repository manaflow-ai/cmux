#!/usr/bin/env bash
# Where `security create-keychain` works on this Mac, and in which launchd domain.
#
# The real keychain import test (tests/test_signing_keychain_real_import.sh) fails on some CI Macs with
# "SecKeychainCreate NAME.keychain: UNIX[Permission denied]", even with a HOME of its own. This prints the
# context (launchd domain, id, HOME, the keychain directory, the user search list) and tries a throwaway
# keychain three ways: by name under a temporary HOME (what the test does), by an absolute /tmp path, and
# by name under the real HOME. With passwordless sudo it also repeats the /tmp case in the user's launchd
# domain (launchctl asuser) and, given --bsexec-label LABEL, inside that system launchd job's bootstrap
# namespace (launchctl bsexec), the context a runner started by that job gives its jobs. There it also
# checks that the user resolves by name, then drops to the user's uid without a name lookup (perl) and
# repeats the create and runs the real import test itself; the same test also runs plainly first.
# Every keychain it makes is deleted and the user search list is put back. No secret is read or made.
#
# Run: cmux-ci run --class light --measurement --label measure --script scripts/measure/keychain-create-probe.sh \
#        --ref <sha> --target-worker HOST --pin-strict [--arg --bsexec-label --arg LABEL]
set -u

label=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --bsexec-label) label="${2:-}"; shift 2 ;;
    *) echo "usage: $0 [--bsexec-label LABEL]" >&2; exit 2 ;;
  esac
done

if [ "$(uname -s)" != Darwin ]; then
  echo "SKIP: macOS only"
  exit 0
fi

echo "launchctl managername: $(/bin/launchctl managername 2>&1)"
echo "id: $(id)"
echo "HOME=$HOME macOS $(sw_vers -productVersion)"
ls -ld "$HOME" "$HOME/Library" "$HOME/Library/Keychains" 2>&1
echo "security list-keychains -d user:"
security list-keychains -d user 2>&1
echo "security default-keychain -d user: $(security default-keychain -d user 2>&1)"

saved=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%\"}"; line="${line#\"}"
  if [ -n "$line" ]; then saved+=("$line"); fi
done < <(security list-keychains -d user 2>/dev/null)

tmp="$(mktemp -d /tmp/keychain-create-probe.XXXXXX)"
mkdir -p "$tmp/home/Library/Keychains"
made=()
cleanup() {
  local k
  for k in ${made[@]+"${made[@]}"}; do
    security delete-keychain "$k" >/dev/null 2>&1 || true
  done
  if [ "${saved[0]+x}" = x ]; then
    security list-keychains -d user -s ${saved[@]+"${saved[@]}"} >/dev/null 2>&1 || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

try() {
  local what="$1" file="$2" out rc
  shift 2
  out="$("$@" 2>&1)"; rc=$?
  echo "--- $what: rc=$rc ${out}"
  if [ -e "$file" ] || [ -e "$file-db" ]; then
    echo "    made: $(ls -d "$file" "$file-db" 2>/dev/null | tr '\n' ' ')"
    made+=("$file")
    [ -e "$file-db" ] && made+=("$file-db")
  fi
  return 0
}

n=$$
try "by name, HOME=$tmp/home (the test's way)" "$tmp/home/Library/Keychains/probe-home-$n.keychain" \
  env HOME="$tmp/home" security create-keychain -p probe "probe-home-$n.keychain"
try "absolute /tmp path" "$tmp/probe-abs-$n.keychain" \
  security create-keychain -p probe "$tmp/probe-abs-$n.keychain"
try "by name, real HOME" "$HOME/Library/Keychains/probe-real-$n.keychain" \
  security create-keychain -p probe "probe-real-$n.keychain"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
real_test="$repo/tests/test_signing_keychain_real_import.sh"
if [ -f "$real_test" ]; then
  out="$(cd "$repo" && bash "$real_test" 2>&1)"; rc=$?
  echo "--- real import test, plain: rc=$rc"; printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /'
fi

if sudo -n /usr/bin/true 2>/dev/null; then
  uid="$(id -u)" user="$(id -un)"
  try "launchctl asuser $uid, absolute /tmp path" "$tmp/probe-asuser-$n.keychain" \
    sudo -n /bin/launchctl asuser "$uid" sudo -n -u "$user" security create-keychain -p probe "$tmp/probe-asuser-$n.keychain"
  if [ -n "$label" ]; then
    pid="$(sudo -n /bin/launchctl print "system/$label" 2>/dev/null | sed -n 's/^[[:space:]]*pid = \([0-9][0-9]*\)$/\1/p' | head -n 1)"
    echo "system/$label pid: ${pid:-none}"
    if [ -n "$pid" ]; then
      echo "    started: $(ps -o lstart= -p "$pid" 2>&1)"
      as_root_in() { sudo -n /bin/launchctl bsexec "$pid" "$@"; }
      echo "--- bsexec $pid, root: id $user: $(as_root_in /usr/bin/id "$user" 2>&1)"
      echo "--- bsexec $pid, root: dscl UniqueID: $(as_root_in /usr/bin/dscl . -read "/Users/$user" UniqueID 2>&1)"
      echo "--- bsexec $pid, root: managername: $(as_root_in /bin/launchctl managername 2>&1)"
      gid="$(id -g)"
      # Drop to uid/gid by number: no name lookup, so it works where sudo -u cannot resolve the user.
      as_user_in() {
        as_root_in /usr/bin/perl -e 'my ($u, $g) = splice @ARGV, 0, 2; $( = $g; $) = "$g $g"; $< = $> = $u; exec @ARGV or die "exec: $!\n"' "$uid" "$gid" "$@"
      }
      echo "--- bsexec $pid, uid $uid: id: $(as_user_in /usr/bin/id 2>&1)"
      mkdir -p "$tmp/bx/home/Library/Keychains"
      try "bsexec $pid, uid $uid, absolute /tmp path" "$tmp/probe-bx-abs-$n.keychain" \
        as_user_in /usr/bin/security create-keychain -p probe "$tmp/probe-bx-abs-$n.keychain"
      try "bsexec $pid, uid $uid, by name, HOME=$tmp/bx/home" "$tmp/bx/home/Library/Keychains/probe-bx-home-$n.keychain" \
        as_user_in /usr/bin/env HOME="$tmp/bx/home" /usr/bin/security create-keychain -p probe "probe-bx-home-$n.keychain"
      if [ -f "$real_test" ]; then
        out="$(cd "$repo" && as_user_in /usr/bin/env HOME="$HOME" PATH="$PATH" /bin/bash "$real_test" 2>&1)"; rc=$?
        echo "--- real import test, bsexec $pid, uid $uid: rc=$rc"; printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /'
      fi
      try "launchctl bsexec $pid (system/$label), absolute /tmp path" "$tmp/probe-bsexec-$n.keychain" \
        sudo -n /bin/launchctl bsexec "$pid" sudo -n -u "$user" security create-keychain -p probe "$tmp/probe-bsexec-$n.keychain"
      try "launchctl bsexec $pid (system/$label), by name, HOME=$tmp/home" "$tmp/home/Library/Keychains/probe-bsexec-home-$n.keychain" \
        sudo -n /bin/launchctl bsexec "$pid" sudo -n -u "$user" env HOME="$tmp/home" security create-keychain -p probe "probe-bsexec-home-$n.keychain"
    fi
  fi
else
  echo "no passwordless sudo: the asuser and bsexec cases are not run"
fi
echo "search list after (restored on exit):"
security list-keychains -d user 2>&1
