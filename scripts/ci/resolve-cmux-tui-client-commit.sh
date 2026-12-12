#!/usr/bin/env bash
# resolve-cmux-tui-client-commit.sh — print the cmux-tui commit whose published client
# an app bundle should carry.
#
# The `cmux-tui artifacts` workflow publishes one client build per main commit that
# touches cmux-tui or its build inputs, at
# https://files.cmux.com/cmux-tui/<commit>/manifest.json. The app workflows bundle the
# client of the newest such commit in the checked-out history.
#
# A bare `git log -1 -- <paths>` is wrong on CI: actions/checkout clones with depth 1,
# and in a one-commit history the grafted root shows every file as added, so the answer
# is always HEAD. HEAD has a published client only when it touched cmux-tui itself, so
# the download 404s on almost every push. This deepens a shallow clone until real
# cmux-tui history is visible, ignores shallow boundary commits, and walks candidates
# newest first until one has a published manifest.
#
# Candidates come from the full history, merge commits included, and are grouped by the
# content of the client inputs. The client depends only on that content, so any
# published commit in a group stands for all of it. Without this, a branch-side merge
# commit that reached main through a merge-commit PR (52020d35 via #14090) was the
# "newest" candidate while only the PR's main-side merge (f4b331d15) was published, and
# every reload build failed in exact mode.
#
# Usage: scripts/ci/resolve-cmux-tui-client-commit.sh [--max-fallback <n>] [--head <rev>]
#   --max-fallback <n>  older input versions (groups of commits with identical client
#                       inputs) that may stand in when no commit with newer inputs has a
#                       manifest yet (artifacts run failed or still running). Default 0: a
#                       commit with HEAD's exact inputs must be published, or this fails.
#   --head <rev>        history to search (default HEAD).
# Env: CMUX_TUI_CLIENT_MANIFEST_BASE (default https://files.cmux.com/cmux-tui),
#      CMUX_TUI_CLIENT_REMOTE (default origin; where a shallow clone deepens from),
#      CMUX_TUI_CLIENT_MIRROR (default /Users/Shared/cmux-build-fleet/git/cmux.git when it is
#      a git directory; a local mirror each deepen tries first, so a GitHub 403 or outage does
#      not fail the nightly; empty turns it off),
#      CMUX_TUI_CLIENT_FETCH_ATTEMPTS (default 5; tries per deepen before giving up),
#      CMUX_TUI_CLIENT_FETCH_RETRY_SECONDS (default 2; first backoff, doubles per try),
#      CMUX_TUI_CLIENT_PROBE_RETRY_SECONDS (default 3; wait between manifest probes after
#      a transient failure; a 404 never waits).
# The chosen 40-hex commit is the only stdout line; diagnostics go to stderr.
# Exit 0 chosen; 4 not published: every probe of the allowed candidates was a definitive
# miss (HTTP 404/410), so the artifacts run for HEAD's inputs failed or was coalesced
# away and a caller may take an older tree (reload-build.yml takes the nightly's,
# scripts/cmux-next/older-tree-for-tip.sh); 1 lookup failed (a probe still failed
# after its retries, or the history could not be read): "not published" is unknown;
# 64 usage error.
set -euo pipefail

PATHS=(cmux-tui ghostty ghostty-next .github/workflows/cmux-tui-artifacts.yml .github/workflows/cmux-tui-build-package.yml)
BASE="${CMUX_TUI_CLIENT_MANIFEST_BASE:-https://files.cmux.com/cmux-tui}"
REMOTE="${CMUX_TUI_CLIENT_REMOTE:-origin}"
MIRROR="${CMUX_TUI_CLIENT_MIRROR-/Users/Shared/cmux-build-fleet/git/cmux.git}"
if [[ -n "$MIRROR" ]] && ! git --git-dir="$MIRROR" rev-parse --git-dir >/dev/null 2>&1; then
  MIRROR=""
fi
MAX_FALLBACK=0
HEAD_REV=HEAD

log() { echo "resolve-cmux-tui-client-commit: $*" >&2; }
usage() { sed -n '2,28p' "$0"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --max-fallback) shift; MAX_FALLBACK="${1:?--max-fallback needs a value}" ;;
    --head) shift; HEAD_REV="${1:?--head needs a value}" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 64 ;;
  esac
  shift
done
case "$MAX_FALLBACK" in
  ''|*[!0-9]*) echo "error: --max-fallback must be a non-negative integer" >&2; exit 64 ;;
esac
# Decimal, so a value with a leading zero (08) is not read as octal by the arithmetic below.
MAX_FALLBACK=$((10#$MAX_FALLBACK))
FETCH_ATTEMPTS="${CMUX_TUI_CLIENT_FETCH_ATTEMPTS:-5}"
FETCH_RETRY_SECONDS="${CMUX_TUI_CLIENT_FETCH_RETRY_SECONDS:-2}"
PROBE_RETRY_SECONDS="${CMUX_TUI_CLIENT_PROBE_RETRY_SECONDS:-3}"
case "$FETCH_ATTEMPTS" in
  ''|*[!0-9]*) echo "error: CMUX_TUI_CLIENT_FETCH_ATTEMPTS must be a positive integer" >&2; exit 64 ;;
esac
case "$FETCH_RETRY_SECONDS" in
  ''|*[!0-9]*) echo "error: CMUX_TUI_CLIENT_FETCH_RETRY_SECONDS must be a non-negative integer" >&2; exit 64 ;;
esac
case "$PROBE_RETRY_SECONDS" in
  ''|*[!0-9]*) echo "error: CMUX_TUI_CLIENT_PROBE_RETRY_SECONDS must be a non-negative integer" >&2; exit 64 ;;
esac
# Normalize before the positive check so an all-zero spelling (00) is rejected too.
FETCH_ATTEMPTS=$((10#$FETCH_ATTEMPTS))
FETCH_RETRY_SECONDS=$((10#$FETCH_RETRY_SECONDS))
PROBE_RETRY_SECONDS=$((10#$PROBE_RETRY_SECONDS))
if [[ $FETCH_ATTEMPTS -lt 1 ]]; then
  echo "error: CMUX_TUI_CLIENT_FETCH_ATTEMPTS must be a positive integer" >&2
  exit 64
fi

head_sha="$(git rev-parse --verify "${HEAD_REV}^{commit}")"
shallow_file="$(git rev-parse --git-path shallow)"
want=$((MAX_FALLBACK + 1))

is_shallow_boundary() {
  [[ -f "$shallow_file" ]] && grep -qx "$1" "$shallow_file"
}

# Candidates: commits in the history that touch the client inputs, newest first. A
# shallow boundary commit is skipped: with its parents missing, git shows it as adding
# every file, so it would match whether or not it touched cmux-tui.
#
# The window counts commits, not input versions. Merge commits of one input version
# interleave with newer ones, so HEAD's version alone can span dozens of commits (on
# main, 14 members of one version sat within the first 23 candidates), and its only
# published member can sit past a small window. The window is sized in versions'
# worth of commits, and the deepen loop below stops on distinct versions, not commits.
CANDIDATE_LIMIT=$((want * 50 + 100))
CANDIDATES=()
WINDOW_FULL=0
collect_candidates() {
  CANDIDATES=()
  WINDOW_FULL=0
  local sha seen=0
  while IFS= read -r sha; do
    [[ -n "$sha" ]] || continue
    seen=$((seen + 1))
    if is_shallow_boundary "$sha"; then continue; fi
    CANDIDATES[${#CANDIDATES[@]}]="$sha"
  done < <(git log --full-history -n "$CANDIDATE_LIMIT" --format=%H "$head_sha" -- "${PATHS[@]}")
  if [[ $seen -ge $CANDIDATE_LIMIT ]]; then WINDOW_FULL=1; fi
}

# The client inputs' content at a commit: a key equal for every commit a client built
# from one of them is valid for.
inputs_key() {
  git ls-tree "$1" -- "${PATHS[@]}"
}

# Succeeds once the candidates span more than `want` input versions: the first `want`
# versions have then reached an older one. Stops computing keys as soon as it knows.
spans_enough_versions() {
  local keys=() key k i known
  for ((i = 0; i < ${#CANDIDATES[@]}; i++)); do
    key="$(inputs_key "${CANDIDATES[$i]}")"
    known=0
    for k in ${keys[@]+"${keys[@]}"}; do
      if [[ "$k" == "$key" ]]; then known=1; break; fi
    done
    if [[ $known -eq 0 ]]; then
      keys[${#keys[@]}]="$key"
      if [[ ${#keys[@]} -gt $want ]]; then return 0; fi
    fi
  done
  return 1
}

# The deepen fetch is the resolver's one network call to GitHub, made after a
# 40-minute build on a release runner. A transient failure there (DNS blip,
# connection reset) must not fail the release, so retry with bounded backoff.
# Release run 34851108495 died on "Could not resolve host: github.com".
# 2026-11-26 (Nightly macOS build runs 45734242541 through 45738487881): every deepen from
# github.com answered 403 for an hour while the fleet hammered GitHub, and four nightlies in a
# row failed here. The runner's local mirror (glaeda-git-mirror) holds the same history, so
# a deepen asks it first and only goes to the remote when the mirror lacks the commits.
fetch_deepen() {
  local attempt=1 delay="$FETCH_RETRY_SECONDS"
  if [[ -n "$MIRROR" ]]; then
    if git fetch --no-recurse-submodules --quiet --deepen="$deepen" "$MIRROR" "$head_sha" 2>/dev/null; then
      return 0
    fi
    log "the local mirror $MIRROR could not deepen to $head_sha; deepening from $REMOTE"
  fi
  while :; do
    # Never fall back to a fetch with no refspec: it deepens every branch and tag of the remote.
    if git fetch --no-recurse-submodules --no-tags --quiet --deepen="$deepen" "$REMOTE" "$head_sha" 2>/dev/null; then
      return 0
    fi
    if [[ $attempt -ge $FETCH_ATTEMPTS ]]; then
      return 1
    fi
    log "deepen attempt $attempt of $FETCH_ATTEMPTS failed; retrying in ${delay}s"
    sleep "$delay"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
}

deepen=200
rounds=0
while :; do
  collect_candidates
  # No shallow file means the history is complete: what we have is all there is.
  if [[ ! -f "$shallow_file" ]]; then break; fi
  # A full window gains nothing from older history.
  if [[ $WINDOW_FULL -eq 1 ]]; then break; fi
  if spans_enough_versions; then break; fi
  if [[ $rounds -ge 6 ]]; then
    log "gave up deepening after $rounds rounds with ${#CANDIDATES[@]} usable candidate(s)"
    break
  fi
  log "shallow clone shows ${#CANDIDATES[@]} usable cmux-tui commit(s) short of $want complete input version(s); deepening by $deepen from $REMOTE"
  if ! fetch_deepen; then
    log "could not deepen the clone from $REMOTE after $FETCH_ATTEMPTS attempt(s)"
    break
  fi
  rounds=$((rounds + 1))
  deepen=$((deepen * 2))
done

if [[ ${#CANDIDATES[@]} -eq 0 ]]; then
  echo "error: no commit touching ${PATHS[*]} is visible from $head_sha" >&2
  exit 1
fi

# Returns 0 when the manifest exists and 1 on a definitive miss (HTTP 404/410, or a
# missing file:// path, curl exit 37), at once. Anything else (DNS, connection reset,
# 5xx, 429, an empty answer) is retried with bounded delay so a network hiccup on the
# release runner does not read as a missing manifest, and returns 2 (lookup failed)
# when every attempt failed. curl --retry-all-errors cannot tell the two apart and
# slept through five retries on every genuine 404.
PROBE_ATTEMPTS=6
probe_manifest() {
  local url="$1" attempt code rc
  for ((attempt = 1; attempt <= PROBE_ATTEMPTS; attempt++)); do
    rc=0
    code="$(curl --proto '=https,file' --tlsv1.2 -sS -o /dev/null -w '%{http_code}' "$url" 2>/dev/null)" || rc=$?
    if [[ $rc -eq 0 ]]; then
      # Like curl -f, anything below 400 is found; file:// reports 000 on success.
      case "$code" in
        404|410) return 1 ;;
        [45]??|'') ;;
        *) return 0 ;;
      esac
    elif [[ $rc -eq 37 ]]; then
      return 1
    fi
    if [[ $attempt -lt $PROBE_ATTEMPTS ]]; then sleep "$PROBE_RETRY_SECONDS"; fi
  done
  log "manifest probe still failing after $PROBE_ATTEMPTS attempts (curl exit $rc, HTTP ${code:-none}): $url"
  return 2
}

# Group candidates by input content, keeping newest-first order of each group's first
# member. Fallback counts groups, not commits: an unpublished commit whose content a
# published one shares is not a fallback.
GROUP_KEYS=()
GROUP_MEMBERS=()
for ((i = 0; i < ${#CANDIDATES[@]}; i++)); do
  sha="${CANDIDATES[$i]}"
  key="$(inputs_key "$sha")"
  found=-1
  for ((g = 0; g < ${#GROUP_KEYS[@]}; g++)); do
    if [[ "${GROUP_KEYS[$g]}" == "$key" ]]; then found=$g; break; fi
  done
  if [[ $found -lt 0 ]]; then
    GROUP_KEYS[${#GROUP_KEYS[@]}]="$key"
    GROUP_MEMBERS[${#GROUP_MEMBERS[@]}]="$sha"
  else
    GROUP_MEMBERS[$found]="${GROUP_MEMBERS[$found]} $sha"
  fi
done

# The newest group must carry HEAD's inputs: git hides a commit only when its inputs
# match every parent, so this holds by construction, and exact mode relies on it.
# release.yml and nightly.yml have no content backstop of their own, so enforce it.
if [[ "${GROUP_KEYS[0]}" != "$(inputs_key "$head_sha")" ]]; then
  echo "error: the newest cmux-tui candidate ${CANDIDATES[0]} does not carry HEAD's client inputs" >&2
  exit 1
fi

chosen=""
skipped=0
unread=()
for ((g = 0; g < ${#GROUP_KEYS[@]}; g++)); do
  # One probe per member: the first published member wins; a group with none moves on
  # to the next group (or fails exact mode).
  for sha in ${GROUP_MEMBERS[$g]}; do
    url="$BASE/$sha/manifest.json"
    prc=0
    probe_manifest "$url" || prc=$?
    if [[ $prc -eq 0 ]]; then
      chosen="$sha"
      break
    fi
    if [[ $prc -eq 1 ]]; then
      log "no published cmux-tui client for $sha ($url): not published (HTTP 404)"
    else
      unread+=("$sha")
      log "could not read the cmux-tui client manifest of $sha ($url): lookup failed, not \"not published\""
    fi
  done
  if [[ -n "$chosen" ]]; then break; fi
  skipped=$((skipped + 1))
  if [[ $skipped -gt $MAX_FALLBACK ]]; then break; fi
done

if [[ -z "$chosen" && ${#unread[@]} -gt 0 ]]; then
  echo "error: lookup failed: could not read the cmux-tui client manifest at $BASE/<commit>/manifest.json for ${unread[*]} after $PROBE_ATTEMPTS attempts each (network, 5xx or 429); whether HEAD's client is published is unknown" >&2
  echo "       tried: ${GROUP_MEMBERS[0]} (--max-fallback $MAX_FALLBACK)" >&2
  exit 1
fi
if [[ -z "$chosen" ]]; then
  echo "error: not published: no commit with HEAD's cmux-tui client inputs has a client at $BASE/<commit>/manifest.json (every probe answered 404)" >&2
  echo "       tried: ${GROUP_MEMBERS[0]}" >&2
  echo "       the 'cmux-tui artifacts' run for those commits failed or was coalesced into a newer push (--max-fallback $MAX_FALLBACK)" >&2
  exit 4
fi
if [[ $skipped -gt 0 ]]; then
  echo "::warning title=cmux-tui client fallback::bundling the client of $chosen; $skipped newer cmux-tui input version(s) have no published artifacts (newest: ${CANDIDATES[0]})" >&2
fi
log "using cmux-tui commit $chosen"
printf '%s\n' "$chosen"
