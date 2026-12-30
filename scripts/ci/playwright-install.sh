#!/usr/bin/env bash
# playwright-install.sh BROWSER... (run from a folder with Playwright in node_modules, as `playwright install` is)
#
# Installs Playwright's browsers and, only where it can and must, their system libraries:
#   root or passwordless sudo: `playwright install --with-deps BROWSER...`, as every CI step ran it before;
#   no sudo: `playwright install BROWSER...` (no apt), then checks that the libraries are there. Some pool
#   runners have no sudo; the plain `--with-deps` stopped there at "sudo: a password is required" before any
#   bench or test ran, even with every library already installed (the perf cron's web-ui parts, red for days).
#   With libraries missing it exits 1 and names them, so a runner that needs a repair says so in one line.
# The check reads Playwright's own package list for each browser (`install-deps --dry-run`) and asks dpkg
# whether each is installed; a host without dpkg skips it (Playwright's launch still checks the host).
set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: playwright-install.sh BROWSER..." >&2
  exit 2
fi

if [ -x ./node_modules/.bin/playwright ]; then
  cli=(./node_modules/.bin/playwright)
elif command -v bunx > /dev/null; then
  cli=(bunx --no-install playwright)
else
  cli=(npx --no-install playwright)
fi

pw_prism="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/playwright_prism_cache.py"
prism_restored=0
if [ -f "$pw_prism" ] && command -v python3 > /dev/null 2>&1; then
  if python3 -I "$pw_prism" restore --project-dir "$PWD" -- "$@" > /dev/null 2>&1; then
    prism_restored=1
    echo "playwright-install.sh: restored $* from prism-cas"
  fi
fi

can_apt=0
if [ "$(uname -s)" != Linux ] || [ "$(id -u)" = 0 ] || sudo -n true 2> /dev/null; then can_apt=1; fi
if [ "$can_apt" = 1 ]; then
  if [ "$prism_restored" = 1 ]; then
    if [ "$(uname -s)" != Linux ]; then
      exit 0
    fi
    if "${cli[@]}" install-deps "$@"; then
      exit 0
    fi
  fi
  "${cli[@]}" install --with-deps "$@"
  if [ -f "$pw_prism" ] && command -v python3 > /dev/null 2>&1; then
    python3 -I "$pw_prism" store --project-dir "$PWD" -- "$@" > /dev/null 2>&1 || true
  fi
  exit 0
fi

if [ "$prism_restored" != 1 ]; then
  echo "playwright-install.sh: no passwordless sudo here; installing $* without system packages, then checking them"
  "${cli[@]}" install "$@"
  if [ -f "$pw_prism" ] && command -v python3 > /dev/null 2>&1; then
    python3 -I "$pw_prism" store --project-dir "$PWD" -- "$@" > /dev/null 2>&1 || true
  fi
fi

if ! command -v dpkg-query > /dev/null; then
  echo "playwright-install.sh: no dpkg on this host; the libraries are not checked (a launch says what is missing)" >&2
  exit 0
fi

# `install-deps --dry-run` prints the apt-get command it would run; the packages follow --no-install-recommends.
plan="$("${cli[@]}" install-deps --dry-run "$@" 2> /dev/null || true)"
packages=()
while IFS= read -r package; do packages+=("$package"); done < <(printf '%s\n' "$plan" | tr ' "' '\n\n' | sed -n '/--no-install-recommends/,$p' | grep -E '^[a-z0-9][a-z0-9.+-]+$' | sort -u)
if [ "${#packages[@]}" -eq 0 ]; then
  echo "playwright-install.sh: no package list from install-deps --dry-run; the libraries are not checked" >&2
  exit 0
fi
missing=()
for package in "${packages[@]}"; do
  status="$(dpkg-query -W -f='${Status}' "$package" 2> /dev/null || true)"
  [ "$status" = "install ok installed" ] || missing+=("$package")
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "playwright-install.sh: this runner has no passwordless sudo and lacks ${#missing[@]} package(s) $* needs: ${missing[*]}" >&2
  echo "::error::Playwright libraries missing and no sudo to install them: ${missing[*]}" >&2
  exit 1
fi
echo "playwright-install.sh: all ${#packages[@]} packages $* needs are installed"
