// The warm-ups' default bound under a loaded host. A cold dev server's transforms and a gallery's
// first mount wait on the host's CPU: about 35 s for the gallery's modules on an idle 96-core builder,
// past 100 s beside other dev servers and browsers at a load of about one runnable task per core (the
// composer suites failed to mount on both sides of an A/B there, with no verdict). So the default
// bound stretches with the load per core: 1x up to half a task per core, 2x at one, at most 4x. A
// bound a caller passes is kept as is (the warm-retry tests pass tight ones on purpose).
import os from "node:os";

export function loadScaledMs(ms: number): number {
  const perCore = os.loadavg()[0]! / Math.max(1, os.cpus().length);
  return Math.round(ms * Math.min(4, Math.max(1, 2 * perCore)));
}
