#!/usr/bin/env bash
# zig-fetch-all.sh <zig project dir>: `zig build --fetch=all` with bounded retries.
#
# zig fetches every package of the tree in parallel and does not retry, so one
# reset connection fails the whole fetch. A package that arrived stays in
# ZIG_GLOBAL_CACHE_DIR, so each retry downloads only what is still missing.
# nightly-next run 40656489166 (2026-10-28) failed twice this way on Blacksmith:
# its zig package cache was evicted, and deps.files.ghostty.org reset the
# connections ("HTTP response read failure: ConnectionResetByPeer").
#
# CMUX_ZIG_FETCH_ATTEMPTS (default 4), CMUX_ZIG_FETCH_TIMEOUT_S per attempt
# (default 120; needs `timeout`, else unbounded) and CMUX_ZIG_FETCH_BACKOFF_S
# (default 5, times the attempt number) bound the total. ZIG names the zig to
# run (default: zig on PATH), for a tree that needs another Zig than PATH's.
#
# No build fetches from a third-party host: the tree's packages come from our
# mirror first (scripts/ci/seed-zig-package-archives.sh, tag = the tree's
# directory name), and with CMUX_ZIG_MIRROR_ONLY=1 (the default when CI=true)
# Zig gets no route anywhere else, so a package missing from the mirror fails
# here, named. CMUX_ZIG_SEED=0 skips the seed.
set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: $0 <zig project dir>" >&2; exit 2; }
dir="$1"
attempts="${CMUX_ZIG_FETCH_ATTEMPTS:-4}"
limit="${CMUX_ZIG_FETCH_TIMEOUT_S:-120}"
backoff="${CMUX_ZIG_FETCH_BACKOFF_S:-5}"
zig="${ZIG:-zig}"
bound=()
command -v timeout >/dev/null 2>&1 && bound=(timeout "$limit")
root="$(cd "$(dirname "$0")/../.." && pwd)"
mirror_only="${CMUX_ZIG_MIRROR_ONLY:-}"
[[ -n "$mirror_only" ]] || { [[ "${CI:-}" == true ]] && mirror_only=1 || mirror_only=0; }
export CMUX_ZIG_MIRROR_ONLY="$mirror_only"
# Reuse regular archive files from a secondary local Zig cache (for example,
# when a workflow restored ~/.cache/zig while the runner sets
# ZIG_GLOBAL_CACHE_DIR elsewhere) before hitting the R2 cache or package mirror.
reuse_local_zig_cache() {
  local dst="$1" src="$2" reused=0 f base tmp_dest dst_real src_real
  [[ -n "$src" && -d "$src/p" ]] || return 0
  dst_real="$(cd "$dst" && pwd -P)"
  src_real="$(cd "$src" && pwd -P)"
  [[ "$dst_real" != "$src_real" ]] || return 0
  for f in "$src/p"/*.tar.gz "$src/p"/*.tar.xz "$src/p"/*.tar.zst; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    base="${f##*/}"
    [[ ! -e "$dst/p/$base" ]] || continue
    tmp_dest="$dst/p/.local-seed-$$-$base"
    if ln "$f" "$tmp_dest" 2>/dev/null || cp -p "$f" "$tmp_dest" 2>/dev/null; then
      mv -n "$tmp_dest" "$dst/p/$base" 2>/dev/null || true
      if [[ ! -e "$tmp_dest" ]]; then
        reused=$((reused + 1))
      else
        rm -f "$tmp_dest"
      fi
    else
      rm -f "$tmp_dest"
    fi
  done
  if ((reused > 0)); then
    echo "Reused $reused Zig package archive(s) from local cache $src/p."
  fi
}

seed_incomplete=0
if [[ "${CMUX_ZIG_SEED:-1}" != 0 ]]; then
  cache="${ZIG_GLOBAL_CACHE_DIR:-}"
  if [[ -z "$cache" ]]; then
    cache="$("$zig" env 2>/dev/null | sed -n 's/.*global_cache_dir"\{0,1\} *[:=] *"\([^"]*\)".*/\1/p' | head -1)" || cache=""
  fi
  if [[ -n "$cache" ]]; then
    mkdir -p "$cache/p" "$cache/tmp"
    if [[ "${CMUX_ZIG_FALLBACK_CACHE_DIR+set}" == set ]]; then
      fallback_cache="$CMUX_ZIG_FALLBACK_CACHE_DIR"
    else
      fallback_cache="${HOME:+$HOME/.cache/zig}"
    fi
    reuse_local_zig_cache "$cache" "$fallback_cache"
    seed_log="$(mktemp "${TMPDIR:-/tmp}/zig-seed.XXXXXX")"
    seed_rc=0
    set +e
    "$root/scripts/ci/seed-zig-package-archives.sh" "$cache" "$dir" 2>&1 | tee "$seed_log"
    seed_rc=${PIPESTATUS[0]}
    set -e
    if [[ "$seed_rc" -ne 0 ]] || grep -Eq 'seed: .*could not (be )?download|seed: stopped after|zig-packages-r2: .*exhausted' "$seed_log"; then
      seed_incomplete=1
    fi
    rm -f "$seed_log"
  fi
fi
# Mirror only: Zig's HTTP client takes these proxies and nothing listens on port 9;
# an inherited NO_PROXY/no_proxy would bypass them, so both are dropped.
proxy=(env)
if [[ "$mirror_only" == 1 ]]; then
  proxy+=(-u NO_PROXY -u no_proxy)
  for name in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; do proxy+=("$name=http://127.0.0.1:9"); done
fi

err_log="$(mktemp "${TMPDIR:-/tmp}/zig-fetch-err.XXXXXX")"
trap 'rm -f "$err_log"' EXIT

for ((attempt = 1; attempt <= attempts; attempt++)); do
  : > "$err_log"
  if (cd "$dir" && ${bound[@]+"${bound[@]}"} "${proxy[@]}" "$zig" build --fetch=all) 2>"$err_log"; then
    cat "$err_log" >&2
    exit 0
  fi
  cat "$err_log" >&2
  echo "zig build --fetch=all in $dir failed (attempt $attempt of $attempts)" >&2
  if ((attempt < attempts)); then
    # A bounded backoff between attempts, not a poll: the next attempt is the retry.
    sleep $((backoff * attempt))
  fi
done
echo "error: zig build --fetch=all in $dir failed $attempts times" >&2
network_err=0
if grep -Eq 'server connection failed:|unable to connect to server:|ConnectionRefused|ConnectionResetByPeer|UnknownHostName|TlsInitializationFailed|TemporaryNameServerFailure|HTTP response' "$err_log"; then
  network_err=1
fi
if [[ "$mirror_only" == 1 ]]; then
  if [[ "$seed_incomplete" == 1 && "$network_err" == 1 ]]; then
    echo "next: mirror only: cache/network fetch failure — local Zig cache/mirror seed did not populate all packages, so Zig hit ConnectionRefused on the offline loopback proxy (check the seed/mirror errors above; this is not a missing license file)" >&2
  else
    echo "next: mirror only: a package above is not in scripts/ci/zig-packages.lock's mirror; run scripts/ci/zig_package_mirror.py check, and mirror it (its docstring)" >&2
  fi
elif [[ "$network_err" == 1 ]]; then
  echo "next: network/connection failure while fetching Zig packages (check the connection errors above; this is not a missing license file)" >&2
fi
exit 1
