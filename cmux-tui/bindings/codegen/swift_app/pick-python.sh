#!/bin/sh
# The SwiftPM wire type plugins pass GENERATOR OUT [BINDINGS]. The code generators need
# Python 3.10+ for dataclass slots. Keep -B so they never write into the source tree.
#
# Xcode and SwiftPM run plugins with PATH=/usr/bin:/bin, whose python3 on macOS is 3.9, so the fixed folders come
# first: Homebrew, /usr/local, python.org and ~/.local/bin (uv's pinned Python). Each folder counts python3 and
# every versioned python3.NN: Homebrew dependencies and uv can link only versioned names.
# PATH is the fallback, with the same names.
#
# This is a file, not `sh -c TEXT`: SwiftPM echoes a failed prebuild command's arguments, so inline script text
# put its own "needs Python" line into every plugin failure's log, and a codegen error read as a missing Python.
generator=$1 out=$2 bindings=${3-}

probe() {
    for py in "$@"; do
        [ -x "$py" ] || continue
        "$py" -I -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null || continue
        set -- "$generator" --out "$out"
        [ -z "$bindings" ] || set -- "$@" --bindings "$bindings"
        exec "$py" -I -B "$@"
    done
}

for dir in /opt/homebrew/bin /usr/local/bin /Library/Frameworks/Python.framework/Versions/Current/bin \
    ${HOME:+"$HOME/.local/bin"}; do
    probe "$dir"/python3 "$dir"/python3.[1-9][0-9]
done
IFS=:
for dir in $PATH; do
    [ -n "$dir" ] && probe "$dir"/python3 "$dir"/python3.[1-9][0-9]
done
echo "error: Swift wire type generation needs Python 3.10+ in /opt/homebrew/bin, /usr/local/bin, ~/.local/bin or PATH (brew install python)" >&2
exit 1
