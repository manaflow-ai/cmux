import type { AcpmuxSnapshot } from "./model";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;
/// One ACP session config option (`configOptions[]`), as the session summary carries it.
export type ConfigOption = NonNullable<Summary["configOptions"]>[number];

// OpenCode 1.19 reports Build, Plan and custom agents only as a mode select.
// Older versions with session modes keep their existing session/set_mode path.
export function openCodeModeOption(summary: AcpmuxSnapshot["summary"]): ConfigOption | undefined {
  if (!summary?.sessionId || summary.modes?.availableModes.length) return;
  if ((summary.family ?? summary.harness) !== "opencode") return;
  return summary.configOptions?.find(
    (option) => (option.id === "mode" || option.category === "mode") && option.options.length > 1,
  );
}

function codexFamily(value: string | undefined): boolean {
  const id = (value ?? "").toLowerCase();
  return id === "codex" || id.startsWith("codex-") || id.startsWith("codex_");
}

/// The config options the composer has no control of its own for: what the Options chip lists.
/// A harness can advertise any select option (a custom harness's `thinking` or `sandbox`); Codex's
/// `collaboration_mode` stays on its command/mode paths instead of becoming a composer chip. The
/// model, effort level, Ultracode and fast mode have their own chips, and a `mode` option
/// duplicates the Access chip when the session also reports modes. acpmux's per-chat usage switches
/// for Claude Code stay out of the composer: the session recap (`session-recap`, Settings > Chats >
/// Session Recap; Leo, 2026-11-04: "this should NOT be in the bottom composer area") and prompt
/// suggestions (`prompt-suggestions`, cmux.json `agents.promptSuggestions`; Leo, 2026-11-03: "why is
/// this here"). An option with one choice has nothing to pick.
export function extraConfigOptions(summary: AcpmuxSnapshot["summary"]): ConfigOption[] {
  const isCodex = codexFamily(summary?.family) || codexFamily(summary?.harness);
  const hasModes = (summary?.modes?.availableModes.length ?? 0) > 0;
  const modeOption = openCodeModeOption(summary);
  return (summary?.configOptions ?? []).filter((option) => {
    if (option === modeOption) return false;
    if (option.options.length < 2) return false;
    // A Cloud v2 chat's place options (machine size) are picks of the start, in the New Tab's Cloud menu: a
    // started chat's machine keeps its size, so the footer draws no picker for them.
    if (summary?.harness === "cloud-v2" && option.id.startsWith("cloud_")) return false;
    // The machine's Claude adaptor also lists its `agent` option (which of the machine's agent definitions answers:
    // "Agent: Default"). Claude Code on this Mac and a v1 Cloud chat list no such option, and its choices are the
    // machine image's files, nothing the person made: a Cloud v2 chat draws no chip for it either (2026-12-05).
    if (summary?.harness === "cloud-v2" && option.id === "agent") return false;
    if (isCodex && (option.id === "collaboration_mode" || option.category === "collaboration_mode")) return false;
    if (option.id === "model" || option.category === "model") return false;
    if (option.category === "thought_level" || option.id === "effort" || option.id === "reasoning_effort") return false;
    if (option.id === "ultracode" || option.id === "fast-mode" || /fast[ _-]?mode/i.test(option.name ?? ""))
      return false;
    if (hasModes && (option.id === "mode" || option.category === "mode")) return false;
    if (option.id === "session-recap" || /^session[ _-]?recap$/i.test(option.name ?? "")) return false;
    if (option.id === "prompt-suggestions" || /^prompt[ _-]?suggestions?$/i.test(option.name ?? "")) return false;
    return true;
  });
}

/// An option's current choice name ("Plan"), else its value as the agent wrote it.
export function optionValueName(option: ConfigOption): string | undefined {
  const current = option.options.find((choice) => choice.value === option.currentValue);
  return current ? (current.name ?? current.value) : option.currentValue;
}
