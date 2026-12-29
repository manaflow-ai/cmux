/** The known-heavy precheck warning from acpmux's `heavy_precheck::Warning`. */
export type AutoSizeWarningProject = "chromium" | "llvm" | "rustc";
export type AutoSizeWarningShort = "disk" | "memory";

export type AutoSizeWarning = {
  command: string;
  project?: AutoSizeWarningProject;
  short: AutoSizeWarningShort[];
  needsDisk?: number;
  needsMemory?: number;
  text: string;
};

function hasNonWhitespace(value: string): boolean {
  const len = value.length;
  if (len === 0) return false;
  const first = value.charCodeAt(0);
  if (first > 32 && first < 127) return true;
  const last = value.charCodeAt(len - 1);
  if (last > 32 && last < 127) return true;
  return value.trim().length > 0;
}

function positiveNumber(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined;
}

/** Reads the Rust payload without allowing malformed host data into the warning row. */
export function readAutoSizeWarning(value: unknown): AutoSizeWarning | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const command = raw.command;
  if (typeof command !== "string" || !hasNonWhitespace(command)) return undefined;
  const text = raw.text;
  if (typeof text !== "string" || !hasNonWhitespace(text)) return undefined;
  const rawShort = raw.short;
  if (!Array.isArray(rawShort) || rawShort.length === 0) return undefined;
  const rawProject = raw.project;
  let project: AutoSizeWarningProject | undefined;
  if (rawProject !== undefined) {
    if (rawProject !== "chromium" && rawProject !== "llvm" && rawProject !== "rustc") return undefined;
    project = rawProject;
  }
  const needsDisk = raw.needsDisk === undefined ? undefined : positiveNumber(raw.needsDisk);
  if (raw.needsDisk !== undefined && needsDisk === undefined) return undefined;
  const needsMemory = raw.needsMemory === undefined ? undefined : positiveNumber(raw.needsMemory);
  if (raw.needsMemory !== undefined && needsMemory === undefined) return undefined;
  const short: AutoSizeWarningShort[] = [];
  for (let i = 0, shortLen = rawShort.length; i < shortLen; i += 1) {
    const item = rawShort[i];
    if (item !== "disk" && item !== "memory") return undefined;
    short.push(item);
  }
  const out: AutoSizeWarning = { command, short, text };
  if (project !== undefined) out.project = project;
  if (needsDisk !== undefined) out.needsDisk = needsDisk;
  if (needsMemory !== undefined) out.needsMemory = needsMemory;
  return out;
}
