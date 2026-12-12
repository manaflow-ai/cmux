/// A Cloud v2 read the host refused (cloudV2Machines.ts, cloudV2Catalog.ts). Each read starts a chat nobody sees
/// (direct.ts `cloudV2Told`), and the pane's host checks its `session/new` like any other. A refusal (a
/// `transport.*` code: `transport.path_invalid` with `path.no_start_folder` when no workspace holds the page, so it
/// has no agent-home to start in) is the host's answer, not a connection that is not up yet: asking again at once
/// gets the same answer. A NIGHTLY logged that refusal ~9 times a minute: the machine list asked five times per read
/// and held nothing back, and the plan's rereads (cloudMachines.ts PLAN_REREAD_MS) read again.
///
/// So a refused read holds the next ones back, longer after each refusal in a row (CLOUD_V2_REFUSED_HOLD_MS), until
/// a read is let in. The host's check stays as strict as it is: this only stops asking it the same question.
import { isHostRefusal } from "./transportErrors";

/// The holds after the 1st, 2nd, 3rd, then every later refusal in a row.
export const CLOUD_V2_REFUSED_HOLD_MS = [60_000, 120_000, 300_000, 600_000];

/// Whether the hidden chat's start was refused by the pane's host (never "could not ask").
export const cloudV2Refused = (error: unknown): boolean => isHostRefusal(error);

/// One reader's hold: `held(now)` while the last refusal's hold runs; `refused(now)` after a refused read; `let()`
/// once a read is let in.
export function cloudV2RefusedHold() {
  let streak = 0;
  let until: number | undefined;
  return {
    held: (now: number) => until !== undefined && now < until,
    refused(now: number) {
      until = now + CLOUD_V2_REFUSED_HOLD_MS[Math.min(streak, CLOUD_V2_REFUSED_HOLD_MS.length - 1)];
      streak += 1;
    },
    let() {
      streak = 0;
      until = undefined;
    },
  };
}
