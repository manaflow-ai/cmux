#!/usr/bin/env bash
# playwright-install.sh BROWSER...
#
# `playwright install BROWSER...`, with `--with-deps` (the OS libraries, through apt under sudo) only where
# that can work: as root, or where sudo needs no password. On self-hosted runners without passwordless sudo,
# `--with-deps` stops at "sudo: I'm sorry runner. I'm afraid I can't do that" and fails the step before any
# test runs; there the browsers are installed without the OS libraries (which such a runner's image provides).
# Run it from a folder with Playwright in node_modules (else bunx, else npx). CI=1 is passed through.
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
  cli=(npx --yes playwright)
fi

if [ "$(id -u)" = 0 ] || sudo -n true 2> /dev/null; then
  exec "${cli[@]}" install --with-deps "$@"
fi
echo "playwright-install.sh: no passwordless sudo; skipping OS dependencies (--with-deps), installing $* only"
exec "${cli[@]}" install "$@"
