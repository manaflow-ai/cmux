The Linux cross-link of the macOS targets (darwin_builder=linux) links
against framework stubs (scripts/ci/macos-stubs) that a new framework
import outdates: CFPreferences on 2026-10-10, CFNetwork (#19601) on 10-12.
Both macOS legs failed together each time, so no tree published and
nightly-next stalled until the stub was regenerated. When the build fails
and only macOS artifacts are missing, this run builds those targets on a
Mac (darwin_builder=mac, the real SDK) and publishes with them; a missing
Linux target still fails the run. A rerun would hit the same stub, so the
fallback runs in the same run.
FALLBACK_AFTER_TIMEOUT: a timed-out leg ends as cancelled, so either a
failure or a timeout can trigger the native build of the missing targets.
