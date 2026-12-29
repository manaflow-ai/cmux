import type { AcpmuxSnapshot } from "./model";
import { isEffortOption } from "./heldOptions";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;
/// One ACP session config option (`configOptions[]`), as the session summary carries it.
export type ConfigOption = NonNullable<Summary["configOptions"]>[number];

function codexFamily(value: string | undefined): boolean {
  if (!value) return false;
  const len = value.length;
  if (len < 5) return false;
  if (
    (value.charCodeAt(0) | 32) !== 99 ||
    (value.charCodeAt(1) | 32) !== 111 ||
    (value.charCodeAt(2) | 32) !== 100 ||
    (value.charCodeAt(3) | 32) !== 101 ||
    (value.charCodeAt(4) | 32) !== 120
  ) {
    return false;
  }
  if (len === 5) return true;
  const sep = value.charCodeAt(5);
  return sep === 45 || sep === 95;
}

function isNameSep(code: number): boolean {
  return code === 32 || code === 95 || code === 45;
}

function containsFastMode(name: string): boolean {
  const len = name.length;
  if (len < 8) return false;
  for (let i = 0; i <= len - 8; i += 1) {
    if (
      (name.charCodeAt(i) | 32) !== 102 ||
      (name.charCodeAt(i + 1) | 32) !== 97 ||
      (name.charCodeAt(i + 2) | 32) !== 115 ||
      (name.charCodeAt(i + 3) | 32) !== 116
    ) {
      continue;
    }
    let pos = i + 4;
    if (isNameSep(name.charCodeAt(pos))) pos += 1;
    if (
      pos + 4 <= len &&
      (name.charCodeAt(pos) | 32) === 109 &&
      (name.charCodeAt(pos + 1) | 32) === 111 &&
      (name.charCodeAt(pos + 2) | 32) === 100 &&
      (name.charCodeAt(pos + 3) | 32) === 101
    ) {
      return true;
    }
  }
  return false;
}

function isSessionRecapName(name: string): boolean {
  const len = name.length;
  if (len !== 12 && len !== 13) return false;
  if (
    (name.charCodeAt(0) | 32) !== 115 ||
    (name.charCodeAt(1) | 32) !== 101 ||
    (name.charCodeAt(2) | 32) !== 115 ||
    (name.charCodeAt(3) | 32) !== 115 ||
    (name.charCodeAt(4) | 32) !== 105 ||
    (name.charCodeAt(5) | 32) !== 111 ||
    (name.charCodeAt(6) | 32) !== 110
  ) {
    return false;
  }
  let pos = 7;
  if (len === 13) {
    if (!isNameSep(name.charCodeAt(7))) return false;
    pos = 8;
  }
  return (
    (name.charCodeAt(pos) | 32) === 114 &&
    (name.charCodeAt(pos + 1) | 32) === 101 &&
    (name.charCodeAt(pos + 2) | 32) === 99 &&
    (name.charCodeAt(pos + 3) | 32) === 97 &&
    (name.charCodeAt(pos + 4) | 32) === 112
  );
}

function isPromptSuggestionsName(name: string): boolean {
  const len = name.length;
  if (len < 16 || len > 18) return false;
  if (
    (name.charCodeAt(0) | 32) !== 112 ||
    (name.charCodeAt(1) | 32) !== 114 ||
    (name.charCodeAt(2) | 32) !== 111 ||
    (name.charCodeAt(3) | 32) !== 109 ||
    (name.charCodeAt(4) | 32) !== 112 ||
    (name.charCodeAt(5) | 32) !== 116
  ) {
    return false;
  }
  let pos = 6;
  if (isNameSep(name.charCodeAt(pos))) pos += 1;
  const rem = len - pos;
  if (rem !== 10 && rem !== 11) return false;
  if (
    (name.charCodeAt(pos) | 32) !== 115 ||
    (name.charCodeAt(pos + 1) | 32) !== 117 ||
    (name.charCodeAt(pos + 2) | 32) !== 103 ||
    (name.charCodeAt(pos + 3) | 32) !== 103 ||
    (name.charCodeAt(pos + 4) | 32) !== 101 ||
    (name.charCodeAt(pos + 5) | 32) !== 115 ||
    (name.charCodeAt(pos + 6) | 32) !== 116 ||
    (name.charCodeAt(pos + 7) | 32) !== 105 ||
    (name.charCodeAt(pos + 8) | 32) !== 111 ||
    (name.charCodeAt(pos + 9) | 32) !== 110
  ) {
    return false;
  }
  return rem === 10 || (name.charCodeAt(pos + 10) | 32) === 115;
}

/// The config options the composer has no control of its own for: what the Options chip lists.
/// A harness can advertise any select option (a custom harness\x27s `thinking` or `sandbox`); Codex\x27s
/// `collaboration_mode` stays on its command/mode paths instead of becoming a composer chip. The
/// model, effort level, Ultracode and fast mode have their own chips, and a `mode` option
/// duplicates the Access chip when the session also reports modes. acpmux\x27s per-chat usage switches
/// for Claude Code stay out of the composer: the session recap (`session-recap`, Settings > Chats >
/// Session Recap; Leo, 2026-11-04: "this should NOT be in the bottom composer area") and prompt
/// suggestions (`prompt-suggestions`, cmux.json `agents.promptSuggestions`; Leo, 2026-11-03: "why is
/// this here"). An option with one choice has nothing to pick.
export function extraConfigOptions(summary: AcpmuxSnapshot["summary"]): ConfigOption[] {
  const options = summary?.configOptions;
  if (!options || options.length === 0) return [];
  const isCloudV2 = summary.harness === "cloud-v2";
  const isCodex = codexFamily(summary.family) || codexFamily(summary.harness);
  const hasModes = (summary.modes?.availableModes.length ?? 0) > 0;
  const out: ConfigOption[] = [];
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    if (option.options.length < 2) continue;
    const id = option.id;
    // A Cloud v2 chat\x27s place options (machine size) are picks of the start, in the New Tab\x27s Cloud menu: a
    // started chat\x27s machine keeps its size, so the footer draws no picker for them.
    if (isCloudV2 && id.startsWith("cloud_")) continue;
    // The machine\x27s Claude adaptor also lists its `agent` option (which of the machine\x27s agent definitions answers:
    // "Agent: Default"). Claude Code on this Mac and a v1 Cloud chat list no such option, and its choices are the
    // machine image\x27s files, nothing the person made: a Cloud v2 chat draws no chip for it either (2026-12-05).
    if (isCloudV2 && id === "agent") continue;
    const category = option.category;
    if (isCodex && (id === "collaboration_mode" || category === "collaboration_mode")) continue;
    if (id === "model" || category === "model") continue;
    if (isEffortOption(option)) continue;
    if (id === "ultracode" || id === "fast-mode" || id === "session-recap" || id === "prompt-suggestions") continue;
    if (hasModes && (id === "mode" || category === "mode")) continue;
    const name = option.name;
    if (name && (containsFastMode(name) || isSessionRecapName(name) || isPromptSuggestionsName(name))) continue;
    out.push(option);
  }
  return out;
}

/// An option\x27s current choice name ("Plan"), else its value as the agent wrote it.
export function optionValueName(option: ConfigOption): string | undefined {
  const currentValue = option.currentValue;
  const choices = option.options;
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    if (choice.value === currentValue) return choice.name ?? choice.value;
  }
  return currentValue;
}
