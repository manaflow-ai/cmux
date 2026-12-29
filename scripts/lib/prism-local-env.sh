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
              local materialized="0"
              local apfs_flag
              apfs_flag="$(printf '%s' "${CMUX_PRISM_APFS_TREE_CACHE:-1}" | tr '[:upper:]' '[:lower:]')"
              if [[ ${#includes[@]} -eq 0 && "$(uname -s)" == "Darwin" ]]                  && [[ "$apfs_flag" != "0" && "$apfs_flag" != "off" && "$apfs_flag" != "false" && "$apfs_flag" != "no" ]]; then
                local apfs_dir="$store/apfs-trees/$tree_hash"
                local apfs_complete="$store/apfs-trees/$tree_hash.complete"
                if [[ -d "$apfs_dir" && ! -L "$apfs_dir" && -f "$apfs_complete" && ! -L "$apfs_complete" ]]; then
                  if cp -cR "$apfs_dir" "$stage_dir" >/dev/null 2>&1; then
                    touch "$apfs_complete" >/dev/null 2>&1 || true
                    materialized="1"
                  else
                    rm -rf "$stage_dir" >/dev/null 2>&1 || true
                  fi
                fi
              fi
              if [[ "$materialized" != "1" ]]; then
                local -a cmd=(prism-bench materialize "$store" "$tree_hash" "$stage_dir" --clone)
                local inc
                for inc in "${includes[@]}"; do
                  cmd+=(--include "$inc")
                done
                "${cmd[@]}" >/dev/null 2>&1 || exit 1
              fi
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
    if [[ -f "$dest/.git" ]] && command -v python3 >/dev/null 2>&1; then
      # Registered Git worktree: .git is a gitdir file, so run `workspace --sync --preserve .git`
      # without `--git`, persist the tree marker inside wt_gitdir, and refresh index via `git-index`.
      if (
        cmux_prism_export_daemon_socket
        PRISM_STORE="$store" python3 -I - "$dest" "$common_git_dir" "$commit" "$store" "${preserves[@]}" <<'PY'
import os, shutil, subprocess, sys, tempfile, uuid
from pathlib import Path

dest = Path(sys.argv[1]).resolve()
common_gitdir = Path(sys.argv[2])
commit = sys.argv[3]
store = Path(sys.argv[4])
preserves = sys.argv[5:]

dot_git = dest / ".git"
raw = dot_git.read_text(encoding="utf-8").strip()
if not raw.startswith("gitdir: "):
    sys.exit(1)
wt_gitdir = Path(raw[len("gitdir: "):])
if not wt_gitdir.is_absolute():
    wt_gitdir = (dest / wt_gitdir).resolve()

cur_head_proc = subprocess.run(["git", "-C", str(dest), "rev-parse", "--verify", "HEAD^{commit}"], capture_output=True, text=True, timeout=15, check=False)
cur_head_sha = cur_head_proc.stdout.strip() if cur_head_proc.returncode == 0 else ""
marker_wt = dest / ".prism-workspace-tree"
marker_gd = wt_gitdir / "prism-workspace-tree"
had_wt_marker = marker_wt.is_file()
cur_tree = ""
if had_wt_marker:
    cur_tree = marker_wt.read_text(encoding="utf-8", errors="ignore").strip()
elif marker_gd.is_file() and cur_head_sha:
    parts = marker_gd.read_text(encoding="utf-8", errors="ignore").strip().split()
    if len(parts) == 2 and parts[0] == cur_head_sha and len(parts[1]) == 64:
        cur_tree = parts[1]
if len(cur_tree) != 64 and cur_head_sha:
    tbc = store / "trees-by-commit" / cur_head_sha
    if tbc.is_file():
        cur_tree = tbc.read_text(encoding="utf-8", errors="ignore").strip()
if len(cur_tree) != 64:
    sys.exit(1)

# Seed single tree-listing blob into prism-bench workspace's PRISM_CACHE/blobs if missing.
_src_blob = store / cur_tree[:2] / cur_tree[2:]
if _src_blob.is_file():
    _pc = os.environ.get("PRISM_CACHE", "").strip()
    if _pc:
        _cdir = Path(_pc).expanduser()
    elif os.environ.get("XDG_CACHE_HOME", "").strip():
        _cdir = Path(os.environ["XDG_CACHE_HOME"].strip()).expanduser() / "prism"
    else:
        _cdir = Path(os.environ.get("HOME", str(Path.home()))).expanduser() / ".cache" / "prism"
    _dst_dir = _cdir / "blobs" / cur_tree[:2]
    _dst_blob = _dst_dir / cur_tree[2:]
    if not _dst_blob.is_file():
        try:
            _dst_dir.mkdir(parents=True, exist_ok=True)
            _fd, _tmp = tempfile.mkstemp(prefix=f".tmp-seed-{cur_tree[:12]}-", dir=str(_dst_dir))
            os.close(_fd)
            try:
                shutil.copyfile(_src_blob, _tmp)
                os.replace(_tmp, _dst_blob)
            except BaseException:
                try:
                    os.unlink(_tmp)
                except OSError:
                    pass
                raise
        except OSError:
            pass

cmd = ["prism-bench", "workspace", str(common_gitdir), commit, str(dest), "--sync", "--preserve", ".git"]
for p in preserves:
    if p and p != ".git":
        cmd.extend(["--preserve", p])

try:
    if not had_wt_marker:
        marker_wt.write_text(f"{cur_tree}\n", encoding="utf-8")
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120, check=False)
    if proc.returncode != 0:
        sys.exit(1)
    if marker_wt.is_file():
        new_tree = marker_wt.read_text(encoding="utf-8", errors="ignore").strip()
        if len(new_tree) == 64:
            marker_gd.write_text(f"{commit} {new_tree}\n", encoding="utf-8")
        if not had_wt_marker:
            marker_wt.unlink(missing_ok=True)
finally:
    if not had_wt_marker:
        marker_wt.unlink(missing_ok=True)

indexed = False
saved = dest / f".prism-wt-gitfile-{os.getpid()}-{uuid.uuid4().hex[:8]}"
if (common_gitdir / "objects").is_dir():
    try:
        os.replace(dot_git, saved)
        shim = dest / ".git"
        try:
            shim.mkdir()
            os.symlink(common_gitdir / "objects", shim / "objects")
            for extra in ("refs", "packed-refs"):
                if (common_gitdir / extra).exists():
                    os.symlink(common_gitdir / extra, shim / extra)
            (shim / "HEAD").write_text(f"{commit}\n", encoding="utf-8")
            gi = subprocess.run(["prism-bench", "git-index", str(dest), commit], capture_output=True, text=True, timeout=30, check=False)
            if gi.returncode == 0 and (shim / "index").is_file():
                os.replace(shim / "index", wt_gitdir / "index")
                indexed = True
        finally:
            shutil.rmtree(shim, ignore_errors=True)
            os.replace(saved, dot_git)
    except OSError:
        if saved.exists() and not dot_git.exists():
            os.replace(saved, dot_git)

(wt_gitdir / "HEAD").write_text(f"{commit}\n", encoding="utf-8")
if not indexed:
    subprocess.run(["git", "-C", str(dest), "read-tree", "HEAD"], check=True, capture_output=True, timeout=120)
    subprocess.run(["git", "-C", str(dest), "update-index", "--refresh", "-q"], check=False, capture_output=True, timeout=120)
PY
      ); then
        return 0
      fi
    elif (
      cmux_prism_export_daemon_socket
      local -a cmd=(env PRISM_STORE="$store" prism-bench workspace "$common_git_dir" "$commit" "$dest" --git --sync)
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
  if [[ -f "$dest/.git" ]]; then
    local _gd
    _gd="$(git -C "$dest" rev-parse --git-dir 2>/dev/null || true)"
    if [[ -n "$_gd" ]]; then
      [[ "$_gd" = /* ]] || _gd="$dest/$_gd"
      rm -f "$_gd/prism-workspace-tree"
    fi
  fi
}

# Run a read-only local check/command with clean-tree prismd L1 Action Cache
# acceleration (Wave 10). Honors Rule #0 (Yield-If-Set) and opt-out kill
# switches (`CMUX_PRISM_AC_RUN=0`, `CMUX_PRISMD_DISABLE=1`, `CMUX_PRISM_DAEMON=off`).
# Never activates in CI, on dirty working trees, or when stdin is piped/redirected.
#
# Usage:
#   cmux_prism_ac_run --scope SCOPE [--repo REPO] [--input-path PATH]... [--extra KEY=VAL]... -- CMD [ARGS...]
# When one or more --input-path values are given, the cache key hashes ONLY those
# declared files/directories so unrelated dirty edits or commits still hit L1 AC.
cmux_prism_ac_run() {
  local scope="" repo="."
  local -a extras=()
  local -a input_paths=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --scope) scope="${2:?missing --scope}"; shift 2 ;;
      --repo) repo="${2:?missing --repo}"; shift 2 ;;
      --input-path) input_paths+=("${2:?missing --input-path}"); shift 2 ;;
      --extra) extras+=("${2:?missing --extra}"); shift 2 ;;
      --) shift; break ;;
      *) echo "cmux_prism_ac_run: unknown option: $1" >&2; return 2 ;;
    esac
  done
  if [[ -z "$scope" || $# -eq 0 ]]; then
    echo "cmux_prism_ac_run: --scope and -- CMD are required" >&2
    return 2
  fi

  local ac_flag
  ac_flag="$(printf '%s' "${CMUX_PRISM_AC_RUN:-1}" | tr '[:upper:]' '[:lower:]')"
  if [[ "$ac_flag" == "0" || "$ac_flag" == "off" || "$ac_flag" == "false" || "$ac_flag" == "no" ]] \
     || cmux_prism__is_disabled \
     || [[ -n "${CI:-}" || -n "${GITHUB_ACTIONS:-}" ]]; then
    "$@"
    return $?
  fi

  local sock=""
  sock="$(cmux_prism_detect_socket 2>/dev/null || true)"
  if [[ -z "$sock" || ! -S "$sock" ]] || ! command -v python3 >/dev/null 2>&1; then
    "$@"
    return $?
  fi

  local extra_joined=""
  if [[ ${#extras[@]} -gt 0 ]]; then
    extra_joined="$(printf '%s\n' "${extras[@]}")"
  fi
  local input_paths_joined=""
  if [[ ${#input_paths[@]} -gt 0 ]]; then
    input_paths_joined="$(printf '%s\n' "${input_paths[@]}")"
  fi

  # Pass script via -c (never a heredoc) so caller stdin is preserved untouched.
  local _py_ac
  _py_ac='
import hashlib, http.client, json, os, platform, socket, stat, subprocess, sys, time
from pathlib import Path

sock, scope, repo_str, extra_raw, input_paths_raw = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
cmd = sys.argv[6:]
repo = Path(repo_str).resolve()
cwd = Path.cwd().resolve()

# Bypass caching when stdin is a pipe/FIFO/socket or non-empty regular file (stdin is not keyed).
try:
    st0 = os.fstat(0)
    has_piped_stdin = (
        stat.S_ISFIFO(st0.st_mode)
        or stat.S_ISSOCK(st0.st_mode)
        or (stat.S_ISREG(st0.st_mode) and st0.st_size > 0)
    )
except OSError:
    has_piped_stdin = False
if has_piped_stdin:
    sys.exit(subprocess.run(cmd).returncode)

def git(*args):
    p = subprocess.run(["git", "-C", str(repo), *args], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10, check=False)
    return p.stdout.strip() if p.returncode == 0 else None

def hash_scoped_inputs(raw_paths):
    h = hashlib.sha256()
    seen_files = 0
    for spec in sorted(raw_paths):
        p = Path(spec)
        target = p if p.is_absolute() else (cwd / p)
        h.update(f"spec:{spec}\0".encode("utf-8"))
        if target.is_symlink():
            try:
                h.update(f"symlink:{os.readlink(target)}\0".encode("utf-8"))
            except OSError:
                return None
        elif target.is_file():
            try:
                st = target.stat()
                fh = hashlib.sha256()
                with target.open("rb") as f:
                    for chunk in iter(lambda: f.read(65536), b""):
                        fh.update(chunk)
                h.update(f"file:{st.st_mode & 0o777:o}:{fh.hexdigest()}\0".encode("utf-8"))
                seen_files += 1
            except OSError:
                return None
        elif target.is_dir():
            for dirpath, dirnames, filenames in os.walk(target):
                dirnames[:] = sorted(d for d in dirnames if d not in (".git", "__pycache__"))
                for fname in sorted(filenames):
                    if fname == ".DS_Store":
                        continue
                    fp = Path(dirpath) / fname
                    rel = fp.relative_to(target).as_posix()
                    seen_files += 1
                    if seen_files > 4096:
                        return None
                    try:
                        if fp.is_symlink():
                            h.update(f"dlink:{rel}:{os.readlink(fp)}\0".encode("utf-8"))
                        else:
                            st = fp.stat()
                            fh = hashlib.sha256()
                            with fp.open("rb") as f:
                                for chunk in iter(lambda: f.read(65536), b""):
                                    fh.update(chunk)
                            h.update(f"dfile:{rel}:{st.st_mode & 0o777:o}:{fh.hexdigest()}\0".encode("utf-8"))
                    except OSError:
                        return None
        elif not target.exists():
            h.update(b"absent\0")
        else:
            return None
    return h.hexdigest()

try:
    cwd_key = str(cwd.relative_to(repo))
except ValueError:
    cwd_key = str(cwd)

input_paths = [x for x in input_paths_raw.splitlines() if x]
scoped_inputs_sha = None
head = None
tree = None
if input_paths:
    scoped_inputs_sha = hash_scoped_inputs(input_paths)
    if not scoped_inputs_sha:
        sys.exit(subprocess.run(cmd).returncode)
    schema = "cmux-prism-ac-run/v2-scoped"
    key_obj = {
        "schema": schema,
        "scope": scope,
        "inputs_sha256": scoped_inputs_sha,
        "cwd": cwd_key,
        "cmd": cmd,
        "extras": [x for x in extra_raw.splitlines() if x],
        "system": platform.system(),
        "machine": platform.machine(),
    }
else:
    clean = git("status", "--porcelain", "--untracked-files=normal") == ""
    tree = git("rev-parse", "HEAD^{tree}") if clean else None
    if not (clean and tree):
        sys.exit(subprocess.run(cmd).returncode)
    schema = "cmux-prism-ac-run/v2-tree"
    key_obj = {
        "schema": schema,
        "scope": scope,
        "tree": tree,
        "cwd": cwd_key,
        "cmd": cmd,
        "extras": [x for x in extra_raw.splitlines() if x],
        "system": platform.system(),
        "machine": platform.machine(),
    }

digest = hashlib.sha256(json.dumps(key_obj, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
ac_path = f"/v1/ac/{scope}/{digest}"

class _UnixConn(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=2.0)
        self._path = path
    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._path)
        self.sock = s

try:
    c = _UnixConn(sock)
    try:
        c.request("GET", ac_path)
        r = c.getresponse()
        raw = r.read(1024 * 1024)
    finally:
        c.close()
    if r.status == 200:
        data = json.loads(raw.decode("utf-8"))
        matched = (
            isinstance(data, dict)
            and data.get("schema") == schema
            and data.get("status") == "passed"
            and (
                (scoped_inputs_sha is not None and data.get("inputs_sha256") == scoped_inputs_sha)
                or (scoped_inputs_sha is None and data.get("tree") == tree)
            )
        )
        if matched:
            out = data.get("stdout") or ""
            if out:
                sys.stdout.write(out)
            _el = data.get("elapsed_s", 0.0)
            sys.stderr.write(f"[prismd-cache hit] {scope} ({_el:.2f}s saved)\n")
            sys.exit(0)
except Exception:
    pass

t0 = time.monotonic()
proc = subprocess.run(cmd, capture_output=True, text=True)
elapsed = round(time.monotonic() - t0, 3)
if proc.stdout:
    sys.stdout.write(proc.stdout)
if proc.stderr:
    sys.stderr.write(proc.stderr)

if proc.returncode == 0:
    stable = (
        (scoped_inputs_sha is not None and hash_scoped_inputs(input_paths) == scoped_inputs_sha)
        or (
            scoped_inputs_sha is None
            and git("status", "--porcelain", "--untracked-files=normal") == ""
            and git("rev-parse", "HEAD^{tree}") == tree
        )
    )
    if stable:
        entry = {
            "schema": schema,
            "status": "passed",
            "elapsed_s": elapsed,
            "stdout": proc.stdout[:56000],
        }
        if scoped_inputs_sha is not None:
            entry["inputs_sha256"] = scoped_inputs_sha
        else:
            entry["tree"] = tree
        payload = json.dumps(entry, separators=(",", ":")).encode("utf-8")
        if len(payload) <= 60000:
            try:
                c = _UnixConn(sock)
                try:
                    c.request("PUT", ac_path, body=payload, headers={
                        "Content-Type": "application/json",
                        "Content-Length": str(len(payload)),
                        "X-Prism-TTL-Seconds": "604800",
                    })
                    c.getresponse().read(4096)
                finally:
                    c.close()
            except Exception:
                pass

sys.exit(proc.returncode)
'
  python3 -I -c "$_py_ac" "$sock" "$scope" "$repo" "$extra_joined" "$input_paths_joined" "$@"
}
