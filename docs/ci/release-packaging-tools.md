# Release packaging tools

The manual RC and tag builds share both signing jobs in `release.yml`.
After selecting Xcode and setting up Node, each checks for Xcode's
`notarytool` and `stapler`, then `codesign`, `ditto`, `hdiutil` and
`spctl`. No signing identity or Apple request is needed for this check.

## Prepare one kit for the canary

Use the existing Nightly pool producer on a trusted Mac with the same
architecture and exact setup-node binary as the signer. Use a fresh
`RUNNER_TEMP` and the workflow's pinned `CREATE_DMG_VERSION`. After
Nightly's `install-create-dmg.sh` has populated `$RUNNER_TEMP/npm-global`,
run `bash scripts/create-dmg-kit.sh pack` and record the SHA-256 of
`$RUNNER_TEMP/live-code-variant/create-dmg-kit.tar.gz` on the producer.
Use a reviewed build of that archive. Do not derive the trusted pin from
a copy on a consuming runner.

The fleet provisioner can stage those same bytes at
`/Users/Shared/cmux-toolchain-store/create-dmg-kit/<sha256>.tar.gz`
(`CMUX_TOOLCHAIN_STORE` overrides the store root). Keep the archive
read-only to jobs. The independently approved lower-case hex digest is
the Release variable `RELEASE_CREATE_DMG_KIT_SHA256`. This change sets
no variable and writes nothing to the fleet store. A canary only needs
one archive across compatible hosts. A different Node build, including
a different architecture, takes the fallback.

The job checks a private copy before extraction, compares the packed
Node byte for byte with setup-node, and runs the CLI with setup-node.
A missing pin, absent or corrupt kit, incompatible Node or wrong CLI
version emits a miss reason and uses the bounded, pinned npm install.
Clearing the pin sends every job to npm. Both paths must run the exact
CLI version before putting the wrapper on PATH. A later PATH override
fails before submission. The existing signature, ticket and final DMG
checks still run.

## Remaining fleet coverage

These are the pins at `ca3f4b8c9`. Read the files again when preparing
an image. Check the binary and target libraries from the runner account
before admitting it to the corresponding lane.

| Tool | Pin and source | Next provisioning check |
| --- | --- | --- |
| Xcode | `scripts/ci/xcode-pins.txt` selects 27.2 on macOS 26/27, 26.3 on 15 | Verify both Xcode tools in the selected developer directory. |
| Node and Bun | `.node-version-22` 22.23.4 for packaging, `.node-version` 24.22.1 for Nightly web tooling, Bun 1.4.4 | Check the setup-node cache, native headers and Bun in addition to the shared store. |
| Go | `daemon/remote/go.mod` pins go1.26.10 for setup-go | Seed the exact toolchain and compare the resolved Go version. |
| Rust | `cmux-tui/rust-toolchain.toml` 1.95.0 and `Native/DiffSidecar/rust-toolchain.toml` 1.98.1 | Verify clippy, rustfmt and both Darwin targets on each channel before the notices fan-out. |
| Zig | Each pinned `build.zig.zon` supplies its own version to `scripts/install-zig-ci.sh` | Keep classic Ghostty 0.16.0 and ghostty-next 0.17.0 side by side, including the reviewed standard library patch. |
