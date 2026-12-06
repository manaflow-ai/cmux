#!/bin/sh
# Fast TypeScript type-checker wrapper: uses native Rust `tsrs --noEmit --fast`
# (https://github.com/oxc-project/tsrs) when available (15-60x faster than tsc,
# 3-4x less RAM), falling back transparently to local/PATH tsgo or tsc.
set -eu
if [ "${CMUX_DISABLE_TSRS:-0}" != 1 ] && command -v tsrs >/dev/null 2>&1; then
  exec tsrs --noEmit --fast "$@"
fi
if [ -x ./node_modules/.bin/tsrs ] && [ "${CMUX_DISABLE_TSRS:-0}" != 1 ]; then
  exec ./node_modules/.bin/tsrs --noEmit --fast "$@"
fi
if [ -x ./node_modules/.bin/tsgo ]; then
  exec ./node_modules/.bin/tsgo --noEmit "$@"
fi
if command -v tsgo >/dev/null 2>&1; then
  exec tsgo --noEmit "$@"
fi
if [ -x ./node_modules/.bin/tsc ]; then
  exec ./node_modules/.bin/tsc --noEmit "$@"
fi
exec tsc --noEmit "$@"
