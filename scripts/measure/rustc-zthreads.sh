#!/bin/bash
# rustc-zthreads.sh: RUSTC_WRAPPER for rust-compile-profile.sh variants. Adds rustc's parallel frontend
# (-Zthreads=$RCP_ZTHREADS, RUSTC_BOOTSTRAP=1 on the pinned stable toolchain) to the crates named in
# $RCP_ZTHREADS_CRATES (rustc crate names, space separated, default acpmux); every other crate compiles unchanged.
rustc="$1"; shift
threads="${RCP_ZTHREADS:-8}"; crates=" ${RCP_ZTHREADS_CRATES:-acpmux} "
hit=0; prev=""
for a in "$@"; do
  [ "$prev" = --crate-name ] && [[ "$crates" == *" $a "* ]] && hit=1
  prev="$a"
done
[ "$hit" = 1 ] || exec "$rustc" "$@"
RUSTC_BOOTSTRAP=1 exec "$rustc" "$@" "-Zthreads=$threads"
