#!/usr/bin/env bash
# llvm-r2.sh fetch DIR | seed | digest DIR
#
# The pinned LLVM (scripts/ci/llvm-toolchain.pin) that scripts/ci/macos-cross.sh uses on Linux, kept in the CI
# cache bucket (r2-cache.sh) as a slim tree: clang, lld and the llvm tools macos-cross.sh, macho_parity.py and
# macos_stubs.py call, plus clang's resource headers (657 MB unpacked, all statically linked to LLVM).
#
# Why: the Linux runners' apt clang is Ubuntu 24.04's 19.1.1. It keeps 10 aws-lc functions exported in
# cmux-tui-acpmux that Apple clang 21 inlines at -Oz and dead-strips, so the macOS cross parity's
# exported_symbols compare failed (run 48705444087, job 149741647929). LLVM 21 inlines them as Apple's does.
# The runners have no sudo and no apt source for clang 21; a job-local tree needs neither.
#
# fetch DIR: restore the tree into DIR (reused when DIR already holds it), check it against tree_sha256 and
#   that every shared library it needs resolves, and print the bin directory as the last line. A miss or a
#   mismatch fails: nothing here downloads from a third-party host at build time.
# seed: when the bucket lacks the key, download the upstream release once, check upstream_sha256, unpack the
#   slim tree, check tree_sha256 and save it with the bucket's write credentials. A key the bucket holds costs
#   one HEAD request.
# digest DIR: print tree_digest of DIR (how tree_sha256 was made).
#
# LLVM_R2_URL is the bucket's public URL (default https://ci-cache-next.cmux.com under GitHub Actions).
set -euo pipefail

usage() { echo "usage: llvm-r2.sh fetch DIR | seed | digest DIR" >&2; exit 2; }
mode="${1:-}"
case "$mode" in
  fetch | digest) [[ -n "${2:-}" ]] || usage ;;
  seed) ;;
  *) usage ;;
esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
r2_cache="$root/scripts/ci/r2-cache.sh"
llvm_prism="$root/scripts/ci/llvm_prism_cache.py"
pin_file="${LLVM_PIN_FILE:-$root/scripts/ci/llvm-toolchain.pin}"

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# Every file's path, executable bit and content hash and every symlink's target, sorted: the same on Linux and macOS.
tree_digest() {
  (cd "$1" && find . \( -type f -o -type l \) -print | LC_ALL=C sort | while IFS= read -r p; do
    if [[ -L "$p" ]]; then printf 'l %s %s\n' "$p" "$(readlink "$p")"
    else printf 'f %s %s %s\n' "$p" "$([[ -x "$p" ]] && echo x || echo -)" "$(sha256_of "$p")"; fi
  done) | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1
}

if [[ "$mode" == digest ]]; then
  tree_digest "$2"
  exit 0
fi

pin() { awk -v k="$1" '$1 == k { print $2; exit }' "$pin_file"; }
version="$(pin version)" upstream_sha="$(pin upstream_sha256)" tree_sha="$(pin tree_sha256)"
[[ -n "$version" && -n "$upstream_sha" && -n "$tree_sha" ]] || { echo "llvm-r2: $pin_file lacks version, upstream_sha256 or tree_sha256" >&2; exit 2; }
major="${version%%.*}"
ns=Linux-X64
key="llvm-slim-v1-$version-${tree_sha:0:16}"
# The slim tree: what macos-cross.sh, macho_parity.py and macos_stubs.py run from LLVM_BIN, and clang's headers.
slim_paths() {
  local p
  for p in clang-"$major" clang clang++ lld ld64.lld ld.lld llvm-ar llvm-ranlib llvm-nm llvm-objcopy llvm-strip \
      llvm-objdump llvm-lipo llvm-size; do
    printf 'bin/%s\n' "$p"
  done
  printf 'lib/clang/%s/include\nlib/clang/%s/share\n' "$major" "$major"
}

url="${LLVM_R2_URL-}"
if [[ -z "${LLVM_R2_URL+set}" && "${GITHUB_ACTIONS:-}" == true ]]; then
  url=https://ci-cache-next.cmux.com
fi

if [[ "$mode" == fetch ]]; then
  dir="$2"
  fail() { echo "::error::[cmux-ci machine: llvm-r2] $*"; exit 1; }
  if [[ -x "$dir/bin/clang" && "$(tree_digest "$dir")" == "$tree_sha" ]]; then
    echo "llvm-r2: $dir already holds LLVM $version"
  else
    [[ -n "$url" ]] || fail "no cache URL (LLVM_R2_URL) to fetch LLVM $version from"
    t0="$(date +%s)"
    from_prism=0
    if [[ -f "$llvm_prism" ]] && command -v python3 >/dev/null 2>&1 \
        && python3 -I "$llvm_prism" restore --namespace "$ns" --key "$key" --tree-sha256 "$tree_sha" --dest "$dir" --url "$url" >/dev/null 2>&1; then
      if [[ -x "$dir/bin/clang" && "$(tree_digest "$dir")" == "$tree_sha" ]]; then
        from_prism=1
        echo "llvm-r2: restored $key from prism-cas in $(( $(date +%s) - t0 )) s"
      else
        rm -rf "$dir"
      fi
    fi
    if (( ! from_prism )); then
      out="$(CI_CACHE_R2_PUBLIC_URL="$url" CI_CACHE_R2_NAMESPACE="$ns" GITHUB_OUTPUT='' \
        bash "$r2_cache" restore "$dir" "$key" 2>&1)" || true
      [[ -x "$dir/bin/clang" ]] || fail "the cache has no $ns/$key ($(printf '%s\n' "$out" | tail -1)); seed it: llvm-r2.sh seed (cmux-next-fast-tier-seed.yml)"
      got="$(tree_digest "$dir")"
      [[ "$got" == "$tree_sha" ]] || fail "$ns/$key unpacked to tree $got, not the pinned $tree_sha"
      if [[ -f "$llvm_prism" ]] && command -v python3 >/dev/null 2>&1; then
        python3 -I "$llvm_prism" store --namespace "$ns" --key "$key" --tree-sha256 "$tree_sha" --src "$dir" --url "$url" >/dev/null 2>&1 || true
      fi
      echo "llvm-r2: restored $key in $(( $(date +%s) - t0 )) s"
    fi
  fi
  if command -v ldd >/dev/null 2>&1; then
    # ldd exits 1 on a file that is not a dynamic ELF (a static build, a script): only "not found" lines fail.
    missing="$({ ldd "$dir/bin/clang-$major" "$dir/bin/lld" "$dir/bin/llvm-nm" 2>&1 || true; } | awk '/not found/ { print $1 }' | sort -u | tr '\n' ' ')"
    [[ -z "$missing" ]] || fail "${RUNNER_NAME:-this runner} lacks the shared libraries LLVM $version needs: $missing"
  fi
  "$dir/bin/clang" --version | head -1 >&2
  printf '%s\n' "$dir/bin"
  exit 0
fi

# seed
[[ -n "$url" ]] || { echo "llvm-r2: no cache URL; nothing to seed"; exit 0; }
for extension in tar.zst tar.gz; do
  if curl --fail --silent --head --location --connect-timeout 15 --max-time 60 \
      "${url%/}/v1/$ns/objects/$key.$extension" >/dev/null; then
    echo "llvm-r2: the cache already holds $ns/$key"
    exit 0
  fi
done
for var in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY CI_CACHE_R2_ENDPOINT CI_CACHE_R2_BUCKET; do
  [[ -n "${!var:-}" ]] || { echo "llvm-r2: seed needs $var (the bucket's write credentials)" >&2; exit 2; }
done
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
name="LLVM-$version-Linux-X64"
source="${LLVM_UPSTREAM_URL:-https://github.com/llvm/llvm-project/releases/download/llvmorg-$version/$name.tar.xz}"
curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 1800 -o "$work/$name.tar.xz" "$source"
got="$(sha256_of "$work/$name.tar.xz")"
[[ "$got" == "$upstream_sha" ]] || { echo "::error::llvm-r2: $source has SHA-256 $got, not the pinned $upstream_sha; not saved" >&2; exit 1; }
mkdir -p "$work/tree"
paths=()
# No mapfile: check-bash32-parse.sh --every enforces bash 3.2 across scripts/ci.
while IFS= read -r path; do
  paths+=("$path")
done < <(slim_paths)
xz -T0 -dc "$work/$name.tar.xz" | tar -x -C "$work/tree" --strip-components=1 "${paths[@]/#/$name/}"
rm -f "$work/$name.tar.xz"
got="$(tree_digest "$work/tree")"
[[ "$got" == "$tree_sha" ]] || { echo "::error::llvm-r2: the slim tree of $name is $got, not the pinned $tree_sha; not saved" >&2; exit 1; }
CI_CACHE_R2_PUBLIC_URL="$url" CI_CACHE_R2_NAMESPACE="$ns" GITHUB_OUTPUT='' bash "$r2_cache" save "$work/tree" "$key"
