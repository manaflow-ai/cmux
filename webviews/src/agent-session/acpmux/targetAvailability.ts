// Which agents a new chat's target runs: one rule for the composer's model chip, its picker and the Cloud
// send, and for Settings' Local | Cloud table. This Mac runs what its acpmux lists; a Cloud machine
// runs the agents it carries (CLOUD_MACHINE_AGENTS) and what the host says Cloud serves
// (`cloud.readiness`, cloudServed.ts). This Mac's launch profiles of an agent (`claude-sr2`, `codex-acp`:
// a harness file or a launcher only this Mac has) never run there: a Cloud start runs the base agent
// instead (cloudStartAgent). Before, a pick made for this Mac carried over to Cloud as it was: the
// composer's chip read "Claude Code (sr2 internal)" while the picker under it, which lists only
// Cloud's agents, read "Claude Code".
import { CLOUD_V2_AGENTS, cloudV2On } from "./cloudV2";
import type { CloudServed } from "./cloudServed";
import { cloudPickerState } from "./cloudServed";
import { CLOUD_DEFAULT_AGENT, CLOUD_MACHINE_AGENTS, cloudStartAgent } from "./harnessModes";

/** Why a Cloud machine does not run an agent as picked.
 *  - `localProfile`: this Mac's launch profile of an agent the machine carries; it runs that agent.
 *  - `notServed`: the host says Cloud does not run it ("Runs on Cloud soon").
 *  - `notOnMachine`: no host answer, and the machine does not carry it. */
export type CloudUnavailable = "localProfile" | "notServed" | "notOnMachine";

/// The harnesses the host names for Cloud: served, pending, or an endpoint it reaches but cannot run.
function hostNamed(served: CloudServed, id: string): boolean {
  return (
    !!served.servedHarnesses?.includes(id) ||
    !!served.pendingHarnesses?.includes(id) ||
    !!served.unavailableEndpointHarnesses?.includes(id)
  );
}

/** The agent a Cloud machine runs for a pick of `id` when it is this Mac's launch profile of one
 *  (`claude-sr2` → `claude`), else `id`. Needs no host answer: a Cloud start names the base agent for
 *  such a profile whatever the host says (cloudModePick.ts `cloudSendAgent`). */
export function cloudLaunchAgent(id: string): string {
  const agent = cloudStartAgent(undefined, id);
  return agent.named && agent.harness && agent.harness !== id.toLowerCase() ? agent.harness : id;
}

/** Why a Cloud machine does not run `id` as picked; undefined when it does. `served` is the host's
 *  answer; without one (an older host, a linked machine) the machine's own agents are all it runs, as
 *  the picker then lists (cloudPickerEntries). A Claude Code or Codex whose Cloud connection is not set
 *  up is available: a send on it shows Set up Cloud, which is the way to run it. */
export function cloudUnavailable(id: string, served: CloudServed | undefined): CloudUnavailable | undefined {
  if (served?.runnableHarnesses) {
    if (cloudLaunchAgent(id) !== id) return "localProfile";
    return served.runnableHarnesses.includes(id) ? undefined : "notOnMachine";
  }
  if (served && hostNamed(served, id)) return undefined;
  if (cloudLaunchAgent(id) !== id) return "localProfile";
  // An agent the machine lacks (UniiChat, which only this Mac's acpmux bundles; amp): a send names none.
  if (!cloudStartAgent(undefined, id).named) return served ? "notServed" : "notOnMachine";
  if (served) return cloudPickerState(served, id) === "unsupported" ? "notServed" : undefined;
  return CLOUD_MACHINE_AGENTS.has(id.toLowerCase()) ? undefined : "notOnMachine";
}

/** The agent a Cloud start runs for a pick of `id`: `id` when Cloud runs it, the base agent for this
 *  Mac's launch profile, else the machine's default agent (Claude Code). */
export function cloudAgentFor(id: string, served: CloudServed | undefined): string {
  const why = cloudUnavailable(id, served);
  if (!why) return id;
  return why === "localProfile" ? cloudLaunchAgent(id) : CLOUD_DEFAULT_AGENT;
}

/** V2 runs the bridge's agents, not the retired machine image's wider list. Keep the host's account
 * names, but not v1 gateway or machine-login readiness, which cannot authorize a v2 start. */
export function cloudTargetServed(
  catalog: readonly { id: string }[],
  served: CloudServed | undefined,
): CloudServed | undefined {
  return cloudV2On(catalog)
    ? {
        runnableFamilies: CLOUD_V2_AGENTS,
        runnableHarnesses: CLOUD_V2_AGENTS,
        families: {},
        ...(served?.accounts ? { accounts: served.accounts } : {}),
      }
    : served;
}
