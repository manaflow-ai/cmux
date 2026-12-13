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

app_pid=""
fixture_dir="${account_home:-$HOME}/.config/cmux/sidebars"
fixture="$fixture_dir/$tag.js"
backup="$work/fixture.js"
had_fixture=0
cleanup() {
  if [ -n "$app_pid" ] && kill -0 "$app_pid" 2>/dev/null; then
    kill "$app_pid" 2>/dev/null || true
  fi
  if [ "$had_fixture" -eq 1 ]; then
    cp "$backup" "$fixture"
  else
    rm -f "$fixture"
  fi
  rm -rf "$work"
}
trap cleanup EXIT

for sub in ghostty ghostty-next; do
  [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub" >/dev/null
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
RUNNER_TEMP="$work" GITHUB_PATH="$work/bun-path" ./scripts/cmux-next/private-bun.sh
PATH="$(tail -n 1 "$work/bun-path"):$PATH"
export PATH

mkdir -p "$fixture_dir"
if [ -e "$fixture" ]; then
  had_fixture=1
  cp "$fixture" "$backup"
fi
cat > "$fixture" <<EOF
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

CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" --release --launch 2>&1 | tee "$work/reload.log"
app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$work/reload.log" | tail -n 1)"
[ -n "$app" ] && [ -d "$app" ] || { echo "reload printed no tagged app path" >&2; exit 1; }

socket="/tmp/cmux-debug-$tag.sock"
deadline=$((SECONDS + 90))
while [ ! -S "$socket" ]; do
  [ "$SECONDS" -lt "$deadline" ] || { echo "timed out waiting for $socket" >&2; exit 1; }
  sleep 1
done
CMUX_TAG="$tag" scripts/cmux-debug-cli.sh sidebar select "$tag"
CMUX_TAG="$tag" scripts/cmux-debug-cli.sh sidebar open "$tag"

app_pid="$(ps -ax -o pid=,command= | awk -v needle="$app/Contents/MacOS/" 'index($0, needle) { print $1; exit }')"
[ -n "$app_pid" ] || { echo "could not identify tagged app process" >&2; exit 1; }
sample_file="$work/sample.txt"
cpu_file="$work/cpu.txt"
sample_status=0
/usr/bin/sample "$app_pid" "$duration" -mayDie -file "$sample_file" >/dev/null 2>&1 &
sample_pid=$!
while kill -0 "$sample_pid" 2>/dev/null; do
  ps -p "$app_pid" -o %cpu= 2>/dev/null | awk '{ if ($1 != "") print $1 }' >> "$cpu_file" || true
  sleep 1
done
wait "$sample_pid" || sample_status=$?

sample_count="$(awk '/Total number of samples:/ {print $5; exit}' "$sample_file" 2>/dev/null || true)"
sample_count="${sample_count:-0}"
attributegraph_samples="$(grep -c 'AttributeGraph' "$sample_file" 2>/dev/null || true)"
attributegraph_percent="$(awk -v count="$attributegraph_samples" -v total="$sample_count" 'BEGIN { if (total > 0) printf "%.2f", 100 * count / total; else print "0.00" }')"
cpu_average="$(awk '{sum += $1; count += 1} END {if (count) printf "%.2f", sum / count; else print "0.00"}' "$cpu_file")"
machine="$(scutil --get ComputerName 2>/dev/null || hostname)"
macos="$(sw_vers -productVersion)"

cat > "$out/measurement.json" <<EOF
{
  "repository": "manaflow-ai/cmux",
  "sha": "$sha",
  "configuration": "Release",
  "tag": "$tag",
  "fixture": "$fixture",
  "machine": "$machine",
  "macos": "$macos",
  "duration_seconds": $duration,
  "workload_rows_per_workspace": $rows,
  "sample_exit": $sample_status,
  "sample_count": $sample_count,
  "attributegraph_stack_lines": $attributegraph_samples,
  "attributegraph_stack_percent": $attributegraph_percent,
  "process_cpu_average_percent": $cpu_average
}
EOF
cat > "$out/MEASUREMENT.md" <<EOF
# Custom sidebar AttributeGraph measurement

- Repository/head: `manaflow-ai/cmux` at `$sha`
- Configuration: Release, tagged app `$tag`
- Workload: `$rows` repeated rows per live workspace from `data.workspaces()`; sampled for `$duration`s
- Machine: `$machine` running macOS `$macos`
- Process CPU average: `$cpu_average`%
- `sample` total samples: `$sample_count`
- `AttributeGraph` stack lines: `$attributegraph_samples` (`$attributegraph_percent`% of total samples)
- Sample exit: `$sample_status`

The fixture was restored after the run. The installed cmux app was not launched or profiled.
EOF
cat "$out/measurement.json"
