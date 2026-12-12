#!/usr/bin/env bash
# Job-private Go for libtailscale: the host's go
# when it is at least cmux-tailnet's go-version, else the pinned
# release, checksummed, in the step's own .build. Go's module and build caches
# also stay in .build, and toolchain downloads go only through the default
# proxy with the checksum database on: nothing is installed on the host.

# tailnet_go_at_least HAVE WANT: whether Go version HAVE (1.27 or 1.27.1) is at least WANT. Builtins only.
tailnet_go_at_least() {
  local IFS=. i
  local -a h=($1) w=($2)
  for i in 0 1 2; do
    if ((${h[i]:-0} > ${w[i]:-0})); then return 0; fi
    if ((${h[i]:-0} < ${w[i]:-0})); then return 1; fi
  done
  return 0
}

# tailnet_go_sha_ok FILE SUM: whether FILE has sha256 SUM.
tailnet_go_sha_ok() {
  if command -v shasum >/dev/null 2>&1; then
    echo "$2  $1" | shasum -a 256 -c - >/dev/null
  else
    echo "$2  $1" | sha256sum -c - >/dev/null
  fi
}

# tailnet_go_fetch URL SUM OUT: the release tarball at OUT, checksummed. A runner-local cache
# (CMUX_CI_CACHE_DIR, else ~/Library/Caches/cmux-ci on a Mac or ~/.cache/cmux-ci) keyed by the
# release's file name is read first and verified; a bad entry is dropped. A miss downloads with
# retries and backoff (CMUX_CI_FETCH_ATTEMPTS, CMUX_CI_FETCH_BACKOFF_SECONDS), verifies, then
# writes the cache atomically. cmux-next / cmux app scheme compile (Debug) run 46519157111 lost
# the one go.dev download to "curl: (35) Recv failure: Operation timed out" after curl's own
# retries and failed the job (hq#23037).
tailnet_go_fetch() {
  local url="$1" sum="$2" out="$3" name="${1##*/}" cache_dir attempt=1 max="${CMUX_CI_FETCH_ATTEMPTS:-5}" rc=0
  if [[ -n "${CMUX_CI_CACHE_DIR:-}" ]]; then cache_dir="$CMUX_CI_CACHE_DIR"
  elif [[ -n "${HOME:-}" && "$(uname -s)" == Darwin ]]; then cache_dir="$HOME/Library/Caches/cmux-ci"
  elif [[ -n "${HOME:-}" ]]; then cache_dir="$HOME/.cache/cmux-ci"
  else cache_dir=""; fi
  if [[ -n "$cache_dir" && -f "$cache_dir/$name" ]]; then
    if cp "$cache_dir/$name" "$out" 2>/dev/null && tailnet_go_sha_ok "$out" "$sum"; then
      echo "go: $name from the runner cache $cache_dir" >&2
      return 0
    fi
    echo "warning: dropping bad cached $cache_dir/$name" >&2
    rm -f "$cache_dir/$name" "$out"
  fi
  while :; do
    rc=0
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 -o "$out" "$url" || rc=$?
    (( rc == 0 )) && break
    if (( attempt >= max )); then echo "error: download of $url failed (curl exit $rc, $attempt attempts)" >&2; return 3; fi
    echo "warning: download of $url failed (curl exit $rc, attempt $attempt); retrying" >&2
    sleep "$(( attempt * ${CMUX_CI_FETCH_BACKOFF_SECONDS:-5} ))"
    attempt=$((attempt + 1))
  done
  tailnet_go_sha_ok "$out" "$sum" || { echo "error: checksum mismatch for $url" >&2; return 3; }
  if [[ -n "$cache_dir" ]] && mkdir -p "$cache_dir" 2>/dev/null && cp "$out" "$cache_dir/$name.tmp.$$" 2>/dev/null; then
    mv -f "$cache_dir/$name.tmp.$$" "$cache_dir/$name" 2>/dev/null || rm -f "$cache_dir/$name.tmp.$$"
  fi
  return 0
}

ensure_tailnet_go() {
  local root=${1:?checkout root}
  # GOFLAGS drops any host flags; -modcacherw keeps the modules Go fetches removable. Go writes
  # its module cache read-only, and the warm nightly builder's `git clean -ffdxq` then failed on
  # it ("failed to remove .build/go-path/pkg/mod/...: Permission denied", run 42940891027). Same
  # as cmux-tui-rust-check.sh's go_caches. A GOTOOLCHAIN=auto switch (host Go older than
  # libtailscale's) reads GOFLAGS too late and still writes golang.org/toolchain read-only, so
  # workflows that clean a kept clone run `chmod -R u+w .build/go-path` before `git clean`.
  export GOTOOLCHAIN=auto GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org GOFLAGS=-modcacherw
  export GOPATH="$root/.build/go-path" GOMODCACHE="$root/.build/go-path/pkg/mod" GOCACHE="$root/.build/go-cache"
  # The version is cmux-tailnet's go-version (build.rs and the workflows' setup-go read it), so a bump is one
  # file plus the four checksums below, never a second pin. Read with builtins: callers may have a bare PATH.
  local here="${BASH_SOURCE[0]%/*}" want=""
  [[ "$here" != "${BASH_SOURCE[0]}" ]] || here=.
  read -r want <"$here/../../cmux-tui/crates/cmux-tailnet/go-version" || true
  [[ -n "$want" ]] || { echo "error: no Go version in cmux-tui/crates/cmux-tailnet/go-version" >&2; return 3; }
  local os arch sum dir="$root/.build/go-$want" tmp
  # The host's go serves only when it is at least $want, so GOTOOLCHAIN=auto never switches: a switch writes
  # golang.org/toolchain into .build/go-path read-only, and on a reused self-hosted runner the next job's
  # actions/checkout then fails before any step can chmod it ("EACCES: permission denied, unlink
  # .../go-path/pkg/mod/golang.org/toolchain@v0.0.1-go1.27.1.darwin-arm64/LICENSE", punch-pair-staging run
  # 46468739474 on a fleet mini's runner 4). An older host go takes the pinned release below instead.
  local installed="" have=""
  if command -v go >/dev/null 2>&1; then installed="$(go version 2>/dev/null || true)"; fi
  [[ "$installed" =~ go([0-9]+\.[0-9]+(\.[0-9]+)?)([[:space:]]|$) ]] && have="${BASH_REMATCH[1]}"
  if [[ -z "$have" ]] || ! tailnet_go_at_least "$have" "$want"; then
    # Linux fleet builders cross-build the macOS acpmux (build-acpmux.sh) with no Go on the image.
    case "$want $(uname -s)-$(uname -m)" in
      "1.27.1 Darwin-arm64") os=darwin arch=arm64; sum=ee215d57e0ec269c60cc9ceca68e6bda321ba9ee5afe24f4b0988703c2d87d12 ;;
      "1.27.1 Darwin-x86_64") os=darwin arch=amd64; sum=8f8f52c6649542cf027bbc9b9c68d1ec042f9f34808a40413f0b8b3f66f3caa4 ;;
      "1.27.1 Linux-x86_64") os=linux arch=amd64; sum=63d339f0da5ab53635a56f2490a7984dfe12dfcff22ad749f63edaf590168445 ;;
      "1.27.1 Linux-aarch64" | "1.27.1 Linux-arm64") os=linux arch=arm64; sum=3450b45a3f9ee8568792736a5c5e70a1f2e9b36c35a8f74958c03e51d7d92bec ;;
      *) echo "error: no pinned Go $want for $(uname -s) $(uname -m) (cmux-tui/crates/cmux-tailnet/go-version; add its checksums to scripts/ci/tailnet-go.sh); install Go 1.21 or later in the build job" >&2; return 3 ;;
    esac
    if [[ ! -x "$dir/go/bin/go" ]]; then
      # Extract beside the target and rename, so a cut-off extract never looks complete.
      tmp="$dir.partial"
      rm -rf "$dir" "$tmp" && mkdir -p "$tmp" || return 3
      tailnet_go_fetch "https://go.dev/dl/go$want.$os-$arch.tar.gz" "$sum" "$tmp/go.tgz" || return 3
      tar -xzf "$tmp/go.tgz" -C "$tmp" && rm -f "$tmp/go.tgz" && mv "$tmp" "$dir" || return 3
    fi
    export PATH="$dir/go/bin:$PATH"
  fi
  # libtailscale's go.mod selects the go-version Go; GOTOOLCHAIN=auto switches to it inside that folder.
  go version || return 3
}
