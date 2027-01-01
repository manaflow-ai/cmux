#!/usr/bin/env bash
# Opt-in/auto-detect local Prism daemon socket and fast git-checkout helpers for
# cmux local dev, worktree, and fast-check scripts.
#
# Invariants:
#   - Rule #0 (Yield-If-Set): if PRISM_DAEMON_SOCKET is already set in the
#     environment (even empty ""), never override it. Also honor
#     CMUX_PRISMD_DISABLE=1 and CMUX_PRISM_DAEMON=0|off|false|no.
#   - Graceful fallback: when prismd or prism-bench is unavailable, stale, or
#     returns non-zero, callers fall back cleanly to plain git/local behavior.

cmux_prism__is_disabled() {
  if [[ "${CMUX_PRISMD_DISABLE:-0}" == "1" ]]; then
    return 0
  fi
  local flag
  flag="$(printf '%s' "${CMUX_PRISM_DAEMON:-}" | tr '[:upper:]' '[:lower:]')"
  case "$flag" in
    0|off|false|no) return 0 ;;
  esac
  return 1
}

cmux_prism__probe_socket() {
  local sock="$1"
  [[ -n "$sock" && -S "$sock" ]] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(0.5)
try:
    s.connect(sys.argv[1])
except OSError:
    sys.exit(1)
finally:
    s.close()
' "$sock" >/dev/null 2>&1
    return $?
  fi
  return 0
}

cmux_prism__real_home() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null && return 0
  fi
  printf '%s\n' "${HOME:-}"
}

# Print the resolved live PRISM_DAEMON_SOCKET path (or exit 1 if disabled/absent).
cmux_prism_detect_socket() {
  if cmux_prism__is_disabled; then
    return 1
  fi
  # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "".
  if [[ -n "${PRISM_DAEMON_SOCKET+set}" ]]; then
    if [[ -n "$PRISM_DAEMON_SOCKET" ]]; then
      printf '%s\n' "$PRISM_DAEMON_SOCKET"
      return 0
    fi
    return 1
  fi

  local -a candidates=()
  if [[ -n "${CMUX_PRISMD_SOCKET:-}" ]]; then
    candidates+=("$CMUX_PRISMD_SOCKET")
  fi
  if [[ $# -gt 0 ]]; then
    candidates+=("$@")
  else
    local real_home
    real_home="$(cmux_prism__real_home)"
    if [[ -n "$real_home" ]]; then
      candidates+=("$real_home/Library/Caches/cmux-prismd/prismd.sock")
    fi
    if [[ -n "${HOME:-}" && "$HOME" != "$real_home" ]]; then
      candidates+=("$HOME/Library/Caches/cmux-prismd/prismd.sock")
    fi
    candidates+=("/run/cmux-prismd/prismd.sock")
  fi

  local cand
  for cand in "${candidates[@]}"; do
    if cmux_prism__probe_socket "$cand"; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

# Export PRISM_DAEMON_SOCKET (and PRISM_ARTIFACT_BIN) iff unset and available.
# Always returns 0 so sourcing/calling never fails a dev script.
cmux_prism_export_daemon_socket() {
  if cmux_prism__is_disabled; then
    return 0
  fi
  if [[ -z "${PRISM_ARTIFACT_BIN+set}" ]]; then
    local real_home
    real_home="$(cmux_prism__real_home)"
    if [[ -n "$real_home" && -x "$real_home/.local/bin/prism-artifact" ]]; then
      export PRISM_ARTIFACT_BIN="$real_home/.local/bin/prism-artifact"
    elif [[ -n "${HOME:-}" && -x "$HOME/.local/bin/prism-artifact" ]]; then
      export PRISM_ARTIFACT_BIN="$HOME/.local/bin/prism-artifact"
    fi
  fi
  if [[ -n "${PRISM_DAEMON_SOCKET+set}" ]]; then
    return 0
  fi
  local detected=""
  if detected="$(cmux_prism_detect_socket "$@")"; then
    export PRISM_DAEMON_SOCKET="$detected"
  fi
  return 0
}

cmux_prism__default_store() {
  if [[ -n "${PRISM_STORE:-}" ]]; then
    printf '%s\n' "$PRISM_STORE"
    return 0
  fi
  local real_home
  real_home="$(cmux_prism__real_home)"
  if [[ -n "$real_home" && -d "$real_home/.local/state.noindex/prism-store" ]]; then
    printf '%s\n' "$real_home/.local/state.noindex/prism-store"
    return 0
  fi
  if [[ -n "${HOME:-}" && -d "$HOME/.local/state.noindex/prism-store" ]]; then
    printf '%s\n' "$HOME/.local/state.noindex/prism-store"
    return 0
  fi
  printf '%s\n' "${real_home:-${HOME:-}}/.local/state/prism-store"
}

# Materialize a git worktree at COMMIT into DEST using prism-bench git-checkout
# when available and cached, transparently falling back to plain
# `git worktree add` on miss or error.
#
# When --branch NAME is given, creates a full registered git worktree via
# `git worktree add --no-checkout -b NAME DEST COMMIT` and hydrates its working
# tree + stat-exact index from prism-bench git-checkout (14x+ faster than plain
# git worktree add on macOS APFS, with clean `git diff-files` & `git status`).
#
# Usage:
#   cmux_prism_git_checkout --repo REPO --commit SHA --dest DEST \
#     [--branch NAME [--no-track]] [--store STORE] [--origin URL] \
#     [--include PREFIX]... [--no-prism]
cmux_prism_git_checkout() {
  local repo="" commit="" dest="" branch="" no_track="0" store="" origin_url="" no_prism="0"
  local -a includes=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) repo="${2:?missing --repo}"; shift 2 ;;
      --commit) commit="${2:?missing --commit}"; shift 2 ;;
      --dest) dest="${2:?missing --dest}"; shift 2 ;;
      --branch) branch="${2:?missing --branch}"; shift 2 ;;
      --no-track) no_track="1"; shift ;;
      --store) store="${2:?missing --store}"; shift 2 ;;
      --origin) origin_url="${2:?missing --origin}"; shift 2 ;;
      --include) includes+=("${2:?missing --include}"); shift 2 ;;
      --no-prism) no_prism="1"; shift ;;
      *) echo "cmux_prism_git_checkout: unknown option: $1" >&2; return 2 ;;
    esac
  done

  if [[ -z "$repo" || -z "$commit" || -z "$dest" ]]; then
    echo "cmux_prism_git_checkout: --repo, --commit, and --dest are required" >&2
    return 2
  fi

  local prism_flag
  prism_flag="$(printf '%s' "${CMUX_PRISM_CHECKOUT:-1}" | tr '[:upper:]' '[:lower:]')"
  case "$prism_flag" in
    0|off|false|no) no_prism="1" ;;
  esac

  if [[ "$no_prism" != "1" ]] && command -v prism-bench >/dev/null 2>&1; then
    [[ -n "$store" ]] || store="$(cmux_prism__default_store)"
    local tree_file="$store/trees-by-commit/$commit"
    if [[ -d "$store" && -f "$tree_file" ]]; then
      local tree_hash
      tree_hash="$(tr -d '[:space:]' < "$tree_file" 2>/dev/null || true)"
      if [[ -n "$tree_hash" ]]; then
        local common_git_dir
        common_git_dir="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || printf '%s' "$repo")"
        local tmp_pack=""
        tmp_pack="$(mktemp "${TMPDIR:-/tmp}/cmux-prism-pack.XXXXXX")"
        if [[ -n "$branch" ]]; then
          rm -f "$tmp_pack"
          mkdir -p "$(dirname "$dest")"
          local -a wt_add=(git -C "$repo" worktree add --no-checkout)
          [[ "$no_track" == "1" ]] && wt_add+=(--no-track)
          wt_add+=(-b "$branch" "$dest" "$commit")
          if "${wt_add[@]}" >/dev/null 2>&1; then
            local stage_parent=""
            stage_parent="$(mktemp -d "$(dirname "$dest")/.cmux-prism-stage.XXXXXX")"
            local stage_dir="$stage_parent/checkout"
            if (
              cmux_prism_export_daemon_socket
              local -a cmd=(prism-bench materialize "$store" "$tree_hash" "$stage_dir" --clone)
              local inc
              for inc in "${includes[@]}"; do
                cmd+=(--include "$inc")
              done
              "${cmd[@]}" >/dev/null 2>&1 || exit 1
              local indexed="0"
              if [[ ${#includes[@]} -eq 0 ]]; then
                if python3 -I - "$dest" "$stage_dir" "$common_git_dir" "$commit" <<'PY'
import errno, os, shutil, subprocess, sys, tempfile
from pathlib import Path
dest, stage, common, sha = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
dot_git = dest / ".git"
if not dot_git.is_file() or not (common / "objects").is_dir():
    sys.exit(1)
raw = dot_git.read_text(encoding="utf-8").strip()
if not raw.startswith("gitdir: "):
    sys.exit(1)
wt_gitdir = Path(raw[len("gitdir: "):])
if not wt_gitdir.is_absolute():
    wt_gitdir = (dest / wt_gitdir).resolve()
shim = stage / ".git"
try:
    shim.mkdir()
    os.symlink(common / "objects", shim / "objects")
    for extra in ("refs", "packed-refs"):
        if (common / extra).exists():
            os.symlink(common / extra, shim / extra)
    (shim / "HEAD").write_text(f"{sha}\n", encoding="utf-8")
    p = subprocess.run(["prism-bench", "git-index", str(stage), sha], capture_output=True, timeout=30, check=False)
    idx = shim / "index"
    if p.returncode != 0 or not idx.is_file():
        sys.exit(1)
    dst_idx = wt_gitdir / "index"
    try:
        os.replace(idx, dst_idx)
    except OSError as exc:
        if exc.errno != errno.EXDEV:
            raise
        fd, tmp_name = tempfile.mkstemp(prefix=".cmux-prism-index-", dir=str(wt_gitdir))
        os.close(fd)
        shutil.copyfile(idx, tmp_name)
        os.replace(tmp_name, dst_idx)
finally:
    shutil.rmtree(shim, ignore_errors=True)
PY
                then
                  indexed="1"
                fi
              fi
              python3 -I - "$dest" "$stage_dir" <<'PY'
import os, sys
from pathlib import Path
dest = Path(sys.argv[1])
stage = Path(sys.argv[2])
for name in os.listdir(stage):
    if name == ".git":
        continue
    os.replace(stage / name, dest / name)
PY
              if [[ "$indexed" != "1" ]]; then
                git -C "$dest" read-tree HEAD >/dev/null 2>&1 || exit 1
                git -C "$dest" update-index --refresh -q >/dev/null 2>&1 || true
              fi
            ); then
              rm -rf "$stage_parent"
              git -C "$dest" hook run --ignore-missing post-checkout -- "0000000000000000000000000000000000000000" "$commit" 1 >/dev/null 2>&1 || true
              return 0
            fi
            rm -rf "$stage_parent"
            git -C "$repo" worktree remove --force --force "$dest" >/dev/null 2>&1 || true
            rm -rf "$dest"
            git -C "$repo" worktree prune >/dev/null 2>&1 || true
            git -C "$repo" branch -D "$branch" >/dev/null 2>&1 || true
          fi
        else
          if (
            cmux_prism_export_daemon_socket
            if prism-bench git-pack "$common_git_dir" "$commit" "$tmp_pack" >/dev/null 2>&1; then
              local -a cmd=(prism-bench git-checkout "$store" "$tree_hash" "$tmp_pack" "$commit" "$dest")
              if [[ -n "$origin_url" ]]; then
                cmd+=(--origin "$origin_url")
              fi
              local inc
              for inc in "${includes[@]}"; do
                cmd+=(--include "$inc")
              done
              "${cmd[@]}" >/dev/null 2>&1
            else
              exit 1
            fi
          ); then
            rm -f "$tmp_pack"
            return 0
          fi
          rm -f "$tmp_pack"
          rm -rf "$dest"
        fi
      fi
    fi
  fi

  # Plain git fallback (zero regressions when prismd/prism-bench/cache is absent).
  mkdir -p "$(dirname "$dest")"
  if [[ -n "$branch" ]]; then
    local -a fb=(git -C "$repo" worktree add)
    [[ "$no_track" == "1" ]] && fb+=(--no-track)
    fb+=(-b "$branch" "$dest" "$commit")
    "${fb[@]}" >/dev/null
  else
    git -C "$repo" worktree add --detach "$dest" "$commit" >/dev/null
  fi
}

# Incrementally sync an existing checkout at DEST to COMMIT using
# `prism-bench workspace --git --sync`, refusing dirty tracked edits unless
# --force is passed and transparently falling back to `git checkout --detach`.
#
# Usage:
#   cmux_prism_git_sync --repo REPO --dest DEST --commit SHA \
#     [--preserve PATH]... [--force] [--store STORE] [--no-prism]
cmux_prism_git_sync() {
  local repo="" dest="" commit="" store="" force="0" no_prism="0"
  local -a preserves=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) repo="${2:?missing --repo}"; shift 2 ;;
      --dest) dest="${2:?missing --dest}"; shift 2 ;;
      --commit) commit="${2:?missing --commit}"; shift 2 ;;
      --preserve) preserves+=("${2:?missing --preserve}"); shift 2 ;;
      --force) force="1"; shift ;;
      --store) store="${2:?missing --store}"; shift 2 ;;
      --no-prism) no_prism="1"; shift ;;
      *) echo "cmux_prism_git_sync: unknown option: $1" >&2; return 2 ;;
    esac
  done

  if [[ -z "$repo" || -z "$dest" || -z "$commit" ]]; then
    echo "cmux_prism_git_sync: --repo, --dest, and --commit are required" >&2
    return 2
  fi
  if [[ ! -d "$dest" ]]; then
    echo "cmux_prism_git_sync: destination does not exist: $dest" >&2
    return 1
  fi
  if [[ "$force" != "1" && -e "$dest/.git" ]]; then
    if [[ -n "$(git -C "$dest" status --porcelain --untracked-files=no 2>/dev/null || true)" ]]; then
      echo "cmux_prism_git_sync: refusing to sync dirty checkout $dest without --force" >&2
      return 1
    fi
  fi

  local prism_flag
  prism_flag="$(printf '%s' "${CMUX_PRISM_CHECKOUT:-1}" | tr '[:upper:]' '[:lower:]')"
  case "$prism_flag" in
    0|off|false|no) no_prism="1" ;;
  esac

  if [[ "$no_prism" != "1" ]] && command -v prism-bench >/dev/null 2>&1; then
    [[ -n "$store" ]] || store="$(cmux_prism__default_store)"
    local common_git_dir
    common_git_dir="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || printf '%s' "$repo")"
    if (
      cmux_prism_export_daemon_socket
      export PRISM_STORE="$store"
      local -a cmd=(prism-bench workspace "$common_git_dir" "$commit" "$dest" --git --sync)
      local p
      for p in "${preserves[@]}"; do
        cmd+=(--preserve "$p")
      done
      "${cmd[@]}" >/dev/null 2>&1
    ); then
      return 0
    fi
  fi

  local -a fb=(git -C "$dest" checkout -q --detach)
  [[ "$force" == "1" ]] && fb+=(--force)
  fb+=("$commit")
  "${fb[@]}"
}
