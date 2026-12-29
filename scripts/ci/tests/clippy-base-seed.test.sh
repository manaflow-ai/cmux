#!/usr/bin/env bash
# scripts/ci/clippy-base-seed.sh against a fake r2-cache.sh and cargo-target-delta.sh in a scratch repo.
set -uo pipefail
src="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/clippy-base-seed-test.XXXXXX")"
fail=0
check() { if ! eval "$2"; then echo "FAIL: $1"; fail=1; else echo "ok: $1"; fi; }

mkdir -p "$work/repo/scripts/ci" "$work/repo/cmux-tui" "$work/repo/.cargo"
cp "$src/scripts/ci/clippy-base-seed.sh" "$work/repo/scripts/ci/"
echo lock > "$work/repo/cmux-tui/Cargo.lock"; echo tc > "$work/repo/cmux-tui/rust-toolchain.toml"; echo c > "$work/repo/.cargo/config.toml"
git -C "$work/repo" init -q && git -C "$work/repo" add -A
log="$work/calls.log"
cat > "$work/repo/scripts/ci/r2-cache.sh" <<F
#!/usr/bin/env bash
echo "r2 \$*" >> "$log"
[[ -n "\${FAKE_R2_FAIL:-}" ]] && exit 1
if [[ -n "\${FAKE_R2_RENDEZVOUS:-}" ]]; then
  case "\$3" in
    *seed-deps*)
      for _ in {1..100}; do
        [[ -e "$work/overlay-started" ]] && break
        sleep 0.02
      done
      [[ -e "$work/overlay-started" ]] || exit 1
      ;;
    *seed-ws*) touch "$work/overlay-started" ;;
  esac
fi
# A hit leaves files in the destination (restore applies the workspace delta only from a non-empty overlay).
[[ "\$1" == restore ]] && mkdir -p "\$2" && echo hit > "\$2/restored"
exit 0
F
cat > "$work/repo/scripts/ci/cargo-target-delta.sh" <<F
#!/usr/bin/env bash
echo "delta \$*" >> "$log"
if [[ -f "\$2/restored" && -f "\$3/restored" ]]; then echo "both archives ready" >> "$log"; fi
exit 0
F
run() { CARGO_HOME="$work/fleet-cargo" CMUX_CLIPPY_SEED_CARGO_HOME="$work/fleet-cargo" bash "$work/repo/scripts/ci/clippy-base-seed.sh" restore "$@"; }

: > "$log"; run "$work/cold" >/dev/null 2>"$work/cold.err"
check "cold target restores the deps entry, the ws delta, then applies" \
  '[[ "$(grep -c "^r2 restore" "$log")" == 2 && "$(grep -c "^delta apply" "$log")" == 1 ]]'
check "restore's exit prints no shell error (its EXIT trap outlived the function's locals)" \
  '! grep -q "unbound variable" "$work/cold.err"'
check "the deps key carries the 8-hex env-id and 16-hex input hash" 'grep -Eq "seed-deps-v2-[0-9a-f]{8}-[0-9a-f]{16} cmux-tui-clippy-seed-deps-v2-[0-9a-f]{8}-$" "$log"'
check "restore never falls back to the unscoped v2- prefix across different CARGO_HOME" '! grep -Eq "cmux-tui-clippy-seed-(deps|ws)-v2-( |$)" "$log"'

: > "$log"; FAKE_R2_RENDEZVOUS=1 run "$work/parallel" >/dev/null 2>&1
check "the workspace restore starts during the dependency restore and both finish before apply" \
  'grep -qx "both archives ready" "$log"'

# The overlay goes beside the target ($work/beside/.clippy-seed-ws.*), $TMPDIR its fallback.
mkdir -p "$work/tmp" "$work/beside"; : > "$log"; TMPDIR="$work/tmp" run "$work/beside/cold-tmp" >/dev/null 2>&1
check "restore placed its overlay beside the target" 'grep -q "beside/.clippy-seed-ws" "$log"'
check "restore leaves no clippy-seed-ws overlay behind" \
  '! ls -A "$work/tmp" "$work/beside" | grep -q clippy-seed-ws'
mkdir -p "$work/tmp/clippy-seed-ws.OLDOLD" "$work/tmp/clippy-seed-ws.NEWNEW" "$work/tmp/other.keep" \
  "$work/beside/.clippy-seed-ws.OLDOLD" "$work/beside/.clippy-seed-ws.NEWNEW"
touch -d '-5 hours' "$work/tmp/clippy-seed-ws.OLDOLD" "$work/tmp/other.keep" "$work/beside/.clippy-seed-ws.OLDOLD"
TMPDIR="$work/tmp" run "$work/beside/cold-tmp2" >/dev/null 2>&1
check "restore sweeps a stale overlay, keeps a fresh one and other names" \
  '[[ ! -e "$work/tmp/clippy-seed-ws.OLDOLD" && -d "$work/tmp/clippy-seed-ws.NEWNEW" && -d "$work/tmp/other.keep" ]]'
check "restore sweeps a stale overlay beside the target, keeps a fresh one" \
  '[[ ! -e "$work/beside/.clippy-seed-ws.OLDOLD" && -d "$work/beside/.clippy-seed-ws.NEWNEW" ]]'
cat > "$work/repo/scripts/ci/cargo-target-delta.sh" <<F
#!/usr/bin/env bash
echo "delta \$*" >> "$log"
sleep 30
F
# A cancelled job: the runner signals the step's whole process group, as kill -TERM -PGID does here.
rm -rf "$work/tmp"/clippy-seed-ws.* "$work/beside"/.clippy-seed-ws.*
TMPDIR="$work/tmp" CARGO_HOME="$work/fleet-cargo" CMUX_CLIPPY_SEED_CARGO_HOME="$work/fleet-cargo" \
  setsid bash "$work/repo/scripts/ci/clippy-base-seed.sh" restore "$work/beside/cold-tmp3" >/dev/null 2>&1 & pid=$!
for _ in $(seq 50); do grep -q "^delta" "$log" 2>/dev/null && ls -A "$work/beside" | grep -q clippy-seed-ws && break; sleep 0.1; done
kill -TERM -- -$pid; wait $pid 2>/dev/null
check "a TERMed restore removes its overlay" '! ls -A "$work/tmp" "$work/beside" | grep -q clippy-seed-ws'
cat > "$work/repo/scripts/ci/cargo-target-delta.sh" <<F
#!/usr/bin/env bash
echo "delta \$*" >> "$log"
exit 0
F

mkdir -p "$work/warm/release/.fingerprint"; : > "$log"; run "$work/warm" >/dev/null 2>&1
check "a warm target is left alone" '[[ ! -s "$log" ]]'

: > "$log"; CMUX_CLIPPY_BASE_SEED=off run "$work/cold2" >/dev/null 2>&1
check "CMUX_CLIPPY_BASE_SEED=off does nothing" '[[ ! -s "$log" ]]'

: > "$log"; FAKE_R2_FAIL=1 run "$work/cold3" >/dev/null 2>&1; rc=$?
check "a miss is not fatal" '[[ $rc == 0 ]]'

: > "$log"; CARGO_HOME="$work/runner-cargo" CMUX_CLIPPY_SEED_CARGO_HOME="$work/fleet-cargo" bash "$work/repo/scripts/ci/clippy-base-seed.sh" restore "$work/cold4" >/dev/null 2>&1; rc=$?
check "another CARGO_HOME than the seed's skips the restore" '[[ $rc == 0 && ! -s "$log" ]]'
check "cargo-home defaults to a fixed checkout-independent path across elastic and container runners" '[[ "$(env -u CMUX_CLIPPY_SEED_CARGO_HOME bash "$work/repo/scripts/ci/clippy-base-seed.sh" cargo-home)" == "/var/tmp/cmux-clippy-seed-cargo-home" ]]'
check "cargo-home prints the seed's CARGO_HOME" '[[ "$(CMUX_CLIPPY_SEED_CARGO_HOME=/x/cargo bash "$work/repo/scripts/ci/clippy-base-seed.sh" cargo-home)" == /x/cargo ]]'

# A seed built under another CARGO_HOME rebuilds every registry crate for its readers (PathToSourceChanged), so the
# CARGO_HOME is in the key: such a seed is a key miss, not a poisoned hit.
inputs() { CARGO_HOME="$1" bash "$work/repo/scripts/ci/clippy-base-seed.sh" inputs; }
check "inputs differ by CARGO_HOME" '[[ -n "$(inputs /srv/cargo)" && "$(inputs /srv/cargo)" != "$(inputs /home/runner/.cargo)" ]]'
check "inputs ignore a trailing slash on CARGO_HOME" '[[ "$(inputs /srv/cargo)" == "$(inputs /srv/cargo/)" ]]'
rustup_home="${RUSTUP_HOME:-$HOME/.rustup}"
check "an unset CARGO_HOME keys as HOME/.cargo" '[[ "$(env -u CARGO_HOME HOME=/h RUSTUP_HOME="$rustup_home" bash "$work/repo/scripts/ci/clippy-base-seed.sh" inputs)" == "$(inputs /h/.cargo)" ]]'
: > "$log"; run "$work/cold5" >/dev/null 2>&1
env_id() { CARGO_HOME="$1" bash "$work/repo/scripts/ci/clippy-base-seed.sh" env-id; }
check "env-id differs by CARGO_HOME" '[[ "$(env_id /srv/cargo)" != "$(env_id /home/runner/.cargo)" ]]'
check "restore asks for the env-id scoped deps key of its own CARGO_HOME" 'grep -q "seed-deps-v2-$(env_id "$work/fleet-cargo")-$(inputs "$work/fleet-cargo") cmux-tui-clippy-seed-deps-v2-$(env_id "$work/fleet-cargo")-" "$log"'

# The seed workflow saves nothing when its build ran under another CARGO_HOME than the seed's.
wf="$src/.github/workflows/cmux-tui-clippy-seed.yml"
check "the cargo-home step reports ok only after it set CARGO_HOME" \
  'awk "/id: cargo-home/,/^      - name: Key the seed/" "$wf" | grep -q "echo \"ok=true\" >> \"\$GITHUB_OUTPUT\""'
check "every R2 save in the seed workflow is gated on the cargo-home step" \
  '[[ "$(python3 - "$wf" <<"PY"
import re, sys
steps = re.split(r"\n      - name: ", open(sys.argv[1]).read())
gated = {s.split(chr(10))[0]: s for s in steps if "cache-save" in s or "id: pack" in s}
ok = {"pack"}
for name, body in gated.items():
    cond = re.search(r"if: \$\{\{(.*)\}\}", body)
    c = cond.group(1) if cond else ""
    if "steps.cargo-home.outputs.ok == '"'"'true'"'"'" in c or any(f"steps.{d}." in c for d in ("pack", "strip")):
        continue
    print("ungated:", name)
PY
)" == "" ]]'

verdict() { bash "$work/repo/scripts/ci/clippy-base-seed.sh" verdict "$@"; }
: > "$log"; verdict "$work/v" abc123 >/dev/null 2>&1; rc=$?
check "verdict restores the base's own key, then the newest by prefix, in the shared namespace" \
  '[[ $rc == 0 ]] && grep -q "^r2 restore $work/v cmux-tui-clippy-verdict-v1-abc123 cmux-tui-clippy-verdict-v1-$" "$log"'
: > "$log"; FAKE_R2_FAIL=1 verdict "$work/v2" abc123 >/dev/null 2>&1; rc=$?
check "a verdict miss is not fatal" '[[ $rc == 0 ]]'
: > "$log"; CMUX_CLIPPY_BASE_VERDICT=off verdict "$work/v3" abc123 >/dev/null 2>&1
check "CMUX_CLIPPY_BASE_VERDICT=off reads nothing" '[[ ! -s "$log" ]]'

# The newest verdict at or before the base, by first-parent order, from a local stand-in for the public URL.
g() { git -C "$work/repo" -c user.name=t -c user.email=t@t "$@"; }
g commit -qm c1 --allow-empty; c1="$(g rev-parse HEAD)"
g commit -qm c2 --allow-empty; c2="$(g rev-parse HEAD)"
g commit -qm c3 --allow-empty; c3="$(g rev-parse HEAD)"
g commit -qm c4 --allow-empty; c4="$(g rev-parse HEAD)"
objs="$work/www/v1/Linux-X64/objects"; mkdir -p "$objs"
: > "$objs/cmux-tui-clippy-verdict-v1-$c1.tar.zst"; : > "$objs/cmux-tui-clippy-verdict-v1-$c4.tar.zst"
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/www" >/dev/null 2>&1 & srv=$!
for _ in $(seq 50); do curl -sf -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.1; done
: > "$log"; CI_CACHE_R2_PUBLIC_URL="http://127.0.0.1:$port" verdict "$work/v4" "$c3" >/dev/null 2>&1
check "verdict reads the newest at or before the base, not a newer one" \
  'grep -q "^r2 restore $work/v4 cmux-tui-clippy-verdict-v1-$c1 cmux-tui-clippy-verdict-v1-$" "$log"'
: > "$log"; CI_CACHE_R2_PUBLIC_URL="http://127.0.0.1:$port" CMUX_CLIPPY_VERDICT_FAST_DEPTH=1 verdict "$work/v4b" "$c3" >/dev/null 2>&1
check "verdict falls back past CMUX_CLIPPY_VERDICT_FAST_DEPTH when fast window misses" \
  'grep -q "^r2 restore $work/v4b cmux-tui-clippy-verdict-v1-$c1 cmux-tui-clippy-verdict-v1-$" "$log"'
: > "$log"; CI_CACHE_R2_PUBLIC_URL="http://127.0.0.1:$port" CMUX_CLIPPY_VERDICT_FAST_DEPTH=1 verdict "$work/v5" "$c4" >/dev/null 2>&1
check "verdict reads the base's own when it has one (within fast window)" \
  'grep -q "^r2 restore $work/v5 cmux-tui-clippy-verdict-v1-$c4 " "$log"'
kill "$srv" 2>/dev/null

prep() { CMUX_CLIPPY_SEED_NO_SUDO=1 CMUX_CLIPPY_SEED_CARGO_HOME="$1" CMUX_CLIPPY_SEED_CARGO_GROUP="$2" bash "$work/repo/scripts/ci/clippy-base-seed.sh" cargo-home-prepare; }
mygroup="$(id -gn)"
out="$(prep "$work/srv/cmux-ci/cache/cargo" "$mygroup" 2>/dev/null)"; rc=$?
check "cargo-home-prepare makes a missing path and prints it" '[[ $rc == 0 && "$out" == "$work/srv/cmux-ci/cache/cargo" && -d "$out" ]]'
check "cargo-home-prepare makes it group-writable and setgid for the shared group" \
  '[[ "$(stat -c %G "$out")" == "$mygroup" && -g "$out" && "$(( 0$(stat -c %a "$out") & 020 ))" != 0 ]]'
out="$(prep "$work/srv/cmux-ci/cache/cargo" "no-such-group-$$" 2>/dev/null)"; rc=$?
check "an existing writable path with no shared group is used as is" '[[ $rc == 0 && "$out" == "$work/srv/cmux-ci/cache/cargo" ]]'
mkdir -p "$work/ro"; chmod 555 "$work/ro"
out="$(prep "$work/ro/cargo" "$mygroup" 2>"$work/prep.err")"; rc=$?
check "a path this user cannot make or write fails with the reason" '[[ $rc == 1 && -z "$out" ]] && grep -q "is not writable here" "$work/prep.err"'
chmod 755 "$work/ro"

# Shared config.toml cross-UID / 0600 / symlink / concurrency regressions (job 4b436cfd19a810a91e43e84b).
cfg_dir="$work/shared-cfg-cargo"
out="$(prep "$cfg_dir" "$mygroup" 2>/dev/null)"; rc=$?
check "cargo-home-prepare pre-populates a world- and group-readable regular config.toml"   '[[ $rc == 0 && -f "$cfg_dir/config.toml" && ! -L "$cfg_dir/config.toml" && "$(( 0$(stat -c %a "$cfg_dir/config.toml") & 044 ))" == "$(( 044 ))" ]]'
# Simulate an existing workflow running `[[ ! -e "$want/config.toml" ]] && cp -n "$have/config.toml" "$want/config.toml"`
# with a 0600 source file written by /opt/cmux-job-start.sh (mktemp + mv).
mkdir -p "$work/private-have"
printf '[build]\njobs = 4\n' > "$work/private-have/config.toml"
chmod 0600 "$work/private-have/config.toml"
if [[ -f "$work/private-have/config.toml" && ! -e "$cfg_dir/config.toml" ]]; then
  cp -n "$work/private-have/config.toml" "$cfg_dir/config.toml" 2>/dev/null || true
fi
check "pre-populated config.toml prevents workflow cp -n from dropping a 0600 config"   '[[ "$(( 0$(stat -c %a "$cfg_dir/config.toml") & 044 ))" == "$(( 044 ))" ]] && ! grep -q "jobs = 4" "$cfg_dir/config.toml"'
# Restrictive 0600 owned config.toml (e.g. left by an earlier runner job) is widened to group+world readable.
printf '[build]\njobs = 4\n' > "$cfg_dir/config.toml"
chmod 0600 "$cfg_dir/config.toml"
out="$(prep "$cfg_dir" "$mygroup" 2>/dev/null)"; rc=$?
check "cargo-home-prepare widens an owned 0600 config.toml to group+world readable"   '[[ $rc == 0 && -f "$cfg_dir/config.toml" && "$(( 0$(stat -c %a "$cfg_dir/config.toml") & 044 ))" == "$(( 044 ))" ]]'
# Unreadable 0000 config.toml (simulating cross-UID 0600 owned by another runner user) is atomically replaced.
printf 'secret\n' > "$cfg_dir/config.toml"
chmod 0000 "$cfg_dir/config.toml"
out="$(prep "$cfg_dir" "$mygroup" 2>/dev/null)"; rc=$?
check "cargo-home-prepare replaces an unreadable config.toml with a readable 0664 file" \
  '[[ $rc == 0 && -r "$cfg_dir/config.toml" && ! -L "$cfg_dir/config.toml" && "$(( 0$(stat -c %a "$cfg_dir/config.toml") & 044 ))" == "$(( 044 ))" ]] && { [[ "$(id -u)" == 0 ]] || ! grep -q "secret" "$cfg_dir/config.toml"; }'
# If POSIX ACLs are active on the filesystem, verify cp -n from a 0600 file masks ACLs and cargo-home-prepare restores mask rw-.
if command -v getfacl >/dev/null 2>&1 && getfacl "$cfg_dir" 2>/dev/null | grep -q "^default:mask::"; then
  rm -f "$cfg_dir/config.toml"
  cp -n "$work/private-have/config.toml" "$cfg_dir/config.toml"
  out="$(prep "$cfg_dir" "$mygroup" 2>/dev/null)"; rc=$?
  check "cargo-home-prepare restores POSIX ACL mask on a 0600 cp -n config.toml" \
    '[[ $rc == 0 ]] && getfacl "$cfg_dir/config.toml" 2>/dev/null | grep -q "^mask::rw-"'
fi
# Symlinked config.toml (e.g. into a 0700 per-user ~/.cargo) and dangling config/credentials symlinks are replaced/removed.
rm -f "$cfg_dir/config.toml"
ln -s "$work/private-have/config.toml" "$cfg_dir/config.toml"
ln -s "$work/no-such-file" "$cfg_dir/config"
ln -s "$work/no-such-file" "$cfg_dir/credentials.toml"
out="$(prep "$cfg_dir" "$mygroup" 2>/dev/null)"; rc=$?
check "cargo-home-prepare replaces symlinked config.toml and removes symlinked config/credentials"   '[[ $rc == 0 && -f "$cfg_dir/config.toml" && ! -L "$cfg_dir/config.toml" && ! -L "$cfg_dir/config" && ! -L "$cfg_dir/credentials.toml" && "$(( 0$(stat -c %a "$cfg_dir/config.toml") & 044 ))" == "$(( 044 ))" ]]'
# Concurrent cargo-home-prepare invocations on a fresh dir all succeed cleanly without stray temp files.
conc_dir="$work/concurrent-cargo"
conc_pids=()
for i in $(seq 1 12); do
  (umask 0077; prep "$conc_dir" "$mygroup" >"$work/conc-$i.out" 2>"$work/conc-$i.err") &
  conc_pids+=($!)
done
conc_ok=1
for i in $(seq 1 12); do
  wait "${conc_pids[$((i - 1))]}" || conc_ok=0
  [[ "$(cat "$work/conc-$i.out")" == "$conc_dir" ]] || conc_ok=0
done
check "concurrent cargo-home-prepare under umask 0077 leaves readable config.toml and no stray temp files"   '[[ $conc_ok == 1 && -f "$conc_dir/config.toml" && ! -L "$conc_dir/config.toml" && "$(( 0$(stat -c %a "$conc_dir/config.toml") & 044 ))" == "$(( 044 ))" && -z "$(find "$conc_dir" -maxdepth 1 -name ".config.toml.*" -print -quit)" ]]'

check "usage error without a mode" '! bash "$work/repo/scripts/ci/clippy-base-seed.sh" >/dev/null 2>&1'
exit $fail
