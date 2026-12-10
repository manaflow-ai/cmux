cmux-tui-artifacts.yml: 2026-12-10-publishes-raw-cmuxtui-the-rust-tui

Moved from the workflow to keep it under GitHub's file size limit.

Publishes raw cmux-tui (the Rust TUI multiplexer), cmux-relay, and
chatmux-relay (the machine agent) binaries to the cmux-binaries R2 bucket
(public under https://files.cmux.com/<prefix>/...) so cloud VM snapshot
builders and install scripts can curl a binary directly, without npm or
PyPI. Binary building is shared with the npm/uvx distribution lane
(cmux-tui-build-package.yml); this workflow only adds the R2 raw-binary
publish.

Layout in R2:
  cmux-tui/<commit-sha>/cmux-tui-<rust-target>   immutable, commit-addressed
  cmux-tui/<commit-sha>/cmux-tui-app-host-<rust-target>  app host; install as
                                                 cmux-app-host next to cmux-tui
  cmux-tui/<commit-sha>/cmux-tui-cloud-server-<rust-target>  Cloud app server;
                                                 install as cmux-cloud beside it
  cmux-tui/<commit-sha>/cmux-tui-browser-host-<rust-target>  browser host (macOS);
                                                 install as cmux-browser-host beside cmux-tui
  cmux-tui/<commit-sha>/cmux-tui-host-<rust-target>  slim terminal host (macOS, Linux);
                                                 install as cmux-tui-host beside cmux-tui
  cmux-tui/<commit-sha>/cmux-tui-holder-<rust-target>  terminal holder (macOS);
                                                 install as cmux-holder beside cmux-tui
  cmux-tui/<commit-sha>/cmux-tui-agent-screen-detection-<rust-target>  agent screen
                                                 detector (macOS and Linux); install as
                                                 cmux-agent-screen-detection beside cmux-tui;
                                                 required (a failed build fails the publish)
  cmux-tui/<commit-sha>/manifest.json
  cmux-tui/tree/<tree-key>/cmux-tui-aarch64-apple-darwin  immutable, source-addressed
  cmux-tui/tree/<tree-key>/cmux-tui-aarch64-apple-darwin.sha256
  cmux-tui/tree/<tree-key>/source.json           the commit and run that built it
  cmux-tui/tree/<tree-key>/cmux-tui-acpmux-<musl or darwin target>(.sha256)
                                                 acpmux for GPUI, listed in completion.json
                                                 (trees published after hq-1f only)
  cmux-tui/tree/<tree-key>/cmux-tui-x86_64-pc-windows-gnu.exe(.sha256)  the
                                                 Windows daemon (unsigned) for GPUI;
                                                 completion-windows.json names its commit
  cmux-tui-windows/<commit-sha>/cmux-tui-x86_64-pc-windows-gnu.exe  immutable, its
                                                 own prefix: never in cmux-tui/latest
  cmux-tui-windows/<commit-sha>/manifest.json
  cmux-tui-windows/latest/cmux-tui-x86_64-pc-windows-gnu.exe  rolling, main
  cmux-tui-windows/latest/manifest.json          dispatches with Windows, forward only
                                                 Windows objects publish only from a
                                                 dispatch with include_windows (no
                                                 Windows release ships; build-windows)
  cmux-tui/latest/cmux-tui-<rust-target>         rolling, every main push
  cmux-tui/latest/manifest.json
  cmux-relay/<commit-sha>/cmux-relay-<rust-target> immutable, commit-addressed
  cmux-relay/<commit-sha>/manifest.json
  cmux-relay/latest/cmux-relay-<rust-target>       rolling, manual publishes only
  cmux-relay/latest/manifest.json
  chatmux-relay/<commit-sha>/chatmux-relay-<rust-target> immutable, commit-addressed
  chatmux-relay/<commit-sha>/manifest.json
The chatmux-relay manifest also records immutable URLs and SHA-256 values for
the matching cmux-tui runtime binaries. Consumers must install both; a
relay-only install is not a supported PTY configuration.
  chatmux-relay/latest/chatmux-relay-<rust-target>       rolling, manual publishes only
  chatmux-relay/latest/manifest.json
