#!/usr/bin/env bash
# Restore or save one cache directory in an R2 bucket.
#
#   r2-cache.sh restore <dir> <key> [<restore-prefix>...]
#   r2-cache.sh save    <dir> <key>
#
# Restores read a public URL and need no credentials, so any runner and any
# pull request can use them. Saves sign with the bucket's S3 credentials and
# run only in main-branch seed jobs. A restore never fails the job: every
# error is a miss.
#
# Layout under CI_CACHE_R2_PUBLIC_URL (and the same keys in the bucket):
#   v1/<os>-<arch>/objects/<key>.tar.zst|.tar.gz   the archived directory
#   v1/<os>-<arch>/latest/<prefix>                 newest key with that prefix
set -euo pipefail

mode="${1:-}"
dir="${2:-}"
key="${3:-}"
if [[ "$mode" != "restore" && "$mode" != "save" ]] || [[ -z "$dir" || -z "$key" ]]; then
  echo "usage: r2-cache.sh restore|save <dir> <key> [<restore-prefix>...]" >&2
  exit 2
fi
shift 3

valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }
if ! valid_name "$key"; then
  echo "r2-cache: key has characters outside [A-Za-z0-9._-]: $key" >&2
  exit 2
fi
if [[ "$dir" == *$'\n'* ]]; then
  echo "r2-cache: one directory per call" >&2
  exit 2
fi

namespace="v1/${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}"
set_output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1=$2" >> "$GITHUB_OUTPUT"; fi; }

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lan_cache="$script_dir/lan_cache_fetch.py"
restore_fetch_deadline=0
run_fetch() {
  # One deadline covers the broker, curl retries, archive formats and prefix
  # lookups. The parent shell still owns cleanup and unpacking.
  if (( restore_fetch_deadline == 0 )); then
    "$@"
    return
  fi
  local remaining=$((restore_fetch_deadline - SECONDS))
  (( remaining > 0 )) || return 124
  python3 "$script_dir/run_with_timeout.py" --timeout-seconds "$remaining" -- "$@"
}

fetch() { # <relative object path> <destination file>
  if (( restore_fetch_deadline > 0 && SECONDS >= restore_fetch_deadline )); then return 124; fi
  # An archive comes from the site's LAN cache host first, through the mini's glaeda broker: the minis
  # share one uplink, and the host fetches each object over it once. A miss there means the bucket has
  # none; anything else (no broker, host down) falls through to the bucket. feat-cmux-next has had this
  # since cmux#26169; main's restores (the seeders' SwiftPM and seed archives, about 1.4 GB a job) still
  # crossed the uplink once per mini.
  if [[ "$1" == */objects/* ]] && [[ -S "${CMUX_LAN_CACHE_SOCKET:-$HOME/.local/state/glaeda/lan-fetch/fetch.sock}" ]] \
      && command -v python3 >/dev/null 2>&1; then
    # The broker writes into a directory of its own, removed afterwards: a broker that answers late can
    # never touch the file the bucket download below writes.
    local lan_status=1 lan_dir
    if lan_dir="$(mktemp -d "${TMPDIR:-/tmp}/r2-cache-lan.XXXXXX")"; then
      lan_status=0
      run_fetch python3 "$lan_cache" "${CI_CACHE_R2_PUBLIC_URL%/}" "$1" "$lan_dir/object" || lan_status=$?
      if [[ "$lan_status" == 0 ]] && mv -f "$lan_dir/object" "$2"; then
        rm -rf "$lan_dir"
        return 0
      fi
      rm -rf "$lan_dir"
      [[ "$lan_status" == 3 ]] && return 22
    fi
  fi
  run_fetch curl --fail --silent --show-error --location --retry 3 --retry-delay 2 \
    --connect-timeout 15 --max-time 900 -o "$2" "${CI_CACHE_R2_PUBLIC_URL%/}/$1"
}

unpack() { # <extension> <archive>
  if [[ "$1" == "tar.zst" ]]; then
    # Consume padding through EOF, otherwise bsdtar exits early and zstd
    # receives SIGPIPE, turning a valid restore into a miss under pipefail.
    zstd -dc "$2" | {
      local tar_status=0
      tar -xf - -C "$dir" || tar_status=$?
      cat > /dev/null
      return "$tar_status"
    }
  else
    tar -xzf "$2" -C "$dir"
  fi
}

restore_key() { # <key>; returns 0 when the directory was restored
  local candidate="$1" work extension
  # A directory the host mounted over the synced read-only toolchain store (an overlay target, see
  # oer-toolchain-store) already holds the pinned crates. A restore would unpack a second copy beside it
  # (registry.r2-restoring.*, ~600 MiB in the slot's private upper layer) and cannot rename over a mount.
  if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$dir" 2>/dev/null; then
    echo "r2-cache: $dir is mounted from the synced toolchain store; not restoring a second copy"
    return 1
  fi
  work="$(mktemp -d)"
  for extension in tar.zst tar.gz; do
    if [[ "$extension" == "tar.zst" ]] && ! command -v zstd >/dev/null 2>&1; then
      continue
    fi
    if fetch "$namespace/objects/$candidate.$extension" "$work/archive" 2>/dev/null; then
      rm -rf "$dir"
      mkdir -p "$dir"
      if unpack "$extension" "$work/archive"; then
        rm -rf "$work"
        return 0
      fi
      # A truncated or corrupt archive must not leave half a cache behind.
      rm -rf "$dir"
      echo "r2-cache: could not unpack $candidate.$extension"
    fi
  done
  rm -rf "$work"
  return 1
}

restore() {
  set_output cache-hit false
  if [[ -z "${CI_CACHE_R2_PUBLIC_URL:-}" ]]; then
    echo "r2-cache: CI_CACHE_R2_PUBLIC_URL is not set; treating as a miss"
    return 0
  fi
  # SwiftPM can resolve cold. A stalled optional cache once used an hour
  # of macOS admission before the build even started.
  local fetch_budget="${CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS:-}"
  case "$key" in
    spm-*|swiftpm-manifests-*) fetch_budget="${fetch_budget:-420}" ;;
  esac
  if [[ -n "$fetch_budget" ]]; then
    if [[ ! "$fetch_budget" =~ ^[1-9][0-9]{0,4}$ ]]; then
      echo "r2-cache: invalid CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS; treating as a miss"
      return 0
    fi
    restore_fetch_deadline=$((SECONDS + fetch_budget))
  fi
  if restore_key "$key"; then
    echo "r2-cache: restored $key"
    set_output cache-hit true
    set_output cache-matched-key "$key"
    return 0
  fi
  local prefix pointer matched
  for prefix in "$@"; do
    [[ -n "$prefix" ]] || continue
    valid_name "$prefix" || { echo "r2-cache: skipping invalid prefix $prefix"; continue; }
    pointer="$(mktemp)"
    if fetch "$namespace/latest/$prefix" "$pointer" 2>/dev/null; then
      matched="$(head -c 512 "$pointer" | tr -d '[:space:]')"
      rm -f "$pointer"
      if valid_name "$matched" && [[ "$matched" == "$prefix"* ]] && restore_key "$matched"; then
        echo "r2-cache: restored $matched for prefix $prefix"
        set_output cache-matched-key "$matched"
        return 0
      fi
    else
      rm -f "$pointer"
    fi
  done
  if (( restore_fetch_deadline > 0 && SECONDS >= restore_fetch_deadline )); then
    echo "r2-cache: restore fetch budget of ${fetch_budget}s exhausted; treating as a miss"
  else
    echo "r2-cache: no entry for $key"
  fi
}

# Authenticated S3 metadata reads avoid CDN state when publishing pointers.
request() {
  printf 'user = "%s:%s"\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" \
    | curl --config - --silent --show-error --retry 3 --retry-delay 2 \
        --connect-timeout 15 --max-time 1800 \
        --aws-sigv4 "aws:amz:auto:s3" \
        -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" \
        -o /dev/null -w '%{http_code}' "$@"
}

header() {
  awk -v name="$1:" 'tolower($1) == name {gsub("\r", ""); value=$2} END {print value}' "$2"
}

valid_generation() { [[ "$1" =~ ^[0-9]{1,12}$ ]]; }

publish_pointer() { # <prefix> <work dir> <archive generation>
  local prefix="$1" work="$2" generation="$3" attempt status etag current condition
  local url="${CI_CACHE_R2_ENDPOINT%/}/$CI_CACHE_R2_BUCKET/$namespace/latest/$prefix"
  for attempt in 1 2 3 4; do
    status="$(request --head --dump-header "$work/headers" "$url")" || return 1
    if [[ "$status" == 200 ]]; then
      current="$(header x-amz-meta-generation "$work/headers")"
      current="${current:-0}"
      valid_generation "$current" || return 1
      # Keep the archive's original generation when retrying a previously
      # uploaded key, so a late retry cannot promote an old archive.
      if (( 10#$current > 10#$generation )); then
        echo "r2-cache: pointer $prefix names a newer save (generation $current > $generation); left as is"
        return 0
      fi
      (( 10#$current == 10#$generation )) && return 0
      etag="$(header etag "$work/headers")"
      [[ -n "$etag" ]] || return 1
      condition="If-Match: $etag"
    elif [[ "$status" == 404 ]]; then
      condition='If-None-Match: *'
    else
      return 1
    fi
    status="$(request -H "$condition" -H "x-amz-meta-generation: $generation" \
      -H "content-type: text/plain" -H "cache-control: no-store" \
      -T "$work/pointer" "$url")" || return 1
    [[ "$status" == 200 ]] && return 0
    # A concurrent writer won. Re-read its generation before trying again.
    [[ "$status" == 412 || "$status" == 409 ]] || return 1
  done
  return 1
}

save() {
  local name
  for name in CI_CACHE_R2_ENDPOINT CI_CACHE_R2_BUCKET CI_CACHE_R2_PUBLIC_URL AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
    if [[ -z "${!name:-}" ]]; then
      echo "::warning::r2-cache: $name is not set; nothing saved"
      return 0
    fi
  done
  if [[ ! -d "$dir" ]]; then
    echo "::warning::r2-cache: $dir does not exist; nothing saved"
    return 0
  fi

  local extension="tar.gz" work status generation url
  command -v zstd >/dev/null 2>&1 && extension="tar.zst"
  # GITHUB_RUN_ID increases across every workflow in the repository, in the
  # order runs were created. Run numbers count per workflow, and nightly.yml
  # and seed-derived-data.yml write the same prefixes.
  generation="${GITHUB_RUN_ID:-0}"
  valid_generation "$generation" || { echo "::warning::r2-cache: invalid run ID; nothing saved"; return 0; }
  work="$(mktemp -d)"
  url="${CI_CACHE_R2_ENDPOINT%/}/$CI_CACHE_R2_BUCKET/$namespace/objects/$key.$extension"
  status="$(request --head --dump-header "$work/headers" "$url")" || status=000
  if [[ "$status" == 404 ]]; then
    if [[ -n "${CI_CACHE_R2_PREBUILT_ARCHIVE:-}" ]]; then
      # An archive a fleet step already packed in this layout
      # (scripts/ci/seed-derived-data-step.sh): upload its bytes as they are.
      [[ "$extension" == "tar.zst" && -f "$CI_CACHE_R2_PREBUILT_ARCHIVE" ]] \
        || { echo "::warning::r2-cache: prebuilt archive needs zstd and a file; nothing saved"; rm -rf "$work"; return 0; }
      cp "$CI_CACHE_R2_PREBUILT_ARCHIVE" "$work/archive"
    elif [[ "$extension" == "tar.zst" ]]; then
      # --long=27: a 128 MiB match window. Seeds and compilation caches repeat
      # content far apart; on real archives this cut seeds 27%, the compilation
      # cache 33% and SwiftPM 12% for about 5 s more on 11 GB. 2^27 is zstd's
      # default decompression limit, so restores need no flag.
      tar -cf - -C "$dir" . | zstd -T0 -3 --long=27 -q -o "$work/archive"
    else
      tar -cf - -C "$dir" . | gzip -1 > "$work/archive"
    fi
    echo "r2-cache: archive is $(du -m "$work/archive" | cut -f1) MB"
    status="$(request -H 'If-None-Match: *' -H "x-amz-meta-generation: $generation" \
      -H 'content-type: application/octet-stream' -T "$work/archive" "$url")" || status=000
    if [[ "$status" == 412 ]]; then
      status="$(request --head --dump-header "$work/headers" "$url")" || status=000
    elif [[ "$status" == 200 ]]; then
      # The archive was created by this run; no metadata read is needed.
      printf 'x-amz-meta-generation: %s\n' "$generation" > "$work/headers"
    fi
  elif [[ "$status" == 200 ]]; then
    echo "r2-cache: $key already exists; not saving archive, checking pointers"
  fi
  if [[ "$status" != 200 ]]; then
    echo "::warning::r2-cache: archive request failed (HTTP $status); nothing published"
    rm -rf "$work"
    return 0
  fi
  generation="$(header x-amz-meta-generation "$work/headers")"
  generation="${generation:-0}"
  if ! valid_generation "$generation"; then
    echo "::warning::r2-cache: invalid stored generation; nothing published"
    rm -rf "$work"
    return 0
  fi

  # One pointer per dash-terminated prefix, so any restore prefix finds the
  # newest key. Pointers go last: a reader never sees one without its object.
  local prefix="" part rest="$key"
  printf '%s\n' "$key" > "$work/pointer"
  while [[ "$rest" == *-* ]]; do
    part="${rest%%-*}"
    rest="${rest#*-}"
    prefix="$prefix$part-"
    publish_pointer "$prefix" "$work" "$generation" \
      || echo "::warning::r2-cache: pointer $prefix was not updated"
  done
  rm -rf "$work"
  echo "r2-cache: saved $key"
}

if [[ "$mode" == "restore" ]]; then
  restore "$@" || { echo "r2-cache: restore failed; treating as a miss"; set_output cache-hit false; }
else
  save
fi
