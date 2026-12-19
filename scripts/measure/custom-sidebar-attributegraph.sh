#!/usr/bin/env bash
# Release custom-sidebar workload with a bounded AttributeGraph sample receipt.
# Run on a CI fleet Mac with --display --measurement; never against the installed app.
set -euo pipefail

duration=30
rows=96
tag=attrgraph
for arg in "$@"; do
  case "$arg" in
    duration=*) duration="${arg#duration=}" ;;
    rows=*) rows="${arg#rows=}" ;;
    tag=*) tag="${arg#tag=}" ;;
    *) echo "custom-sidebar-attributegraph.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
case "$duration" in ''|*[!0-9]*) echo "duration must be a positive integer" >&2; exit 2 ;; esac
case "$rows" in ''|*[!0-9]*) echo "rows must be a positive integer" >&2; exit 2 ;; esac
[ "$duration" -gt 0 ] || { echo "duration must be positive" >&2; exit 2; }
[ "$rows" -gt 0 ] || { echo "rows must be positive" >&2; exit 2; }
case "$tag" in
  ''|*[!A-Za-z0-9._-]*) echo "tag must contain only letters, numbers, '.', '_' or '-'" >&2; exit 2 ;;
esac
duration=$((10#$duration))
rows=$((10#$rows))

root="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
cd "$root"
sha="$(git rev-parse HEAD)"
out="artifacts/custom-sidebar-attributegraph"
work="$(mktemp -d "${TMPDIR:-/tmp}/cmux-attrgraph.XXXXXX")"
mkdir -p "$out"

account_home="$(perl -e 'print((getpwuid($<))[7])' 2>/dev/null || true)"
for tool_dir in "$account_home/.bun/bin" "$account_home/.local/node/bin"; do
  [ -n "$account_home" ] && [ -d "$tool_dir" ] && export PATH="$tool_dir:$PATH"
done

tag_slug="$(printf '%s' "$tag" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//; s/-+/-/g')"
[ -n "$tag_slug" ] || tag_slug=agent

app_pid=""
fixture_dir="${account_home:-$HOME}/.config/cmux/sidebars"
fixture="$fixture_dir/$tag.js"
backup="$work/fixture.js"
fixture_temp="$fixture.tmp.$$"
had_fixture=0
fixture_replaced=0
cleanup() {
  if [ -n "$app_pid" ] && kill -0 "$app_pid" 2>/dev/null; then
    kill "$app_pid" 2>/dev/null || true
  fi
  if [ "$fixture_replaced" -eq 1 ]; then
    if [ "$had_fixture" -eq 1 ]; then
      cp "$backup" "$fixture"
    else
      rm -f "$fixture"
    fi
  fi
  rm -f "$fixture_temp"
  rm -rf "$work"
}

for path in ghostty vendor/bonsplit; do
  if [ ! -e "$path/.git" ]; then
    bash scripts/ci/init-submodule.sh "$path"
  fi
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
mkdir -p "$fixture_dir"
if [ -e "$fixture" ]; then
  had_fixture=1
  cp "$fixture" "$backup"
fi
cat > "$fixture_temp" <<EOF
const rows = computed(() => {
  const workspaces = data.workspaces() ?? [];
  const result = [];
  for (let repeat = 0; repeat < $rows; repeat += 1) {
    for (const workspace of workspaces) {
      result.push({ key: workspace.id + ":" + repeat, workspace, repeat });
    }
  }
  return result;
});

sidebar(() =>
  VStack({ spacing: 3 }, [
    Text(() => "AttributeGraph workload " + rows().length).font(11).monospaced(),
    Divider(),
    ForEach({ items: rows, key: (entry) => entry.key }, (entry) =>
      HStack({ spacing: 6 }, [
        Circle({ size: 5 }).fill(() => (entry().workspace.selected ? "accent" : "clear")),
        Text(() => entry().workspace.title + " " + entry().repeat)
          .font(10).monospaced().lineLimit(1).truncation("tail"),
        Spacer({ minLength: 0 }),
      ]).paddingHorizontal(8).paddingVertical(3)
    ),
  ]).paddingHorizontal(6),
  { surface: "glass" }
)
EOF
mv "$fixture_temp" "$fixture"
fixture_replaced=1
trap cleanup EXIT

RUNNER_TEMP="$work" GITHUB_PATH="$work/bun-path" ./scripts/cmux-next/private-bun.sh
PATH="$(tail -n 1 "$work/bun-path"):$PATH"
export PATH

# Build without reload.sh's credential-gated tagged launcher.  The fleet
# measurement uses the local backend and controls the tagged app through its
# private socket, so authenticated dev credentials are neither needed nor
# available on CI fleet Macs.
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" --release 2>&1 | tee "$work/reload.log"
app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$work/reload.log" | tail -n 1)"
[ -n "$app" ] && [ -d "$app" ] || { echo "reload printed no tagged app path" >&2; exit 1; }

socket="/tmp/cmux-debug-$tag_slug.sock"
cmuxd_socket="$account_home/Library/Application Support/cmux/cmuxd-dev-$tag_slug.sock"
rm -f "$socket" "$cmuxd_socket"
CMUX_BUNDLE_ID="com.cmuxterm.app.debug.$tag_slug" \
  CMUX_SOCKET_PATH="$socket" \
  CMUXD_UNIX_PATH="$cmuxd_socket" \
  open -n -g "$app"
glaeda-gh wait file "$socket" --exists --timeout 90 || {
  echo "timed out waiting for $socket" >&2
  exit 1
}
CMUX_TAG="$tag" scripts/cmux-debug-cli.sh sidebar select "$tag"
CMUX_TAG="$tag" scripts/cmux-debug-cli.sh sidebar open "$tag"

app_pid="$(ps -ax -o pid=,command= | awk -v needle="$app/Contents/MacOS/" 'index($0, needle) { print $1; exit }')"
[ -n "$app_pid" ] || { echo "could not identify tagged app process" >&2; exit 1; }
sample_file="$work/sample.txt"
cpu_file="$work/cpu.txt"
sample_status=0
/usr/bin/sample "$app_pid" "$duration" -mayDie -file "$sample_file" >/dev/null 2>&1 &
sample_pid=$!
/usr/bin/top -l "$duration" -s 1 -pid "$app_pid" -stats pid,cpu > "$cpu_file" 2>&1 &
cpu_pid=$!
wait "$sample_pid" || sample_status=$?
wait "$cpu_pid" || true

if [ "$sample_status" -ne 0 ] || [ ! -s "$sample_file" ]; then
  echo "sample failed (exit $sample_status) or produced no report" >&2
  if [ "$sample_status" -ne 0 ]; then
    exit "$sample_status"
  fi
  exit 1
fi
sample_count="$(awk '
/^Call graph:/ { in_call_graph = 1; next }
in_call_graph && /^Total number in stack/ {
  value = $NF
  gsub(/[^0-9]/, "", value)
  if (value ~ /^[0-9]+$/ && value > 0) { print value; found = 1; exit }
}
END { if (!found) exit 1 }
' "$sample_file")" || {
  echo "sample report has no positive 'Total number in stack' count in Call graph" >&2
  exit 1
}
if ! [[ "$sample_count" =~ ^[0-9]+$ ]] || [ "$sample_count" -le 0 ]; then
  echo "sample report has no positive 'Total number in stack' count" >&2
  exit 1
fi
attributegraph_samples="$(awk '
/^Call graph:/ { in_call_graph = 1; next }
in_call_graph && /^Total number in stack/ { exit }
in_call_graph && /AttributeGraph/ && !found {
  value = $1
  gsub(/[^0-9]/, "", value)
  if (value != "") { print value; found = 1; exit }
}
END { if (!found) exit 1 }
' "$sample_file")" || {
  echo "sample report has no AttributeGraph frame count in Call graph" >&2
  exit 1
}
if ! [[ "$attributegraph_samples" =~ ^[0-9]+$ ]]; then
  echo "sample report has an invalid AttributeGraph frame count" >&2
  exit 1
fi
attributegraph_percent="$(awk -v count="$attributegraph_samples" -v total="$sample_count" 'BEGIN { if (total > 0) printf "%.2f", 100 * count / total; else print "0.00" }')"
cpu_average="$(awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9.]+$/ {sum += $2; count += 1} END {if (count) printf "%.2f", sum / count; else print "0.00"}' "$cpu_file")"
machine="$(scutil --get ComputerName 2>/dev/null || hostname)"
macos="$(sw_vers -productVersion)"

MEASUREMENT_JSON="$out/measurement.json" \
MEASUREMENT_SHA="$sha" \
MEASUREMENT_TAG="$tag" \
MEASUREMENT_TAG_SLUG="$tag_slug" \
MEASUREMENT_FIXTURE="$fixture" \
MEASUREMENT_MACHINE="$machine" \
MEASUREMENT_MACOS="$macos" \
MEASUREMENT_DURATION="$duration" \
MEASUREMENT_ROWS="$rows" \
MEASUREMENT_SAMPLE_EXIT="$sample_status" \
MEASUREMENT_SAMPLE_COUNT="$sample_count" \
MEASUREMENT_ATTRIBUTEGRAPH_SAMPLES="$attributegraph_samples" \
MEASUREMENT_ATTRIBUTEGRAPH_PERCENT="$attributegraph_percent" \
MEASUREMENT_CPU_AVERAGE="$cpu_average" \
python3 - <<'PY'
import json
import os

payload = {
    "repository": "manaflow-ai/cmux",
    "sha": os.environ["MEASUREMENT_SHA"],
    "configuration": "Release",
    "tag": os.environ["MEASUREMENT_TAG"],
    "tag_slug": os.environ["MEASUREMENT_TAG_SLUG"],
    "fixture": os.environ["MEASUREMENT_FIXTURE"],
    "machine": os.environ["MEASUREMENT_MACHINE"],
    "macos": os.environ["MEASUREMENT_MACOS"],
    "duration_seconds": int(os.environ["MEASUREMENT_DURATION"]),
    "workload_rows_per_workspace": int(os.environ["MEASUREMENT_ROWS"]),
    "sample_exit": int(os.environ["MEASUREMENT_SAMPLE_EXIT"]),
    "sample_count": int(os.environ["MEASUREMENT_SAMPLE_COUNT"]),
    "attributegraph_stack_samples_inclusive": int(os.environ["MEASUREMENT_ATTRIBUTEGRAPH_SAMPLES"]),
    "attributegraph_stack_percent": float(os.environ["MEASUREMENT_ATTRIBUTEGRAPH_PERCENT"]),
    "process_cpu_average_percent": float(os.environ["MEASUREMENT_CPU_AVERAGE"]),
}
with open(os.environ["MEASUREMENT_JSON"], "w", encoding="utf-8") as output:
    json.dump(payload, output, indent=2)
    output.write("\n")
PY
cat > "$out/MEASUREMENT.md" <<EOF
# Custom sidebar AttributeGraph measurement

- Repository/head: \`manaflow-ai/cmux\` at \`$sha\`
- Configuration: Release, tagged app \`$tag\` (socket slug \`$tag_slug\`)
- Workload: \`$rows\` repeated rows per live workspace from \`data.workspaces()\`; sampled for \`$duration\`s
- Machine: \`$machine\` running macOS \`$macos\`
- Process CPU average: \`$cpu_average\`%
- \`sample\` total samples: \`$sample_count\`
- \`AttributeGraph\` inclusive stack samples: \`$attributegraph_samples\` (\`$attributegraph_percent\`% of total samples)
- Counting definition: one count from the first matching \`AttributeGraph\` frame in the aggregated call graph; each sampled stack contributes at most once.
- Sample exit: \`$sample_status\`

The fixture was restored after the run. The installed cmux app was not launched or profiled.
EOF
cat "$out/measurement.json"
