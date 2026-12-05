#!/usr/bin/env bash
# prism-cas.sh: Prism's content-addressed store, stage 1 (nightly inputs read by hash before the network).
#
#   prism-cas.sh get KEY OUT          fetch KEY's bytes to OUT, verified; exit 0 hit, 1 miss (never fails a job)
#   prism-cas.sh put KEY FILE         store FILE under KEY (S3 write credentials); a present key is left alone
#   prism-cas.sh has KEY              exit 0 when the store answers for KEY
#   prism-cas.sh key-of FILE          print sha256:<hex> of FILE
#   prism-cas.sh git-pack REPO REV PATH... OUT
#                                     write a pack of REV's commit, its root tree and every object under PATHs
#   prism-cas.sh git-key REV PATH...  print the key that git-pack's output is stored under
#   prism-cas.sh git-get REV DIR PATH...
#                                     make DIR a fresh repository holding REV's objects under PATHs, from the
#                                     store, with FETCH_HEAD = REV; exit 0 hit, 1 miss
#
# Keys name content, never a location or a time:
#   sha256:<64 hex>                   any bytes; `get` checks the digest before it writes OUT
#   git:<40 hex rev>:<16 hex>         a git pack of REV restricted to PATHs (the suffix is the first 16 hex of the
#                                     sha256 of the sorted, newline-joined PATHs); `git-get` reads it through
#                                     `git index-pack`, which checks every object's id, then checks REV is there
#                                     and each PATH resolves in it, so a wrong or damaged pack is a miss
#
# Why (cmuxterm-hq docs/findings/2026-12-05-nightly-pareto.md): a nightly that fetches its inputs from the network at
# build time fails on a network blip. Run 47442234064 (2026-12-04) published nothing because the signing runner's
# proxy to github.com died while the notices step fetched the remote browser host source, a commit whose bytes never
# change. Inputs named by hash can be read from any copy, checked, and reused; this is the same interface Prism
# (cmuxterm-hq RFD 0265 draft, docs/research/prism-prior-art) uses for trees, so later stages (build steps keyed by
# input tree hash, PR CI outputs reused by the nightly, tree mounts into VMs) read and write through it.
#
# Layout (public reads, signed writes), under PRISM_CAS_URL (default https://ci-cache-next.cmux.com, the public URL
# of cmux-ci-cache-next) and the same object names in CI_CACHE_R2_BUCKET (.github/workflows/prism-cas-seed.yml):
#   prism-cas/v1/sha256/<hex>
#   prism-cas/v1/git/<rev>/<16 hex>.pack
set -euo pipefail

say() { echo "prism-cas: $*" >&2; }

base_url() { # NEXT's public CI cache bucket (cmux-ci-cache-next); PRISM_CAS_URL= (empty) turns reads off
  local u="${PRISM_CAS_URL-https://ci-cache-next.cmux.com}"
  printf '%s' "${u%/}"
}

paths_digest() { # PATH...: first 16 hex of sha256 over the sorted, newline-joined paths
  printf '%s\n' "$@" | LC_ALL=C sort -u | sha256_stdin | cut -c1-16
}

sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}

sha256_file() { sha256_stdin <"$1"; }

object_name() { # KEY -> object path under the base, or fail on a malformed key
  local key="$1"
  if [[ "$key" =~ ^sha256:([0-9a-f]{64})$ ]]; then
    printf 'prism-cas/v1/sha256/%s' "${BASH_REMATCH[1]}"
  elif [[ "$key" =~ ^git:([0-9a-f]{40}):([0-9a-f]{16})$ ]]; then
    printf 'prism-cas/v1/git/%s/%s.pack' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  else
    say "not a key: $key (sha256:<64 hex> or git:<rev>:<16 hex>)"
    return 2
  fi
}

# One read: the environment's route first (a runner may need its proxy), then direct, since a dead loopback proxy
# (run 47442234064: "Failed to connect ... over proxy 127.0.0.1 after 0 ms") must not turn a stored input into a miss.
download() { # URL OUT
  local url="$1" out="$2"
  curl --fail --silent --show-error --location --connect-timeout 10 --max-time "${PRISM_CAS_MAX_S:-300}" \
    -o "$out" "$url" 2>/dev/null && return 0
  curl --fail --silent --show-error --location --noproxy '*' --connect-timeout 10 --max-time "${PRISM_CAS_MAX_S:-300}" \
    -o "$out" "$url" 2>/dev/null
}

cmd_get() { # KEY OUT
  local key="$1" out="$2" name base tmp
  name="$(object_name "$key")" || return 1
  base="$(base_url)"
  [[ -n "$base" ]] || { say "no store URL (PRISM_CAS_URL is empty); $key is a miss"; return 1; }
  tmp="$(mktemp "${out}.prism-cas.XXXXXX")"
  if ! download "$base/$name" "$tmp"; then
    rm -f "$tmp"; say "$key: not in the store"; return 1
  fi
  if [[ "$key" == sha256:* ]] && [[ "sha256:$(sha256_file "$tmp")" != "$key" ]]; then
    rm -f "$tmp"; say "$key: the store's bytes do not hash to the key; a miss"; return 1
  fi
  mv -f "$tmp" "$out"
  say "$key: read from the store ($(wc -c <"$out" | tr -d ' ') bytes)"
}

s3_request() { # METHOD OBJECT [FILE]: prints the HTTP code
  local method="$1" name="$2" file="${3:-}" args=()
  [[ -n "$file" ]] && args=(--upload-file "$file")
  printf 'user = "%s:%s"\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" \
    | curl --config - --silent --show-error --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 900 \
        --aws-sigv4 "aws:amz:auto:s3" -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" \
        -X "$method" "${args[@]}" -o /dev/null -w '%{http_code}' \
        "${CI_CACHE_R2_ENDPOINT%/}/$CI_CACHE_R2_BUCKET/$name"
}

cmd_put() { # KEY FILE
  local key="$1" file="$2" name code v
  name="$(object_name "$key")" || return 2
  [[ -f "$file" ]] || { say "put $key: no file $file"; return 2; }
  if [[ "$key" == sha256:* && "sha256:$(sha256_file "$file")" != "$key" ]]; then
    say "put $key: $file does not hash to the key"; return 2
  fi
  for v in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY CI_CACHE_R2_ENDPOINT CI_CACHE_R2_BUCKET; do
    [[ -n "${!v:-}" ]] || { say "put $key: $v is not set; nothing stored"; return 3; }
  done
  code="$(s3_request HEAD "$name")" || code=000
  if [[ "$code" == 200 ]]; then say "$key: already stored"; return 0; fi
  code="$(s3_request PUT "$name" "$file")" || code=000
  [[ "$code" == 200 ]] || { say "put $key: HTTP $code"; return 1; }
  say "$key: stored ($(wc -c <"$file" | tr -d ' ') bytes)"
}

cmd_has() {
  local name base
  name="$(object_name "$1")" || return 2
  base="$(base_url)"
  [[ -n "$base" ]] || return 1
  curl --fail --silent --head --location --connect-timeout 10 --max-time 30 "$base/$name" >/dev/null 2>&1 \
    || curl --fail --silent --head --location --noproxy '*' --connect-timeout 10 --max-time 30 "$base/$name" >/dev/null 2>&1
}

cmd_git_key() { # REV PATH...
  local rev="$1"; shift
  [[ "$rev" =~ ^[0-9a-f]{40}$ && $# -gt 0 ]] || { say "git-key: REV (40 hex) and at least one PATH"; return 2; }
  printf 'git:%s:%s\n' "$rev" "$(paths_digest "$@")"
}

cmd_git_pack() { # REPO REV PATH... OUT
  local repo="$1" rev="$2"; shift 2
  local out="${*: -1}" paths=("${@:1:$#-1}") p
  [[ ${#paths[@]} -gt 0 ]] || { say "git-pack: at least one PATH"; return 2; }
  {
    git -C "$repo" rev-parse "$rev^{commit}" "$rev^{tree}"
    for p in "${paths[@]}"; do
      # every tree on the way down, so `git archive REV PATH` can walk to it
      local walk="" part parts
      IFS=/ read -r -a parts <<<"$p"
      for part in "${parts[@]}"; do
        walk="${walk:+$walk/}$part"
        git -C "$repo" rev-parse "$rev:$walk"
      done
      if [[ "$(git -C "$repo" cat-file -t "$rev:$p")" == tree ]]; then
        # trees and blobs below it; a submodule entry (a commit) is not an object of this repository
        git -C "$repo" ls-tree -r -t "$rev:$p" | awk '$2 != "commit" { print $3 }'
      fi
    done
  } | LC_ALL=C sort -u | git -C "$repo" pack-objects --stdout --quiet >"$out"
}

cmd_git_get() { # REV DIR PATH...
  local rev="$1" dir="$2"; shift 2
  local key pack p
  key="$(cmd_git_key "$rev" "$@")" || return 1
  rm -rf "$dir" && git init --quiet "$dir"
  pack="$(git -C "$dir" rev-parse --path-format=absolute --git-dir)/prism-cas.pack"
  cmd_get "$key" "$pack" || return 1
  if ! git -C "$dir" index-pack --stdin <"$pack" >/dev/null 2>&1; then
    rm -f "$pack"; say "$key: the pack does not read as git objects; a miss"; return 1
  fi
  rm -f "$pack"
  git -C "$dir" cat-file -e "$rev^{commit}" 2>/dev/null || { say "$key: $rev is not in the pack; a miss"; return 1; }
  for p in "$@"; do
    git -C "$dir" rev-parse --verify --quiet "$rev:$p" >/dev/null || { say "$key: $p is not in the pack; a miss"; return 1; }
  done
  printf '%s\n' "$rev" >"$(git -C "$dir" rev-parse --path-format=absolute --git-path FETCH_HEAD)"
  say "$key: $rev restored from the store, no network fetch"
}

main() {
  local mode="${1:-}"; shift || true
  case "$mode" in
    get) [[ $# -eq 2 ]] || { say "usage: get KEY OUT"; return 2; }; cmd_get "$@" ;;
    put) [[ $# -eq 2 ]] || { say "usage: put KEY FILE"; return 2; }; cmd_put "$@" ;;
    has) [[ $# -eq 1 ]] || { say "usage: has KEY"; return 2; }; cmd_has "$@" ;;
    key-of) [[ $# -eq 1 ]] || { say "usage: key-of FILE"; return 2; }; printf 'sha256:%s\n' "$(sha256_file "$1")" ;;
    git-key) cmd_git_key "$@" ;;
    git-pack) [[ $# -ge 4 ]] || { say "usage: git-pack REPO REV PATH... OUT"; return 2; }; cmd_git_pack "$@" ;;
    git-get) [[ $# -ge 3 ]] || { say "usage: git-get REV DIR PATH..."; return 2; }; cmd_git_get "$@" ;;
    *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2; return 2 ;;
  esac
}

main "$@"
