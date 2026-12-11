The stable Windows download (CMUX-570; Leo: "anyone should be able to
install/use TUI"): cmux-tui-windows/latest/ rolls to the newest main
commit whose Windows build published, as cmux-tui/latest/ does for
macOS and Linux. Its own prefix, so the public installer's
cmux-tui/latest/ still lists no Windows file. Only a main dispatch
with include_windows builds Windows, and dispatches may overlap or
target an older commit, so latest moves only forward (GitHub's
compare says this commit is ahead of the one it names, or there is
none yet). The immutable manifest is verified first, latest's
manifest.json is written last, and it is read back.
