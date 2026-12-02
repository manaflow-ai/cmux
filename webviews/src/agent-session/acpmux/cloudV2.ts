/// Cloud v2 (cloud-ts/, experimental) as what a Cloud pick starts. Off unless this computer's acpmux lists the
/// `cloud-v2` harness: the bridge profile `cmux-cloud-v2 enable` writes (cloud-ts/apps/cmux-bridge). With it listed,
/// a new chat's Cloud send (the composer's Cloud or Auto pick, a page's Cloud send) starts a chat on that harness
/// instead of `cloud.startChat`: the bridge makes the Cloud v2 thread with the first prompt and the chat streams as
/// any acpmux chat does. Without it every call below passes through untouched, and Cloud runs as it always has.
/// The map of both paths is cloud-ts/docs/composer-integration.md.

import type { ComposerAttachment } from "./attachments";
import type { CloudStart, CloudStartAnswer } from "./cloudRun";
import { cloudV2StartOptions } from "./cloudV2Moves";
import { isCloneFolder } from "./githubRepos";

/// The harness id the bridge's profile carries (cloud-ts/apps/cmux-bridge/src/config.ts `HARNESS_ID`).
export const CLOUD_V2_HARNESS = "cloud-v2";

/// The bridge's config option for the machine size (cloud-ts/apps/cmux-bridge/src/bridge.ts `OPTION`).
export const CLOUD_V2_SIZE_OPTION = "cloud_machine_size";
/// Its effort option.
export const CLOUD_V2_EFFORT_OPTION = "effort";

/// The agents a Cloud v2 machine runs; any other Cloud pick starts the bridge's default.
const CLOUD_V2_AGENTS = ["claude", "codex"];

/// Whether Cloud v2 is on: acpmux's catalog lists the bridge harness.
export function cloudV2On(catalog: readonly { id: string }[] | undefined): boolean {
  return catalog?.some((entry) => entry.id === CLOUD_V2_HARNESS) ?? false;
}

/// The bridge's model id for a Cloud pick: `<agent>/<model>`, the agent alone (`<agent>/default`) when the pick
/// names no model. The bridge reads the agent from it, so the machine runs what the chips show. A pick of an agent
/// Cloud v2 does not run names nothing: the bridge's default starts.
export function cloudV2Model(harness: string | undefined, family: string | undefined, model: string | undefined) {
  const agent = [family, harness].find((name) => name !== undefined && CLOUD_V2_AGENTS.includes(name));
  return agent ? `${agent}/${model || "default"}` : undefined;
}

/// What the start needs from the pane: its harness switch and client (App.tsx wires it).
export type CloudV2Port = {
  /// Cloud v2 is on (`cloudV2On` of the catalog drawn now).
  on(): boolean;
  /// The harness family of a catalog entry (`claude-sr` is `claude`), if known.
  family(harness: string): string | undefined;
  /// Starts a new chat on `harness` and shows it (HarnessSwitch `switchTo`, then `pickMode`): the chat's session
  /// once open, else why not, in the switch's words.
  open(
    harness: string,
    folder: string | null,
    picks: { model?: string; mode?: string; options: Record<string, string> },
  ): Promise<{ sessionId: string } | { error?: string }>;
  /// Sends the first prompt to the chat just opened.
  send(text: string, attachments: ComposerAttachment[]): void;
};

type StartCloud = (start: CloudStart, key?: string) => Promise<CloudStartAnswer> | undefined;

/// `startCloud` with Cloud v2 in front: on, the start opens a chat on the bridge harness and sends the prompt there;
/// off, `start` runs exactly as before. One v2 start at a time, as `oneCloudStart` keeps for the host's.
///
/// The answer keeps `cloud.startChat`'s contract, so the page's card, prompt hand-back and Retry work unchanged:
/// ok once the chat is open and the prompt sent (the card then waits for the chat's first row,
/// cloudStartOpened.ts), else `cloud_start_failed` with the reason.
export function cloudV2Start(start: StartCloud, port: CloudV2Port): StartCloud {
  let waiting = false;
  return (request, key) => {
    if (!port.on()) return start(request, key);
    if (waiting) return undefined;
    waiting = true;
    return runCloudV2(request, port).finally(() => {
      waiting = false;
    });
  };
}

async function runCloudV2(request: CloudStart, port: CloudV2Port): Promise<CloudStartAnswer> {
  const options: Record<string, string> = cloudV2StartOptions(request);
  if (request.effort) options[CLOUD_V2_EFFORT_OPTION] = request.effort;
  if (request.size) options[CLOUD_V2_SIZE_OPTION] = request.size;
  const model = cloudV2Model(
    request.harness,
    request.harness ? port.family(request.harness) : undefined,
    request.model,
  );
  try {
    const opened = await port.open(
      CLOUD_V2_HARNESS,
      // The chat's folder on this Mac: the bridge reads its GitHub remote, which the machine clones. The folder
      // itself is not copied yet, and a repository picked with no folder here (githubRepos.ts) has no way to the
      // bridge (composer-integration.md, "needs from v2"): that chat starts in the machine's own folder.
      request.cwd && !isCloneFolder(request.cwd) ? request.cwd : null,
      { ...(model ? { model } : {}), ...(request.mode ? { mode: request.mode } : {}), options },
    );
    if (!("sessionId" in opened))
      return {
        ok: false,
        code: "cloud_start_failed",
        ...(opened.error ? { message: opened.error } : {}),
        retryable: true,
      };
    port.send(request.task, request.attachments ?? []);
    return { ok: true };
  } catch (error) {
    const message = error instanceof Error ? error.message : typeof error === "string" ? error : undefined;
    return { ok: false, code: "cloud_start_failed", ...(message ? { message } : {}), retryable: true };
  }
}
