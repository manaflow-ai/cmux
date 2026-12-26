#!/usr/bin/env bash
set -euo pipefail

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE_DIR="${ROOT}/Native/DiffSidecar"
BINARY_NAME="cmux-diff-sidecar"
BUILD_OUTPUT_DIR="${TARGET_BUILD_DIR:-${CRATE_DIR}/target/cmux-diff-sidecar}"
BUILD_WORK_DIR="${TARGET_TEMP_DIR:-${CRATE_DIR}/target/cmux-diff-sidecar-build}"
CARGO_RUNNER="${ROOT}/scripts/run-diff-sidecar-cargo.sh"
VERIFY_SCRIPT="${ROOT}/scripts/verify-diff-sidecar-artifact.sh"
TOOLCHAIN="$(awk -F '"' '/^[[:space:]]*channel[[:space:]]*=/{print $2; exit}' "${CRATE_DIR}/rust-toolchain.toml")"

# shellcheck source=scripts/build-phase-caller-path.sh
. "${ROOT}/scripts/build-phase-caller-path.sh"
# Xcode build phases do not inherit a login-shell PATH. Prefer rustup's
# conventional bin directory, then the standard Homebrew prefixes.
export PATH="${CARGO_HOME:-${HOME}/.cargo}/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"

if ! command -v rustup >/dev/null 2>&1; then
  echo "error: rustup is required to build ${BINARY_NAME}; run ./scripts/setup.sh after installing Rust from https://rustup.rs" >&2
  exit 1
fi

sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}

sha256_file() {
  if [[ -f "$1" ]]; then
    sha256_stdin < "$1"
  else
    printf 'missing\n'
  fi
}

rust_target_for_arch() {
  case "$1" in
    arm64|arm64e) echo "aarch64-apple-darwin" ;;
    x86_64) echo "x86_64-apple-darwin" ;;
    *)
      echo "error: unsupported Rust macOS arch $1" >&2
      return 1
      ;;
  esac
}

# shellcheck source=scripts/lib/rust-targets.sh
. "${ROOT}/scripts/lib/rust-targets.sh"
ensure_rust_target() {
  ensure_rust_targets --toolchain "$TOOLCHAIN" "$1"
}

requested_archs="${CMUX_DIFF_SIDECAR_ARCHS:-${ARCHS:-}}"
if [[ -z "$requested_archs" ]]; then
  case "$(uname -m)" in
    arm64|aarch64) requested_archs="arm64" ;;
    x86_64) requested_archs="x86_64" ;;
    *)
      echo "error: cannot infer Rust macOS target for host arch $(uname -m)" >&2
      exit 1
      ;;
  esac
fi

targets=()
seen_targets=""
for arch in $requested_archs; do
  target="$(rust_target_for_arch "$arch")"
  case " $seen_targets " in
    *" $target "*) continue ;;
  esac
  seen_targets="$seen_targets $target"
  targets+=("$target")
done

output_binary="${BUILD_OUTPUT_DIR}/${BINARY_NAME}"
destination=""
if [[ -n "${TARGET_BUILD_DIR:-}" ]]; then
  destination_dir="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/bin"
  destination="${destination_dir}/${BINARY_NAME}"
fi
key_file="${BUILD_WORK_DIR}/cmux-diff-sidecar.input-key"

hash_crate_and_local_deps() {
  python3 -I - "$ROOT" "$CRATE_DIR" <<'PY'
from __future__ import annotations
import hashlib
import os
import re
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
start_crate = Path(sys.argv[2]).resolve()

SECTION_RE = re.compile(r"^\s*\[([^\]]+)\]\s*$")
PATH_KV_RE = re.compile(r'\bpath\s*=\s*"([^"]+)"')
PKG_KV_RE = re.compile(r'\bpackage\s*=\s*"([^"]+)"')
WS_TRUE_RE = re.compile(r"\bworkspace\s*=\s*true\b")
KEY_ASSIGN_RE = re.compile(r"^\s*([A-Za-z0-9_-]+)(?:\.([A-Za-z0-9_.-]+))?\s*=\s*(.+)$")


def strip_comment(line: str) -> str:
    in_str = False
    esc = False
    for idx, ch in enumerate(line):
        if in_str:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
        elif ch == '"':
            in_str = True
        elif ch == "#":
            return line[:idx]
    return line


def is_dep_section(section: str) -> tuple[bool, str | None]:
    parts = [p.strip() for p in section.split(".")]
    for i, part in enumerate(parts):
        if part in ("dependencies", "build-dependencies", "dev-dependencies"):
            if i + 1 < len(parts):
                return True, parts[i + 1]
            return True, None
    return False, None


def find_enclosing_workspace(crate_dir: Path) -> Path | None:
    cur = crate_dir.parent
    while True:
        manifest = cur / "Cargo.toml"
        if manifest.is_file():
            try:
                text = manifest.read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            if re.search(r"^\s*\[workspace(?:\.|\])", text, re.MULTILINE):
                return manifest
        if cur == root or cur.parent == cur:
            break
        cur = cur.parent
    return None


def parse_workspace_dep_paths(ws_manifest: Path) -> dict[str, Path]:
    paths: dict[str, Path] = {}
    section = ""
    ws_dir = ws_manifest.parent
    for raw in ws_manifest.read_text(encoding="utf-8", errors="replace").splitlines():
        line = strip_comment(raw).strip()
        if not line:
            continue
        m = SECTION_RE.match(line)
        if m:
            section = m.group(1).strip()
            continue
        if section == "workspace.dependencies":
            km = KEY_ASSIGN_RE.match(line)
            if km:
                dep_name, subkey, rhs = km.group(1), km.group(2), km.group(3)
                if subkey == "path":
                    pm = re.match(r'^"([^"]+)"$', rhs.strip())
                    if pm:
                        paths[dep_name] = (ws_dir / pm.group(1)).resolve()
                elif subkey is None:
                    pm = PATH_KV_RE.search(rhs)
                    if pm:
                        paths[dep_name] = (ws_dir / pm.group(1)).resolve()
        elif section.startswith("workspace.dependencies."):
            dep_name = section.split(".", 2)[2].strip()
            pm = PATH_KV_RE.search(line)
            if pm:
                paths[dep_name] = (ws_dir / pm.group(1)).resolve()
    return paths


def parse_crate_deps(manifest: Path) -> tuple[list[Path], set[str], bool]:
    local_paths: list[Path] = []
    ws_deps: set[str] = set()
    uses_workspace = False
    section = ""
    crate_dir = manifest.parent
    for raw in manifest.read_text(encoding="utf-8", errors="replace").splitlines():
        line = strip_comment(raw).strip()
        if not line:
            continue
        m = SECTION_RE.match(line)
        if m:
            section = m.group(1).strip()
            continue
        if WS_TRUE_RE.search(line):
            uses_workspace = True
        in_dep, table_dep = is_dep_section(section)
        if not in_dep:
            continue
        if table_dep is not None:
            pm = PATH_KV_RE.search(line)
            if pm:
                local_paths.append((crate_dir / pm.group(1)).resolve())
            if WS_TRUE_RE.search(line):
                ws_deps.add(table_dep)
            pkg = PKG_KV_RE.search(line)
            if pkg and table_dep in ws_deps:
                ws_deps.add(pkg.group(1))
            continue
        km = KEY_ASSIGN_RE.match(line)
        if not km:
            continue
        dep_name, subkey, rhs = km.group(1), km.group(2), km.group(3)
        if subkey == "path":
            pm = re.match(r'^"([^"]+)"$', rhs.strip())
            if pm:
                local_paths.append((crate_dir / pm.group(1)).resolve())
        elif subkey == "workspace" and rhs.strip() == "true":
            ws_deps.add(dep_name)
        elif subkey is None:
            pm = PATH_KV_RE.search(rhs)
            if pm:
                local_paths.append((crate_dir / pm.group(1)).resolve())
            if WS_TRUE_RE.search(rhs):
                ws_deps.add(dep_name)
                pkg = PKG_KV_RE.search(rhs)
                if pkg:
                    ws_deps.add(pkg.group(1))
    return local_paths, ws_deps, uses_workspace


seen_dirs: set[Path] = set()
extra_files: set[Path] = set()
ws_dep_cache: dict[Path, dict[str, Path]] = {}
queue: list[Path] = [start_crate]

while queue:
    cdir = queue.pop(0)
    if cdir in seen_dirs:
        continue
    seen_dirs.add(cdir)
    manifest = cdir / "Cargo.toml"
    if not manifest.is_file():
        continue
    local_paths, ws_deps, uses_workspace = parse_crate_deps(manifest)
    for dep_dir in local_paths:
        if dep_dir not in seen_dirs:
            queue.append(dep_dir)
    if uses_workspace or ws_deps:
        ws_manifest = find_enclosing_workspace(cdir)
        if ws_manifest is not None:
            extra_files.add(ws_manifest)
            for cfg_name in (".cargo/config.toml", ".cargo/config"):
                cfg = ws_manifest.parent / cfg_name
                if cfg.is_file():
                    extra_files.add(cfg)
            ws_map = ws_dep_cache.get(ws_manifest)
            if ws_map is None:
                ws_map = ws_dep_cache[ws_manifest] = parse_workspace_dep_paths(ws_manifest)
            for dep_name in sorted(ws_deps):
                dep_dir = ws_map.get(dep_name)
                if dep_dir is not None and dep_dir not in seen_dirs:
                    queue.append(dep_dir)

for cfg_name in (".cargo/config.toml", ".cargo/config"):
    cfg = root / cfg_name
    if cfg.is_file():
        extra_files.add(cfg)


def rel_label(path: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        return path.as_posix()


def hash_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


out = hashlib.sha256()
for extra in sorted(extra_files, key=rel_label):
    if extra.is_file():
        out.update(f"extra:{rel_label(extra)}:{hash_file(extra)}\n".encode("utf-8"))
    else:
        out.update(f"extra-missing:{rel_label(extra)}\n".encode("utf-8"))

for cdir in sorted(seen_dirs, key=rel_label):
    label = rel_label(cdir)
    if not cdir.is_dir():
        out.update(f"dir-missing:{label}\n".encode("utf-8"))
        continue
    out.update(f"dir:{label}\n".encode("utf-8"))
    entries: list[tuple[str, str]] = []
    for dirpath, dirnames, filenames in os.walk(cdir):
        dirnames[:] = sorted(d for d in dirnames if d not in ("target", ".git"))
        cur = Path(dirpath)
        for name in sorted(filenames):
            fp = cur / name
            rpath = fp.relative_to(cdir).as_posix()
            if fp.is_symlink():
                entries.append((rpath, f"link:{os.readlink(fp)}"))
            elif fp.is_file():
                entries.append((rpath, hash_file(fp)))
    for rpath, digest in sorted(entries):
        out.update(f"f:{label}/{rpath}:{digest}\n".encode("utf-8"))

print(out.hexdigest())
PY
}

diff_sidecar_input_key() {
  local crate_digest
  crate_digest="$(hash_crate_and_local_deps)"
  {
    printf 'v=2\n'
    printf 'script=%s\n' "$(sha256_file "$SCRIPT_PATH")"
    printf 'cargo_runner=%s\n' "$(sha256_file "$CARGO_RUNNER")"
    printf 'verify=%s\n' "$(sha256_file "$VERIFY_SCRIPT")"
    printf 'toolchain=%s\n' "$TOOLCHAIN"
    printf 'requested_archs=%s\n' "$requested_archs"
    printf 'target=%s\n' "${targets[@]}"
    printf 'min_macos=%s\n' "${CMUX_DIFF_SIDECAR_MIN_MACOS:-14.0}"
    printf 'max_bytes=%s\n' "${CMUX_DIFF_SIDECAR_MAX_BYTES:-5242880}"
    printf 'output_binary=%s\n' "$output_binary"
    printf 'destination=%s\n' "$destination"
    printf 'code_signing_allowed=%s\n' "${CODE_SIGNING_ALLOWED:-YES}"
    printf 'sign_identity=%s\n' "${EXPANDED_CODE_SIGN_IDENTITY:-}"
    printf 'rustflags=%s\n' "${RUSTFLAGS:-}"
    printf 'cargo_build_rustflags=%s\n' "${CARGO_BUILD_RUSTFLAGS:-}"
    printf 'cargo_net_offline=%s\n' "${CARGO_NET_OFFLINE:-}"
    printf 'crate_deps=%s\n' "$crate_digest"
  } | sha256_stdin
}

diff_sidecar_output_sig() {
  {
    printf 'output=%s\n' "$(sha256_file "$output_binary")"
    if [[ -n "$destination" ]]; then
      printf 'dest=%s\n' "$(sha256_file "$destination")"
    else
      printf 'dest=none\n'
    fi
  } | sha256_stdin
}

write_stamp() {
  if [[ -z "${CMUX_DIFF_SIDECAR_STAMP:-}" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$CMUX_DIFF_SIDECAR_STAMP")"
  local stamp_tmp
  stamp_tmp="$(mktemp "${CMUX_DIFF_SIDECAR_STAMP}.tmp.XXXXXX")"
  cleanup_stamp_tmp() {
    [[ -e "${stamp_tmp:-}" ]] && rm -f "$stamp_tmp"
  }
  trap cleanup_stamp_tmp EXIT
  {
    printf 'requested_archs=%s\n' "$requested_archs"
    printf 'min_macos=%s\n' "${CMUX_DIFF_SIDECAR_MIN_MACOS:-14.0}"
    printf '%s  %s\n' "$(sha256_file "$destination")" "$destination"
  } > "$stamp_tmp"
  mv -f "$stamp_tmp" "$CMUX_DIFF_SIDECAR_STAMP"
  trap - EXIT
}

# Warm builds skip rustup, cargo, lipo, artifact verification (otool/nm/dwarfdump/handshake),
# rsync, and codesign when all crate inputs, transitive local path dependencies, workspace
# manifests, scripts, build settings, and outputs are unchanged.
# The key lives in BUILD_WORK_DIR, outside the app bundle.
input_key=""
if command -v python3 >/dev/null 2>&1; then
  input_key="$(diff_sidecar_input_key)"
fi
if [[ -n "$input_key" && -f "$key_file" && -x "$output_binary" && ! -L "$output_binary" ]] \
  && { [[ -z "$destination" ]] || [[ -x "$destination" && ! -L "$destination" ]]; }; then
  cached_pair="$(cat "$key_file" 2>/dev/null || true)"
  if [[ "$cached_pair" == "$input_key $(diff_sidecar_output_sig)" ]]; then
    if [[ -n "$destination" ]]; then
      write_stamp
      echo "diff sidecar: unchanged (${destination})"
    else
      echo "diff sidecar: unchanged (${output_binary})"
    fi
    exit 0
  fi
fi
rm -f "$key_file"

mkdir -p "$BUILD_OUTPUT_DIR"
mkdir -p "$BUILD_WORK_DIR"

# Install/verify Rust targets sequentially so rustup never races on RUSTUP_HOME.
for target in "${targets[@]}"; do
  ensure_rust_target "$target"
done

build_one_target() {
  local target="$1"
  local target_dir="${BUILD_WORK_DIR}/${target}"
  CARGO_TARGET_DIR="$target_dir" \
    MACOSX_DEPLOYMENT_TARGET="${CMUX_DIFF_SIDECAR_MIN_MACOS:-14.0}" \
    "$CARGO_RUNNER" build \
      --manifest-path "${CRATE_DIR}/Cargo.toml" \
      --bin "$BINARY_NAME" \
      --release \
      --locked \
      --target "$target" \
      --no-default-features
}

if [[ -f "${ROOT}/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
  # shellcheck source=cmux-next/lib/rust-cache-env.sh
  source "${ROOT}/scripts/cmux-next/lib/rust-cache-env.sh"
  cmux_next_rust_cache_env
fi

if [[ "${#targets[@]}" -eq 1 ]]; then
  build_one_target "${targets[0]}"
else
  build_pids=()
  for target in "${targets[@]}"; do
    build_one_target "$target" &
    build_pids+=("$!")
  done
  build_status=0
  for pid in "${build_pids[@]}"; do
    wait "$pid" || build_status=1
  done
  (( build_status == 0 )) || exit 1
fi

binaries=()
for target in "${targets[@]}"; do
  source_binary="${BUILD_WORK_DIR}/${target}/${target}/release/${BINARY_NAME}"
  [[ -x "$source_binary" ]] || { echo "error: missing ${source_binary}" >&2; exit 1; }
  binaries+=("$source_binary")
done

rm -f "$output_binary"
if [[ "${#binaries[@]}" -eq 1 ]]; then
  rsync -a "${binaries[0]}" "$output_binary"
else
  lipo -create -output "$output_binary" ${binaries[@]+"${binaries[@]}"}
fi
chmod +x "$output_binary"
"$VERIFY_SCRIPT" "$output_binary" --archs "$requested_archs"

if [[ -z "${TARGET_BUILD_DIR:-}" ]]; then
  if [[ -n "$input_key" ]]; then
    tmp_key="$(mktemp "${BUILD_WORK_DIR}/.cmux-diff-sidecar.key.XXXXXX")"
    printf '%s %s\n' "$input_key" "$(diff_sidecar_output_sig)" > "$tmp_key"
    mv -f "$tmp_key" "$key_file"
  fi
  echo "built ${output_binary}"
  exit 0
fi

mkdir -p "$destination_dir"
rm -f "$destination"
rsync -a "$output_binary" "$destination"
chmod +x "$destination"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$destination" >/dev/null
fi

# Xcode's dependency-analysis output is keyed by the normal architecture and
# deployment-target settings. The Xcode phase pins the script overrides to
# those same build settings before invoking this script. The stamp is
# intentionally optional so direct script callers retain override support.
write_stamp

if [[ -n "$input_key" ]]; then
  tmp_key="$(mktemp "${BUILD_WORK_DIR}/.cmux-diff-sidecar.key.XXXXXX")"
  printf '%s %s\n' "$input_key" "$(diff_sidecar_output_sig)" > "$tmp_key"
  mv -f "$tmp_key" "$key_file"
fi
