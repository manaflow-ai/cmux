// l10n-allow-file: a probe's report words, never shown in the app.
// RFD 0132's confirm count for cmuxterm-hq's `cloud-ergonomics-linux` probe: "confirms that guard nothing
// irreversible: 0". The Cloud page's confirmations are declared in Swift (PageDescriptor.cloud in
// Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift): `confirmedOps` (every sheet),
// `clickRunsOps` (those a person's own click runs with no sheet) and `confirmGuards` (why each other sheet
// stays: irreversible, spends or exposes). A confirm a person's click still meets with no guard counts.
// This reads the declaration as text, as the Swift initializer reads it: click-run ops count only when
// confirmed, and a guard counts only on a confirmed op the click does not run.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

export const GUARDS = ["irreversible", "spends", "exposes"] as const;
export type ConfirmGuard = (typeof GUARDS)[number];

export type ConfirmReading = { op: string; guard: ConfirmGuard | null };

export type CloudConfirmsReport = {
  /// Sheets a person's click on the Cloud page still meets.
  confirms_total: number;
  /// Of those, the ones with no irreversible, spends or exposes guard (the goal is 0).
  confirms_guarding_nothing: number;
  /// Confirmed ops a person's click runs with no sheet (an agent's call still gets it).
  confirms_click_runs: number;
  confirms: ConfirmReading[];
};

export const PAGE_DESCRIPTOR_SWIFT = fileURLToPath(
  new URL("../../../../../Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift", import.meta.url),
);

const CLOUD_DECL_RE = /static\s+let\s+cloud\s*=\s*PageDescriptor\(/;
const LINE_COMMENT_RE = /\/\/[^\n]*/g;
const CONFIRMED_OPS_RE = /\bconfirmedOps\s*:\s*\[([^\]]*)\]/;
const CLICK_RUNS_OPS_RE = /\bclickRunsOps\s*:\s*\[([^\]]*)\]/;
const CONFIRM_GUARDS_RE = /\bconfirmGuards\s*:\s*\[([^\]]*)\]/;
const OP_PAIR_RE = /"([^"]+)"\s*:\s*\.\w+/g;
const QUOTED_RE = /"([^"]+)"/g;
const GUARD_PAIR_RE = /"([^"]+)"\s*:\s*\.(\w+)/g;
const GUARD_SET: ReadonlySet<string> = new Set(GUARDS);

/// The text of `static let cloud = PageDescriptor(...)`, line comments dropped, or null when it is not there.
function cloudDeclaration(swift: string): string | null {
  const found = CLOUD_DECL_RE.exec(swift);
  if (!found) return null;
  const slice = swift.slice(found.index);
  const body = slice.includes("//") ? slice.replace(LINE_COMMENT_RE, "") : slice;
  let depth = 0;
  const open = body.indexOf("(");
  if (open < 0) return null;
  for (let i = open; i < body.length; i += 1) {
    const c = body.charCodeAt(i);
    if (c === 40) depth += 1;
    else if (c === 41 && --depth === 0) return body.slice(0, i + 1);
  }
  return null;
}

/// The Cloud page's confirm count from PageDescriptor.swift's text; null when the declaration or its
/// `confirmedOps` cannot be read (the probe then reports the inventory missing instead of a quiet zero).
export function readCloudConfirms(swift: string): CloudConfirmsReport | null {
  const call = cloudDeclaration(swift);
  if (!call) return null;
  const confirmed = CONFIRMED_OPS_RE.exec(call)?.[1];
  if (!confirmed) return null;
  const ops: string[] = [];
  const opsSet = new Set<string>();
  OP_PAIR_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = OP_PAIR_RE.exec(confirmed)) !== null) {
    const op = match[1]!;
    ops.push(op);
    opsSet.add(op);
  }
  if (ops.length === 0) return null;

  const clickRuns = new Set<string>();
  const clickText = CLICK_RUNS_OPS_RE.exec(call)?.[1];
  if (clickText) {
    QUOTED_RE.lastIndex = 0;
    while ((match = QUOTED_RE.exec(clickText)) !== null) {
      const op = match[1]!;
      if (opsSet.has(op)) clickRuns.add(op);
    }
  }

  const guards = new Map<string, ConfirmGuard>();
  const guardsText = CONFIRM_GUARDS_RE.exec(call)?.[1];
  if (guardsText) {
    GUARD_PAIR_RE.lastIndex = 0;
    while ((match = GUARD_PAIR_RE.exec(guardsText)) !== null) {
      const guard = match[2]!;
      if (GUARD_SET.has(guard)) guards.set(match[1]!, guard as ConfirmGuard);
    }
  }

  const confirms: ConfirmReading[] = [];
  let guardingNothing = 0;
  for (let i = 0; i < ops.length; i += 1) {
    const op = ops[i]!;
    if (clickRuns.has(op)) continue;
    const guard = guards.get(op) ?? null;
    if (guard === null) guardingNothing += 1;
    confirms.push({ op, guard });
  }
  return {
    confirms_total: confirms.length,
    confirms_guarding_nothing: guardingNothing,
    confirms_click_runs: clickRuns.size,
    confirms,
  };
}

/// The count from the checkout's own PageDescriptor.swift (null when unreadable).
export function measureCloudConfirms(path = PAGE_DESCRIPTOR_SWIFT): CloudConfirmsReport | null {
  try {
    return readCloudConfirms(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}
