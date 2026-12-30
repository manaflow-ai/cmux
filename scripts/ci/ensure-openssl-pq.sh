#!/usr/bin/env bash
# An `openssl` that checks and makes ML-DSA-87 signatures (OpenSSL 3.5 or newer), for every job that runs
# scripts/cmux-next/web-ota-pointer.py: the signed update envelopes carry an ML-DSA-87 signature beside the
# Ed25519 one once web-update-keys.json names a partner, and that script refuses to sign or check one with an
# older OpenSSL (Ubuntu 24.04 and Debian 12 ship 3.0).
#
# Uses the first OpenSSL 3.5+ it finds (CMUX_OPENSSL, PATH, Homebrew openssl@3, or local cache); otherwise
# restores a verified prebuilt binary from the CI R2 cache (public read-only, ~2 s) keyed by OpenSSL version,
# source SHA-256, OS, architecture, libc/ABI, and configure flags. On any R2 miss, outage, or integrity
# rejection, builds the pinned release below from source (verified by SHA-256) into the local cache and, on
# trusted base-branch runs with R2 write credentials, uploads the verified bundle to R2. Prints the binary path
# and, under GitHub Actions, sets CMUX_OPENSSL for the job's later steps.
#
#   ensure-openssl-pq.sh                    find, restore from R2, or build, then set CMUX_OPENSSL
#   ensure-openssl-pq.sh --check            exit 0 when OPENSSL (or `openssl`) is 3.5 or newer, 1 otherwise
#   ensure-openssl-pq.sh --cache-key        print the platform/ABI-scoped R2 cache key and exit 0
#   ensure-openssl-pq.sh --cache-namespace  print the R2 cache namespace (e.g. Linux-X64) and exit 0
#   ensure-openssl-pq.sh --seed             seed the R2 cache if absent (HEAD check -> build -> upload)
set -euo pipefail

OPENSSL_VERSION=3.5.10
# From the release's own .sha256 asset and GitHub's asset digest (2026-12-06); checked before extraction.
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"
OPENSSL_CONFIGURE_FLAGS="${CMUX_OPENSSL_CONFIGURE_FLAGS:---libdir=lib no-shared no-tests no-docs}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
openssl_prism="$script_dir/openssl_pq_prism_cache.py"
scratch=()
cleanup_scratch() {
  local d
  for d in ${scratch[@]+"${scratch[@]}"}; do
    [[ -n "$d" ]] && rm -rf "$d"
  done
}
trap cleanup_scratch EXIT
r2_cache="$script_dir/r2-cache.sh"
lan_cache="$script_dir/lan_cache_fetch.py"

sha256_file() { # FILE
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    shasum -a 256 "$1" | awk '{ print $1 }'
  fi
}

sha256_str() { # STRING
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{ print $1 }'
  else
    printf '%s' "$1" | shasum -a 256 | awk '{ print $1 }'
  fi
}

sanitize_token() { # VALUE
  local raw="$1" clean
  clean="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//')"
  printf '%s\n' "${clean:-unknown}"
}

detect_os() {
  sanitize_token "${CMUX_OPENSSL_OS:-$(uname -s)}"
}

detect_arch() {
  local raw="${CMUX_OPENSSL_ARCH:-$(uname -m)}" os
  os="$(detect_os)"
  case "$raw" in
    amd64) raw=x86_64 ;;
    arm64)
      if [[ "$os" == linux ]]; then raw=aarch64; else raw=arm64; fi
      ;;
  esac
  sanitize_token "$raw"
}

detect_abi() {
  if [[ -n "${CMUX_OPENSSL_ABI:-}" ]]; then
    sanitize_token "$CMUX_OPENSSL_ABI"
    return
  fi
  local os ldd_out ver
  os="$(detect_os)"
  case "$os" in
    linux)
      ldd_out="$(ldd --version 2>&1 || true)"
      if printf '%s\n' "$ldd_out" | grep -qi 'musl'; then
        ver="$(printf '%s\n' "$ldd_out" | sed -nE 's/.*[Vv]ersion[[:space:]]+([0-9]+(\.[0-9]+)*).*/\1/p' | head -1)"
        sanitize_token "musl${ver:+-$ver}"
        return
      fi
      ver="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{ print $2 }' || true)"
      if [[ -z "$ver" ]]; then
        ver="$(printf '%s\n' "$ldd_out" | head -1 | sed -nE 's/.*[[:space:]]([0-9]+\.[0-9]+(\.[0-9]+)?)[[:space:]]*$/\1/p')"
      fi
      if [[ -n "$ver" ]]; then
        sanitize_token "glibc-$ver"
      else
        printf 'libc-unknown\n'
      fi
      ;;
    darwin)
      ver="$(sw_vers -productVersion 2>/dev/null | cut -d. -f1 || true)"
      sanitize_token "macos${ver:+-$ver}"
      ;;
    *)
      printf 'abi-unknown\n'
      ;;
  esac
}

config_hash() {
  sha256_str "$OPENSSL_CONFIGURE_FLAGS" | cut -c1-8
}

cache_key() {
  local os arch abi cfg
  os="$(detect_os)"
  arch="$(detect_arch)"
  abi="$(detect_abi)"
  cfg="$(config_hash)"
  printf 'openssl-pq-%s-%s-%s-%s-%s-%s-v1\n' \
    "$OPENSSL_VERSION" "${OPENSSL_SHA256:0:16}" "$os" "$arch" "$abi" "$cfg"
}

r2_namespace() {
  if [[ -n "${CI_CACHE_R2_NAMESPACE:-}" ]]; then
    printf '%s\n' "$CI_CACHE_R2_NAMESPACE"
    return
  fi
  local os="${RUNNER_OS:-$(uname -s)}" arch="${RUNNER_ARCH:-$(uname -m)}"
  case "$os" in
    Darwin | darwin) os=macOS ;;
    Linux | linux) os=Linux ;;
  esac
  case "$arch" in
    x86_64 | amd64 | X64) arch=X64 ;;
    aarch64 | arm64 | ARM64) arch=ARM64 ;;
  esac
  printf '%s-%s\n' "$os" "$arch"
}

resolve_r2_url() {
  if [[ -n "${CMUX_OPENSSL_R2_URL+set}" ]]; then
    printf '%s\n' "$CMUX_OPENSSL_R2_URL"
  elif [[ -n "${CI_CACHE_R2_PUBLIC_URL+set}" ]]; then
    printf '%s\n' "$CI_CACHE_R2_PUBLIC_URL"
  elif [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    printf 'https://ci-cache-next.cmux.com\n'
  else
    printf ''
  fi
}

has_ml_dsa() { # BINARY
  local version
  version="$("$1" version 2>/dev/null)" || return 1
  [[ "$version" =~ ^OpenSSL\ ([0-9]+)\.([0-9]+) ]] || return 1
  local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
  ((major > 3 || (major == 3 && minor >= 5)))
}

has_exact_openssl_pq() { # BINARY
  local version
  version="$("$1" version 2>/dev/null)" || return 1
  [[ "$version" == "OpenSSL ${OPENSSL_VERSION} "* || "$version" == "OpenSSL ${OPENSSL_VERSION}" ]] || return 1
  has_ml_dsa "$1" || return 1
  "$1" list -signature-algorithms 2>/dev/null | grep -qi 'ML-DSA-87'
}

curl_proto_args() { # URL
  case "$1" in
    http://127.0.0.1:* | http://localhost:*)
      printf '--proto\n=http,https\n'
      ;;
    *)
      printf '--proto\n=https\n--tlsv1.2\n'
      ;;
  esac
}

r2_fetch_object() { # URL REL_PATH DEST
  local base_url="$1" rel="$2" dest="$3" full_url
  if [[ -S "${CMUX_LAN_CACHE_SOCKET:-$HOME/.local/state/glaeda/lan-fetch/fetch.sock}" ]] \
      && [[ -f "$lan_cache" ]] && command -v python3 >/dev/null 2>&1; then
    local lan_dir lan_status=0
    if lan_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/openssl-r2-lan.XXXXXX")"; then
      python3 "$lan_cache" "${base_url%/}" "$rel" "$lan_dir/object" >/dev/null 2>&1 || lan_status=$?
      if [[ "$lan_status" == 0 ]] && mv -f "$lan_dir/object" "$dest"; then
        rm -rf "$lan_dir"
        return 0
      fi
      rm -rf "$lan_dir"
      [[ "$lan_status" == 3 ]] && return 22
    fi
  fi
  full_url="${base_url%/}/$rel"
  local proto_opts=()
  while IFS= read -r opt; do
    [[ -n "$opt" ]] && proto_opts+=("$opt")
  done < <(curl_proto_args "$full_url")
  curl "${proto_opts[@]}" --fail --silent --show-error --location \
    --connect-timeout 10 --max-time 60 --retry 2 --retry-delay 1 \
    --output "$dest" "$full_url" 2>/dev/null
}

r2_key_held() { # URL NS KEY
  local base_url="$1" ns="$2" key="$3" ext full_url
  for ext in tar.zst tar.gz; do
    full_url="${base_url%/}/v1/$ns/objects/$key.$ext"
    local proto_opts=()
    while IFS= read -r opt; do
      [[ -n "$opt" ]] && proto_opts+=("$opt")
    done < <(curl_proto_args "$full_url")
    if curl "${proto_opts[@]}" --fail --silent --head --location \
        --connect-timeout 10 --max-time 30 "$full_url" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

safe_extract_and_verify_bundle() { # ARCHIVE_PATH EXT DEST_DIR EXPECTED_KEY
  local archive="$1" ext="$2" dest="$3" expected_key="$4" tar_path="$1"
  if [[ "$ext" == "tar.zst" ]]; then
    tar_path="$archive.tar"
    zstd -dc "$archive" >"$tar_path" 2>/dev/null || return 1
  fi
  python3 -I - "$tar_path" "$ext" "$dest" "$OPENSSL_VERSION" "$OPENSSL_SHA256" "$expected_key" <<'PY'
import hashlib
import os
import posixpath
import sys
import tarfile

tar_path, ext, dest, expected_version, expected_src_sha, expected_key = sys.argv[1:]
ALLOWED = {".", "bin", "bin/openssl", "manifest.sha256", "metadata.txt"}
MAX_MEMBERS = 16
MAX_FILE_BYTES = 100 * 1024 * 1024

mode = "r:gz" if ext == "tar.gz" else "r:"
try:
    tf = tarfile.open(tar_path, mode)
except Exception as exc:
    raise SystemExit(f"unreadable archive: {exc}")

with tf:
    members = tf.getmembers()
    if not members or len(members) > MAX_MEMBERS:
        raise SystemExit(f"unexpected member count: {len(members)}")
    seen = set()
    for m in members:
        raw_name = m.name
        if not raw_name or raw_name.startswith("/") or "\\" in raw_name:
            raise SystemExit(f"unsafe path: {raw_name!r}")
        if m.issym() or m.islnk() or m.isdev() or m.ischr() or m.isblk() or m.isfifo():
            raise SystemExit(f"disallowed tar member type for {raw_name!r}")
        parts = [p for p in raw_name.split("/") if p not in ("", ".")]
        if any(p == ".." for p in parts):
            raise SystemExit(f"path traversal in {raw_name!r}")
        norm = posixpath.normpath("/".join(parts)) if parts else "."
        if norm not in ALLOWED:
            raise SystemExit(f"unexpected member: {norm!r}")
        if norm in seen and not m.isdir():
            raise SystemExit(f"duplicate member: {norm!r}")
        seen.add(norm)
        if m.isdir():
            if norm != ".":
                os.makedirs(os.path.join(dest, norm), exist_ok=True)
            continue
        if not m.isfile():
            raise SystemExit(f"non-regular member: {norm!r}")
        if m.size < 0 or m.size > MAX_FILE_BYTES:
            raise SystemExit(f"invalid member size for {norm!r}: {m.size}")
        out_path = os.path.realpath(os.path.join(dest, norm))
        dest_real = os.path.realpath(dest)
        if not (out_path == dest_real or out_path.startswith(dest_real + os.sep)):
            raise SystemExit(f"escape outside destination: {norm!r}")
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        src = tf.extractfile(m)
        if src is None:
            raise SystemExit(f"cannot read member: {norm!r}")
        with src, open(out_path, "wb") as dst:
            remaining = MAX_FILE_BYTES + 1
            while True:
                chunk = src.read(65536)
                if not chunk:
                    break
                remaining -= len(chunk)
                if remaining <= 0:
                    raise SystemExit(f"member exceeded byte limit: {norm!r}")
                dst.write(chunk)
        os.chmod(out_path, 0o755 if norm == "bin/openssl" else 0o644)

bin_path = os.path.join(dest, "bin", "openssl")
manifest_path = os.path.join(dest, "manifest.sha256")
meta_path = os.path.join(dest, "metadata.txt")
for req in (bin_path, manifest_path, meta_path):
    if not os.path.isfile(req):
        raise SystemExit(f"missing required bundle file: {os.path.basename(req)}")

manifest_lines = [line.strip() for line in open(manifest_path, encoding="utf-8") if line.strip()]
if len(manifest_lines) != 1:
    raise SystemExit("invalid manifest.sha256 line count")
tokens = manifest_lines[0].split()
if len(tokens) != 2 or tokens[1] != "bin/openssl" or len(tokens[0]) != 64:
    raise SystemExit("invalid manifest.sha256 format")
expected_bin_sha = tokens[0].lower()
if any(c not in "0123456789abcdef" for c in expected_bin_sha):
    raise SystemExit("non-hex sha256 in manifest.sha256")

h = hashlib.sha256()
with open(bin_path, "rb") as fh:
    while True:
        chunk = fh.read(65536)
        if not chunk:
            break
        h.update(chunk)
actual_bin_sha = h.hexdigest()
if actual_bin_sha != expected_bin_sha:
    raise SystemExit(f"bin/openssl sha256 mismatch: got {actual_bin_sha}, expected {expected_bin_sha}")

meta = {}
with open(meta_path, encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if not line or "=" not in line:
            continue
        k, v = line.split("=", 1)
        meta[k] = v

if meta.get("OPENSSL_VERSION") != expected_version:
    got_ver = meta.get("OPENSSL_VERSION")
    raise SystemExit(f"metadata version mismatch: {got_ver!r}")
if meta.get("OPENSSL_SHA256") != expected_src_sha:
    raise SystemExit("metadata source sha256 mismatch")
if meta.get("CACHE_KEY") != expected_key:
    got_key = meta.get("CACHE_KEY")
    raise SystemExit(f"metadata key mismatch: {got_key!r}")
PY
}

promote_into_cache() { # SRC_DIR CACHE_DIR
  local src="$1" target="$2" stage_parent stage_dir
  stage_parent="$(dirname "$target")"
  mkdir -p "$stage_parent"
  stage_dir="$(mktemp -d "$stage_parent/.openssl-stage.XXXXXX")"
  mv "$src" "$stage_dir/install"
  # Atomic rename(2) on the same filesystem: fails cleanly with EEXIST/ENOTEMPTY if a sibling
  # runner job already published $target (unlike `mv`, which would nest `$target/install`).
  if python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$stage_dir/install" "$target" 2>/dev/null; then
    rmdir "$stage_dir" 2>/dev/null || true
  else
    rm -rf "$stage_dir"
  fi
}

restore_from_prism() { # CACHE_DIR
  local target="$1" base_url ns key work stage t0
  [[ -f "$openssl_prism" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  base_url="$(resolve_r2_url)"
  ns="$(r2_namespace)"
  key="$(cache_key)"
  t0="$(date +%s)"
  work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/openssl-prism-restore.XXXXXX")"
  scratch+=("$work")
  stage="$work/bundle"
  if python3 -I "$openssl_prism" restore \
      --namespace "$ns" --key "$key" --version "$OPENSSL_VERSION" --src-sha256 "$OPENSSL_SHA256" \
      --dest "$stage" --url "$base_url" >/dev/null 2>&1; then
    if has_exact_openssl_pq "$stage/bin/openssl"; then
      promote_into_cache "$stage" "$target"
      if [[ -x "$target/bin/openssl" ]] && has_ml_dsa "$target/bin/openssl"; then
        rm -rf "$work"
        echo "ensure-openssl-pq: restored $ns/$key from prism-cas in $(( $(date +%s) - t0 )) s"
        return 0
      fi
    fi
  fi
  rm -rf "$work"
  return 1
}

store_to_prism() { # CACHE_DIR
  local src="$1" base_url ns key
  [[ -f "$openssl_prism" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  base_url="$(resolve_r2_url)"
  ns="$(r2_namespace)"
  key="$(cache_key)"
  python3 -I "$openssl_prism" store \
    --namespace "$ns" --key "$key" --version "$OPENSSL_VERSION" --src-sha256 "$OPENSSL_SHA256" \
    --src "$src" --url "$base_url" >/dev/null 2>&1 || true
}

restore_from_r2() { # CACHE_DIR
  local target="$1" base_url ns key work ext archive extract_dir verify_err t0
  base_url="$(resolve_r2_url)"
  [[ -n "$base_url" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  ns="$(r2_namespace)"
  key="$(cache_key)"
  t0="$(date +%s)"
  work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/openssl-r2-restore.XXXXXX")"
  scratch+=("$work")
  for ext in tar.zst tar.gz; do
    if [[ "$ext" == "tar.zst" ]] && ! command -v zstd >/dev/null 2>&1; then
      continue
    fi
    archive="$work/bundle.$ext"
    if r2_fetch_object "$base_url" "v1/$ns/objects/$key.$ext" "$archive"; then
      extract_dir="$work/extract-$ext"
      mkdir -p "$extract_dir"
      verify_err=""
      if verify_err="$(safe_extract_and_verify_bundle "$archive" "$ext" "$extract_dir" "$key" 2>&1)"; then
        if has_exact_openssl_pq "$extract_dir/bin/openssl"; then
          promote_into_cache "$extract_dir" "$target"
          if [[ -x "$target/bin/openssl" ]] && has_ml_dsa "$target/bin/openssl"; then
            rm -rf "$work"
            echo "ensure-openssl-pq: restored $ns/$key.$ext from R2 in $(( $(date +%s) - t0 )) s"
            return 0
          fi
        else
          echo "ensure-openssl-pq: R2 bundle $ns/$key.$ext failed runtime ML-DSA-87 check; falling back to source build" >&2
        fi
      else
        echo "ensure-openssl-pq: R2 bundle $ns/$key.$ext rejected ($verify_err); falling back to source build" >&2
      fi
    fi
  done
  rm -rf "$work"
  return 1
}

can_upload_r2() {
  local base_url
  base_url="$(resolve_r2_url)"
  [[ -n "$base_url" && -f "$r2_cache" ]] || return 1
  local var
  for var in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY CI_CACHE_R2_ENDPOINT CI_CACHE_R2_BUCKET; do
    [[ -n "${!var:-}" ]] || return 1
  done
  case "${GITHUB_EVENT_NAME:-}" in
    pull_request | pull_request_target) return 1 ;;
  esac
  if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    if [[ -n "${GITHUB_REPOSITORY:-}" && "$GITHUB_REPOSITORY" != "manaflow-ai/cmux" ]]; then
      return 1
    fi
    case "${GITHUB_REF:-}" in
      refs/heads/feat-cmux-next | refs/heads/main | refs/heads/nightly-next) ;;
      *) return 1 ;;
    esac
  fi
  return 0
}

upload_to_r2() { # OPENSSL_BIN
  local bin="$1" base_url ns key work bundle bin_sha status=0
  can_upload_r2 || return 1
  base_url="$(resolve_r2_url)"
  ns="$(r2_namespace)"
  key="$(cache_key)"
  work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/openssl-r2-upload.XXXXXX")"
  scratch+=("$work")
  bundle="$work/bundle"
  mkdir -p "$bundle/bin"
  cp -p "$bin" "$bundle/bin/openssl"
  chmod 755 "$bundle/bin/openssl"
  bin_sha="$(sha256_file "$bundle/bin/openssl")"
  printf '%s  bin/openssl\n' "$bin_sha" >"$bundle/manifest.sha256"
  {
    printf 'OPENSSL_VERSION=%s\n' "$OPENSSL_VERSION"
    printf 'OPENSSL_SHA256=%s\n' "$OPENSSL_SHA256"
    printf 'CACHE_KEY=%s\n' "$key"
  } >"$bundle/metadata.txt"
  CI_CACHE_R2_PUBLIC_URL="$base_url" CI_CACHE_R2_NAMESPACE="$ns" GITHUB_OUTPUT='' \
    bash "$r2_cache" save "$bundle" "$key" || status=$?
  rm -rf "$work"
  return "$status"
}

build_from_source() { # CACHE_DIR
  local target="$1" work got jobs cfg_args=()
  work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/openssl-build.XXXXXX")"
  scratch+=("$work")
  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --connect-timeout 10 \
    --max-time 300 --retry 5 --retry-delay 2 --retry-all-errors --output "$work/src.tar.gz" "$OPENSSL_URL"
  got="$(sha256_file "$work/src.tar.gz")"
  if [[ "$got" != "$OPENSSL_SHA256" ]]; then
    echo "ensure-openssl-pq: $OPENSSL_URL has sha256 $got, not the pinned $OPENSSL_SHA256" >&2
    return 1
  fi
  if command -v pigz >/dev/null 2>&1; then
    pigz -dc "$work/src.tar.gz" | tar -xf - -C "$work"
  else
    tar -xzf "$work/src.tar.gz" -C "$work"
  fi
  jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
  read -r -a cfg_args < <(printf '%s\n' "$OPENSSL_CONFIGURE_FLAGS")
  (
    cd "$work/openssl-${OPENSSL_VERSION}"
    ./Configure --prefix="$target" ${cfg_args[@]+"${cfg_args[@]}"} >"$work/configure.log" 2>&1 ||
      { tail -40 "$work/configure.log" >&2; exit 1; }
    make -j"$jobs" >"$work/make.log" 2>&1 || { tail -40 "$work/make.log" >&2; exit 1; }
    # Staged, then moved into place whole: a build stopped midway never leaves a half-installed cache.
    make install_sw DESTDIR="$work/stage" >"$work/install.log" 2>&1 || { tail -40 "$work/install.log" >&2; exit 1; }
  )
  promote_into_cache "$work/stage$target" "$target"
  has_ml_dsa "$target/bin/openssl" || { echo "ensure-openssl-pq: the built $target/bin/openssl has no ML-DSA" >&2; return 1; }
}

resolve_cache_dir() {
  # HOME's cache first: an owned elastic runner (<host>-el-<hex>) gives each job a fresh work dir, RUNNER_TOOL_CACHE
  # included, while every unit on a host shares HOME, so a tool-cache copy was rebuilt on every job (2.5 min of each
  # cmux-machine-channel point job, run 49355773067). Detector: scripts/ci/tests/ensure-openssl-pq-cache.test.sh.
  local raw="${CMUX_OPENSSL_CACHE:-${HOME:-${RUNNER_TOOL_CACHE:-/tmp}}/.cache/cmux-openssl/${OPENSSL_SHA256:0:16}}"
  mkdir -p "$(dirname "$raw")"
  printf '%s/%s\n' "$(cd "$(dirname "$raw")" && pwd -P)" "$(basename "$raw")"
}

case "${1:-}" in
  --check)
    has_ml_dsa "${OPENSSL:-openssl}"
    exit
    ;;
  --cache-key)
    cache_key
    exit 0
    ;;
  --cache-namespace)
    r2_namespace
    exit 0
    ;;
  --seed)
    base_url="$(resolve_r2_url)"
    if [[ -z "$base_url" ]]; then
      echo "ensure-openssl-pq: --seed needs CMUX_OPENSSL_R2_URL or CI_CACHE_R2_PUBLIC_URL" >&2
      exit 2
    fi
    if ! can_upload_r2; then
      echo "ensure-openssl-pq: --seed requires trusted branch and R2 write credentials" >&2
      exit 2
    fi
    ns="$(r2_namespace)"
    key="$(cache_key)"
    if r2_key_held "$base_url" "$ns" "$key"; then
      echo "ensure-openssl-pq: R2 cache already holds $ns/$key"
      exit 0
    fi
    cache="$(resolve_cache_dir)"
    found="$cache/bin/openssl"
    if ! { [[ -x "$found" ]] && has_exact_openssl_pq "$found"; }; then
      build_from_source "$cache"
    fi
    upload_to_r2 "$found"
    echo "ensure-openssl-pq: seeded $ns/$key ($("$found" version))"
    exit 0
    ;;
  "")
    ;;
  *)
    echo "usage: ensure-openssl-pq.sh [--check | --cache-key | --cache-namespace | --seed]" >&2
    exit 2
    ;;
esac

found=""
if [[ "${CMUX_OPENSSL_SKIP_SYSTEM:-0}" != "1" ]]; then
  candidates=("${CMUX_OPENSSL:-}")
  if [[ -n "${PATH:-}" ]]; then
    IFS=: read -r -a path_dirs < <(printf '%s\n' "$PATH")
    for dir in "${path_dirs[@]}"; do
      [[ -n "$dir" ]] && candidates+=("$dir/openssl")
    done
  fi
  candidates+=(/opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl)
  for candidate in "${candidates[@]}"; do
    if [[ -n "$candidate" && -x "$candidate" ]] && has_ml_dsa "$candidate"; then
      found="$candidate"
      break
    fi
  done
fi

if [[ -z "$found" ]]; then
  cache="$(resolve_cache_dir)"
  found="$cache/bin/openssl"
  if ! { [[ -x "$found" ]] && has_ml_dsa "$found"; }; then
    if ! restore_from_prism "$cache"; then
      if restore_from_r2 "$cache"; then
        store_to_prism "$cache"
      else
        build_from_source "$cache"
        store_to_prism "$cache"
        if can_upload_r2; then
          upload_to_r2 "$found" || echo "ensure-openssl-pq: R2 cache upload failed (non-fatal)" >&2
        fi
      fi
    fi
  fi
fi

echo "ensure-openssl-pq: $found ($("$found" version))"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "CMUX_OPENSSL=$found" >>"$GITHUB_ENV"
fi
