The source-addressed copy cmux-next dev, tagged and nightly builds fetch
(scripts/cmux-next/pin-cmux-tui.sh fetch). Published only after the build,
the commit-addressed publication and the cmux_next_ daemon tests of this
commit pass. A key is published once: the first passing commit with a tree
wins, and a later commit with the same tree keeps that binary.
MACOS-CROSS-COMPILE-ON-LINUX shadow. Builds every macOS artifact of the
build job on Linux without an Apple SDK (cmux-app-host, cmux-browser-host,
cmux-cloud, libghostty-vt, and through the framework stubs in
scripts/ci/macos-stubs: cmux-tui, cmux-tui-hook, acpmux, cmux-relay,
chatmux-relay) and compares each with the Mac-built artifact that `publish`
just uploaded for this commit (scripts/ci/macos-cross.sh, macho_parity.py).
It replaces nothing: no job reads its output, it holds no credentials, and
continue-on-error keeps a red comparison out of the run's conclusion. The
report is the job summary and the macos-cross-parity artifact. The switch
file scripts/ci/cmux-tui-darwin-builder moves publication to the same
Linux build once this comparison is clean.
