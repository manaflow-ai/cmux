# shellcheck shell=bash
# Sourced after origin-net.sh (net_retry). generate-third-party-notices.sh reads the remote browser
# host crate at its pin's source_commit from this fetch.
#
# rbh_fetch_source ROOT GIT_DIR REV REMOTE: makes GIT_DIR a fresh repository whose FETCH_HEAD is REV.
#
# A full checkout at ROOT lends its objects (and, on a warm nightly builder, the fleet mirror's that
# it borrows), so the remote sends only what REV adds. A lone `--depth 1` fetch asks GitHub to pack
# the whole tree: nightly run 45796327994 (2026-11-26) lost 48 min to it, every attempt ending
# `curl 56` / `bad pack header` (reproduced off the fleet too), while the same fetch with the mirror
# lent took 33 s and 244 KB. A shallow ROOT cannot lend its history (the remote would leave out
# objects only its missing ancestors hold), so it, and a failed lent fetch, take the lone fetch.
#
# CMUX_SOURCE_CACHE_URL (optional): a read-only source cache tried before any fetch. A pinned commit's source never
# changes, and run 47442234064 (2026-12-04) published nothing because the runner's proxy to github.com died during
# this fetch. The cache holds a git pack of REV restricted to RBH_CACHE_PATHS at
#   $CMUX_SOURCE_CACHE_URL/git/<REV>/<first 16 hex of sha256 of the sorted, newline-joined paths>.pack
# The pack goes through `git index-pack`, which checks every object against its id, then REV and each path must
# resolve in it; a miss, a bad pack or an unset URL falls through to the fetches below. Unset, nothing is read.
RBH_CACHE_PATHS=(cmux-tui/Cargo.toml cmux-tui/crates)

rbh_cache_url() { # REV: the cache URL of REV's pack, or fail when no cache is set
  local base="${CMUX_SOURCE_CACHE_URL:-}" digest
  [[ -n "$base" && "$1" =~ ^[0-9a-f]{40}$ ]] || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    digest="$(printf '%s\n' "${RBH_CACHE_PATHS[@]}" | LC_ALL=C sort -u | sha256sum | cut -c1-16)"
  else
    digest="$(printf '%s\n' "${RBH_CACHE_PATHS[@]}" | LC_ALL=C sort -u | shasum -a 256 | cut -c1-16)"
  fi
  printf '%s/git/%s/%s.pack' "${base%/}" "$1" "$digest"
}

# One read: the environment's route first, then direct, since a dead loopback proxy must not turn a hit into a miss.
rbh_cache_curl() { # curl ARGS...
  curl --fail --silent --location --connect-timeout 10 --max-time "${CMUX_SOURCE_CACHE_MAX_S:-300}" "$@" 2>/dev/null ||
    curl --fail --silent --location --noproxy '*' --connect-timeout 10 --max-time "${CMUX_SOURCE_CACHE_MAX_S:-300}" "$@" 2>/dev/null
}

# rbh_cache_has REV: the cache answers for REV's source (no network fetch needed).
rbh_cache_has() {
  local url
  url="$(rbh_cache_url "$1")" || return 1
  rbh_cache_curl --head -o /dev/null "$url"
}

# rbh_cache_get REV DIR: DIR (a fresh repository) gets REV's objects under RBH_CACHE_PATHS and FETCH_HEAD = REV.
rbh_cache_get() {
  local rev="$1" dir="$2" url pack p
  url="$(rbh_cache_url "$rev")" || return 1
  pack="$(git -C "$dir" rev-parse --path-format=absolute --git-dir)/source-cache.pack"
  rbh_cache_curl -o "$pack" "$url" || { rm -f "$pack"; echo "source cache: $rev not there; fetching" >&2; return 1; }
  if ! git -C "$dir" index-pack --stdin <"$pack" >/dev/null 2>&1; then
    rm -f "$pack"; echo "warn: source cache: the pack for $rev does not read as git objects; fetching" >&2; return 1
  fi
  rm -f "$pack"
  # Batch commit + path existence checks into one git cat-file --batch-check fork.
  local _idx=0 _oid_line
  while IFS= read -r _oid_line; do
    if (( _idx == 0 )); then
      case "$_oid_line" in
        *" missing"|*" ambiguous"|"missing"|"") echo "warn: source cache: $rev is not in its pack; fetching" >&2; return 1 ;;
      esac
    else
      p="${RBH_CACHE_PATHS[$((_idx - 1))]}"
      case "$_oid_line" in
        *" missing"|*" ambiguous"|"missing"|"") echo "warn: source cache: $p is not in $rev's pack; fetching" >&2; return 1 ;;
      esac
    fi
    _idx=$((_idx + 1))
  done < <(
    { printf '%s^{commit}\n' "$rev"; for p in "${RBH_CACHE_PATHS[@]}"; do printf '%s:%s\n' "$rev" "$p"; done; } \
      | git -C "$dir" cat-file --batch-check='%(objectname)' 2>/dev/null || echo missing
  )
  (( _idx == ${#RBH_CACHE_PATHS[@]} + 1 )) || { echo "warn: source cache: $rev pack check incomplete; fetching" >&2; return 1; }
  printf '%s\n' "$rev" >"$(git -C "$dir" rev-parse --path-format=absolute --git-path FETCH_HEAD)"
}

# rbh_extract GITDIR DEST: REV's RBH_CACHE_PATHS out of GITDIR (FETCH_HEAD) into DEST, one path at a time from its own
# tree. Never `git archive REV PATH...`: git 2.55+ reads every tree of REV for a pathspec archive, and a cache pack
# holds only the named paths' objects, so that archive fails on a hit ("fatal: unable to read tree").
rbh_extract() {
  local dir="$1" dest="$2" p
  for p in "${RBH_CACHE_PATHS[@]}"; do
    if [[ "$(git -C "$dir" cat-file -t "FETCH_HEAD:$p")" == tree ]]; then
      git -C "$dir" archive --prefix="$p/" "FETCH_HEAD:$p" | tar -x -C "$dest" || return 1
    else
      mkdir -p "$dest/$(dirname "$p")" && git -C "$dir" cat-file blob "FETCH_HEAD:$p" >"$dest/$p" || return 1
    fi
  done
}

# rbh_tree_ids DIR PATH...: "<path> <git object id>" for each PATH as it is on disk under DIR, hashed from its bytes
# into a throwaway object store (the ids git gives the same content at a commit), so a kept extract can be checked
# against the ids its commit had when it was written, not trusted for being there.
rbh_tree_ids() {
  local dir="$1" tmp root p _idx _oid_line; shift
  local _paths=("$@")
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/rbh-verify.XXXXXX")" || return 1
  if git init --quiet --bare "$tmp/g" &&
     GIT_INDEX_FILE="$tmp/index" git --git-dir="$tmp/g" --work-tree="$dir" -c core.autocrlf=false add -A -f -- "${_paths[@]}" &&
     root="$(GIT_INDEX_FILE="$tmp/index" git --git-dir="$tmp/g" write-tree)"; then
    _idx=0
    while IFS= read -r _oid_line; do
      p="${_paths[$_idx]}"; _idx=$((_idx + 1))
      case "$_oid_line" in
        *" missing"|*" ambiguous"|"missing"|"") printf '%s \n' "$p" ;;
        *) printf '%s %s\n' "$p" "$_oid_line" ;;
      esac
    done < <(
      for p in "${_paths[@]}"; do printf '%s:%s\n' "$root" "$p"; done \
        | git --git-dir="$tmp/g" cat-file --batch-check='%(objectname)' 2>/dev/null
    )
  fi
  rm -rf "$tmp"
}

# rbh_commit_ids GITDIR PATH...: the same lines for FETCH_HEAD's PATHs, written beside an extract as its key.
rbh_commit_ids() {
  local dir="$1" p _idx=0 _oid_line; shift
  local _paths=("$@")
  (( ${#_paths[@]} > 0 )) || return 0
  while IFS= read -r _oid_line; do
    p="${_paths[$_idx]}"; _idx=$((_idx + 1))
    case "$_oid_line" in
      *" missing"|*" ambiguous"|"missing"|"") printf '%s \n' "$p" ;;
      *) printf '%s %s\n' "$p" "$_oid_line" ;;
    esac
  done < <(
    for p in "${_paths[@]}"; do printf 'FETCH_HEAD:%s\n' "$p"; done \
      | git -C "$dir" cat-file --batch-check='%(objectname)' 2>/dev/null
  )
}

# rbh_has_local_paths GITDIR REV: 0 when REV and every RBH_CACHE_PATHS entry exist locally without lazy promisor fetches.
rbh_has_local_paths() {
  local dir="$1" rev="$2" p _count=0 _oid_line
  while IFS= read -r _oid_line; do
    case "$_oid_line" in
      *" missing"|*" ambiguous"|"missing"|"") return 1 ;;
    esac
    _count=$((_count + 1))
  done < <(
    { printf '%s^{commit}\n' "$rev"; for p in "${RBH_CACHE_PATHS[@]}"; do printf '%s:%s\n' "$rev" "$p"; done; } \
      | GIT_NO_LAZY_FETCH=1 git -c safe.directory="$dir" -C "$dir" cat-file --batch-check='%(objectname)' 2>/dev/null || echo missing
  )
  (( _count == ${#RBH_CACHE_PATHS[@]} + 1 ))
}

# rbh_try_host_mirror DIR REV: lend a ready, non-partial local host mirror's objects when it already holds REV.
rbh_try_host_mirror() {
  local dir="$1" rev="$2" m mp mlent gdir="${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}"
  for m in "${gdir%/}/cmux.git" "${CMUX_GIT_MIRROR_LINUX:-/var/lib/cmux-git/cmux.git}"; do
    m="${m%/}"
    if ! { [[ -f "$m/glaeda-verified" && ! -e "$m/glaeda-repair-pending" ]] || [[ -e "$m/cmux-ready" && ! -e "$(dirname "$m")/repair" ]]; }; then
      continue
    fi
    mp="$(git -c safe.directory="$m" --git-dir="$m" config --get extensions.partialClone 2>/dev/null || true)"
    [[ -z "$mp" ]] || continue
    GIT_NO_LAZY_FETCH=1 git -c safe.directory="$m" --git-dir="$m" cat-file -e "$rev^{commit}" 2>/dev/null || continue
    mlent="$(git -C "$dir" rev-parse --path-format=absolute --git-path objects/info/alternates)"
    mkdir -p "$(dirname "$mlent")"
    if git -c safe.directory="$m" --git-dir="$m" rev-parse --path-format=absolute --git-path objects >"$mlent"       && rbh_has_local_paths "$dir" "$rev"; then
      printf '%s\n' "$rev" >"$(git -C "$dir" rev-parse --path-format=absolute --git-path FETCH_HEAD)"
      return 0
    fi
    rm -rf "$dir" && git init --quiet "$dir"
  done
  return 1
}

rbh_fetch_source() {
  local root="$1" dir="$2" rev="$3" remote="$4"
  rm -rf "$dir" && git init --quiet "$dir"
  local shallow partial have_local=0
  shallow="$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null || echo true)"
  partial="$(git -C "$root" config --get extensions.partialClone 2>/dev/null || true)"
  if [[ $shallow == false && -z $partial ]] && rbh_has_local_paths "$root" "$rev"; then
    have_local=1
  fi
  # A shallow or partial-clone checkout lends nothing below (a promisor checkout's bare cat-file -e
  # without GIT_NO_LAZY_FETCH=1 silently fetches gigabytes from origin: RC run 48901340321 spent 437 s /
  # 2901 MiB there). Check a ready host mirror, then CMUX_SOURCE_CACHE_URL, before any remote fetch.
  if (( ! have_local )) && rbh_try_host_mirror "$dir" "$rev"; then
    echo "remote browser host source $rev: read from host git mirror"
    return 0
  fi
  if [[ -n "${CMUX_SOURCE_CACHE_URL:-}" ]] && (( ! have_local )); then
    if rbh_cache_get "$rev" "$dir"; then
      echo "remote browser host source $rev: read from the source cache"
      return 0
    fi
    rm -rf "$dir" && git init --quiet "$dir"
  fi
  if [[ $shallow == false && -z $partial ]]; then
    local lent
    lent="$(git -C "$dir" rev-parse --path-format=absolute --git-path objects/info/alternates)"
    mkdir -p "$(dirname "$lent")"
    git -C "$root" rev-parse --path-format=absolute --git-path objects >"$lent"
    if rbh_has_local_paths "$dir" "$rev"; then
      printf '%s\n' "$rev" >"$(git -C "$dir" rev-parse --path-format=absolute --git-path FETCH_HEAD)"
      echo "remote browser host source $rev: already in this checkout's objects"
      return 0
    fi
    if net_retry "fetch the remote browser host source $rev beside this checkout's objects" \
      git -C "$dir" fetch --no-recurse-submodules --quiet --no-tags "$remote" "$rev"; then
      echo "remote browser host source $rev: fetched beside this checkout's objects"
      return 0
    fi
    echo "warn: fetching $rev beside this checkout's objects failed; fetching it alone" >&2
    rm -rf "$dir" && git init --quiet "$dir"
  fi
  net_retry "fetch the remote browser host source $rev" git -C "$dir" fetch --no-recurse-submodules --quiet --depth 1 "$remote" "$rev" || return
  # Every way out prints one line, so the build log always says where the source came from.
  echo "remote browser host source $rev: fetched alone from $remote"
}
