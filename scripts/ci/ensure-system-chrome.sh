#!/usr/bin/env bash
# ensure-system-chrome.sh [--optional]
#
# Makes sure the system Google Chrome (Playwright's channel "chrome") is installed and has the
# fixes for CVE-2026-118306, -118331, -118348 and -118344 (Chrome 156.0.8078.73 or later).
# Tests launch it instead of Playwright's bundled Chromium, which every Playwright release up to
# 1.64.1 ships older than that, unsandboxed (webviews/test/support/systemChrome.ts).
#
# Linux CI: installs or updates Chrome stable with `playwright install --with-deps chrome` (run
# from a folder with Playwright in node_modules, or with bunx/npx on PATH). macOS (GitHub Actions
# runners only, see below): uses /Applications/Google Chrome.app, installed by Playwright where sudo
# needs no password.
# --optional: where Chrome is missing or old and cannot be installed, warn and exit 0 (a fleet
# step's browser lane then skips Chromium, as it skips any engine that cannot launch).
#
# Headless launches use Chrome for Testing's chrome-headless-shell at $shell_pin, not whatever is
# stable today (the engine Playwright's own headless launches use, so tests keep its rendering and timing; full
# Chrome's new headless mode fails timing-sensitive tests, run 41567413265). It is fetched into
# $CMUX_CI_CACHE_DIR (or ~/.cache/cmux-ci), needs no install rights, and its path is written as
# CMUX_CHROME_HEADLESS_SHELL to $GITHUB_ENV when set and printed as the last line
# (`CMUX_CHROME_HEADLESS_SHELL=<path>`), which test/support/systemChrome.ts reads.
set -euo pipefail

min="156.0.8078.73"
# The headless shell is pinned: a new stable can change how the BeginFrame clock answers. On 158.0.8127.36
# a HeadlessExperimental.beginFrame sent to a page with nothing new to draw went unanswered for a minute
# (63.6 s seen), so the send motion contract's settle never saw its 12 still frames and two Chromium
# cases hung to their 400 s limit; on 157.0.8103.78 the same commit passes (agent-pane-send-motion-
# contract.test.ts, 2026-11-18). Move the pin by hand, with that file green on the new version.
shell_pin="157.0.8103.78"
optional=0
[ "${1:-}" = --optional ] && optional=1

# No Playwright on Macs (Lawrence, 2026-11-02): no Playwright, Puppeteer or downloaded Chromium on his
# Mac or a fleet Mac, and Playwright turns the Chromium sandbox off whatever Chrome it drives. So on
# a Mac outside GitHub Actions this never copies Chrome into /Applications, never installs it
# through Playwright, and never vouches for a Chrome for Playwright to drive. --optional still exits
# 0 there, and the Chromium cases skip (the webviews browser files skip on a Mac anyway).
if [ "${GITHUB_ACTIONS:-}" != true ] && [ "$(uname -s)" = Darwin ]; then
  echo "ensure-system-chrome.sh: not on a Mac (Lawrence's rule: no Playwright on Macs); run it in CI or on a cloud VM" >&2
  exit $((1 - optional))
fi

chrome_bin() {
  case "$(uname -s)" in
    Darwin) echo "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" ;;
    *) command -v google-chrome-stable || command -v google-chrome || echo /opt/google/chrome/chrome ;;
  esac
}

chrome_version() {
  local bin
  bin="$(chrome_bin)"
  [ -x "$bin" ] || return 0
  "$bin" --version 2> /dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

at_least() { # at_least HAVE WANT
  [ -n "$1" ] && [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

playwright_cli() {
  if [ -x ./node_modules/.bin/playwright ]; then
    echo ./node_modules/.bin/playwright
  elif command -v bunx > /dev/null; then
    echo "bunx playwright"
  else
    echo "npx --yes playwright"
  fi
}


# apt waits for dpkg's lock (DPkg::Lock::Timeout) instead of failing when another apt-get holds it. Best effort and
# idempotent: written once per box; no-op where sudo needs a password. CMUX_APT_LOCK_CONF moves the file (tests).
lock_wait="${CMUX_APT_LOCK_WAIT_SECONDS:-600}"
apt_lock_wait() {
  [ "$(uname -s)" = Linux ] || return 0
  local conf="${CMUX_APT_LOCK_CONF:-/etc/apt/apt.conf.d/90-cmux-ci-lock-timeout}" line
  line="DPkg::Lock::Timeout \"$lock_wait\";"
  [ -f "$conf" ] && grep -qxF "$line" "$conf" && return 0
  if [ -d "$(dirname "$conf")" ] && [ -w "$(dirname "$conf")" ]; then
    printf '%s\n' "$line" > "$conf"
  elif ! printf '%s\n' "$line" | sudo -n tee "$conf" > /dev/null 2>&1; then
    echo "warning: could not write $conf; apt fails at once on a held dpkg lock" >&2
    return 0
  fi
  echo "apt waits up to $lock_wait s for the dpkg lock ($conf)"
}

# chrome-headless-shell from Chrome for Testing, at $shell_pin. Best effort: prints nothing
# when it cannot be fetched, and launches then fall back to channel "chrome".
ensure_headless_shell() {
  local platform version url cache dir bin
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) platform=mac-arm64 ;;
    Darwin-x86_64) platform=mac-x64 ;;
    Linux-x86_64) platform=linux64 ;;
    Linux-aarch64) platform=linux-arm64 ;;
    *) return 0 ;;
  esac
  cache="${CMUX_CI_CACHE_DIR:-$HOME/.cache/cmux-ci}"
  version="$shell_pin"
  dir="$cache/chrome-headless-shell-$version"
  # The pinned shell, once cached, is used without asking the network; any other cached version is not.
  bin="$dir/chrome-headless-shell-$platform/chrome-headless-shell"
  if [ -x "$bin" ]; then
    echo "$bin"
    return 0
  fi
  local script_dir chs_prism
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  chs_prism="$script_dir/chrome_headless_shell_prism_cache.py"
  if [ -f "$chs_prism" ] && command -v python3 > /dev/null 2>&1; then
    mkdir -p "$cache" 2> /dev/null || true
    if python3 -I "$chs_prism" restore --version "$version" --platform "$platform" --dest "$dir" > /dev/null 2>&1 &&
      [ -x "$bin" ]; then
      echo "$bin"
      return 0
    fi
  fi
  url="https://storage.googleapis.com/chrome-for-testing-public/$version/$platform/chrome-headless-shell-$platform.zip"
  mkdir -p "$cache"
  local tmp
  tmp="$(mktemp -d "$cache/.chs.XXXXXX")"
  if curl -fsSL --retry 3 -m 900 -o "$tmp/shell.zip" "$url" && (cd "$tmp" && unzip -q shell.zip) &&
    [ -x "$tmp/chrome-headless-shell-$platform/chrome-headless-shell" ]; then
    rm -f "$tmp/shell.zip"
    rm -rf "$dir"
    mv "$tmp" "$dir"
    if [ -f "$chs_prism" ] && command -v python3 > /dev/null 2>&1; then
      python3 -I "$chs_prism" store --version "$version" --platform "$platform" --src "$dir" > /dev/null 2>&1 || true
    fi
    echo "$dir/chrome-headless-shell-$platform/chrome-headless-shell"
  else
    rm -rf "$tmp"
  fi
}

ensure_chrome() {
  have="$(chrome_version || true)"
  if at_least "$have" "$min"; then
    echo "system Chrome $have at $(chrome_bin)"
    return 0
  fi

  can_install=0
  # Installing Chrome stable (a .deb on Linux, /Applications on a Mac) takes root: as root or with passwordless
  # sudo only. A self-hosted runner without it stopped at "sudo: I'm sorry runner. I'm afraid I can't do that".
  if [ "$(id -u)" = 0 ] || sudo -n true 2> /dev/null; then
    can_install=1
  else
    echo "ensure-system-chrome.sh: no passwordless sudo; not installing Chrome stable"
  fi
  if [ "$can_install" = 1 ]; then
    echo "system Chrome ${have:-missing}; installing Chrome stable (need $min or later)"
    # CI=1: reinstall over an older system Chrome instead of stopping at Playwright's prompt.
    # The install runs apt-get update, which fails on a hash mismatch when Google republishes its
    # apt repository mid-fetch (job 127181004735: "Hashes of received file ... do not match"); one
    # more try a little later reads the new index.
    # Playwright fetches the 140 MB .deb with one plain `curl -L -O`, no retry: a stream cut
    # mid-transfer failed the shard's engine gate (job 131599730461, 2026-11-13: "curl: (92) HTTP/2
    # stream 1 was not closed cleanly"), the shard ran 24 more min to a red, and its rerun made the
    # head's verdict 51 min. A cut transfer is tried again: curl exit 18 (partial file), 28 (timed
    # out), 35 (TLS connect), 52 (empty reply), 56 (receive failure), 92 (HTTP/2 stream). A 404
    # (curl 22) or a name that does not resolve is not: another try does not fix it.
    # Another apt-get on the box holds dpkg's lock: a fleet Linux VM packs up to 4 light jobs, and two
    # `playwright install --with-deps` at once collide (job 92c95b17ff19cd8dde8d2b2b, 2026-11-28: "Could not get
    # lock /var/lib/dpkg/lock-frontend. It is held by process 16395 (apt-get)", no Chrome, no verdict). Playwright
    # runs its own apt-get under sudo, so the wait goes in apt's config: every apt call waits up to
    # $lock_wait s for the lock instead of failing at once. A lock still held past that is tried again below.
    apt_lock_wait
    local log attempt delay="${CMUX_CHROME_INSTALL_RETRY_SECONDS:-15}"
    log="$(mktemp)"
    for attempt in 1 2 3; do
      # shellcheck disable=SC2046
      if CI=1 $(playwright_cli) install --with-deps chrome 2>&1 | tee "$log"; then break; fi
      if [ "$attempt" = 1 ] && grep -qE 'Hash Sum mismatch|Hashes of received file' "$log"; then
        echo "warning: apt index changed during the fetch; trying once more in $delay s" >&2
        sleep "$delay"
        continue
      fi
      if [ "$attempt" -lt 3 ] && grep -qE 'Could not get lock|Unable to acquire the dpkg frontend lock|Unable to lock directory' "$log"; then
        echo "warning: another apt-get holds the dpkg lock; trying again in $delay s (try $((attempt + 1)) of 3)" >&2
        sleep "$delay"
        continue
      fi
      if [ "$attempt" -lt 3 ] && grep -qE 'curl: \((18|28|35|52|56|92)\)' "$log"; then
        echo "warning: the Chrome download was cut off; trying again in $delay s (try $((attempt + 1)) of 3)" >&2
        sleep "$delay"
        continue
      fi
      echo "warning: Chrome stable install failed" >&2
      break
    done
    rm -f "$log"
    have="$(chrome_version || true)"
    if at_least "$have" "$min"; then
      echo "system Chrome $have at $(chrome_bin)"
      return 0
    fi
  fi

  msg="system Chrome ${have:-missing} at $(chrome_bin); need $min or later (CVE-2026-118306)"
  if [ "$optional" = 1 ]; then
    echo "warning: $msg; headed Chromium cases skip here" >&2
    return 0
  fi
  echo "error: $msg" >&2
  return 1
}

status=0
ensure_chrome || status=$?
shell_bin="$(ensure_headless_shell || true)"
if [ -n "$shell_bin" ]; then
  echo "chrome-headless-shell $("$shell_bin" --version 2> /dev/null | grep -oE '[0-9.]+$' || echo '?') at $shell_bin"
  [ -n "${GITHUB_ENV:-}" ] && echo "CMUX_CHROME_HEADLESS_SHELL=$shell_bin" >> "$GITHUB_ENV"
  echo "CMUX_CHROME_HEADLESS_SHELL=$shell_bin"
fi
exit "$status"
