import type { EnvironmentId } from "@cmux-engine/contracts";

/**
 * The upstream client asked users to star its repository after a few prompts. cmux removes that
 * prompt; this stays as the no-op the composer calls after each send.
 */
export async function recordPromptSent(_environmentId: EnvironmentId): Promise<void> {}
