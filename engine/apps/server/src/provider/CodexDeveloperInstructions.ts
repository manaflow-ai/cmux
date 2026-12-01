import type { AgentFeedbackMode } from "@cmux-engine/contracts";
import type { V2TurnStartParams__AdditionalContextEntry } from "effect-codex-app-server/schema";
import { buildRuntimeInstructions } from "@cmux-engine/provider-core/server/runtimeInstructions";

import {
  CMUX_ENGINE_BROWSER_TOOL_INSTRUCTIONS,
  CMUX_ENGINE_DEVICE_TOOL_INSTRUCTIONS,
  cmuxEngineOrchestrationSections,
} from "@cmux-engine/provider-core/server/orchestrationInstructions";

/** Codex silently truncates additionalContext values over 1,000 tokens, counted as UTF-8 bytes / 4. */
export const CODEX_ADDITIONAL_CONTEXT_VALUE_MAX_BYTES = 4_000;

export interface CmuxEngineToolAvailability {
  readonly browser: boolean;
  readonly device: boolean;
  readonly nativeSubagents?: boolean;
}

const normalizeAvailability = (
  availability: boolean | CmuxEngineToolAvailability,
): CmuxEngineToolAvailability =>
  typeof availability === "boolean" ? { browser: availability, device: false } : availability;

/** Instructions for unavailable tools would steer the model away from its remaining automation. */
const toolInstructions = (tools: CmuxEngineToolAvailability): string =>
  [
    tools.browser ? CMUX_ENGINE_BROWSER_TOOL_INSTRUCTIONS : "",
    tools.device ? CMUX_ENGINE_DEVICE_TOOL_INSTRUCTIONS : "",
  ]
    .filter(Boolean)
    .join("\n\n");

export interface CodexRuntimeInfo {
  readonly agentFeedback?: AgentFeedbackMode;
  readonly model: string;
  readonly modelName?: string | undefined;
  readonly reasoningEffort?: string | undefined;
}

/** Keep this outside collaboration mode; model-catalog mode text overrides client developer_instructions. */
export function buildCodexAdditionalContext(
  runtime: CodexRuntimeInfo,
  toolsAvailable: boolean | CmuxEngineToolAvailability = true,
): Record<string, V2TurnStartParams__AdditionalContextEntry> {
  const availability = normalizeAvailability(toolsAvailable);
  const tools = toolInstructions(availability);
  // Split values to fit per-entry caps; number keys because Codex emits them in key order.
  return {
    ...Object.fromEntries(
      cmuxEngineOrchestrationSections(availability.nativeSubagents).map((section, index) => [
        `cmux_engine_orchestration_${String(index + 1).padStart(2, "0")}`,
        { kind: "application" as const, value: section },
      ]),
    ),
    cmux_engine_runtime: {
      kind: "application",
      value: buildRuntimeInstructions({ harness: "Codex", ...runtime }),
    },
    ...(tools ? { cmux_engine_tools: { kind: "application", value: tools } } : {}),
  };
}
