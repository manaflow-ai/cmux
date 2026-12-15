# cmux-doctor

Fast, zero-dependency, multi-pack static analyzer encoding recurring cmux performance and reliability regressions across WebViews (TypeScript/React), macOS Swift host, and Rust crates.

## Usage

```bash
# Full-repo scan across all built-in packs
python3 scripts/cmux-doctor/cmux-doctor.py

# Single pack or comma-separated packs
python3 scripts/cmux-doctor/cmux-doctor.py --pack webviews
python3 scripts/cmux-doctor/cmux-doctor.py --pack swift,rust --top 20

# Fast PR diff mode (only files changed vs base + working tree)
python3 scripts/cmux-doctor/cmux-doctor.py --changed --base origin/feat-cmux-next

# Machine-readable JSON output for CI and automation
python3 scripts/cmux-doctor/cmux-doctor.py --json --top 25

# Fail non-zero if any error-level findings exist
python3 scripts/cmux-doctor/cmux-doctor.py --changed --fail-on error

# List packs and rules
python3 scripts/cmux-doctor/cmux-doctor.py --list-packs
```

## Built-in Packs & Rules

### `webviews` (`webviews/src`)
- `whole-store-subscribe` (`warn`): un-narrowed whole-store hook reads (`useSettingsState()`) outside allowlisted store modules.
- `scroll-hot-layout-or-flush` (`error`): `flushSync(...)` or synchronous layout reads (`getBoundingClientRect`, `scrollHeight`, `clientHeight`, `offsetTop`, etc.) directly inside `scroll`/`wheel` handlers without `requestAnimationFrame` batching.
- `per-item-resize-observer` (`warn`): `new ResizeObserver(...)` inside `.tsx` components instead of a shared per-window observer.
- `unbounded-module-map` (`warn`): module-level `new Map()` / `new Set()` mutated with `.set()`/`.add()` without `.delete()`/`.clear()` or a size cap.
- `json-stringify-equality` (`warn`): `JSON.stringify(a) === JSON.stringify(b)` comparisons on hot paths.

### `swift` (`Packages/macOS/CmuxNext/Sources`)
- `swift-tracking-area-invisiblerect` (`warn`): tearing down and recreating `.inVisibleRect` `NSTrackingArea` inside `updateTrackingAreas()`.
- `swift-task-sleep-in-chunk-or-loop` (`warn`): unbounded `Task { ... Task.sleep(...) }` spawned inside loops or hot per-chunk/event methods without cancelling a stored handle or documenting a wakeup annotation.

### `rust` (`cmux-tui/crates`)
- `rust-build-rs-unconditional-write` (`warn`): `fs::write(...)` in `build.rs` without checking existing file bytes (`write_if_changed`).
- `rust-vec-remove-zero` (`warn`): `Vec::remove(0)` O(n) front shift in non-test code (excluding single-element O(1) extractions).

## Inline Suppression

Suppress a verified intentional line with a comment on the same or preceding line:

```ts
// cmux-doctor-ignore-next-line: json-stringify-equality
const same = JSON.stringify(a) === JSON.stringify(b);
```

## Adding a Custom Pack

`cmux-doctor` is pack-extensible: pass `--pack-dir /path/to/packs` containing any `.py` module exporting `PACK = DoctorPack(...)` (using `DoctorPack`, `RuleSpec`, and `Finding` from `engine.py`).

## Running Tests

```bash
python3 -m unittest discover -s scripts/cmux-doctor/tests -v
```
