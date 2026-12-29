#!/usr/bin/env bash
# The base's clippy target, for a cold clippy-changed slot (goal ci-min-per-pr-140).
#
#   clippy-base-seed.sh inputs              the 16-hex key of the toolchain and lockfiles (after the pinned cargo is on PATH)
#   clippy-base-seed.sh cargo-home          the CARGO_HOME the seed is built with and read under (the fleet step's)
#   clippy-base-seed.sh cargo-home-prepare  make that CARGO_HOME usable by this user and every runner user on the box;
#                                           prints it, or exits 1 with the reason on stderr
#   clippy-base-seed.sh restore TARGET      seed an empty TARGET from the base's build; any failure is a miss, exit 0
#   clippy-base-seed.sh verdict DIR BASE    the newest recorded whole-workspace clippy verdict at or before BASE into
#                                           DIR/verdict.json (else the newest); any failure is a miss, exit 0
#
# Leo, 2026-11-21: "whatever we need to cut, we cut. whatever we can reuse, we reuse."
#
# Why: 54% of fleet clippy-changed steps began on a just-created slot (median 486 s against 337 s on a reused one):
# an empty target, so every workspace crate and its build scripts (libghostty-vt's zig build, libtailscale's Go build)
# ran from nothing. Registry crates already come from sccache; the workspace does not. The seed is written only by
# cmux-tui-clippy-seed.yml on feat-cmux-next (the next-cache-writer environment), so a pull request only reads it:
#   cmux-tui-clippy-seed-deps-v2-<inputs>       dependencies only (cargo_target_strip.py)
#   cmux-tui-clippy-seed-ws-v2-<inputs>-<sha>   the workspace delta (cargo-target-delta.sh), with source mtimes
# restore puts the dependency entry in TARGET, the newest workspace delta on top, and gives every source whose bytes
# equal the base build's its recorded mtime back (scripts/ci/cargo-target-delta.sh apply), so Cargo rechecks only what
# this commit changed and its dependents. A changed file keeps a fresh mtime: correctness never rests on the seed.
#
# One CARGO_HOME for writer and reader: Cargo fingerprints a registry crate by its absolute source path
# ($CARGO_HOME/registry/src/...). The v1 seed was built under the GitHub runner's /home/runner/.cargo and read by fleet
# steps under /srv/cmux-ci/cache/cargo (the worker's shared cache dir), so every registry crate came back
# "dirty: PathToSourceChanged" (354 of 402 dirty units, fleet job bef36aa6e408b09eea39f386, 2026-11-28) and the 15-57 s
# restore bought nothing. v2 is built under the fleet's path (the seed workflow), and a reader whose CARGO_HOME is
# another path skips the restore, which could only recheck everything.
# A reused slot (a target that already holds a build) is left alone. CMUX_CLIPPY_BASE_SEED=off turns it off.
# Test: scripts/ci/tests/clippy-base-seed.test.sh.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$repo/scripts/ci"
mode="${1:-}"
# The CARGO_HOME the seed is built and read under: a fixed, checkout-independent path under /var/tmp so every elastic
# runner slot (/cache/work/elastic/w1..w32/work/cmux/cmux), container runner (/home/runner/work/cmux/cmux), and pool
# runner shares one exact CARGO_HOME string. Previously this was $repo/.build/clippy-seed-cargo-home, which differed
# across every elastic slot (e.g. w18 writer vs w23 reader): Cargo fingerprinted every registry crate by its absolute
# $CARGO_HOME/registry/src path ("dirty: PathToSourceChanged"), invalidating all ~849 units after a 160 s restore and
# forcing a 15-minute cold rebuild on PR #86795 (job 155670197192) and a 35-minute cold rebuild on the seed writer
# itself (job 155689016900). Workspace path crates and OUT_DIR are fingerprinted relatively by Cargo, so with one
# fixed CARGO_HOME, seeds hit cleanly across different checkout paths. CMUX_CLIPPY_SEED_CARGO_HOME overrides it.
seed_cargo_home="${CMUX_CLIPPY_SEED_CARGO_HOME:-/var/tmp/cmux-clippy-seed-cargo-home}"

# A box with several runner users (the Hetzner pool: runner, runner2..runner16, skills/infra/linux-runner-pool/pool.sh)
# shares one /srv. The old step made the path with sudo and chowned it to the first slot's user, so every other slot
# found it not writable and skipped the seed: job 141573963774 (a Linux host, 2026-11-30) rebuilt all 231 units in
# 12 min 26 s. So the path is made (or, when an earlier run of this step left it owned by one runner user, re-made)
# setgid and group-writable for the box's shared cache group (pool.sh adds every runner user to cmux-cache), with a
# default ACL so files cargo writes later stay group-writable whatever the umask. A path some other owner made (the
# build-fleet worker's own /srv/cmux-ci) is never taken over: it is used only if this user can already write it.
prepare_cargo_home() {
  local want="${seed_cargo_home%/}" group="${CMUX_CLIPPY_SEED_CARGO_GROUP:-cmux-cache}" g="" owner="" cur_group=""
  local -a sudo=(sudo -n)
  [[ "${CMUX_CLIPPY_SEED_NO_SUDO:-}" == 1 ]] && sudo=()
  if id -nG 2>/dev/null | tr ' ' '\n' | grep -qx -- "$group"; then g="$group"; fi
  share() {
    [[ -n "$g" ]] || return 0
    # Try without sudo first: elastic runners own $want as the runner user and do not allow passwordless sudo.
    if chgrp -R "$g" "$want" 2>/dev/null && chmod -R g+rwX "$want" 2>/dev/null \
        && find "$want" -type d -exec chmod g+s {} + 2>/dev/null; then
      if command -v setfacl >/dev/null 2>&1; then
        setfacl -R -d -m "g::rwX,m::rwX" "$want" 2>/dev/null || true
      fi
      return 0
    fi
    if (( ${#sudo[@]} == 0 )); then return 1; fi
    "${sudo[@]}" chgrp -R "$g" "$want" && "${sudo[@]}" chmod -R g+rwX "$want" \
      && "${sudo[@]}" find "$want" -type d -exec chmod g+s {} + || return 1
    if command -v setfacl >/dev/null 2>&1; then
      "${sudo[@]}" setfacl -R -d -m "g::rwX,m::rwX" "$want" 2>/dev/null || true
    fi
  }
  if [[ ! -e "$want" ]]; then
    if mkdir -p "$want" 2>/dev/null || { (( ${#sudo[@]} > 0 )) && "${sudo[@]}" install -d -o "$(id -u)" -g "$(id -g)" "$want" 2>/dev/null; }; then
      share || true
    fi
  else
    read -r owner cur_group < <(stat -c '%U %G' "$want" 2>/dev/null || echo "") || true
    if [[ -n "$g" && "$owner" =~ ^(runner[0-9]*|cmux-step)$ && "$cur_group" != "$g" ]]; then
      share || echo "clippy base seed: could not share $want with group $g" >&2
    fi
  fi
  if [[ ! -d "$want" || ! -w "$want" ]]; then
    echo "$want is not writable here (owner ${owner:-?}, shared group ${g:-none})" >&2
    return 1
  fi
  # Heal or remove any symlinked/unreadable config/credentials files that another UID cannot read.
  # On dual-use Linux hosts (e.g. owned cmux-step + pool runner sharing /var/tmp/cmux-clippy-seed-cargo-home),
  # /opt/cmux-job-start.sh writes ~/.cargo/config.toml via mktemp (0600) + mv; workflows that then run
  # `cp -n "$have/config.toml" "$want/config.toml"` preserve 0600 on open(O_CREAT, 0600), which masks
  # the directory default POSIX ACL (mask::---, effective:---) and leaves config.toml unreadable by every
  # other UID (`cargo metadata` fails with Permission denied, os error 13; job 4b436cfd19a810a91e43e84b).
  # Symlinks into a 0700 per-user ~/.cargo fail the same way.
  # Atomically replace any symlink/unreadable config.toml (or pre-populate if absent) with a clean 0664
  # regular file so existing workflows' `[[ ! -e "$want/config.toml" ]] && cp -n ...` never drop a 0600
  # per-slot config into the shared directory.
  local name path tmp
  path="$want/config.toml"
  if [[ -L "$path" || ! -e "$path" || ! -r "$path" ]]; then
    tmp="$(mktemp "$want/.config.toml.XXXXXX" 2>/dev/null)" || tmp=""
    if [[ -n "$tmp" ]]; then
      if printf '# Shared clippy-seed CARGO_HOME; per-slot settings come from env vars.\n' > "$tmp" 2>/dev/null \
          && chmod 0664 "$tmp" 2>/dev/null; then
        [[ -z "$g" ]] || chgrp "$g" "$tmp" 2>/dev/null || true
        if [[ -L "$path" || ( -e "$path" && ! -r "$path" ) ]]; then
          mv -f "$tmp" "$path" 2>/dev/null \
            || { (( ${#sudo[@]} > 0 )) && "${sudo[@]}" mv -f "$tmp" "$path" 2>/dev/null; } || true
        else
          ln "$tmp" "$path" 2>/dev/null || [[ -r "$path" ]] || mv -f "$tmp" "$path" 2>/dev/null || true
        fi
      fi
      rm -f "$tmp" 2>/dev/null || true
    fi
  elif [[ -f "$path" && -O "$path" ]]; then
    [[ -z "$g" ]] || chgrp "$g" "$path" 2>/dev/null || true
    chmod 0664 "$path" 2>/dev/null || true
  fi
  for name in config credentials.toml; do
    path="$want/$name"
    if [[ -L "$path" || ( -e "$path" && ! -r "$path" ) ]]; then
      rm -f "$path" 2>/dev/null || { (( ${#sudo[@]} > 0 )) && "${sudo[@]}" rm -f "$path" 2>/dev/null; } || true
    elif [[ -f "$path" && -O "$path" ]]; then
      [[ -z "$g" ]] || chgrp "$g" "$path" 2>/dev/null || true
      if [[ "$name" == credentials.toml ]]; then
        chmod 0640 "$path" 2>/dev/null || true
      else
        chmod 0664 "$path" 2>/dev/null || true
      fi
    fi
  done
  for name in config.toml config credentials.toml; do
    path="$want/$name"
    if [[ ( -e "$path" || -L "$path" ) && ! -r "$path" ]]; then
      echo "$path is not readable here" >&2
      return 1
    fi
  done
  echo "$want"
  return 0
}

# The resolved CARGO_HOME is part of the key: Cargo fingerprints registry crates by their absolute source path, so a
# seed built under another CARGO_HOME is a full rebuild for its readers. The 8d6cb478 seed was built under
# /home/runner/.cargo (the prepare step found the seed's CARGO_HOME not writable) yet saved under the shared key, and
# its fleet readers rebuilt 559 units each. Keyed by CARGO_HOME, such a seed is a clean miss, never a poisoned hit.
# The 8-hex key of CARGO_HOME + rustc + cargo: prefix fallbacks stay inside one env-id so a reader never wastes
# minutes restoring a seed built under a different CARGO_HOME or rustc version (which would recheck every crate).
seed_env_id() {
  local home="${CARGO_HOME:-${HOME:-}/.cargo}"
  { printf 'CARGO_HOME=%s\n' "${home%/}"; rustc -Vv; cargo -V; } | sha256sum | cut -c1-8
}

seed_inputs() {
  local home="${CARGO_HOME:-${HOME:-}/.cargo}"
  { printf 'CARGO_HOME=%s\n' "${home%/}"
    git -C "$repo" ls-files -z -- 'cmux-tui/Cargo.lock' 'cmux-tui/**/Cargo.lock' 'cmux-tui/rust-toolchain.toml' '.cargo/config.toml' \
      | (cd "$repo" && xargs -0 sha256sum)
    rustc -Vv; cargo -V; } | sha256sum | cut -c1-16
}

# A target that already holds a build: any .fingerprint directory within four levels.
target_is_warm() {
  [[ -d "$1" ]] && [[ -n "$(find "$1" -maxdepth 4 -type d -name .fingerprint -print -quit 2>/dev/null)" ]]
}

# An overlay older than CMUX_CLIPPY_SEED_STALE_MIN minutes (240; a restore takes under 2) beside the target or in this
# TMPDIR is a dead run's: a SIGKILL or a lost runner skips the EXIT trap. Only this script's own names are touched.
sweep_stale_overlays() {
  # Both homes an overlay has: beside the target (.clippy-seed-ws.*) and $TMPDIR (clippy-seed-ws.*, the fallback).
  local min="${CMUX_CLIPPY_SEED_STALE_MIN:-240}" dir
  [[ "$min" =~ ^[0-9]+$ ]] || return 0
  for dir in "${1:-}" "${TMPDIR:-/tmp}"; do
    [[ -n "$dir" && -d "$dir" ]] || continue
    find "$dir" -maxdepth 1 \( -name 'clippy-seed-ws.??????*' -o -name '.clippy-seed-ws.??????*' \) -user "$(id -u)" \
      -mmin "+$min" -exec rm -rf -- {} + 2>/dev/null || true
  done
}

restore() {
  local target="${1:-}" start=$SECONDS env_id inputs overlay stamp
  [[ -n "$target" ]] || { echo "usage: $0 restore TARGET" >&2; return 2; }
  if [[ "${CMUX_CLIPPY_BASE_SEED:-}" == off ]]; then echo "clippy base seed: off"; return 0; fi
  if target_is_warm "$target"; then echo "clippy base seed: skipped, $target already holds a build (a reused slot)"; return 0; fi
  local home="${CARGO_HOME:-${HOME:-}/.cargo}"
  if [[ "${home%/}" != "${seed_cargo_home%/}" ]]; then
    echo "clippy base seed: skipped, CARGO_HOME $home is not the seed's $seed_cargo_home (every registry crate would recheck)"
    return 0
  fi
  export CI_CACHE_R2_PUBLIC_URL="${CI_CACHE_R2_PUBLIC_URL:-https://ci-cache-next.cmux.com}"
  # The writer is a Linux X64 runner; a fleet step has no RUNNER_OS or RUNNER_ARCH.
  export CI_CACHE_R2_NAMESPACE="${CI_CACHE_R2_NAMESPACE:-Linux-X64}"
  local tc_ver=""
  tc_ver="$(rustc -Vv && cargo -V)" || { echo "clippy base seed: miss (no rustc/cargo: $?)"; return 0; }
  env_id="$({ printf 'CARGO_HOME=%s\n' "${home%/}"; printf '%s\n' "$tc_ver"; } | sha256sum | cut -c1-8)" \
    || { echo "clippy base seed: miss (no env-id: $?)"; return 0; }
  inputs="$({ printf 'CARGO_HOME=%s\n' "${home%/}"
    git -C "$repo" ls-files -z -- 'cmux-tui/Cargo.lock' 'cmux-tui/**/Cargo.lock' 'cmux-tui/rust-toolchain.toml' '.cargo/config.toml' \
      | (cd "$repo" && xargs -0 sha256sum)
    printf '%s\n' "$tc_ver"; } | sha256sum | cut -c1-16)" \
    || { echo "clippy base seed: miss (no key: $?)"; return 0; }
  # The overlay holds a whole workspace delta (11-13 GB). It was never removed: one Linux host's runner2 tmp held two,
  # 24 GB together, while the host sat at 91-100% full (2026-11-30). It goes on every exit now, a killed run's
  # included (TERM, INT, HUP exit through the EXIT trap); one a SIGKILL left behind is swept by age on the next restore.
  mkdir -p "$target"
  # The delta next to the target, on its filesystem: cargo-target-delta.sh apply hard-links it in (cp -a --link) and
  # falls back to copying every byte when that fails across filesystems. From $TMPDIR the 77,774-file delta was copied,
  # 54 s and 52 s of the 273 s and 194 s restores (compile jobs 142203384937, 142203935658, 2026-11-30).
  # The target exists (mkdir above), so cd resolves it as realpath -m did, with no GNU-only flag
  # (scripts/measure/tests/gnu-only-realpath.test.sh); a target it cannot enter falls back to $TMPDIR, as mktemp does.
  local beside sweep_pid=""
  beside="$(CDPATH='' cd -- "$target" 2>/dev/null && pwd -P)" && beside="$(dirname -- "$beside")" || beside="${TMPDIR:-/tmp}"
  overlay="$(mktemp -d "$beside/.clippy-seed-ws.XXXXXX" 2>/dev/null || mktemp -d "${TMPDIR:-/tmp}/clippy-seed-ws.XXXXXX")" || return 0
  stamp="$overlay.stamp"
  # The EXIT trap also fires after restore has returned, when its locals are gone: under set -u it printed
  # "overlay: unbound variable" at the end of every restore (fast-gates compile job 142484468710, 2026-12-01).
  # It reads the names with a default and is cleared once the overlay is removed below.
  trap '[[ -z "${overlay:-}" ]] || rm -rf -- "$overlay" "$overlay.stamp" "$overlay.stamp.list"' EXIT
  trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
  # Sweep stale overlays concurrently with the R2 restores so directory walks hide behind network I/O.
  sweep_stale_overlays "$beside" &
  sweep_pid=$!
  # Each archive has its own destination. Wait for both before applying the overlay.
  # Keep these as direct children so r2-cache can detect if this restore was killed.
  local deps_pid overlay_pid
  # Prefix fallbacks are strictly scoped to $env_id (CARGO_HOME + rustc + cargo). Never fall back to the bare
  # v2- prefix: restoring a seed from another CARGO_HOME takes ~160 s and invalidates every crate in Cargo.
  GITHUB_OUTPUT= bash "$here/r2-cache.sh" restore "$target" "cmux-tui-clippy-seed-deps-v2-$env_id-$inputs" "cmux-tui-clippy-seed-deps-v2-$env_id-" &
  deps_pid=$!
  GITHUB_OUTPUT= bash "$here/r2-cache.sh" restore "$overlay" "cmux-tui-clippy-seed-ws-v2-$env_id-$inputs-" "cmux-tui-clippy-seed-ws-v2-$env_id-$inputs-" "cmux-tui-clippy-seed-ws-v2-$env_id-" &
  overlay_pid=$!
  wait "$deps_pid" || echo "clippy base seed: dependency entry not restored"
  wait "$overlay_pid" || echo "clippy base seed: workspace delta not restored"
  [[ -z "$sweep_pid" ]] || wait "$sweep_pid" || true
  # Legacy exact-only fallback (v2-$inputs, no bare v2- prefix) bridges runs before the writer publishes $env_id keys.
  if [[ -z "$(find "$target" -mindepth 1 -print -quit 2>/dev/null)" && -z "$(find "$overlay" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    GITHUB_OUTPUT= bash "$here/r2-cache.sh" restore "$target" "cmux-tui-clippy-seed-deps-v2-$inputs" &
    deps_pid=$!
    GITHUB_OUTPUT= bash "$here/r2-cache.sh" restore "$overlay" "cmux-tui-clippy-seed-ws-v2-$inputs-" "cmux-tui-clippy-seed-ws-v2-$inputs-" &
    overlay_pid=$!
    wait "$deps_pid" || echo "clippy base seed: dependency entry not restored"
    wait "$overlay_pid" || echo "clippy base seed: workspace delta not restored"
  fi
  # x86_64-unknown-linux-gnu as the clippy job's warm target: libghostty-vt is built for baseline x86-64 (CMUX_GHOSTTY_VT_ZIG_CPU).
  local delta=""
  if [[ -n "$(find "$overlay" -mindepth 1 -print -quit 2>/dev/null)" ]] \
      && bash "$here/cargo-target-delta.sh" apply "$target" "$overlay" "$stamp" x86_64-unknown-linux-gnu; then
    delta=applied
  else
    echo "clippy base seed: delta not applied"
  fi
  rm -rf -- "$overlay" "$stamp" "$stamp.list"
  trap - EXIT TERM INT HUP
  # The seed is the base's `--workspace` resolve: cmux-tui-clippy-changed.py lints with `--workspace` over it once
  # (a `-p` subset resolves other features and rebuilt 44 crates on #48371), and consumes this marker.
  # Only with the workspace delta: on the dependencies alone `--workspace` would check every member from nothing.
  if [[ "$delta" == applied && -n "$(find "$target" -maxdepth 4 -type d -name .fingerprint -print -quit 2>/dev/null)" ]]; then
    printf '%s\n' "$inputs" > "$target/.cmux-clippy-workspace-seed"
  fi
  echo "clippy base seed: restore took $((SECONDS - start)) s into $target"
  return 0
}

# The seed's clippy step also records which members the commit it lints fails to compile
# (cmux-tui-clippy-changed.py CMUX_CLIPPY_VERDICT_OUT), under cmux-tui-clippy-verdict-v1-<sha>. clippy-changed then
# leaves out a member the change does not touch that this verdict has red, when every input the red rests on is the
# same at BASE (the verdict's commit need not be BASE: the seed runs at most every SEED_INTERVAL_MINUTES).
#
# The verdict read is the newest one at or before BASE on its first-parent line, not the newest overall: a pull
# request's base is often an hour or two behind the tip, and the newest verdict is then from after the base's red
# was fixed (green, so nothing is left out). 2026-11-29: 6 of 16 sampled base-red fleet steps read a verdict newer
# than their base (bbe4f3192df2: base b10258ae7f72 at 01:13Z red on router_socket, read bde6ea8075e4 at 03:20Z,
# green). Each candidate is one HEAD on the public URL, CMUX_CLIPPY_VERDICT_DEPTH (400) commits back, from one parallel curl;
# none found falls back to the newest (trusted_base_reds() then uses it only when it is an ancestor of BASE).
_probe_verdict_shas() { # URL SHAS -> newest sha in SHAS order with a 200 on .tar.zst or .tar.gz
  local url="$1" shas="$2"
  [[ -n "$shas" ]] || return 0
  # One curl, its HEADs in parallel over one connection; the first sha in first-parent order that has one wins.
  # r2-cache.sh save packs .tar.zst where zstd is installed, else .tar.gz: ask for both.
  printf '%s\n' "$shas" \
    | sed -e "s|.*|url = \"$url&.tar.zst\"|" -e "p" -e "s|\.tar\.zst\"$|.tar.gz\"|" \
    | curl -sI --parallel --parallel-max 64 --connect-timeout 5 --max-time 20 -o /dev/null \
        -w '%{http_code} %{url_effective}\n' --config - 2>/dev/null \
    | awk -v pre="$url" '$1 == 200 { sub(".*" pre, "", $2); sub("[.]tar[.](zst|gz)$", "", $2); print $2 }' \
    | grep -Fx -f - <(printf '%s\n' "$shas") | head -n 1
}

verdict_key_for() { # BASE: the key of the newest recorded verdict at or before BASE, or nothing
  local base="$1" depth="${CMUX_CLIPPY_VERDICT_DEPTH:-400}" fast_depth="${CMUX_CLIPPY_VERDICT_FAST_DEPTH:-32}"
  local url shas fast rest found=""
  [[ -n "$base" ]] || return 0
  url="${CI_CACHE_R2_PUBLIC_URL%/}/v1/$CI_CACHE_R2_NAMESPACE/objects/cmux-tui-clippy-verdict-v1-"
  shas="$(git -C "$repo" rev-list --first-parent -n "$depth" "$base" 2>/dev/null)" || return 0
  [[ -n "$shas" ]] || return 0
  # Probe the newest fast_depth commits first (one 64-way parallel wave) before falling back to deeper commits,
  # avoiding 800 HEAD requests on every run when a recent verdict exists while preserving exact first-parent order.
  if [[ "$fast_depth" =~ ^[1-9][0-9]*$ ]] && (( fast_depth < depth )); then
    fast="$(printf '%s\n' "$shas" | head -n "$fast_depth")"
    found="$(_probe_verdict_shas "$url" "$fast")"
    if [[ -z "$found" ]]; then
      rest="$(printf '%s\n' "$shas" | tail -n "+$((fast_depth + 1))")"
      [[ -z "$rest" ]] || found="$(_probe_verdict_shas "$url" "$rest")"
    fi
  else
    found="$(_probe_verdict_shas "$url" "$shas")"
  fi
  [[ -n "$found" ]] && echo "cmux-tui-clippy-verdict-v1-$found"
  return 0
}

verdict() {
  local dir="${1:-}" base="${2:-}" key
  [[ -n "$dir" ]] || { echo "usage: $0 verdict DIR BASE" >&2; return 2; }
  if [[ "${CMUX_CLIPPY_BASE_VERDICT:-}" == off ]]; then echo "clippy base verdict: off"; return 0; fi
  export CI_CACHE_R2_PUBLIC_URL="${CI_CACHE_R2_PUBLIC_URL:-https://ci-cache-next.cmux.com}"
  export CI_CACHE_R2_NAMESPACE="${CI_CACHE_R2_NAMESPACE:-Linux-X64}"
  key="$(verdict_key_for "$base")"
  [[ -n "$key" ]] && echo "clippy base verdict: the newest at or before ${base:0:12} is ${key#cmux-tui-clippy-verdict-v1-}"
  bash "$here/r2-cache.sh" restore "$dir" "${key:-cmux-tui-clippy-verdict-v1-${base:-none}}" "cmux-tui-clippy-verdict-v1-" \
    || echo "clippy base verdict: not restored"
  if [[ -s "$dir/verdict.json" ]]; then
    echo "clippy base verdict: $(head -c 400 "$dir/verdict.json" | tr -d '\n' | cut -c1-200)"
  else
    echo "clippy base verdict: none recorded"
  fi
  return 0
}

case "$mode" in
  env-id) seed_env_id ;;
  inputs) seed_inputs ;;
  cargo-home) echo "$seed_cargo_home" ;;
  cargo-home-prepare) prepare_cargo_home ;;
  restore) shift; restore "$@" ;;
  verdict) shift; verdict "$@" ;;
  *) echo "usage: $0 env-id | inputs | cargo-home | cargo-home-prepare | restore TARGET | verdict DIR BASE" >&2; exit 2 ;;
esac
