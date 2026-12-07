#!/usr/bin/env bash
# Measure how long a selected chat's disk read waits behind 16 saves in a 500-file cache.
# Compare both revisions in one optimized Swift process, alternating order over nine pairs.
#   cmux-ci run --os macos --class light --script scripts/measure/chat-cache-save-burst.sh \
#     --ref HEAD_SHA --arg=BASE_SHA --arg=HEAD_SHA
# Run from a checkout with macOS and Swift 6.2 or newer. Both hashes are full commit IDs.
set -euo pipefail

base=${1:-}
head=${2:-}
if [[ ! "$base" =~ ^[0-9a-f]{40}$ || ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
  echo 'usage: chat-cache-save-burst.sh BASE_SHA HEAD_SHA' >&2
  exit 2
fi

root=$(git rev-parse --show-toplevel)
cd "$root"
source scripts/measure/fetch-commit.sh
measure_fetch_commit "$root" "$base"
measure_fetch_commit "$root" "$head"

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
sources=Packages/macOS/CmuxNext/Sources

# Flatten just this slice of the package into one module. Use the real writer and
# tail disk from each revision, with matching names within each arm.
extract_arm() {
  local ref=$1 arm=$2
  git show "$ref:$sources/CmuxNextAgentPane/AgentPaneTailDisk.swift" |
    sed -e '/^\(public \)\{0,1\}import CmuxNext/d' \
        -e "s/AgentPaneTailDisk/${arm}TailDisk/g" \
        -e "s/CoalescingFileWriter/${arm}FileWriter/g" > "$scratch/${arm}TailDisk.swift"
  git show "$ref:$sources/CmuxNextCompat/CoalescingFileWriter.swift" |
    sed "s/CoalescingFileWriter/${arm}FileWriter/g" > "$scratch/${arm}FileWriter.swift"
}
extract_arm "$base" Before
extract_arm "$head" After

for name in BlockingAllowance BlockingCheck BlockingKind CheckedFileManager \
    Data+Blocking DispatchQueue+Blocking FileManager+Checked URL+Blocking; do
  git show "$head:$sources/CmuxNextCompat/Threading/$name.swift" > "$scratch/$name.swift"
done
git show "$head:$sources/CmuxNextCompat/Mutex.swift" > "$scratch/Mutex.swift"
git show "$head:$sources/CmuxNextSettings/JSONValue.swift" > "$scratch/JSONValue.swift"
git show "$head:$sources/CmuxNextSettings/Managed/EffectiveSettings.swift" |
  sed -n '/^extension JSONValue {$/,/^}$/p' > "$scratch/JSONValueSetting.swift"
# The rest of AgentPaneTailCache depends on app state. Extract its limits and
# tail validation, which are the only parts used by the disk tier.
{
  echo 'public enum AgentPaneTailCache {'
  git show "$head:$sources/CmuxNextAgentPane/AgentPaneTailCache.swift" |
    sed -n -e '/^    .*static let events =/p' -e '/^    .*static let bytes =/p' \
      -e '/^    .*static func holds(/,/^    }$/p'
  echo '}'
} > "$scratch/AgentPaneTailCache.swift"

echo "CHAT_CACHE_SAVE_BURST base=$base head=$head"
xcrun swiftc -O -swift-version 6 "$scratch"/*.swift scripts/measure/chat-cache-save-burst.swift -o "$scratch/bench"
"$scratch/bench" "$scratch"
