// What kind of option an agent's config option is (its effort, its Fast mode), and how a pick held
// before a chat has a session lands on the session that opens. Before the session the composer
// knows what was picked ("high", Fast on) but not always the id the agent names the option by, or
// whether it offers it: the harness switch holds the pick under its kind's usual id and, once the
// session opens and names its options, sends it under that session's own id and values, before the
// first prompt (harnessSwitch.ts `run`).

type ConfigOption = {
  id: string;
  name?: string | null;
  category?: string | null;
  options?: readonly { value: string }[];
};

/// The id a held effort pick goes under when the composer has no session option to name it.
export const HELD_EFFORT_ID = "effort";
/// The id a held Fast pick goes under when the composer has no session option to name it.
export const HELD_FAST_ID = "fast-mode";
/// The value a held Fast pick turns it on with, when the composer has no session option.
export const HELD_FAST_ON = "on";

/// Claude Code's Ultracode (acpmux's claude_stdio): no level its effort option lists, but a value
/// that option takes where the session offers the `ultracode` switch and the model runs Extra High
/// (composerPickerModel.ts `effortTakes`). A New Tab holds it as its effort pick.
export const ULTRACODE = "ultracode";

function isEffortId(id: string): boolean {
  switch (id) {
    case "effort":
    case "reasoning_effort":
    case "reasoning":
    case "thinking":
    case "thinking_level":
    case "thought_level":
      return true;
    default:
      return false;
  }
}

/// The session's reasoning option, whatever the harness calls it (matches acpmux `model_catalog::effort_option_id`,
/// including Antigravity's `thinking_level`).
export function isEffortOption(option: { id: string; category?: string | null }): boolean {
  return option.category === "thought_level" || isEffortId(option.id);
}

function isFastModeId(id: string): boolean {
  return id === "fast-mode" || id === "fast_mode" || id === "fast";
}

function hasFastModeName(name: string): boolean {
  const len = name.length;
  if (len < 8) return false;
  if (name === "Fast Mode" || name === "Fast mode" || name === "fast mode") return true;
  // ASCII case-insensitive match for /fast[ _-]?mode/i without invoking RegExp.
  for (let i = 0; i <= len - 8; i += 1) {
    if ((name.charCodeAt(i) | 32) !== 102) continue; // 'f'
    if (
      (name.charCodeAt(i + 1) | 32) === 97 && // 'a'
      (name.charCodeAt(i + 2) | 32) === 115 && // 's'
      (name.charCodeAt(i + 3) | 32) === 116 // 't'
    ) {
      let next = i + 4;
      const sep = name.charCodeAt(next);
      if (sep === 32 || sep === 95 || sep === 45) next += 1;
      if (
        next + 4 <= len &&
        (name.charCodeAt(next) | 32) === 109 && // 'm'
        (name.charCodeAt(next + 1) | 32) === 111 && // 'o'
        (name.charCodeAt(next + 2) | 32) === 100 && // 'd'
        (name.charCodeAt(next + 3) | 32) === 101 // 'e'
      ) {
        return true;
      }
    }
  }
  return false;
}

/// The session's Fast mode option, whatever the harness calls it.
export function isFastModeOption(option: { id: string; name?: string | null }): boolean {
  if (isFastModeId(option.id)) return true;
  const name = option.name;
  return typeof name === "string" && hasFastModeName(name);
}

/// A tiered Fast option's tier with Fast off: the session's standard, the catalog's default.
function isOffOrStandard(value: string): boolean {
  switch (value) {
    case "off":
    case "false":
    case "disabled":
    case "standard":
    case "default":
      return true;
  }
  const len = value.length;
  if (len !== 3 && len !== 5 && len !== 7 && len !== 8) return false;
  const lower = value.toLowerCase();
  return lower === "off" || lower === "false" || lower === "disabled" || lower === "standard" || lower === "default";
}

/// A tiered Fast option's plain tier, as acpmux's session options (fast) or the model catalog's
/// service tiers (priority, pendingSpeed.ts) name it.
function isFastTier(value: string): boolean {
  if (value === "fast" || value === "priority") return true;
  const len = value.length;
  if (len !== 4 && len !== 8) return false;
  const lower = value.toLowerCase();
  return lower === "fast" || lower === "priority";
}

function isOnValue(value: string): boolean {
  if (value === "on" || value === "true" || value === "enabled") return true;
  const len = value.length;
  if (len !== 2 && len !== 4 && len !== 7) return false;
  const lower = value.toLowerCase();
  return lower === "on" || lower === "true" || lower === "enabled";
}

function isUltraValue(value: string): boolean {
  const len = value.length;
  if (len < 5) return false;
  if (value.includes("ultra")) return true;
  for (let i = 0; i <= len - 5; i += 1) {
    if (
      (value.charCodeAt(i) | 32) === 117 && // 'u'
      (value.charCodeAt(i + 1) | 32) === 108 && // 'l'
      (value.charCodeAt(i + 2) | 32) === 116 && // 't'
      (value.charCodeAt(i + 3) | 32) === 114 && // 'r'
      (value.charCodeAt(i + 4) | 32) === 97 // 'a'
    ) {
      return true;
    }
  }
  return false;
}

/// The value a Fast pick takes on an option that lists `values` but not the pick itself, read by
/// what the pick means. Off (off, false, standard, default) is the option's off-like or standard
/// value, else its first. A higher tier (ultrafast) is the option's own spelling of it, else none.
/// Anything else is Fast on (on, true, fast, priority; a typed combo's "fast" holds `HELD_FAST_ON`):
/// the option's plain fast tier, else its on-like value, else its second value unless that is a
/// higher tier. On never becomes a higher tier: the user asked for fast, not more.
export function fastValue(value: string, values: readonly string[]): string | undefined {
  const len = values.length;
  if (len === 0) return undefined;
  if (isOffOrStandard(value)) {
    for (let i = 0; i < len; i += 1) {
      const candidate = values[i]!;
      if (isOffOrStandard(candidate)) return candidate;
    }
    return values[0];
  }
  if (isUltraValue(value)) {
    for (let i = 0; i < len; i += 1) {
      const candidate = values[i]!;
      if (isUltraValue(candidate)) return candidate;
    }
    return undefined;
  }
  let onMatch: string | undefined;
  for (let i = 0; i < len; i += 1) {
    const candidate = values[i]!;
    if (isFastTier(candidate)) return candidate;
    if (onMatch === undefined && isOnValue(candidate)) onMatch = candidate;
  }
  if (onMatch !== undefined) return onMatch;
  const second = values[1];
  return second !== undefined && !isUltraValue(second) && !isOffOrStandard(second) ? second : undefined;
}

function fastValueFromChoices(value: string, choices: readonly { value: string }[]): string | undefined {
  const len = choices.length;
  if (len === 0) return undefined;
  if (isOffOrStandard(value)) {
    for (let i = 0; i < len; i += 1) {
      const candidate = choices[i]!.value;
      if (isOffOrStandard(candidate)) return candidate;
    }
    return choices[0]!.value;
  }
  if (isUltraValue(value)) {
    for (let i = 0; i < len; i += 1) {
      const candidate = choices[i]!.value;
      if (isUltraValue(candidate)) return candidate;
    }
    return undefined;
  }
  let onMatch: string | undefined;
  for (let i = 0; i < len; i += 1) {
    const candidate = choices[i]!.value;
    if (isFastTier(candidate)) return candidate;
    if (onMatch === undefined && isOnValue(candidate)) onMatch = candidate;
  }
  if (onMatch !== undefined) return onMatch;
  const second = choices[1]?.value;
  return second !== undefined && !isUltraValue(second) && !isOffOrStandard(second) ? second : undefined;
}

/// The `configId: value` an opened session takes for a held pick, given the options it names: the
/// option with that id, else its option of the same kind (effort, Fast mode) under its own id, a
/// Fast pick as that option spells what it means (its fast tier for Fast on, `fastValue`).
/// Undefined when the session offers no such option,
/// or an effort or Fast option that does not list the value: the pick is the user's, so no other
/// level stands in for it. A pick of another kind goes as held to an option of its id.
/// `anyEffortLevel`: the levels `offered` lists are another model's (the switch sets the picked
/// model first), so an effort goes under the session's effort option whatever it lists.
export function heldOptionPick(
  configId: string,
  value: string,
  offered: readonly ConfigOption[],
  { anyEffortLevel = false }: { anyEffortLevel?: boolean } = {},
): { configId: string; value: string } | undefined {
  const kind = isEffortId(configId) ? 1 : isFastModeId(configId) ? 2 : 0;
  let exact: ConfigOption | undefined;
  let fallback: ConfigOption | undefined;
  let hasUltracode = false;
  const checkUltracode = kind === 1 && value === ULTRACODE;
  for (let i = 0; i < offered.length; i += 1) {
    const candidate = offered[i]!;
    if (exact === undefined && candidate.id === configId) {
      exact = candidate;
      if (!checkUltracode) break;
    } else if (fallback === undefined && exact === undefined && kind !== 0) {
      if (kind === 1 ? isEffortOption(candidate) : isFastModeOption(candidate)) fallback = candidate;
    }
    if (checkUltracode && !hasUltracode && candidate.id === ULTRACODE) {
      hasUltracode = true;
      if (exact !== undefined) break;
    }
  }
  const option = exact ?? fallback;
  if (!option) return undefined;
  if (kind === 0) return { configId: option.id, value };
  if (kind === 1 && anyEffortLevel) return { configId: option.id, value };
  const choices = option.options;
  if (choices && choices.length > 0) {
    let hasXhigh = false;
    for (let i = 0; i < choices.length; i += 1) {
      const candidate = choices[i]!.value;
      if (candidate === value) return { configId: option.id, value };
      if (checkUltracode && candidate === "xhigh") hasXhigh = true;
    }
    // A held Ultracode goes where the session offers its switch on a model that runs Extra High: the
    // start dropped it as an unlisted level, and a New Tab's "opus ultracode" ran at Medium (2026-12-06).
    if (kind === 1) return checkUltracode && hasXhigh && hasUltracode ? { configId: option.id, value } : undefined;
    const spelled = fastValueFromChoices(value, choices);
    return spelled === undefined ? undefined : { configId: option.id, value: spelled };
  }
  return undefined;
}
