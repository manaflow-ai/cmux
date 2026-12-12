The Windows legs of the build, in their own call so that publish and
publish-tree start as soon as the macOS and Linux targets are built: the
nightly bundles only the macOS daemon, and nightly-next promotes only a
commit whose tree is published. publish-windows and publish-tree-windows
then add the Windows daemon to this commit's publication and to the tree
(completion-windows.json); a later dispatch with include_windows does the
same for a tree published without Windows.

Only a workflow_dispatch with include_windows builds it. No Windows release
ships, and this leg spent two Blacksmith Windows jobs (about 24 min, p90 32)
on every push that built a tree (Leo, 2026-10-21: "HOW ... CAN THERE BE ...
WINDOWS ... JOBS WHEN WE DONT EVEN HAVE A RELEASE FOR ... WINDOWS SUPPORT").
The Linux cross-check (cmux-tui-windows-check.yml) still keeps the Windows
build compiling on every change.
A Linux cross build red with a rustc compile error and no machine fix on a feat-cmux-next push
(cmux-tui-build-package.yml's fixit_nofix): fixit-handoff.yml names the culprit and pushes its revert when clear,
else opens the revert's own pull request (check=cargo). A job of its own that only dispatches, as
cmux-next-post-merge.yml's fixit-handoff does for the web type check; the builds stay read-only.
