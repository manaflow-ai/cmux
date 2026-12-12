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
# Given --daemon-matrix (needs passwordless sudo) it starts two one-shot system launchd daemons that run as this user,
# the shape of a runner started by a system launchd job: one without SessionCreate and one with it. Each prints its
# id, a lookup of the user by name and its keychain creates, and runs the real import test.
# Given --bsexec-label LABEL it also prints whether /Library/LaunchDaemons/LABEL.plist sets SessionCreate, and with
# --daemon-matrix it adds a third daemon with the SessionCreate value that plist has (the runner's real shape).
# Given --real-test it sets CMUX_SIGNING_KEYCHAIN_REAL_TEST=1, so the real import test runs instead of skipping.
# Given --codesign-diff it only runs the real test's create on a throwaway identity and prints what codesign depends on
# (search list, find-identity with and without -v, key ACL and partition ids, intermediates, trust settings, lock
# state, clock) before and after three codesign calls, then deletes the keychain.
# Every keychain it makes is deleted and the user search list is put back. No secret is read or made.
# Everything it prints is also written to keychain-create-probe-report.txt in the checkout.
#
# Run: cmux-ci run --class light --measurement --label measure --script scripts/measure/keychain-create-probe.sh \
#        --ref <sha> --target-worker HOST --artifact keychain-create-probe-report.txt \
#        [--arg=--bsexec-label --arg=LABEL] [--arg=--daemon-matrix] [--arg=--real-test]
set -u

label=""
daemon_matrix=no
codesign_diff=no
real_env=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --bsexec-label) label="${2:-}"; shift 2 ;;
    --daemon-matrix) daemon_matrix=yes; shift ;;
    --codesign-diff) codesign_diff=yes; shift ;;
    --real-test) export CMUX_SIGNING_KEYCHAIN_REAL_TEST=1; real_env="<key>CMUX_SIGNING_KEYCHAIN_REAL_TEST</key><string>1</string>"; shift ;;
    *) echo "usage: $0 [--bsexec-label LABEL] [--daemon-matrix] [--real-test] [--codesign-diff]" >&2; exit 2 ;;
  esac
done

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
report="$repo/keychain-create-probe-report.txt"

main() {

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
  if [ "${#saved[@]}" -gt 0 ]; then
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
# --codesign-diff: the real test's create, then everything codesign depends on, dumped before and after signing.
codesign_diff() {
  local d="$tmp/cdiff" tool="$repo/scripts/ci/signing-keychain.sh" name="cmux-cdiff-$n.keychain" subj="cmux CI throwaway codesign diff $n"
  local file hash out rc ossl=/usr/bin/openssl
  mkdir -p "$d/home/Library/Keychains" "$d/state"
  file="$d/home/Library/Keychains/$name-db"
  echo "=== codesign diff: date -u $(date -u '+%Y-%m-%dT%H:%M:%SZ') ntp: $(sntp -t 3 time.apple.com 2>&1 | tail -n 1)"
  cat > "$d/req.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $subj
[ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
  "$ossl" req -x509 -newkey rsa:2048 -nodes -days 1 -config "$d/req.cnf" -keyout "$d/key.pem" -out "$d/cert.pem" >/dev/null 2>&1
  echo "--- cert dates: $("$ossl" x509 -in "$d/cert.pem" -noout -dates 2>&1 | tr '\n' ' ')"
  "$ossl" x509 -inform DER -in "$repo/scripts/apple-developer-id-certs/DeveloperIDG2CA.cer" -out "$d/g2.pem" 2>/dev/null
  local pw; pw="$("$ossl" rand -hex 16)"
  local a=(-export -inkey "$d/key.pem" -in "$d/cert.pem" -certfile "$d/g2.pem" -out "$d/id.p12" -passout "pass:$pw" -name "$subj" -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1)
  "$ossl" pkcs12 "${a[@]}" >/dev/null 2>&1 || "$ossl" pkcs12 -legacy "${a[@]}" >/dev/null 2>&1
  rm -f "$d/key.pem"
  out="$(cd "$d" && HOME="$d/home" CMUX_SIGNING_KEYCHAIN_STATE_DIR="$d/state" APPLE_CERTIFICATE_BASE64="$(base64 < "$d/id.p12" | tr -d '\n')" \
    APPLE_CERTIFICATE_PASSWORD="$pw" "$tool" create --keychain "$name" 2>&1)"; rc=$?
  made+=("$file")
  echo "--- create: rc=$rc"; printf '%s\n' "$out" | sed 's/^/    /'
  dump() {
    echo "--- [$1] list-keychains -d user:"; HOME="$d/home" security list-keychains -d user 2>&1 | sed 's/^/    /'
    echo "--- [$1] default-keychain: $(HOME="$d/home" security default-keychain -d user 2>&1)"
    echo "--- [$1] show-keychain-info: $(HOME="$d/home" security show-keychain-info "$file" 2>&1)"
    echo "--- [$1] find-identity -p codesigning FILE:"; HOME="$d/home" security find-identity -p codesigning "$file" 2>&1 | sed 's/^/    /'
    echo "--- [$1] find-identity -v -p codesigning FILE:"; HOME="$d/home" security find-identity -v -p codesigning "$file" 2>&1 | sed 's/^/    /'
    echo "--- [$1] find-identity -v -p codesigning (search list):"; HOME="$d/home" security find-identity -v -p codesigning 2>&1 | sed 's/^/    /'
    echo "--- [$1] certificates in FILE:"; HOME="$d/home" security find-certificate -a -Z "$file" 2>&1 | grep -E 'SHA-1|"labl"' | sed 's/^/    /'
    echo "--- [$1] key ACL / partition ids:"; HOME="$d/home" security dump-keychain -a "$file" 2>&1 | grep -iE 'class:|partition|teamid|apple|description|entry' | head -n 30 | sed 's/^/    /'
  }
  dump before-codesign
  hash="$(HOME="$d/home" security find-identity -p codesigning "$file" 2>/dev/null | awk -v s="$subj" 'index($0, s) {print $2; exit}')"
  echo "--- hash: ${hash:-none}"
  echo "--- verify-cert codeSign, keychain FILE: $(HOME="$d/home" security verify-cert -c "$d/cert.pem" -p codeSign -k "$file" 2>&1 | tr '\n' ' ')"
  echo "--- verify-cert G2 intermediate: $(security verify-cert -c "$d/g2.pem" 2>&1 | tr '\n' ' ')"
  echo "--- Developer ID CA in System/SystemRoots: $(security find-certificate -a -c 'Developer ID Certification Authority' -Z /Library/Keychains/System.keychain /System/Library/Keychains/SystemRootCertificates.keychain 2>&1 | grep -c 'SHA-1')"
  echo "--- Apple Root CA in SystemRoots: $(security find-certificate -a -c 'Apple Root CA' -Z /System/Library/Keychains/SystemRootCertificates.keychain 2>&1 | grep -c 'SHA-1')"
  for dom in "" -d -s; do
    echo "--- dump-trust-settings $dom: $(security dump-trust-settings $dom 2>&1 | head -n 6 | tr '\n' ' ' | cut -c1-300)"
  done
  echo "--- unlock: $(cd "$d" && HOME="$d/home" CMUX_SIGNING_KEYCHAIN_STATE_DIR="$d/state" "$tool" unlock 2>&1 | tr '\n' ' ')"
  cp /usr/bin/true "$d/bin1"; cp /usr/bin/true "$d/bin2"; cp /usr/bin/true "$d/bin3"
  if [ -n "$hash" ]; then
    echo "--- codesign --sign HASH --keychain FILE: $(HOME="$d/home" codesign --force -v --sign "$hash" --keychain "$file" "$d/bin1" 2>&1 | tr '\n' ' ')"
    echo "--- codesign --sign HASH (search list): $(HOME="$d/home" codesign --force -v --sign "$hash" "$d/bin2" 2>&1 | tr '\n' ' ')"
  fi
  echo "--- codesign --sign SUBJECT --keychain FILE: $(HOME="$d/home" codesign --force -v --sign "$subj" --keychain "$file" "$d/bin3" 2>&1 | tr '\n' ' ')"
  dump after-codesign
  echo "--- unified log, codesign/trustd/securityd/secd, last 2 min:"
  sudo -n /usr/bin/log show --last 2m --style compact --predicate 'process == "codesign" OR process == "trustd" OR process == "securityd" OR process == "secd"' 2>&1 \
    | grep -iE 'identit|keychain|error|fail|denied|partition|not found' | grep -v SecKeyVerifySignature | tail -n 40 | cut -c1-260 | sed 's/^/    /'
  echo "--- delete: $(cd "$d" && HOME="$d/home" CMUX_SIGNING_KEYCHAIN_STATE_DIR="$d/state" "$tool" delete 2>&1 | tail -n 2 | tr '\n' ' ')"
}
if [ "$codesign_diff" = yes ]; then
  codesign_diff
  echo "search list after (restored on exit):"
  security list-keychains -d user 2>&1
  return 0
fi

try "by name, HOME=$tmp/home (the test's way)" "$tmp/home/Library/Keychains/probe-home-$n.keychain" \
  env HOME="$tmp/home" security create-keychain -p probe "probe-home-$n.keychain"
try "absolute /tmp path" "$tmp/probe-abs-$n.keychain" \
  security create-keychain -p probe "$tmp/probe-abs-$n.keychain"
try "by name, real HOME" "$HOME/Library/Keychains/probe-real-$n.keychain" \
  security create-keychain -p probe "probe-real-$n.keychain"

real_test="$repo/tests/test_signing_keychain_real_import.sh"
if [ -f "$real_test" ]; then
  out="$(cd "$repo" && bash "$real_test" 2>&1)"; rc=$?
  echo "--- real import test, plain: rc=$rc"; printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /'
fi

if sudo -n /usr/bin/true 2>/dev/null; then
  uid="$(id -u)" user="$(id -un)"
  try "launchctl asuser $uid, absolute /tmp path" "$tmp/probe-asuser-$n.keychain" \
    sudo -n /bin/launchctl asuser "$uid" sudo -n -u "$user" security create-keychain -p probe "$tmp/probe-asuser-$n.keychain"
  if [ -f "$real_test" ] && [ -n "${CMUX_SIGNING_KEYCHAIN_REAL_TEST:-}" ]; then
    out="$(cd "$repo" && sudo -n /bin/launchctl asuser "$uid" sudo -n -u "$user" /usr/bin/env HOME="$HOME" PATH="$PATH" CMUX_SIGNING_KEYCHAIN_REAL_TEST=1 /bin/bash "$real_test" 2>&1)"; rc=$?
    echo "--- real import test, launchctl asuser $uid: rc=$rc"; printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /'
  fi
  echo "--- launchctl print user/$uid/com.apple.trustd.agent: $(sudo -n /bin/launchctl print "user/$uid/com.apple.trustd.agent" 2>&1 | grep -E 'state|pid =|domain' | head -n 4 | tr '\n' ' ')"
  echo "--- launchctl print gui/$uid: $(sudo -n /bin/launchctl print "gui/$uid" 2>&1 | head -n 2 | tr '\n' ' ')"
  echo "--- unified log, codesign/trustd/securityd, last 3 min:"
  sudo -n /usr/bin/log show --last 3m --style compact --predicate 'process == "codesign" OR process == "trustd" OR process == "securityd"' 2>&1 \
    | grep -iE 'trust|identity|keychain|error|fail' | grep -v '^Timestamp' | tail -n 40 | cut -c1-260 | sed 's/^/    /'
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

asker_session=""
if [ -n "$label" ]; then
  asker_plist="/Library/LaunchDaemons/$label.plist"
  if [ -f "$asker_plist" ]; then
    sc="$(/usr/bin/plutil -extract SessionCreate raw -o - "$asker_plist" 2>/dev/null)"
    if [ "$sc" = true ]; then asker_session=yes; else asker_session=no; fi
    echo "$asker_plist: SessionCreate=${sc:-absent}, modified $(/usr/bin/stat -f %Sm "$asker_plist" 2>&1)"
  else
    echo "$asker_plist: none"
  fi
fi

# A one-shot system daemon as this user, with or without SessionCreate; $1 its name, $2 yes|no.
run_daemon() {
  local name="$1" session="$2" lbl="ai.manaflow.keychain-create-probe.$n.$1" dir="$tmp/daemon-$1" i
  mkdir -p "$dir/home/Library/Keychains"
  cat > "$dir/run.sh" <<'RUN'
#!/bin/bash
dir="$1" real_test="$2" n="$3"
echo "id: $(/usr/bin/id 2>&1)"
echo "id -un: $(/usr/bin/id -un 2>&1)"
echo "lookup by name: $(/usr/bin/id "$(/usr/bin/id -un 2>/dev/null || echo "$USER")" 2>&1)"
echo "launchctl managername: $(/bin/launchctl managername 2>&1)"
echo "HOME=$HOME"
out="$(HOME="$dir/home" /usr/bin/security create-keychain -p probe "probe-daemon-$n.keychain" 2>&1)"
echo "--- by name, HOME=$dir/home: rc=$? $out"
HOME="$dir/home" /usr/bin/security delete-keychain "probe-daemon-$n.keychain" >/dev/null 2>&1
out="$(/usr/bin/security create-keychain -p probe "$dir/probe-daemon-abs-$n.keychain" 2>&1)"
echo "--- absolute path: rc=$? $out"
/usr/bin/security delete-keychain "$dir/probe-daemon-abs-$n.keychain" >/dev/null 2>&1
if [ -f "$real_test" ]; then
  out="$(cd "$(dirname "$real_test")/.." && /bin/bash "$real_test" 2>&1)"; rc=$?
  echo "--- real import test: rc=$rc"; printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /'
fi
: > "$dir/done"
RUN
  local extra=""
  [ "$session" = yes ] && extra="<key>SessionCreate</key><true/>"
  cat > "$dir/job.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$lbl</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$dir/run.sh</string><string>$dir</string><string>${real_test:-none}</string><string>$n</string></array>
<key>UserName</key><string>$(id -un)</string>
<key>GroupName</key><string>$(id -gn)</string>
<key>EnvironmentVariables</key><dict><key>HOME</key><string>$HOME</string><key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>$real_env</dict>
<key>ProcessType</key><string>Interactive</string>
<key>StandardOutPath</key><string>$dir/out.txt</string>
<key>StandardErrorPath</key><string>$dir/out.txt</string>
<key>RunAtLoad</key><true/>
$extra
</dict></plist>
PLIST
  # launchd loads a system job only from a root-owned plist.
  sudo -n /usr/bin/install -o root -g wheel -m 644 "$dir/job.plist" "$dir/job-root.plist"
  echo "=== system daemon as $(id -un), SessionCreate=$session"
  if ! sudo -n /bin/launchctl bootstrap system "$dir/job-root.plist" 2>&1; then
    echo "    bootstrap failed"
  else
    for i in $(seq 1 180); do [ -e "$dir/done" ] && break; sleep 1; done
    [ -e "$dir/done" ] || echo "    no result within 180 s"
    sudo -n /bin/launchctl bootout "system/$lbl" >/dev/null 2>&1 || true
  fi
  sed 's/^/    /' "$dir/out.txt" 2>/dev/null
  sudo -n /bin/rm -f "$dir/job-root.plist"
}
if [ "$daemon_matrix" = yes ]; then
  if sudo -n /usr/bin/true 2>/dev/null; then
    run_daemon nosession no
    run_daemon session yes
    if [ -n "$asker_session" ]; then run_daemon asker-plist "$asker_session"; fi
  else
    echo "no passwordless sudo: the daemon matrix is not run"
  fi
fi
echo "search list after (restored on exit):"
security list-keychains -d user 2>&1
}

main 2>&1 | tee "$report"
exit "${PIPESTATUS[0]}"
