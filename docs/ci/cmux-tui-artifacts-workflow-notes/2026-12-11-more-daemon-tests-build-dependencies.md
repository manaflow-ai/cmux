The publish jobs take the build from here: the matrix build, or that
build with its macOS targets rebuilt by build-darwin-fallback, or every
target recovered by an earlier attempt's fallback (darwin-fallback-plan
recovered). publish and sentry-dsyms read the three results themselves;
a separate build-ok job only added a runner queue (0-7 min on 2026-10-28)
between the build and the tree publish.
The daemon tests the cmux-next app relies on (Rust tests named
cmux_next_), on the exact commit. No publisher waits for them (cx-y0nf2);
publish-tree-tested writes the tree's daemon-tests marker when they pass.
