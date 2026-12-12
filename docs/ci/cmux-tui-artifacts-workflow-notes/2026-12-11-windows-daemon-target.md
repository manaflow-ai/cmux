The Windows daemon (cmux-tui-x86_64-pc-windows-gnu.exe) for GPUI's
Windows daemon mode: published UNSIGNED (coordinator decision
2026-10-08; signing is a later release decision) on files.cmux.com
only, under its own prefix cmux-tui-windows/<sha>/ and in the tree,
never in cmux-tui/<sha>/ or cmux-tui/latest/ (the public Windows
installer, web/public/tui/install-static.ps1, installs whatever
cmux-tui/latest/manifest.json lists). pin-cmux-tui.sh fetch checks
its tree .sha256. The same build also makes cmux-tui-hook, cmux-relay
and chatmux-relay for Windows: none is published (the Rust machine
relay has no Windows PTY backend yet; no misleading Windows relay,
machine package or manifest entry).
