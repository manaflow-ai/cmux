# Pre-Flight Release and RC Input Manifest Verifier

`scripts/release_preflight_manifest.py` is a fast (`<5 s`), strictly read-only
pre-flight verifier designed to run on a Linux/control runner **before**
reserving any Mac for a Release or RC build.

It checks three input contracts for a pinned 40-character commit SHA in parallel
under a bounded wall-clock budget (default `4.5 s`):

1. **Unstripped universal Ghostty CLI helper (`ghostty_helper`)**
   - Computes the exact `ghostty-cli-helper-reuse-v1` input key from the pinned
     `ghostty` gitlink, `scripts/build-ghostty-cli-helper.sh`, and
     `scripts/ghostty-zig-version.sh`.
   - Verifies an unexpired unstripped universal helper artifact or staged RC
     seed matching the exact input key.
   - Explicitly rejects the stripped Nightly artifact
     (`cmux-nightly-ghostty-cli-helper`) when Release requires an unstripped
     helper.
2. **Universal `cmux-tui` companion slices (`tui_companions`)**
   - Verifies both `aarch64-apple-darwin` (`arm64`) and `x86_64-apple-darwin`
     (`x86_64`) slices across the full shipped companion set (`cmux-tui`,
     `cmux-tui-app-host`, `cmux-tui-cloud-server`, `cmux-tui-browser-host`,
     `cmux-tui-host`, `cmux-tui-holder`, `cmux-tui-agent-screen-detection`).
   - Checks active `cmux-tui-artifacts.yml` runs to distinguish `building` from
     `missing`.
3. **Reusable compiled ARM64 / Intel app slices (`app_slices`)**
   - Checks the identity-neutral ARM64 product index
     (`cmux-nightly-arm64-product-<key>`) and falls back to a verified green
     `nightly-next` prebuild handoff (`cmux-nightly-prebuilt-app-<run_id>`) when
     the index is absent.
   - Checks unsigned Intel (`x86_64`) compile products and refuses signed
     channel artifacts (`cmux-nightly-variant-*`) as unsigned compile inputs.
   - Reports exact thin-slice work (`compile_x86_64_thin_slice_only`,
     `reuse_all_ready`, `wait_for_building_inputs`, or
     `fail_fast_missing_tui_slices`).

## Usage

```bash
# Compact one-screen summary
python3 -I scripts/release_preflight_manifest.py --sha <40-hex> --variants universal

# Machine-readable JSON + fail-fast exit codes (0=ready, 2=missing, 3=building)
python3 -I scripts/release_preflight_manifest.py --sha <40-hex> --variants universal --json --fail-fast
```

## Testing

```bash
python3 -IB tests/test_release_preflight_manifest.py
```
