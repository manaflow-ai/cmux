#!/usr/bin/env bash
# Give this runner instance a CARGO_HOME of its own when several runner
# instances share one HOME (the owned Macs run 7-9 runners as one user).
#
# With one shared ~/.cargo, Swatinem/rust-cache's post step in one job
# (cleanRegistry with cache-all-crates: false) deletes every crate source in
# ~/.cargo/registry/src while a cargo build in a sibling runner still compiles
# from it. That build then fails with "could not execute process `rustc ...`
# (os error 2)" or "could not parse/generate dep info ... (os error 2)":
#   ultra1-glaeda-2 cleaned at 12:20:25.0Z, ultra1-glaeda-1 failed at 12:20:25.5Z
#   (run 42477732646); ultra2-glaeda-5 cleaned at 13:06:16.9Z, ultra2-glaeda-4
#   failed at 13:06:17.4Z (run 42478799348), both on 2026-11-08.
#
# The home is <runner>/_work/.cargo-home: it persists between this runner's jobs,
# and the hosts' idle-runner eviction skips dot names in _work. On shared macOS
# hosts Rustup gets a sibling per-runner home too, so downloads and component
# renames cannot race. Linux owned images keep their image-provided RUSTUP_HOME.
# A single runner whose ~/.cargo or registry holds entries it cannot write (the
# Linux pool slots share one crate cache across uids) gets one too. Other
# ephemeral and single-runner hosts, and a job that sets CARGO_HOME itself to
# anything but $HOME/.cargo, keep their CARGO_HOME.
#
# Sibling runners are found two ways: .runner markers beside this runner's
# directory (the Macs' layout), and on Linux any other live Runner.Listener that
# runs as this user with this HOME. The owned elastic hosts (ovh-N-el-wK,
# hetzner-N-el-wK) run 20-30 slots as user runner, HOME /home/runner, each with
# its work folder at /cache/work/elastic/wK/work and its runner directory
# elsewhere, so no marker sat beside another and every slot printed "does not
# share its HOME" while all of them built from one ~/.cargo/registry/src. Another
# slot's rust-cache post step, its "Strip the workspace's own output" step
# (rm -rf the registry's src) or its R2 registry restore (which replaces the
# registry) then removed a crate's source directory under a running build, and
# cargo failed canonicalizing that package root after rustc finished:
# "could not parse/generate dep info at: .../target/debug/deps/syn-*.d ... No such
# file or directory" (nightly App Store shelf, jobs 143643045587 on ovh-3-el-w7
# at 17:12:14Z, when the syn it had compiled since 17:11:54Z finished, its sources
# removed at 17:12:10Z by ovh-3-el-w14's strip; and 143699857213 on ovh-1-el-w11
# at 19:10:32Z, during ovh-1-el-w3's rust-cache post step; 2026-12-02). 19 of 35
# failed cargo jobs sampled on elastic slots on 2026-12-01/02 failed this way.
set -euo pipefail

: "${GITHUB_ENV:?GITHUB_ENV is required}"
: "${GITHUB_PATH:?GITHUB_PATH is required}"

# The registry is a directory before rust-cache restores, never a link. A pool runner keeps
# HOME between jobs, and the darwin warm-target leg (scripts/ci/machine-channel-warm-target.sh)
# left ~/.cargo/registry a link into its slot's tree; rust-cache then saved the link, and on a
# runner without that path its restore made a dangling one, so cargo's first call failed with
# "failed to create directory ~/.cargo/registry/cache/...: File exists (os error 17)" (acpmux
# tests, jobs 140850174447 and 140851740236, 2026-11-28; entry
# v0-rust-cmux-tui-acpmux-tests-ad0a7f2f...). With a directory there, tar cannot lay a saved
# link over it, so such an entry restores everything else and the job runs.
# Best effort: a ~/.cargo this user cannot write (a pool slot's) is no reason to fail the step; the check below
# gives that runner a CARGO_HOME of its own, where the registry is a fresh directory.
registry="${CARGO_HOME:-${HOME:-}/.cargo}/registry"
if [[ "$registry" == /* ]]; then
  if [[ -L "$registry" ]]; then
    target="$(readlink "$registry" || true)"
    if rm -f "$registry" 2>/dev/null; then
      echo "::warning::$registry was a link (to $target); replaced with a directory"
    else
      echo "::warning::$registry is a link (to $target) this user cannot replace"
    fi
  fi
  mkdir -p "$registry" 2>/dev/null || echo "cannot make $registry here"
fi

# dtolnay/rust-toolchain writes CARGO_HOME=$HOME/.cargo to GITHUB_ENV: that is
# the shared home, not a home of the job's own, so it does not count.
if [[ -n "${CARGO_HOME:-}" && "${CARGO_HOME%/}" != "${HOME%/}/.cargo" ]]; then
  echo "CARGO_HOME is set by the job ($CARGO_HOME); it is kept"
  return 0 2>/dev/null || exit 0
fi
if [[ "${RUNNER_OS:-}" == "Windows" || -z "${RUNNER_TEMP:-}" || -z "${HOME:-}" ]]; then
  echo "a Windows runner, or RUNNER_TEMP or HOME is unset; the default CARGO_HOME is kept"
  return 0 2>/dev/null || exit 0
fi

# <runner>/_work
if ! work="$(cd "$RUNNER_TEMP/.." 2>/dev/null && pwd -P)"; then
  echo "cannot resolve the work directory of $RUNNER_TEMP; the default CARGO_HOME is kept"
  return 0 2>/dev/null || exit 0
fi
runner_root="$(dirname "$work")"
runners=0
for marker in "$(dirname "$runner_root")"/*/.runner; do
  [[ -f "$marker" ]] && runners=$((runners + 1))
done
# Linux: the live runner listeners (one per running runner instance, busy or idle, this one's own among them) that
# run as this user with this HOME (the header above: the elastic slots). /proc/PID belongs to the process's user,
# who can read its environ. Builtins for the walk (a busy host runs thousands of processes); tr only for a listener.
# On a Mac, or in a container whose /proc holds no listener, this counts none and the markers decide.
listeners=0
for proc in /proc/[0-9]*; do
  comm=""
  { read -r comm < "$proc/comm"; } 2>/dev/null || true
  [[ "$comm" == Runner.Listener && -O "$proc" ]] || continue
  listener_home="$( { tr '\0' '\n' < "$proc/environ"; } 2>/dev/null | sed -n 's/^HOME=//p' | head -n 1 || true)"
  if [[ -n "$listener_home" && "${listener_home%/}" == "${HOME%/}" ]]; then
    listeners=$((listeners + 1))
  fi
done
why=""
if [[ "$runners" -ge 2 && -f "$runner_root/.runner" ]]; then
  why="$runners runner instances share $HOME"
elif [[ "$listeners" -ge 2 ]]; then
  why="$listeners live runner instances run as $(id -un) with HOME $HOME"
else
  # A host's registry this user cannot write: the Linux pool slots bind one crate cache
  # under every slot's ~/.cargo/registry/cache, and a crate another slot's uid fetched (or
  # a restore of the registry archive unpacked) is 0644 and not ours: cargo then fails with
  # "failed to open .../cargo-zigbuild-0.20.0.crate: Permission denied (os error 13)"
  # (run 46104595002, build-linux aarch64 musl, 2026-11-28; job 140826310692, 847 of them).
  # Three levels reach registry/{cache,src,index}/<index>/<entry>, so the walk stays bounded.
  registry="$HOME/.cargo/registry"
  if [[ -e "$HOME/.cargo" && ! -w "$HOME/.cargo" ]]; then
    why="$HOME/.cargo is not writable by $(id -un)"
  elif [[ -d "$registry" ]]; then
    foreign="$(find "$registry" -mindepth 1 -maxdepth 3 \( ! -user "$(id -u)" -o ! -perm -u+w \) -print -quit 2>/dev/null || true)"
    [[ -z "$foreign" ]] || why="$registry holds entries $(id -un) cannot write (first: $foreign)"
  fi
fi
if [[ -z "$why" ]]; then
  echo "this runner does not share its HOME with other runner instances and its cargo registry is its own; the default CARGO_HOME is kept"
  return 0 2>/dev/null || exit 0
fi

# Rustup's downloads and component renames are not safe when sibling runners
# share RUSTUP_HOME. Keep the Linux owned image's /opt/rustup contract intact,
# while giving shared macOS runners an independent home before rustup runs.
if [[ "$(uname -s)" == "Darwin" ]]; then
  rustup_home="$work/.rustup-home"
  mkdir -p "$rustup_home"
  export RUSTUP_HOME="$rustup_home"
  echo "RUSTUP_HOME=$rustup_home" >> "$GITHUB_ENV"
fi

cargo_home="$work/.cargo-home"
export CARGO_HOME="$cargo_home"
mkdir -p "$cargo_home/bin"
# Keep the host's cargo configuration (read through a link), never its caches.
for name in config.toml config; do
  if [[ -f "$HOME/.cargo/$name" && ! -e "$cargo_home/$name" && ! -L "$cargo_home/$name" ]]; then
    ln -s "$HOME/.cargo/$name" "$cargo_home/$name"
  fi
done
echo "CARGO_HOME=$cargo_home" >> "$GITHUB_ENV"
echo "$cargo_home/bin" >> "$GITHUB_PATH"
echo "CARGO_HOME=$cargo_home ($why)"
