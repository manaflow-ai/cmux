#!/usr/bin/env bash
# Model-check closefocus.tla (plans/cmux-next/close-focus.md) with a pinned,
# sha256-checked tla2tools.jar (the same pin as run-tlc.sh).
#   default: strip, strip-recent and list configs must pass;
#   --mutants: each broken variant (history, noanchor, center, noreveal, nudge) must
#   violate its expected property on the config that exposes it.
# Needs Java 11+. TLC_WORKERS overrides 2.
set -euo pipefail
TLA_VERSION=1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
CACHE_DIR="${CMUX_TLA_CACHE:-$HOME/.cache/cmux-tla}"
JAR="$CACHE_DIR/tla2tools-$TLA_VERSION.jar"
WORKERS="${TLC_WORKERS:-2}"
HERE="$(cd "$(dirname "$0")" && pwd)"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --mutants ) ]]; then
  echo "usage: $0 [--mutants]" >&2; exit 2
fi
java -version >/dev/null 2>&1 || { echo "error: java not found; TLC was not run." >&2; exit 2; }
mkdir -p "$CACHE_DIR"
if [ ! -f "$JAR" ] || ! echo "$TLA_SHA256  $JAR" | shasum -a 256 -c - >/dev/null 2>&1; then
  tmp="$JAR.tmp.$$"
  curl -fsSL -o "$tmp" "https://github.com/tlaplus/tlaplus/releases/download/v$TLA_VERSION/tla2tools.jar"
  echo "$TLA_SHA256  $tmp" | shasum -a 256 -c - >/dev/null || { rm -f "$tmp"; echo "error: tla2tools.jar sha256 mismatch" >&2; exit 3; }
  mv "$tmp" "$JAR"
fi

# TLC 1.7.4 ExitStatus: 12 = invariant violation, 13 = temporal/action
# violation. Require a named property as well: evaluation errors can share
# an exit class, and a different counterexample does not kill this mutant.
expected_violation() {
  local mutant="$1" rc="$2" output="$3"
  case "$mutant" in
    history) [[ "$rc" -eq 13 ]] && grep -Fxq 'Error: Action property SuccessorRule is violated.' "$output" ;;
    noanchor) [[ "$rc" -eq 13 ]] && grep -Fxq 'Error: Action property NoJump is violated.' "$output" ;;
    center) [[ "$rc" -eq 13 ]] && grep -Fxq 'Error: Action property MinimalReveal is violated.' "$output" ;;
    noreveal) [[ "$rc" -eq 12 ]] && grep -Fxq 'Error: Invariant Safety is violated.' "$output" ;;
    nudge) { [[ "$rc" -eq 12 ]] && grep -Fxq 'Error: Invariant Safety is violated.' "$output"; } ||
           { [[ "$rc" -eq 13 ]] && grep -Fxq 'Error: Action property NoSecondScroll is violated.' "$output"; } ;;
    *) return 1 ;;
  esac
}

tlc() { # $1 = cfg file, $2 = optional mutant; returns normalized result
  local meta rc=0 cfg="$1" mutant="${2:-}"
  meta="$(mktemp -d "${TMPDIR:-/tmp}/tlc-closefocus.XXXXXX")" || return 1
  if [[ -n "$mutant" ]]; then
    # Private config: independent invocations cannot overwrite each other.
    if ! grep -Eq '^[[:space:]]*MUTANT = "none"$' "$HERE/$cfg" ||
       ! sed "s/MUTANT = \"none\"/MUTANT = \"$mutant\"/" "$HERE/$cfg" > "$meta/mutant.cfg"; then
      echo "error: could not configure mutant $mutant" >&2
      rm -rf "$meta"; return 1
    fi
    cfg="$meta/mutant.cfg"
  fi
  (cd "$HERE" && java -XX:+UseParallelGC -Xmx2g -cp "$JAR" tlc2.TLC -workers "$WORKERS" -deadlock \
      -metadir "$meta" -config "$cfg" closefocus.tla) > "$meta/out.txt" 2>&1 || rc=$?
  if [[ -n "$mutant" ]]; then
    if expected_violation "$mutant" "$rc" "$meta/out.txt"; then
      grep -E 'is violated\.' "$meta/out.txt" || true
      echo "caught $mutant (TLC exit $rc)"
      rc=0
    else
      cat "$meta/out.txt" >&2
      echo "FAIL: $mutant did not produce its expected property violation (TLC exit $rc)" >&2
      rc=1
    fi
  elif [[ "$rc" -eq 0 ]]; then
    awk '/states generated|distinct states|depth of the complete|No error/ && ++n <= 8' "$meta/out.txt"
  else
    cat "$meta/out.txt" >&2
  fi
  rm -rf "$meta"
  return "$rc"
}

status=0
if [ "${1:-}" = "--mutants" ]; then
  for pair in history:strip noanchor:list noanchor:strip center:strip noreveal:strip nudge:list nudge:strip; do
    mutant="${pair%%:*}"; cfg="${pair##*:}"
    echo "== mutant $mutant on $cfg (must violate its expected property) =="
    tlc "closefocus-$cfg.cfg" "$mutant" || status=1
  done
  exit $status
fi
for cfg in strip strip-recent list; do
  echo "== TLC closefocus-$cfg =="
  tlc "closefocus-$cfg.cfg" || status=1
done
exit $status
