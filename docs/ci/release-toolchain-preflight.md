# Pre-Compile Release Toolchain Presence Check

`scripts/release_toolchain_preflight.py` is a fast (`<5 s`), strictly read-only check that runs in `.github/workflows/release.yml` (`build-sign-notarize`) **before** any compilation begins.

## Verified Tools & Source-of-Truth Pins

| Tool | Source of Truth | Check |
| --- | --- | --- |
| `create-dmg` | `CREATE_DMG_VERSION` in `.github/workflows/release.yml` | Exact version match on `PATH` |
| `Rust` | `cmux-tui/rust-toolchain.toml` | `rustc +<channel>`, `cargo`, and installed `aarch64-apple-darwin` + `x86_64-apple-darwin` targets |
| `Go` | `daemon/remote/go.mod` | Exact Go version match (`build_remote_daemon_release_assets.sh` refuses any other Go) |
| `Node` | `.node-version-22` | Exact pinned Node version |
| `Zig` | `ghostty/build.zig.zon` | Compatible `major.minor` series (`auto` honors `bundle-acpmux.sh`'s `mode=alias-to-cmux`; `--zig-policy require` enforces unconditionally) |
| Selected Xcode | `xcode-select -p` & `xcrun` | Runnable `notarytool` + `stapler`, plus `hdiutil`, `spctl`, and `codesign` |

## Usage

```bash
python3 -IB scripts/release_toolchain_preflight.py
python3 -IB scripts/release_toolchain_preflight.py --zig-policy require --json
```

Exit codes: `0` = PASS (or WARN without `--strict-warnings`), `2` = FAIL or budget exceeded, `3` = WARN with `--strict-warnings`.
