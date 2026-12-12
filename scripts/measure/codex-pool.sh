#!/usr/bin/env bash
# Codex chats as processes against threads of one shared app-server (codex-pool.py), with the
# acpmux of this checkout and a Codex that serves `--listen unix://` (>= 0.174; installed into a
# scratch folder from npm when the machine's is older).
#
# Run: cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/codex-pool.sh --ref SHA
#      [--arg=chats=100] [--arg=resumes=20] [--arg=turns=20]
#   or here: scripts/measure/codex-pool.sh chats=100
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
chats=100 resumes=20 turns=20 codex_version=0.174.0 pinned=0
for kv in "$@"; do
  case "$kv" in
    chats=*) chats="${kv#chats=}" ;;
    resumes=*) resumes="${kv#resumes=}" ;;
    turns=*) turns="${kv#turns=}" ;;
    codex=*) codex_version="${kv#codex=}" pinned=1 ;;
    *) echo "codex-pool.sh: unknown argument $kv" >&2; exit 2 ;;
  esac
done

cd "$root/cmux-tui"
cargo build --profile gate -p acpmux --bin acpmux 2>&1 | tail -2
target="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
acpmux="$target/gate/acpmux"

codex="$(command -v codex || true)"
# codex=VERSION runs that release (an older Codex: the pool must stay off and the chat keep its own).
if [ "$pinned" = 1 ] || [ -z "$codex" ] || ! "$codex" app-server --help 2>/dev/null | grep -q 'unix://'; then
  scratch="$(mktemp -d)"
  trap 'rm -rf -- "$scratch"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  npm install --silent --prefix "$scratch" "@openai/codex@$codex_version" >/dev/null
  codex="$scratch/node_modules/.bin/codex"
fi
"$codex" --version

python3 -I "$here/codex-pool.py" --acpmux "$acpmux" --codex "$codex" \
  --chats "$chats" --resumes "$resumes" --turns "$turns" | tee "${FAST_CHECKS_OUT:-/tmp}/codex-pool.jsonl"
