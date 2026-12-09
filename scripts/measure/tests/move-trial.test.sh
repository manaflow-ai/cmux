#!/usr/bin/env bash
# move-trial.sh: its arguments, and that `reap` removes what an older run left (its Cloud machines by ledger and by
# name, its folder) while it keeps a live run's folder and machines, and that `list` counts leftovers.
# A stand-in NIGHTLY cli records the machines it was asked to delete.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mt="$here/../move-trial.sh"
tmp="$(mktemp -d)"
trap 'chmod -R u+rwX "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

bash -n "$mt" || fail "move-trial.sh does not parse"
"$mt" --help >/dev/null || fail "--help exits non-zero"
out="$("$mt" run --runs 0 2>&1)"; [[ $? == 2 && "$out" == *"--runs takes"* ]] || fail "--runs 0 is not refused: $out"
out="$("$mt" run --config fast 2>&1)"; [[ $? == 2 ]] || fail "--config fast is not refused: $out"
"$mt" bogus >/dev/null 2>&1; [[ $? == 2 ]] || fail "an unknown command is not refused"

# A stand-in NIGHTLY: `cloud list-machines` answers the machines in $tmp/machines.json, `cloud kill-machine` takes
# one out and logs it.
nightly="$tmp/cmux NIGHTLY.app"
mkdir -p "$nightly/Contents/Resources/bin"
cat >"$nightly/Contents/Resources/bin/cmux" <<'EOF'
#!/usr/bin/env bash
state="$(dirname "$0")/machines.json"
[[ "$1" == --json ]] && shift
case "$1 $2" in
  "cloud list-machines") cat "$state" ;;
  "cloud kill-machine")
    id="${4#machine:}"; echo "$id" >>"$(dirname "$0")/killed"
    python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["result"]["machines"]=[m for m in d["result"]["machines"] if m["machine_id"]!=sys.argv[2]]; json.dump(d,open(p,"w"))' "$state" "$id" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$nightly/Contents/Resources/bin/cmux"
cat >"$nightly/Contents/Resources/bin/machines.json" <<'EOF'
{"result": {"machines": [
  {"machine_id": "vm_old_ledger", "name": "mt-20200101-000000-aaaaaaa-11"},
  {"machine_id": "vm_old_named", "name": "mt-20200101-000000-aaaaaaa-12"},
  {"machine_id": "vm_live", "name": "mt-20200101-000001-bbbbbbb-13"},
  {"machine_id": "vm_someone", "name": "my-own-machine"}
]}}
EOF
root="$tmp/root"
old="$root/mt-20200101-000000-aaaaaaa" live="$root/mt-20200101-000001-bbbbbbb"
mkdir -p "$old/out" "$old/app/x.app" "$live/out"
echo vm_old_ledger >"$old/machines"
echo 999999 >"$old/run.pid"               # a run that is gone
echo $$ >"$live/run.pid"                  # a run that still runs (this test)
chmod 555 "$old/app"                       # a read-only tree, as Go's module cache leaves one
touch -t 202001010000 "$old" "$live"

export MOVE_TRIAL_ROOT="$root" MOVE_TRIAL_NIGHTLY="$nightly"
out="$("$mt" reap 2>&1)"; status=$?
[[ ! -e "$old" ]] || fail "the old run's folder stayed: $out"
[[ -d "$live" ]] || fail "the live run's folder was removed: $out"
killed="$(sort "$nightly/Contents/Resources/bin/killed" | tr '\n' ' ')"
[[ "$killed" == "vm_old_ledger vm_old_named " ]] || fail "deleted machines: '$killed' (want the old run's two only)"
[[ "$status" == 1 && "$out" == *"MT leftovers 2"* ]] || fail "list after reap should count the live run's folder and machine: $out"

# Once the live run is gone too, nothing is left and list exits 0.
echo 999999 >"$live/run.pid"
out="$("$mt" reap 2>&1)" || fail "reap with nothing left exits non-zero: $out"
[[ "$out" == *"MT leftovers 0"* ]] || fail "leftovers not 0: $out"
grep -q vm_someone "$nightly/Contents/Resources/bin/machines.json" || fail "a machine move-trial did not make was deleted"
echo "PASS move-trial"
