#!/usr/bin/env bash
# Work-machine loss drill on real Firecracker (RFD 0144 split, workstream G). Leo: "you decouple the agent's
# machine from the machine they work with stuff on so it can't softlock itself".
#
# Done when: filling disk, OOM or wedging a work machine leaves the agent (cmux-vmd and its API) alive and told
# why; no command hangs silently. Each scenario boots a fresh small machine, runs the command that breaks it,
# times how long the exec takes to say why, checks the daemon still answers, then replaces the machine and runs
# `true` on the new one.
#
#   sudo workvm-drill.sh --bins DIR --bundle DIR [--mem-mib 256] [--out DIR]
# DIR holds cmux-vmd; the bundle is host-artifacts.sh bundle's output (bin/firecracker, images/autocloud/*).
set -euo pipefail

bins="" bundle="" mem=256 out="${RUNNER_TEMP:-/tmp}/workvm-drill"
while [ $# -gt 0 ]; do
  case "$1" in
    --bins) bins="$2"; shift 2 ;;
    --bundle) bundle="$2"; shift 2 ;;
    --mem-mib) mem="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    *) echo "workvm-drill: unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$bins" ] && [ -n "$bundle" ] || { echo "workvm-drill: --bins and --bundle are required" >&2; exit 2; }
mkdir -p "$out"

root=/var/lib/cmux-vmd-drill
mkdir -p "$root/images/drill"
cp "$bundle/images/autocloud/vmlinux" "$root/images/drill/vmlinux"
zstd -q -d -f -o "$root/images/drill/rootfs.ext4" "$bundle/images/autocloud/rootfs.ext4.zst"
head -c 24 /dev/urandom | base64 | tr -d '/+=' > "$out/token"
TOKEN="$(cat "$out/token")"
API=http://127.0.0.1:7070

"$bins/cmux-vmd" --listen 127.0.0.1:7070 --token-file "$out/token" --root "$root" \
  --firecracker "$bundle/bin/firecracker" --image drill --vcpus 1 --mem-mib "$mem" --max-mem-mib 2048 \
  --warm-slots 2 --no-ipv6 > "$out/cmux-vmd.log" 2>&1 &
VMD_PID=$!
trap 'kill "$VMD_PID" 2>/dev/null || true' EXIT
for _ in $(seq 60); do curl -fsS --max-time 2 "$API/healthz" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS --max-time 2 "$API/healthz" >/dev/null || { echo "cmux-vmd never answered"; tail -50 "$out/cmux-vmd.log"; exit 1; }

# api METHOD PATH [BODY] [MAX_S] -> prints "STATUS SECONDS", body in $out/last.json
api() {
  local m="$1" p="$2" body="${3:-}" max="${4:-60}" t0 t1 code
  t0=$(date +%s.%N)
  code=$(curl -sS -o "$out/last.json" -w '%{http_code}' --max-time "$max" -X "$m" \
    -H "Authorization: Bearer $TOKEN" -H 'content-type: application/json' \
    ${body:+--data "$body"} "$API$p" || echo 000)
  t1=$(date +%s.%N)
  printf '%s %.1f\n' "$code" "$(echo "$t1 - $t0" | bc)"
}

daemon_alive() {
  local r; r=$(api GET /v1/machines "" 5); [ "${r%% *}" = 200 ] && kill -0 "$VMD_PID" 2>/dev/null && echo yes || echo NO
}

exec_body() { # PROGRAM ARGS_JSON TIMEOUT_MS
  jq -cn --arg p "$1" --argjson a "$2" --argjson t "$3" '{program: $p, args: $a, timeout_ms: $t}'
}

rows=()
scenario() { # NAME SH_COMMAND EXPECT [host-kill]
  local name="$1" cmd="$2" expect="$3" mode="${4:-}" id r code secs told reason fast replace_r rid ok
  echo "::group::$name"
  r=$(api POST /v1/machines "{\"name\":\"drill-$name\",\"mem_mib\":$mem}" 120)
  if [ "${r%% *}" != 201 ]; then
    echo "create failed: $r $(cat "$out/last.json")"; tail -30 "$out/cmux-vmd.log"
    rows+=("| $name | create failed (${r%% *}) | - | - | $(daemon_alive) | - | - |"); echo "::endgroup::"; return
  fi
  id=$(jq -r .machine.id "$out/last.json")
  echo "machine $id: $(jq -c .timing "$out/last.json")"
  if [ "$mode" = host-kill ]; then
    local pid; pid=$(jq -r .machine.pid "$out/last.json")
    ( sleep 5; echo "host: kill -9 firecracker $pid"; kill -9 "$pid" ) &
  fi
  r=$(api POST "/v1/machines/$id/exec" "$(exec_body /bin/sh "$(jq -cn --arg c "$cmd" '["-c", $c]')" 240000)" 300)
  code=${r%% *}; secs=${r##* }
  cp "$out/last.json" "$out/$name.exec.json"
  echo "exec -> $code in ${secs}s: $(jq -c 'del(.stdout, .stderr)' "$out/last.json" 2>/dev/null || head -c 600 "$out/last.json")"
  if [ "$code" = 502 ]; then
    told="502 $(jq -r .error.code "$out/last.json")"
  else
    told="$code exit=$(jq -r .exit_code "$out/last.json") oom_killed=$(jq -r '.oom_killed // false' "$out/last.json") disk_full=$(jq -r '.disk_full // false' "$out/last.json") signal=$(jq -r '.signal // "-"' "$out/last.json")"
  fi
  r=$(api GET "/v1/machines/$id" "" 5)
  reason=$(jq -r '.machine.lost.reason // "-"' "$out/last.json")
  # A later call on a lost machine must fail fast, not hang.
  r=$(api POST "/v1/machines/$id/exec" "$(exec_body /bin/true '[]' 10000)" 30)
  fast="${r%% *} in ${r##* }s"
  replace_r=$(api POST "/v1/machines/$id/replace" "" 180)
  if [ "${replace_r%% *}" = 201 ]; then
    rid=$(jq -r .machine.id "$out/last.json")
    local rmem; rmem=$(jq -r .machine.mem_mib "$out/last.json")
    r=$(api POST "/v1/machines/$rid/exec" "$(exec_body /bin/true '[]' 10000)" 30)
    ok=$([ "$(jq -r .exit_code "$out/last.json" 2>/dev/null)" = 0 ] && echo "true ok" || echo "true FAILED ${r%% *}")
    replace_r="201 in ${replace_r##* }s, ${rmem} MiB, $ok"
    api DELETE "/v1/machines/$rid" "" 30 >/dev/null
  else
    replace_r="${replace_r%% *}: $(head -c 200 "$out/last.json")"
    api DELETE "/v1/machines/$id" "" 30 >/dev/null
  fi
  rows+=("| $name (expect $expect) | $told | $reason | $secs | $(daemon_alive) | $fast | $replace_r |")
  echo "::endgroup::"
}

scenario oom 'tail /dev/zero' "oom_killed or lost oom"
scenario disk 'dd if=/dev/zero of=/drill-fill bs=1M; sync; df -k /' "disk_full or lost disk_full"
scenario wedge 'pkill -STOP -x cmux-vmd-guest; sleep 600' "lost wedged"
scenario crash 'sleep 600' "lost crashed" host-kill

{
  echo "### Work-machine loss drill (real Firecracker, ${mem} MiB machines)"
  echo
  echo "| scenario | exec reply | lost.reason | seconds to reply | daemon alive | next call on it | replace |"
  echo "|---|---|---|---|---|---|---|"
  printf '%s\n' "${rows[@]}"
} | tee "$out/summary.md"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$out/summary.md" >> "$GITHUB_STEP_SUMMARY"
echo "--- cmux-vmd log tail"; tail -40 "$out/cmux-vmd.log"
