#!/usr/bin/env bash
# A remote that does not answer is retried, then named as the network; it is never read as a ref
# the remote lacks (run 43113697713: a 20 s github.com outage on a nightly input runner read as a
# missing remote browser host source tag). And no script reads a remote in a way that swallows
# that failure: `git ls-remote ... || true` and `git ls-remote ... 2>/dev/null | ...` turn "no
# answer" into "no ref" (scripts/cmux-next/lib/origin-net.sh has the helpers that tell them apart).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { printf '%s\n' "$@" >&2; exit 1; }
# shellcheck source=scripts/cmux-next/lib/origin-net.sh
source "$ROOT/scripts/cmux-next/lib/origin-net.sh"
export ORIGIN_NET_SLEEP_S=0
unset CMUX_GITHUB_EGRESS_PROBE

# A stand-in git: ls-remote fails (exit 128, as an unreachable host does) until $TMP/answer-after
# calls, then prints the refs in $TMP/refs (none: an empty answer, exit 0).
mkdir -p "$TMP/bin"
# With $TMP/proxy set, git reports that proxy for github.com; with $TMP/proxy-dead too, every try
# through it fails and a try without it (http.proxy set empty) answers.
cat > "$TMP/bin/git" <<EOF
#!/usr/bin/env bash
if [[ \$1 == config ]]; then [[ -s "$TMP/proxy" ]] && cat "$TMP/proxy" && exit 0; exit 1; fi
n=\$(( \$(cat "$TMP/calls" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$TMP/calls"
direct=0
for ((i = 0; i < \${GIT_CONFIG_COUNT:-0}; i++)); do
  k=GIT_CONFIG_KEY_\$i v=GIT_CONFIG_VALUE_\$i
  [[ \${!k} == http.proxy && -z \${!v} ]] && direct=1
done
echo "\$direct" >> "$TMP/routes"
if [[ -e "$TMP/proxy-dead" ]] && (( ! direct )); then
  echo "fatal: unable to access 'https://github.com/manaflow-ai/cmux/': Proxy CONNECT aborted" >&2
  exit 128
fi
if (( n <= \$(cat "$TMP/answer-after") )); then
  echo "fatal: unable to access 'https://github.com/manaflow-ai/cmux/': Failed to connect to github.com port 443" >&2
  exit 128
fi
cat "$TMP/refs" 2>/dev/null || true
EOF
chmod +x "$TMP/bin/git"
# A stand-in curl for the proxy probe: with $TMP/proxy-refused nothing listens on the proxy (exit 7,
# "Failed to connect to 127.0.0.1 port"); else the proxy takes the connection and github.com fails
# behind it (exit 56, "CONNECT tunnel failed"), as a blocked-egress proxy does.
cat > "$TMP/bin/curl" <<EOF
#!/usr/bin/env bash
echo x >> "$TMP/curl-calls"
[[ -e "$TMP/proxy-refused" ]] && exit 7
exit 56
EOF
chmod +x "$TMP/bin/curl"
run() { # <failures before an answer> <refs or ""> -> sets out, err, status, calls
  rm -f "$TMP/calls" "$TMP/routes"; echo "$1" > "$TMP/answer-after"; printf '%s' "$2" > "$TMP/refs"
  status=0
  out="$(PATH="$TMP/bin:$PATH" remote_refs "$TMP" origin refs/tags/x 2> "$TMP/err")" || status=$?
  err="$(cat "$TMP/err")"; calls="$(cat "$TMP/calls")"
}
tag="044877560be6ead1d76a464add312bef886d2024	refs/tags/cmux-rbh-src-044877560be"

# The tag is there and the remote answers at once.
run 0 "$tag"
[[ $status == 0 && $out == "$tag" && $calls == 1 ]] || fail "answered at once: status=$status calls=$calls out=$out"

# The remote does not answer twice, then does: the tag is found, nothing is missing.
run 2 "$tag"
[[ $status == 0 && $out == "$tag" && $calls == 3 ]] || fail "answered on try 3: status=$status calls=$calls out=$out"
grep -q "try 1 of 4" < <(printf '%s\n' "$err") || fail "a retry names its try: $err"

# The remote answers that it has no such tag: success with no lines (the caller says it is missing).
run 0 ""
[[ $status == 0 && -z $out && $calls == 1 ]] || fail "an empty answer is an answer: status=$status calls=$calls out=$out"

# The remote never answers: a failure that names the network, never an empty answer.
run 9 "$tag"
[[ $status == 128 && -z $out && $calls == 4 ]] || fail "never answered: status=$status calls=$calls out=$out"
grep -q "the remote did not answer" < <(printf '%s\n' "$err") || fail "names the network: $err"
[[ $(tr -d '\n' < "$TMP/routes") == 0000 ]] || fail "no proxy configured: every try is the plain one: $(cat "$TMP/routes")"

# Run 47442234064: the runner's loopback proxy stopped answering while github.com answered direct.
# Nothing listens on the proxy: the second try goes without it and answers.
echo "http://127.0.0.1:18440" > "$TMP/proxy"; touch "$TMP/proxy-dead" "$TMP/proxy-refused"
run 0 "$tag"
[[ $status == 0 && $out == "$tag" && $calls == 2 ]] || fail "dead proxy: status=$status calls=$calls out=$out err=$err"
grep -q "without the proxy http://127.0.0.1:18440" < <(printf '%s\n' "$err") || fail "names the skipped proxy: $err"
# A caller's own GIT_CONFIG_* stays in force on the direct try.
rm -f "$TMP/calls" "$TMP/routes"; status=0
out="$(PATH="$TMP/bin:$PATH" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.askPass GIT_CONFIG_VALUE_0=true remote_refs "$TMP" origin refs/tags/x 2> "$TMP/err")" || status=$?
[[ $status == 0 && $out == "$tag" ]] || fail "caller config: status=$status err=$(cat "$TMP/err")"
# The direct route is down too: tries alternate, proxy then direct, and the failure names the network.
rm -f "$TMP/proxy-dead"
run 9 "$tag"
[[ $status == 128 && $calls == 4 && $(tr -d '\n' < "$TMP/routes") == 0101 ]] || fail "both down: status=$status routes=$(cat "$TMP/routes")"
# A proxy that answers after one failure is kept for the third try.
run 2 "$tag"
[[ $status == 0 && $calls == 3 && $(tr -d '\n' < "$TMP/routes") == 010 ]] || fail "third try proxied: routes=$(cat "$TMP/routes")"
# The proxy takes the connection but github.com fails behind it (the egress control, or a
# blocked-egress drill, said no): every try stays on the proxy, none goes around it to github.com
# (the blocked-egress drill, 2026-12-16, saw a direct ls-remote here).
rm -f "$TMP/proxy-refused"; touch "$TMP/proxy-dead"
run 0 "$tag"
[[ $status == 128 && $calls == 4 && $(tr -d '\n' < "$TMP/routes") == 0000 ]] \
  || fail "a proxy that answers is never bypassed: status=$status routes=$(cat "$TMP/routes")"
if grep -q "without the proxy" < <(printf '%s\n' "$err"); then fail "says it went direct: $err"; fi
# CMUX_GITHUB_EGRESS_PROBE=0 (the drill's opt-out): never direct, never probed, even with nothing
# listening on the proxy.
touch "$TMP/proxy-refused"; rm -f "$TMP/curl-calls"
CMUX_GITHUB_EGRESS_PROBE=0 run 0 "$tag"
[[ $status == 128 && $(tr -d '\n' < "$TMP/routes") == 0000 && ! -e "$TMP/curl-calls" ]] \
  || fail "probe off stays on the proxy: status=$status routes=$(cat "$TMP/routes")"
rm -f "$TMP/proxy" "$TMP/proxy-dead" "$TMP/proxy-refused"

# origin_tag keeps a yes: the second read of the same tag at the same commit asks no remote, a
# missing tag is 1 and kept nowhere, no answer is 2, and a stamp for another commit asks again.
rev=044877560be6ead1d76a464add312bef886d2024
tag_run() { # <failures before an answer> <refs> <rev> -> status, calls
  rm -f "$TMP/calls"; echo "$1" > "$TMP/answer-after"; printf '%s' "$2" > "$TMP/refs"
  status=0
  PATH="$TMP/bin:$PATH" origin_tag "$TMP" cmux-rbh-src-044877560be "$3" "$TMP/stamps" 2> "$TMP/err" || status=$?
  calls="$(cat "$TMP/calls" 2>/dev/null || echo 0)"
}
tag_run 0 "" "$rev"
[[ $status == 1 && $calls == 1 && ! -e $TMP/stamps/cmux-rbh-src-044877560be ]] || fail "missing tag: status=$status calls=$calls"
tag_run 9 "$tag" "$rev"
[[ $status == 2 && $calls == 4 ]] || fail "no answer: status=$status calls=$calls"
tag_run 0 "$tag" "$rev"
[[ $status == 0 && $calls == 1 ]] || fail "first yes: status=$status calls=$calls"
tag_run 9 "$tag" "$rev"
[[ $status == 0 && $calls == 0 ]] || fail "a kept yes reads no network: status=$status calls=$calls"
tag_run 0 "$tag" "${rev/0/1}"
[[ $status == 1 && $calls == 1 ]] || fail "a yes for another commit is no yes: status=$status calls=$calls"
tag_run 0 "$tag" ""
[[ $status == 0 && $calls == 1 ]] || fail "any commit: status=$status calls=$calls"

# The notices script reads origin only through these helpers.
notices="$ROOT/scripts/cmux-next/generate-third-party-notices.sh"
# shellcheck disable=SC2016 # the literal text of the script's lines, not this shell's variables
grep -qF 'source "$ROOT/scripts/cmux-next/lib/origin-net.sh"' "$notices" || fail "notices sources origin-net.sh"
# shellcheck disable=SC2016
if grep -nF 'git -C "$ROOT" ls-remote' "$notices"; then fail "notices reads origin without remote_refs"; fi

# The remote browser host source (lib/rbh-source.sh): a full checkout lends its objects, so the
# remote sends only what the commit adds (nightly run 45796327994 lost 48 min to a lone depth-1
# fetch of the whole tree); a shallow checkout takes the lone fetch.
# shellcheck source=scripts/cmux-next/lib/rbh-source.sh
source "$ROOT/scripts/cmux-next/lib/rbh-source.sh"
export GLAEDA_GIT_MIRROR_DIR="$TMP/no-mirror" CMUX_GIT_MIRROR_LINUX="$TMP/no-linux-mirror"
g() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main -c advice.detachedHead=false "$@"; }
r="$TMP/rbh"; mkdir -p "$r"
g init -q "$r/remote" && g -C "$r/remote" config uploadpack.allowAnySHA1InWant true
mkdir -p "$r/remote/cmux-tui/crates/host"
head -c 200000 /dev/urandom > "$r/remote/big.bin"
echo '[workspace]' > "$r/remote/cmux-tui/Cargo.toml"; echo 'one' > "$r/remote/cmux-tui/crates/host/lib.rs"
g -C "$r/remote" add -A && g -C "$r/remote" commit -qm one
old=$(g -C "$r/remote" rev-parse HEAD); big=$(g -C "$r/remote" rev-parse HEAD:big.bin)
g clone -q "file://$r/remote" "$r/full"
echo 'two' > "$r/remote/cmux-tui/crates/host/lib.rs" && g -C "$r/remote" commit -qam two
new=$(g -C "$r/remote" rev-parse HEAD)
# Already in the checkout: no fetch at all.
out=$(rbh_fetch_source "$r/full" "$r/a.git" "$old" "file://$r/gone" 2>&1) || fail "in checkout: $out"
[[ $(git -C "$r/a.git" rev-parse FETCH_HEAD) == "$old" && $(git -C "$r/a.git" rev-parse FETCH_HEAD:cmux-tui/crates/host/lib.rs) ]] || fail "in checkout: FETCH_HEAD"
# Newer than the checkout: fetched beside it; the big unchanged file stays lent, not sent.
out=$(rbh_fetch_source "$r/full" "$r/b.git" "$new" "file://$r/remote" 2>&1) || fail "beside: $out"
grep -q "beside this checkout's objects" < <(printf '%s\n' "$out") || fail "beside: $out"
[[ $(git -C "$r/b.git" rev-parse FETCH_HEAD) == "$new" ]] || fail "beside: FETCH_HEAD"
git -C "$r/b.git" archive FETCH_HEAD cmux-tui/Cargo.toml cmux-tui/crates | tar -t | grep -q crates/host/lib.rs || fail "beside: archive"
mv "$(git -C "$r/b.git" rev-parse --path-format=absolute --git-path objects/info/alternates)" "$r/alternates.off"
if git -C "$r/b.git" cat-file -e "$big" 2>/dev/null; then fail "beside: the remote sent a file the checkout had"; fi
# A shallow checkout lends nothing: the lone depth-1 fetch.
g clone -q --depth 1 "file://$r/remote" "$r/shallow"
echo 'three' > "$r/remote/cmux-tui/crates/host/lib.rs" && g -C "$r/remote" commit -qam three
third=$(g -C "$r/remote" rev-parse HEAD)
out=$(rbh_fetch_source "$r/shallow" "$r/c.git" "$third" "file://$r/remote" 2>&1) || fail "shallow: $out"
[[ ! -s "$(git -C "$r/c.git" rev-parse --path-format=absolute --git-path objects/info/alternates)" && $(git -C "$r/c.git" rev-parse FETCH_HEAD) == "$third" ]] || fail "shallow: lone fetch"
# A failed lent fetch falls back to the lone fetch (here it fails too, and says so).
out=$(ORIGIN_NET_TRIES=1 rbh_fetch_source "$r/full" "$r/d.git" "$third" "file://$r/gone" 2>&1) && fail "gone remote succeeded"
grep -q "fetching it alone" < <(printf '%s\n' "$out") || fail "fallback: $out"

# CMUX_SOURCE_CACHE_URL: a commit's pack in the optional source cache is read before any fetch, so a dead remote
# does not fail the notices (run 47442234064); a damaged pack or a miss falls through to the fetch; unset reads nothing.
cache="$TMP/source-cache"
cache_put() { # REV [corrupt]
  local url dest
  url="$(CMUX_SOURCE_CACHE_URL="file://$cache" rbh_cache_url "$1")" || fail "cache url"
  dest="${url#file://}"; mkdir -p "$(dirname "$dest")"
  # Only the named paths' objects, as the cache's writer packs them (the commit, its root tree, each tree on the way
  # down, and everything below a tree path): no sibling trees, so a reader that walks all of REV fails here.
  {
    git -C "$r/remote" rev-parse "$1^{commit}" "$1^{tree}" "$1:cmux-tui" "$1:cmux-tui/Cargo.toml" "$1:cmux-tui/crates"
    git -C "$r/remote" ls-tree -r -t "$1:cmux-tui/crates" | awk '$2 != "commit" { print $3 }'
  } | git -C "$r/remote" pack-objects --stdout --quiet > "$dest"
  if [[ ${2:-} == corrupt ]]; then printf 'garbage' | dd of="$dest" bs=1 seek=40 conv=notrunc 2>/dev/null; fi
}
digest=$(printf '%s\n' cmux-tui/Cargo.toml cmux-tui/crates | LC_ALL=C sort -u | { command -v sha256sum >/dev/null && sha256sum || shasum -a 256; } | cut -c1-16)
[[ $(CMUX_SOURCE_CACHE_URL="https://cache.example/v1/" rbh_cache_url "$third") == "https://cache.example/v1/git/$third/$digest.pack" ]] || fail "cache url layout"
if rbh_cache_url "$third" >/dev/null; then fail "no cache set: no url"; fi
cache_put "$third"
CMUX_SOURCE_CACHE_URL="file://$cache" rbh_cache_has "$third" || fail "cache has: hit"
if CMUX_SOURCE_CACHE_URL="file://$cache" rbh_cache_has "$new"; then fail "cache has: miss"; fi
out=$(CMUX_SOURCE_CACHE_URL="file://$cache" ORIGIN_NET_TRIES=1 rbh_fetch_source "$r/shallow" "$r/e.git" "$third" "file://$r/gone" 2>&1) || fail "cache hit with a dead remote: $out"
grep -q "read from the source cache" < <(printf '%s\n' "$out") || fail "cache hit: $out"
[[ $(git -C "$r/e.git" rev-parse FETCH_HEAD) == "$third" ]] || fail "cache hit: FETCH_HEAD"
mkdir -p "$r/e.out" && rbh_extract "$r/e.git" "$r/e.out" || fail "cache hit: extract"
[[ -f "$r/e.out/cmux-tui/crates/host/lib.rs" && -f "$r/e.out/cmux-tui/Cargo.toml" ]] || fail "cache hit: extracted paths"
# A kept extract is checked against the ids its commit had (generate-third-party-notices.sh writes them beside it):
# the same bytes hash to the same ids; one changed file does not.
key=$(rbh_commit_ids "$r/e.git" "${RBH_CACHE_PATHS[@]}" cmux-tui/crates/host)
[[ $(printf '%s\n' "$key" | grep -c ' [0-9a-f]\{40\}$') == 3 ]] || fail "commit ids: $key"
[[ $(rbh_tree_ids "$r/e.out" "${RBH_CACHE_PATHS[@]}" cmux-tui/crates/host) == "$key" ]] || fail "kept extract: ids differ from its commit"
printf 'changed\n' >>"$r/e.out/cmux-tui/crates/host/lib.rs"
[[ $(rbh_tree_ids "$r/e.out" "${RBH_CACHE_PATHS[@]}" cmux-tui/crates/host) != "$key" ]] || fail "kept extract: a changed file still verified"
# A shallow checkout that holds REV (here through alternates, as CI's warm checkouts do) still reads the cache: it
# could not lend REV, so skipping the cache meant a silent lone fetch.
g clone -q --depth 1 "file://$r/remote" "$r/shallow-has"
printf '%s\n' "$(git -C "$r/remote" rev-parse --path-format=absolute --git-path objects)" >"$(git -C "$r/shallow-has" rev-parse --path-format=absolute --git-path objects/info/alternates)"
git -C "$r/shallow-has" cat-file -e "$third^{commit}" || fail "shallow-has: setup"
out=$(CMUX_SOURCE_CACHE_URL="file://$cache" ORIGIN_NET_TRIES=1 rbh_fetch_source "$r/shallow-has" "$r/e2.git" "$third" "file://$r/gone" 2>&1) || fail "shallow with REV: $out"
grep -q "read from the source cache" < <(printf '%s\n' "$out") || fail "shallow with REV skipped the cache: $out"
# The lone fetch says so too.
out=$(rbh_fetch_source "$r/shallow" "$r/e3.git" "$third" "file://$r/remote" 2>&1) || fail "lone fetch: $out"
grep -q "source $third: fetched alone from" < <(printf '%s\n' "$out") || fail "lone fetch printed no line: $out"
cache_put "$third" corrupt
out=$(CMUX_SOURCE_CACHE_URL="file://$cache" rbh_fetch_source "$r/shallow" "$r/f.git" "$third" "file://$r/remote" 2>&1) || fail "damaged pack falls through: $out"
grep -q "does not read as git objects" < <(printf '%s\n' "$out") || fail "damaged pack named: $out"
[[ $(git -C "$r/f.git" rev-parse FETCH_HEAD) == "$third" ]] || fail "damaged pack: fetched instead"
out=$(rbh_fetch_source "$r/shallow" "$r/g.git" "$third" "file://$r/remote" 2>&1) || fail "unset: $out"
if grep -q "source cache" < <(printf '%s\n' "$out"); then fail "unset URL read the cache: $out"; fi

# A non-shallow partial clone (promisor, like nightly-source.sh unpack) must never trigger a lazy
# promisor fetch inside cat-file -e: it skips straight to CMUX_SOURCE_CACHE_URL even when its origin is dead.
g clone -q "file://$r/remote" "$r/partial"
g -C "$r/partial" config core.repositoryformatversion 1
g -C "$r/partial" config extensions.partialClone origin
g -C "$r/partial" config remote.origin.promisor true
g -C "$r/partial" config remote.origin.partialclonefilter blob:none
g -C "$r/partial" remote set-url origin "file://$r/gone"
cache_put "$third"
out=$(CMUX_SOURCE_CACHE_URL="file://$cache" ORIGIN_NET_TRIES=1 rbh_fetch_source "$r/partial" "$r/h0.git" "$third" "file://$r/gone" 2>&1) || fail "partial-has cache hit: $out"
grep -q "read from the source cache" < <(printf '%s\n' "$out") || fail "partial-has skipped cache: $out"
# Drop third from partial's objects by cloning from $old instead, then making it a promisor pointing at gone:
g init -q "$r/partial-miss"
g -C "$r/partial-miss" remote add origin "file://$r/gone"
g -C "$r/partial-miss" config core.repositoryformatversion 1
g -C "$r/partial-miss" config extensions.partialClone origin
g -C "$r/partial-miss" config remote.origin.promisor true
g -C "$r/partial-miss" config remote.origin.partialclonefilter blob:none
out=$(CMUX_SOURCE_CACHE_URL="file://$cache" ORIGIN_NET_TRIES=1 rbh_fetch_source "$r/partial-miss" "$r/h.git" "$third" "file://$r/gone" 2>&1) || fail "partial-miss cache hit: $out"
grep -q "read from the source cache" < <(printf '%s\n' "$out") || fail "partial-miss skipped cache: $out"
mkdir -p "$r/h.out" && rbh_extract "$r/h.git" "$r/h.out" || fail "partial-miss extract"
[[ -f "$r/h.out/cmux-tui/crates/host/lib.rs" ]] || fail "partial-miss extracted file"

# A ready, non-partial local host mirror serves REV with zero network reads before the source cache or remote.
mkdir -p "$r/mirror-root"
g clone -q --bare "file://$r/remote" "$r/mirror-root/cmux.git"
touch "$r/mirror-root/cmux.git/glaeda-verified"
out=$(GLAEDA_GIT_MIRROR_DIR="$r/mirror-root" ORIGIN_NET_TRIES=1 rbh_fetch_source "$r/partial-miss" "$r/i.git" "$third" "file://$r/gone" 2>&1) || fail "host mirror hit: $out"
grep -q "read from host git mirror" < <(printf '%s\n' "$out") || fail "host mirror not used: $out"
mkdir -p "$r/i.out" && rbh_extract "$r/i.git" "$r/i.out" || fail "host mirror extract"
[[ -f "$r/i.out/cmux-tui/crates/host/lib.rs" ]] || fail "host mirror extracted file"

# A partial-clone host mirror is skipped safely (falls through to source cache).
g -C "$r/mirror-root/cmux.git" config core.repositoryformatversion 1
g -C "$r/mirror-root/cmux.git" config extensions.partialClone origin
out=$(GLAEDA_GIT_MIRROR_DIR="$r/mirror-root" CMUX_SOURCE_CACHE_URL="file://$cache" ORIGIN_NET_TRIES=1 rbh_fetch_source "$r/partial-miss" "$r/j.git" "$third" "file://$r/gone" 2>&1) || fail "partial mirror fallback: $out"
grep -q "read from the source cache" < <(printf '%s\n' "$out") || fail "partial mirror was not skipped: $out"

# No script reads a remote and swallows its failure (code, not a comment that names the pattern).
pattern='^[^#]*ls-remote[^#]*(\|\| *true|2> */dev/null *\|)'
# Ignore only the two complete reads of the parity check's saved exit code and output.
# Keep the filename and line number from grep -Hn for every other match.
without_saved_reads() {
  local src='^scripts/ci/feat-parity-check\.sh:[0-9]+:[[:blank:]]*'
  grep -Ev -e "$src"'ls_rc="\$\(cat "\$lg_dir/ls-remote\.rc" 2>/dev/null \|\| echo 1\)"$' \
           -e "$src"'refs="\$\(cat "\$lg_dir/ls-remote\.out" 2>/dev/null \|\| true\)"$' || [[ $? == 1 ]]
}

# The command can be on the previous line. The redirect is then the only
# mention of ls-remote on the line that hides the failure.
remote_read='git -C repo ls-remote'
capture='"$dir/ls-remote.out"'
continued="$remote_read origin "$'\\\n'"  > $capture"
for command in "$remote_read||true" "$remote_read origin > $capture || true" \
    "$remote_read origin 2>/dev/null | head" "$continued || true" \
    "$continued 2>/dev/null | head" "refs=\"\$($continued || true)\""; do
  hit="$(printf '%s\n' "$command" | grep -nE "$pattern" || true)"
  [[ -n "$hit" && -n "$(printf 'scripts/ci/feat-parity-check.sh:%s\n' "$hit" | without_saved_reads)" ]] \
    || fail "missed a hidden remote failure: $command"
done
swallowed="$(git -C "$ROOT" ls-files -z -- '*.sh' | (cd "$ROOT" && xargs -0 grep -HnE "$pattern" || true) | without_saved_reads)"
[[ -z "$swallowed" ]] || fail "these read a remote and swallow its failure (use remote_refs from scripts/cmux-next/lib/origin-net.sh):" "$swallowed"
echo "origin-net: ok"
