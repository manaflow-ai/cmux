#!/usr/bin/env bash
# toolchain-r2.sh restore|seed node VERSION | bun VERSION | go VERSION | rust [TOOLCHAIN_FILE]
# toolchain-r2.sh key rust [TOOLCHAIN_FILE] prints namespace/key without contacting the cache.
#
# The pinned Node, Bun, Go and Rust toolchains, kept in the CI cache bucket (r2-cache.sh) so a Freestyle runner
# installs them from the bucket instead of nodejs.org, github.com and static.rust-lang.org. Same shape as
# zig-tarball-r2.sh. Node, Bun and Go also restore on macOS (the nightly Macs), Rust on Linux only.
#
# Why: Freestyle runners read those hosts at about 0.3-1 MB/s. Over 24 h on 2026-11-23 the measured install
# steps took (p50 / p90 s): Setup Node 190 / 697, Setup Bun 96 / 580, Set up pinned Rust 522 / 1357,
# Set up pinned cmux-tui Rust 377 / 1445, about 14,000 runner minutes a day. On the self-hosted nightly Macs
# github.com refuses setup-bun's anonymous release download outright (403, runs 45765712386 and 45756842046 on
# 2026-11-26); their restore steps set TOOLCHAIN_R2_ALL=1 so setup-bun finds Bun in place and reads nothing.
#
# restore: runs only on a Freestyle or self-hosted runner (RUNNER_NAME fsr-*, RUNNER_ENVIRONMENT self-hosted;
#   TOOLCHAIN_R2_ALL=1 runs anywhere) that lacks
#   the exact version, and puts it where the real installer looks first, so the installer then downloads
#   nothing: node in RUNNER_TOOL_CACHE/node/VERSION/ARCH (actions/setup-node), bun at ~/.bun/bin/bun
#   (oven-sh/setup-bun), go in RUNNER_TOOL_CACHE/go/VERSION/ARCH (actions/setup-go), rust in RUSTUP_HOME/toolchains (rustup toolchain install). Node, Bun and Go archives are
#   the upstream ones and must match scripts/ci/toolchain-archives.sha256; the Rust toolchain must run and
#   report the pinned version. Every error is a miss and exits 0: the upstream installer still runs and
#   still works.
# seed: when the bucket has no copy, download from upstream (node, bun and go: checked against the pins file),
#   and save with the bucket's write credentials. `seed all` seeds every Node, Bun and Go pin, each into its own
#   platform's namespace (macOS-ARM64 for a darwin-arm64 archive: verified bytes, nothing runs them, so the
#   Linux seeder fills the Macs' keys too), and this runner's Rust.
# TOOLCHAIN_R2_RUST_TARGETS optionally sets the space-separated extra Rust targets for both seed and restore.
#   A non-empty set uses a separate key and requires libstd for every target before accepting the bundle.
#
# TOOLCHAIN_R2_URL is the bucket's public URL (default https://ci-cache-next.cmux.com under GitHub Actions;
# empty turns it off).
set -euo pipefail

mode="${1:-}"
kind="${2:-}"
version="${3:-}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
r2_cache="$root/scripts/ci/r2-cache.sh"
toolchain_prism="$root/scripts/ci/toolchain_prism_cache.py"
pins="${TOOLCHAIN_PINS_FILE:-$root/scripts/ci/toolchain-archives.sha256}"
if [[ "$mode" == key && "$kind" != rust ]]; then
  echo "usage: toolchain-r2.sh key rust [TOOLCHAIN_FILE]" >&2
  exit 2
fi
if [[ "$mode" != restore && "$mode" != seed && "$mode" != key ]] || [[ "$kind" != node && "$kind" != bun && "$kind" != go && "$kind" != rust && "$kind" != all ]] \
    || { [[ "$kind" == node || "$kind" == bun || "$kind" == go ]] && [[ -z "$version" ]]; }; then
  echo "usage: toolchain-r2.sh restore|seed node VERSION | bun VERSION | go VERSION | rust [TOOLCHAIN_FILE]; key rust [TOOLCHAIN_FILE]" >&2
  exit 2
fi
[[ "$kind" == all && "$mode" == seed ]] || [[ "$kind" != all ]] || { echo "toolchain-r2: all is for seed" >&2; exit 2; }

url="${TOOLCHAIN_R2_URL-}"
if [[ -z "${TOOLCHAIN_R2_URL+set}" && "${GITHUB_ACTIONS:-}" == true ]]; then
  url=https://ci-cache-next.cmux.com
fi
namespace="${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}"
say() { echo "toolchain-r2: $*"; }

# bun answers "error: EACCES accessing temporary directory. set $BUN_TMPDIR or $BUN_INSTALL" when the system temp
# dir is not writable to the runner user: 6 of 22 gallery-health shards of batch run 46058976708 (a Linux host,
# -1-21, -1-25, -2-16, -2-19, -2-23; 11-27 20:17Z) failed at their first bun install so, and the bisect's probes
# chased those legs. Every bun step after this one gets a temp dir under the runner's own $RUNNER_TEMP, which it
# owns, on every runner and before any early exit below (scripts/cmux-next/build-web-bundles.sh and
# fast_gate_webviews_checks.py fixed it for themselves alone).
bun_tmpdir() {
  [[ -z "${BUN_TMPDIR:-}" && -n "${RUNNER_TEMP:-}" && -n "${GITHUB_ENV:-}" ]] || return 0
  mkdir -p "$RUNNER_TEMP/bun-tmp" 2>/dev/null && [[ -w "$RUNNER_TEMP/bun-tmp" ]] || return 0
  echo "BUN_TMPDIR=$RUNNER_TEMP/bun-tmp" >> "$GITHUB_ENV"
  say "BUN_TMPDIR=$RUNNER_TEMP/bun-tmp for the job's bun steps"
}

[[ "$mode" != restore || "$kind" != bun ]] || bun_tmpdir

# setup-bun runs mkdirSync("$HOME/.bun/bin", {recursive: true}) and fails the job on anything but EEXIST. On a
# Mac whose ~/.bun (or ~/.bun/bin) is a link to a directory that is gone, that mkdir answers ENOENT: action
# exports (Mac) of base autofix run 46214877420 (a cloud Mac, 11-29 03:05Z) failed so with
# "ENOENT: no such file or directory, mkdir '/Users/ec2-user/.bun/bin'" while rustup installed into the same
# HOME a step earlier. Make the directory setup-bun wants before it runs: a dangling link gets its target back
# (nothing is removed; the link may be another runner instance's), and what still cannot be made is named.
bun_home_dir() {
  local d="$HOME/.bun/bin" p t
  mkdir -p "$d" 2>/dev/null && return 0
  for p in "$HOME/.bun" "$d"; do
    if [[ -L "$p" && ! -e "$p" ]]; then
      t="$(readlink "$p")"
      [[ "$t" == /* ]] || t="$(dirname "$p")/$t"
      mkdir -p "$t" 2>/dev/null && say "$p linked to $t, which was gone; made it again"
    fi
  done
  mkdir -p "$d" 2>/dev/null && return 0
  echo "::warning title=toolchain-r2::$d cannot be made, so setup-bun will fail: $(ls -ld "$HOME/.bun" "$d" 2>&1 | tr '\n' ';')"
}
[[ "$mode" != restore || "$kind" != bun || -z "${HOME:-}" ]] || bun_home_dir
scratch=()
trap 'for d in ${scratch[@]+"${scratch[@]}"}; do rm -rf "$d"; done' EXIT

# restore bun, on any runner (Macs too): the minis share ~/.bun between runner instances and other jobs leave
# another bun there (a fleet mini, 11-26 07:00Z: ~/.bun/bin/bun was 1.4.5), so setup-bun downloaded 1.4.4 from
# github.com and failed the nightly on a 403 (run 45771452504). Keep each version seen at ~/.bun/bin/bun in a
# version-keyed store and put the pinned one back first, so setup-bun downloads nothing.
bun_store_dir="${TOOLCHAIN_BUN_STORE:-$HOME/.cache/cmux-toolchains/bun}"
bun_store_keep() { # BIN: keep a copy of BIN under its own version
  local b="$1" v
  v="$("$b" --version 2>/dev/null)" || return 0
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  [[ -x "$bun_store_dir/$v/bun" ]] && return 0
  mkdir -p "$bun_store_dir/$v" && cp "$b" "$bun_store_dir/$v/bun.tmp.$$" && mv -f "$bun_store_dir/$v/bun.tmp.$$" "$bun_store_dir/$v/bun" \
    && say "kept bun $v in $bun_store_dir/$v" || true
}
if [[ "$mode" == restore && "$kind" == bun ]]; then
  shared_bun="$HOME/.bun/bin/bun"
  [[ -x "$shared_bun" ]] && bun_store_keep "$shared_bun"
  if [[ -x "$shared_bun" && "$("$shared_bun" --version 2>/dev/null)" == "$version" ]]; then
    say "bun $version is at $shared_bun"; exit 0
  fi
  if [[ -x "$bun_store_dir/$version/bun" && "$("$bun_store_dir/$version/bun" --version 2>/dev/null)" == "$version" ]]; then
    mkdir -p "$(dirname "$shared_bun")"
    if cp "$bun_store_dir/$version/bun" "$shared_bun.tmp.$$" && mv -f "$shared_bun.tmp.$$" "$shared_bun"; then
      say "bun $version put back at $shared_bun from $bun_store_dir/$version (no download)"; exit 0
    fi
  fi
fi

if [[ "$mode" == restore ]]; then
  if [[ -z "$url" && "$kind" != go ]]; then say "no cache URL; nothing to restore"; exit 0; fi
  # Self-hosted runners (the glaeda Macs) restore too: their setup-node reads the node manifest through the
  # GitHub App installation's shared API quota, and run 46245088990 failed Setup Node on "API rate limit
  # exceeded for installation" when the direct nodejs.org fallback failed as well.
  case "${RUNNER_NAME:-}" in
    fsr-*) ;;
    *) [[ "${TOOLCHAIN_R2_ALL:-}" == 1 || "${RUNNER_ENVIRONMENT:-}" == self-hosted ]] \
         || { say "not a Freestyle or self-hosted runner; the installer is left alone"; exit 0; } ;;
  esac
fi

case "$(uname -s)" in
  Linux) plat=linux ;;
  Darwin) plat=darwin ;;
  *) say "Linux and macOS only"; exit 0 ;;
esac
case "$(uname -m)" in
  x86_64) node_arch=x64 bun_arch=x64 go_arch=amd64 triple=x86_64-unknown-linux-gnu ;;
  aarch64 | arm64) node_arch=arm64 bun_arch=aarch64 go_arch=arm64 triple=aarch64-unknown-linux-gnu ;;
  *) say "unsupported arch $(uname -m)"; exit 0 ;;
esac
if [[ "$plat" == darwin && "$kind" == rust ]]; then say "Rust is Linux only"; exit 0; fi

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{ print $1 }'
  else shasum -a 256 "$1" | awk '{ print $1 }'; fi
}
pin_of() { awk -v f="$1" '$1 !~ /^#/ && $2 == f { print $1 }' "$pins"; }
r2() { # NAMESPACE restore|save DIR KEY
  local ns="$1"; shift
  CI_CACHE_R2_PUBLIC_URL="$url" CI_CACHE_R2_NAMESPACE="$ns" GITHUB_OUTPUT='' bash "$r2_cache" "$@"
}
toolchain_prism_restore_archive() { # NAMESPACE KEY NAME SHA256 DEST
  [[ -f "$toolchain_prism" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -I "$toolchain_prism" restore-archive \
    --namespace "$1" --key "$2" --name "$3" --sha256 "$4" --dest "$5" --url "$url" >/dev/null 2>&1
}
toolchain_prism_store_archive() { # NAMESPACE KEY NAME SHA256 SRC
  [[ -f "$toolchain_prism" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -I "$toolchain_prism" store-archive \
    --namespace "$1" --key "$2" --name "$3" --sha256 "$4" --src "$5" --url "$url" >/dev/null 2>&1 || true
}
toolchain_prism_restore_tree() { # NAMESPACE KEY RUST_NAME DEST
  [[ -f "$toolchain_prism" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -I "$toolchain_prism" restore-tree \
    --namespace "$1" --key "$2" --rust-name "$3" --dest "$4" --url "$url" >/dev/null 2>&1
}
toolchain_prism_store_tree() { # NAMESPACE KEY RUST_NAME SRC
  [[ -f "$toolchain_prism" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -I "$toolchain_prism" store-tree \
    --namespace "$1" --key "$2" --rust-name "$3" --src "$4" --url "$url" >/dev/null 2>&1 || true
}
key_held() { # NAMESPACE KEY
  local extension
  for extension in tar.zst tar.gz; do
    curl --fail --silent --head --location --connect-timeout 15 --max-time 60 \
      "${url%/}/v1/$1/objects/$2.$extension" >/dev/null && return 0
  done
  return 1
}
need_write() {
  local var
  for var in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY CI_CACHE_R2_ENDPOINT CI_CACHE_R2_BUCKET; do
    [[ -n "${!var:-}" ]] || { echo "toolchain-r2: seed needs $var (the bucket's write credentials)" >&2; exit 2; }
  done
}

archive_name() { # KIND VERSION: this runner's archive
  case "$1" in
    node) echo "node-v$2-$plat-$node_arch.tar.gz" ;;
    bun) echo "bun-v$2-$plat-$bun_arch.zip" ;;
    go) echo "go$2.$plat-$go_arch.tar.gz" ;;
  esac
}
archive_key() { # ARCHIVE-NAME -> key; the pin's prefix moves the key when the pin moves
  echo "toolchain-$1-$(pin_of "$1" | cut -c1-16)"
}
archive_namespace() { # ARCHIVE-NAME -> the r2-cache.sh namespace (RUNNER_OS-RUNNER_ARCH) of the platform it is for
  case "$1" in
    *-linux-x64.* | go*.linux-amd64.*) echo Linux-X64 ;;
    *-linux-arm64.* | *-linux-aarch64.* | go*.linux-arm64.*) echo Linux-ARM64 ;;
    *-darwin-x64.* | go*.darwin-amd64.*) echo macOS-X64 ;;
    *-darwin-arm64.* | *-darwin-aarch64.* | go*.darwin-arm64.*) echo macOS-ARM64 ;;
    *) return 1 ;;
  esac
}
upstream_url() { # ARCHIVE-NAME
  local v="${1#*-v}"; v="${v%%-*}"
  case "$1" in
    node-v*) echo "https://nodejs.org/dist/v$v/$1" ;;
    go*.tar.gz) echo "https://go.dev/dl/$1" ;;
    bun-v*) echo "https://github.com/oven-sh/bun/releases/download/bun-v$v/bun-${1#bun-v"$v"-}" ;;
  esac
}

# Rust: the pinned channel, profile and components of the toolchain file.
rust_pin() {
  local file="${1:-$root/cmux-tui/rust-toolchain.toml}"
  channel="$(sed -n 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -1)"
  profile="$(sed -n 's/^[[:space:]]*profile[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -1)"
  components="$(sed -n 's/^[[:space:]]*components[[:space:]]*=[[:space:]]*\[\([^]]*\)\].*/\1/p' "$file" | head -1 | tr -d '" ' | tr ',' ' ')"
  [[ -n "$channel" && -n "$profile" ]] || { say "no channel and profile in $file"; return 1; }
  rust_name="$channel-$triple"
  rust_key="toolchain-rust-$rust_name-$profile-$(echo "$components" | tr ' ' '-')-v1"
  rust_targets=()
  if [[ -n "${TOOLCHAIN_R2_RUST_TARGETS:-}" ]]; then
    local target target_set target_hash
    [[ "$TOOLCHAIN_R2_RUST_TARGETS" =~ ^[a-z0-9_\ -]+$ ]] || { say "invalid Rust target list"; return 1; }
    read -r -a rust_targets < <(printf '%s\n' "$TOOLCHAIN_R2_RUST_TARGETS")
    for target in "${rust_targets[@]}"; do
      [[ "$target" =~ ^[a-z0-9][a-z0-9_-]*-[a-z0-9_-]+$ ]] || { say "invalid Rust target: $target"; return 1; }
    done
    if (( ${#rust_targets[@]} )); then
      target_set="$(printf '%s\n' "${rust_targets[@]}" | LC_ALL=C sort -u)"
      rust_targets=()
      while IFS= read -r target; do
        rust_targets+=("$target")
      done < <(printf '%s\n' "$target_set")
      target_hash="$(printf '%s\n' "$target_set" | sha256sum)"
      rust_key="${rust_key%-v1}-targets-${target_hash:0:32}-v2"
    fi
  fi
}

restore_node() {
  local ver="$version" tool name work dir expected stage
  [[ -n "${RUNNER_TOOL_CACHE:-}" ]] || { say "no RUNNER_TOOL_CACHE"; return 0; }
  tool="$RUNNER_TOOL_CACHE/node/$ver/$node_arch"
  if [[ -f "$tool.complete" ]]; then say "node $ver is in the tool cache"; return 0; fi
  name="$(archive_name node "$ver")"
  expected="$(pin_of "$name")"
  [[ -n "$expected" ]] || { say "no pin for $name; setup-node downloads it"; return 0; }
  work="$(mktemp -d)"; scratch+=("$work")
  [[ -n "$url" ]] || { say "no cache URL; nothing to restore"; return 0; }
  restore_archive "$name" "$work" || return 0
  mkdir -p "$(dirname "$tool")"
  stage="$(mktemp -d "$tool.XXXXXX")"; scratch+=("$stage")
  if { if command -v pigz >/dev/null 2>&1; then pigz -dc "$work/$name" | tar -xf - -C "$stage" --strip-components=1; else tar -xzf "$work/$name" -C "$stage" --strip-components=1; fi; } && [[ "$("$stage/bin/node" --version 2>/dev/null)" == "v$ver" ]]; then
    rm -rf "$tool"
    mv "$stage" "$tool" && touch "$tool.complete" && say "node $ver restored into $tool"
  else
    say "the copy of $name did not unpack to node v$ver; setup-node downloads it"
  fi
  rm -rf "$stage"
}

go_store_dir="${TOOLCHAIN_GO_STORE:-$HOME/.cache/cmux-toolchains/go}"
go_resident_dir="${TOOLCHAIN_RESIDENT_GO_ROOT:-/Users/Shared/cmux-toolchain-store/tools}"

go_modcache_env() {
  [[ -z "${GOMODCACHE:-}" && -n "${HOME:-}" && -n "${GITHUB_ENV:-}" ]] || return 0
  local modcache="${TOOLCHAIN_GO_MODCACHE:-$HOME/.cache/cmux-toolchains/gomodcache}"
  mkdir -p "$modcache" 2>/dev/null && [[ -w "$modcache" ]] || return 0
  echo "GOMODCACHE=$modcache" >> "$GITHUB_ENV"
  say "GOMODCACHE=$modcache for Go module reuse"
}

clone_or_copy_tree() { # SRC DEST (DEST must not exist)
  local src="$1" dest="$2"
  if [[ -f "$root/scripts/ci/apfs_clone.py" ]] && python3 -I "$root/scripts/ci/apfs_clone.py" "$src" "$dest" 2>/dev/null; then
    return 0
  fi
  cp -R "$src" "$dest"
}

install_go_stage() { # STAGE DEST VER
  local stage="$1" dest="$2" ver="$3"
  if python3 -I - "$stage" "$dest" <<'PYINSTALL'
import os, sys
stage, dest = sys.argv[1:]
if os.path.lexists(dest):
    raise SystemExit(1)
os.rename(stage, dest)
PYINSTALL
  then
    touch "$dest.complete" && return 0
  fi
  return 1
}

go_has_module_defaults() {
  local defaults="$1/go.env"
  [[ -f "$defaults" ]] &&
    grep -Eq '^GOPROXY=[^[:space:]]' "$defaults" &&
    grep -Eq '^GOSUMDB=[^[:space:]]' "$defaults"
}

# A Go folder can lose files and still answer `go version`: an age sweep of ~/.cache took every file but bin/go, and
# left the folders (a CI Mac, 12-23).
go_is_whole() {
  go_has_module_defaults "$1" && compgen -G "$1/src/runtime/*.go" >/dev/null
}

go_is_sound() { # DIR EXPECTED_VERSION_LINE
  go_is_whole "$1" && [[ "$(GOTOOLCHAIN=local GOROOT="$1" "$1/bin/go" version 2>/dev/null)" == "$2" ]]
}

path_id() { # which folder is at PATH now; nothing when there is none
  python3 -I -c 'import os, sys; s = os.lstat(sys.argv[1]); print(s.st_dev, s.st_ino, s.st_ctime_ns)' "$1" 2>/dev/null || true
}

save_go_store() { # TOOL ENTRY EXPECTED_VERSION_LINE ASIDE: keep a copy of TOOL as the host's store entry
  local tool="$1" entry="$2" expected="$3" aside="$4" half stage="$2.stage.$$"
  # A whole entry stays. One that lost files goes aside, but only the very folder judged here: another runner of this
  # Mac may put a good one there meanwhile.
  half="$(path_id "$entry")"
  if [[ -n "$half" ]] && go_is_sound "$entry" "$expected"; then return 0; fi
  mkdir -p "$(dirname "$entry")" "$(dirname "$aside")" 2>/dev/null || return 0
  rm -rf "$stage"
  scratch+=("$stage")
  if clone_or_copy_tree "$tool" "$stage" 2>/dev/null && go_is_sound "$stage" "$expected"; then
    python3 -I - "$stage" "$entry" "$aside" "$half" <<'PYSAVE' || say "the local Go store entry could not be saved"
import fcntl, os, shutil, sys
stage, entry, aside, half = sys.argv[1:]
with open(os.path.dirname(aside) + ".lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)  # held for renames only, and let go if this process dies
    try:
        s = os.lstat(entry)
    except FileNotFoundError:
        pass
    else:
        if f"{s.st_dev} {s.st_ino} {s.st_ctime_ns}" != half:
            sys.exit(0)  # another runner's entry
        shutil.rmtree(aside, ignore_errors=True)
        os.rename(entry, aside)
    os.rename(stage, entry)
PYSAVE
  fi
  rm -rf "$stage"
}

restore_go() {
  local ver="$version" name tool stage work cand store_entry expected
  # Allow passing a go.mod path directly (reads exact `toolchain goX.Y.Z` or `go X.Y.Z`).
  if [[ -f "$ver" ]]; then
    ver="$(awk '/^toolchain go/{sub(/^toolchain go/, ""); t=$0} /^go [0-9]/{g=$2} END{print (t != "" ? t : g)}' "$ver")"
  fi
  # setup-go accepts version ranges; the cache accepts only an exact checked-in archive pin.
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { say "Go version is not an exact pin; setup-go downloads it"; return 0; }
  go_modcache_env
  [[ -n "${RUNNER_TOOL_CACHE:-}" ]] || { say "no RUNNER_TOOL_CACHE"; return 0; }
  tool="$RUNNER_TOOL_CACHE/go/$ver/$node_arch"
  if [[ -f "$tool.complete" ]]; then
    if go_is_whole "$tool"; then say "Go $ver is in the tool cache"; return 0; fi
    # setup-go takes any entry with a .complete, so this one goes first; the last husk of a version is kept to look at.
    local aside="$RUNNER_TOOL_CACHE/.set-aside/go-$ver-$node_arch"
    if rm -rf "$aside" && mkdir -p "$aside" && mv "$tool.complete" "$aside/" && mv "$tool" "$aside/"; then
      say "Go $ver tool cache lacks go.env's module defaults or its sources; set aside in $aside"
    else
      say "Go $ver tool cache lacks files and could not be set aside; leaving it to setup-go"
      return 0
    fi
  fi
  if [[ -e "$tool" || -L "$tool" ]]; then say "Go $ver has an incomplete cache entry; leaving it to setup-go"; return 0; fi
  expected="go version go$ver $plat/$go_arch"
  # Fast path: reuse a verified resident or persistent host-local Go store via APFS clonefile (0 network I/O).
  store_entry="$go_store_dir/$ver/$node_arch"
  for cand in "$store_entry" "$go_resident_dir/go-$ver"; do
    [[ -x "$cand/bin/go" ]] || continue
    # The version probe succeeds even if go.env was lost from the local copy.
    if ! go_is_whole "$cand"; then
      say "skipping local Go $ver at $cand: it lacks go.env's module defaults or its sources"
      continue
    fi
    if go_is_sound "$cand" "$expected"; then
      mkdir -p "$(dirname "$tool")" || return 0
      stage="$tool.local.$$"
      rm -rf "$stage"
      scratch+=("$stage")
      # The copy is judged too: a cleaner may take the store away while it is read.
      if clone_or_copy_tree "$cand" "$stage" && go_is_sound "$stage" "$expected"; then
        if install_go_stage "$stage" "$tool" "$ver"; then
          say "Go $ver restored into $tool from local store $cand"
          return 0
        fi
        say "Go cache entry appeared during local restoration; leaving it to setup-go"
        return 0
      fi
      say "the copy of local Go $ver from $cand lacks files; trying the next source"
      rm -rf "$stage"
    fi
  done
  name="$(archive_name go "$ver")"
  [[ -n "$(pin_of "$name")" ]] || { say "no pin for $name; setup-go downloads it"; return 0; }
  work="$(mktemp -d)"; scratch+=("$work")
  restore_archive "$name" "$work" || return 0
  mkdir -p "$(dirname "$tool")" || return 0
  stage="$(mktemp -d "$tool.XXXXXX")"; scratch+=("$stage")
  if { if command -v pigz >/dev/null 2>&1; then pigz -dc "$work/$name" | tar -xf - -C "$stage" --strip-components=1; else tar -xzf "$work/$name" -C "$stage" --strip-components=1; fi; } &&
      go_is_sound "$stage" "$expected"; then
    # Each runner's tool cache is local to that runner. If an installer filled the path meanwhile,
    # leave it in place; a checked archive should never overwrite the other install.
    if install_go_stage "$stage" "$tool" "$ver"; then
      say "Go $ver restored into $tool"
      # Persist into the host-local store so subsequent jobs on this runner skip R2/network entirely.
      save_go_store "$tool" "$store_entry" "$expected" "$go_store_dir/.set-aside/go-$ver-$node_arch"
    else
      say "Go cache entry appeared during restoration; leaving it to setup-go"
    fi
  else
    say "the copy of $name did not unpack to Go $ver for $plat/$go_arch; setup-go downloads it"
  fi
}

restore_archive() { # NAME WORKDIR: fills WORKDIR/NAME with the bucket's copy when it matches its pin
  local name="$1" work="$2" t0 got ns key expected
  t0="$(date +%s)"
  ns="$(archive_namespace "$name")"
  key="$(archive_key "$name")"
  expected="$(pin_of "$name")"
  mkdir -p "$work/get"
  if toolchain_prism_restore_archive "$ns" "$key" "$name" "$expected" "$work/get"; then
    if [[ -f "$work/get/$name" ]] && [[ "$(sha256_of "$work/get/$name")" == "$expected" ]]; then
      mv "$work/get/$name" "$work/$name"
      say "fetched $name from prism-cas in $(( $(date +%s) - t0 )) s, sha256 matches the pin"
      return 0
    fi
    rm -rf "$work/get"
    mkdir -p "$work/get"
  fi
  r2 "$ns" restore "$work/get" "$key" >/dev/null 2>&1 || true
  if [[ ! -f "$work/get/$name" ]]; then say "no cached $name; the installer downloads it"; return 1; fi
  got="$(sha256_of "$work/get/$name")"
  if [[ "$got" != "$expected" ]]; then say "the cached $name does not match its pin; discarded"; return 1; fi
  toolchain_prism_store_archive "$ns" "$key" "$name" "$expected" "$work/get"
  mv "$work/get/$name" "$work/$name"
  say "fetched $name in $(( $(date +%s) - t0 )) s, sha256 matches the pin"
}

restore_bun() {
  local ver="$version" bin="$HOME/.bun/bin/bun" name work expected
  if [[ -x "$bin" && "$("$bin" --version 2>/dev/null)" == "$ver" ]]; then say "bun $ver is at $bin"; return 0; fi
  name="$(archive_name bun "$ver")"
  [[ -n "$(pin_of "$name")" ]] || { say "no pin for $name; setup-bun downloads it"; return 0; }
  work="$(mktemp -d)"; scratch+=("$work")
  restore_archive "$name" "$work" || return 0
  python3 -I - "$work/$name" "$work/out" <<'PY' || { say "the copy of $name would not unpack; setup-bun downloads it"; return 0; }
import sys, zipfile, os
z = zipfile.ZipFile(sys.argv[1])
members = [m for m in z.namelist() if m.endswith("/bun") and m.count("/") == 1]
if len(members) != 1:
    raise SystemExit("no bun in the zip")
os.makedirs(sys.argv[2])
with z.open(members[0]) as src, open(os.path.join(sys.argv[2], "bun"), "wb") as dst:
    dst.write(src.read())
PY
  chmod 755 "$work/out/bun"
  if [[ "$("$work/out/bun" --version 2>/dev/null)" != "$ver" ]]; then say "the copy of $name is not bun $ver; setup-bun downloads it"; return 0; fi
  mkdir -p "$(dirname "$bin")"
  cp "$work/out/bun" "$bin.tmp.$$" && mv -f "$bin.tmp.$$" "$bin" && say "bun $ver restored to $bin" && bun_store_keep "$bin"
}

rust_has_targets() {
  local dir="$1" target
  for target in "${rust_targets[@]}"; do
    compgen -G "$dir/lib/rustlib/$target/lib/libstd-*.rlib" >/dev/null || return 1
  done
}

restore_rust() {
  local rustup_home="${RUSTUP_HOME:-$HOME/.rustup}" work t0 f
  rust_pin "${version:-}" || return 0
  if [[ -x "$rustup_home/toolchains/$rust_name/bin/rustc" ]] && [[ "$("$rustup_home/toolchains/$rust_name/bin/rustc" --version 2>/dev/null)" == "rustc $channel "* ]] \
    && rust_has_targets "$rustup_home/toolchains/$rust_name"; then
    say "Rust $channel is installed"; return 0
  fi
  if (( ${#rust_targets[@]} )) && [[ -e "$rustup_home/toolchains/$rust_name" || -L "$rustup_home/toolchains/$rust_name" ]]; then
    say "Rust $channel already occupies its toolchain directory; not replacing it with $rust_key"
    return 0
  fi
  t0="$(date +%s)"
  work="$(mktemp -d)"; scratch+=("$work")
  local from_prism=0
  if toolchain_prism_restore_tree "$namespace" "$rust_key" "$rust_name" "$work/get"; then
    if [[ -x "$work/get/toolchains/$rust_name/bin/rustc" ]] \
      && [[ "$("$work/get/toolchains/$rust_name/bin/rustc" --version 2>/dev/null)" == "rustc $channel "* ]] \
      && rust_has_targets "$work/get/toolchains/$rust_name"; then
      from_prism=1
    else
      rm -rf "$work/get"
    fi
  fi
  if (( ! from_prism )); then
    r2 "$namespace" restore "$work/get" "$rust_key" >/dev/null 2>&1 || true
    if [[ ! -x "$work/get/toolchains/$rust_name/bin/rustc" ]]; then say "no cached $rust_key; rustup downloads it"; return 0; fi
    if [[ "$("$work/get/toolchains/$rust_name/bin/rustc" --version 2>/dev/null)" != "rustc $channel "* ]]; then
      say "the cached $rust_key does not run as Rust $channel; discarded"; return 0
    fi
    if ! rust_has_targets "$work/get/toolchains/$rust_name"; then
      say "the cached $rust_key lacks requested Rust targets; discarded"; return 0
    fi
    toolchain_prism_store_tree "$namespace" "$rust_key" "$rust_name" "$work/get"
  fi
  mkdir -p "$rustup_home/toolchains" "$rustup_home/update-hashes"
  if (( ${#rust_targets[@]} )); then
    # Linux only here. Do not replace a toolchain installed in parallel after our first local check.
    local move_status=0
    mv -T -n "$work/get/toolchains/$rust_name" "$rustup_home/toolchains/$rust_name" || move_status=$?
    # GNU mv versions differ in the exit status of a skipped no-clobber
    # move. If a competitor installed the destination and our source still
    # exists, leave its toolchain and metadata alone on either exit status.
    if [[ -e "$work/get/toolchains/$rust_name" || -L "$work/get/toolchains/$rust_name" ]]; then
      if [[ -e "$rustup_home/toolchains/$rust_name" || -L "$rustup_home/toolchains/$rust_name" ]]; then
        say "another installer populated Rust $channel during restore"; return 0
      fi
      say "could not install cached Rust $channel; rustup will install it"; return 0
    fi
    if (( move_status != 0 )) || [[ ! -x "$rustup_home/toolchains/$rust_name/bin/rustc" ]]; then
      say "could not install cached Rust $channel; rustup will install it"; return 0
    fi
  else
    rm -rf "$rustup_home/toolchains/$rust_name"
    mv "$work/get/toolchains/$rust_name" "$rustup_home/toolchains/$rust_name"
  fi
  [[ ! -f "$work/get/update-hashes/$rust_name" ]] || cp "$work/get/update-hashes/$rust_name" "$rustup_home/update-hashes/$rust_name"
  if ! command -v rustup >/dev/null 2>&1 && [[ ! -x "$HOME/.cargo/bin/rustup" && -x "$work/get/cargo-bin/rustup" ]]; then
    mkdir -p "$HOME/.cargo/bin"
    cp "$work/get/cargo-bin/rustup" "$HOME/.cargo/bin/rustup"
    for f in "$work"/get/cargo-bin/*; do
      [[ "$(basename "$f")" == rustup ]] || ln -sf rustup "$HOME/.cargo/bin/$(basename "$f")"
    done
  fi
  say "Rust $channel restored in $(( $(date +%s) - t0 )) s"
}

restore_one() {
  case "$kind" in node) restore_node ;; bun) restore_bun ;; go) restore_go ;; rust) restore_rust ;; esac
}

seed_archive() { # ARCHIVE-NAME
  local name="$1" key work ns
  [[ -n "$(pin_of "$name")" ]] || { echo "toolchain-r2: no pin for $name" >&2; return 1; }
  ns="$(archive_namespace "$name")" || { echo "toolchain-r2: no platform in $name" >&2; return 1; }
  key="$(archive_key "$name")"
  if key_held "$ns" "$key"; then say "the cache already holds $key"; return 0; fi
  work="$(mktemp -d)"; scratch+=("$work")
  mkdir -p "$work/dir"
  curl -fsSL --retry 3 --retry-all-errors --connect-timeout 20 --max-time 900 -o "$work/dir/$name" "$(upstream_url "$name")"
  [[ "$(sha256_of "$work/dir/$name")" == "$(pin_of "$name")" ]] \
    || { echo "::error::toolchain-r2: $name does not match scripts/ci/toolchain-archives.sha256" >&2; return 1; }
  r2 "$ns" save "$work/dir" "$key"
}

seed_rust() {
  local work
  rust_pin "${version:-}" || return 1
  if key_held "$namespace" "$rust_key"; then say "the cache already holds $rust_key"; return 0; fi
  work="$(mktemp -d)"; scratch+=("$work")
  mkdir -p "$work/cargo" "$work/rustup" "$work/dir/toolchains" "$work/dir/update-hashes" "$work/dir/cargo-bin"
  curl --proto '=https' --tlsv1.2 -sSf --retry 3 --retry-all-errors --connect-timeout 20 --max-time 120 -o "$work/rustup-init.sh" https://sh.rustup.rs
  RUSTUP_HOME="$work/rustup" CARGO_HOME="$work/cargo" RUSTUP_INIT_SKIP_PATH_CHECK=yes \
    sh "$work/rustup-init.sh" -y --profile minimal --default-toolchain none --no-modify-path
  local args=(toolchain install "$channel" --profile "$profile") c
  for c in $components; do args+=(--component "$c"); done
  for c in "${rust_targets[@]}"; do args+=(--target "$c"); done
  RUSTUP_HOME="$work/rustup" CARGO_HOME="$work/cargo" "$work/cargo/bin/rustup" "${args[@]}"
  [[ "$("$work/rustup/toolchains/$rust_name/bin/rustc" --version)" == "rustc $channel "* ]] \
    || { echo "::error::toolchain-r2: the installed toolchain is not Rust $channel" >&2; return 1; }
  rust_has_targets "$work/rustup/toolchains/$rust_name" \
    || { echo "::error::toolchain-r2: installed Rust $channel lacks requested targets" >&2; return 1; }
  mv "$work/rustup/toolchains/$rust_name" "$work/dir/toolchains/$rust_name"
  cp "$work/rustup/update-hashes/$rust_name" "$work/dir/update-hashes/$rust_name"
  cp "$work/cargo/bin/rustup" "$work/dir/cargo-bin/rustup"
  for c in "$work"/cargo/bin/*; do
    [[ "$(basename "$c")" == rustup ]] || ln -s rustup "$work/dir/cargo-bin/$(basename "$c")"
  done
  r2 "$namespace" save "$work/dir" "$rust_key"
}

if [[ "$mode" == key ]]; then
  rust_pin "${version:-}" >&2
  printf '%s/%s\n' "$namespace" "$rust_key"
  exit 0
fi

if [[ "$mode" == restore ]]; then
  restore_one
  exit 0
fi

[[ -n "$url" ]] || { echo "toolchain-r2: seed needs TOOLCHAIN_R2_URL (the bucket's public URL)" >&2; exit 2; }
need_write
case "$kind" in
  node | bun | go) seed_archive "$(archive_name "$kind" "$version")" ;;
  rust) seed_rust ;;
  all)
    status=0
    while read -r _ name; do
      case "$name" in
        node-v*.tar.gz | bun-v*.zip | go*.darwin-*.tar.gz | go*.linux-*.tar.gz) seed_archive "$name" || status=1 ;;
      esac
    done < <(grep -v '^#' "$pins")
    seed_rust || status=1
    exit "$status"
    ;;
esac
