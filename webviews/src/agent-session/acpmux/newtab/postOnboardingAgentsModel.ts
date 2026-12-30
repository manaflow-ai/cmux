import { type HarnessHealth, needsLogin } from "../harnessHealthNoticeModel";
import { INSTALL_COMMANDS, type HarnessRow, type HarnessStatus } from "../harnesses/harnessRows";
import { agentKey } from "../../shared/agentKey";

export function indexHealthRows(rows: readonly unknown[] | undefined): Record<string, HarnessHealth> {
  const out: Record<string, HarnessHealth> = {};
  if (!rows) return out;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i];
    if (!row || typeof row !== "object") continue;
    const id = (row as { id?: unknown }).id;
    if (typeof id !== "string" || !id) continue;
    out[id] = row as HarnessHealth;
  }
  return out;
}

// Exclude cmux-internal harnesses, Gemini CLI (shown as Antigravity), and OpenCode provider
// aliases (synthesized from opencode in acpmux discover.rs) so they never displace core CLIs.
export const HIDDEN_HARNESSES = new Set([
  "chief",
  "unii",
  "cloud-v2",
  "cmux",
  "gemini",
  "github-copilot",
  "openrouter",
]);
const PRIMARY_ORDER: Readonly<Record<string, number>> = {
  claude: 0,
  codex: 1,
  opencode: 2,
  antigravity: 3,
};
const STATUS_RANK: Readonly<Record<HarnessStatus, number>> = {
  ready: 0,
  signIn: 1,
  unavailable: 2,
  checking: 3,
  notInstalled: 4,
};

function canonicalAgentKey(harness: string): string {
  const lower = harness.toLowerCase();
  const base = agentKey(lower) ?? lower;
  return base === "agy" ? "antigravity" : base;
}

function primaryRank(harness: string): number {
  const key = canonicalAgentKey(harness);
  return PRIMARY_ORDER[harness.toLowerCase()] ?? PRIMARY_ORDER[key] ?? 99;
}

function fallbackAntigravityStatus(health: HarnessHealth | undefined, checking: boolean): HarnessStatus {
  if (health?.verdict) {
    if (health.verdict === "missing") return "notInstalled";
    if (health.verdict === "installed-signed-out") return "signIn";
    return "ready";
  }
  if (health) {
    if (needsLogin(health.auth)) return "signIn";
    if (health.auth === "signedIn") return "ready";
  }
  return checking ? "checking" : "notInstalled";
}

function preferRow(existing: HarnessRow, candidate: HarnessRow): HarnessRow {
  const statusDiff = (STATUS_RANK[candidate.status] ?? 9) - (STATUS_RANK[existing.status] ?? 9);
  if (statusDiff !== 0) return statusDiff < 0 ? candidate : existing;
  const key = canonicalAgentKey(existing.harness);
  const existingExact = existing.harness.toLowerCase() === key;
  const candidateExact = candidate.harness.toLowerCase() === key;
  if (candidateExact && !existingExact) return candidate;
  return existing;
}

function dedupeAgentRows(rows: readonly HarnessRow[]): HarnessRow[] {
  const lowerIds = new Set<string>();
  for (let i = 0; i < rows.length; i += 1) lowerIds.add(rows[i]!.harness.toLowerCase());
  const byIdentity = new Map<string, HarnessRow>();
  const byName = new Map<string, string>();
  const order: string[] = [];

  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    const id = row.harness.toLowerCase();
    const dash = id.indexOf("-");
    const base = dash > 0 ? id.slice(0, dash) : undefined;
    // Collapse secondary/transport profiles (opencode-v2, codex-acp, codex-app-server, claude-sr)
    // into their base agent when both exist or share the same display name.
    let identity: string;
    if (base && (lowerIds.has(base) || base in PRIMARY_ORDER)) {
      identity = base;
    } else {
      const canon = canonicalAgentKey(id);
      identity = canon in PRIMARY_ORDER ? canon : id;
    }
    const normName = row.name.trim().toLowerCase();
    const key = byName.get(normName) ?? identity;
    const prev = byIdentity.get(key);
    if (!prev) {
      byIdentity.set(key, row);
      if (normName) byName.set(normName, key);
      order.push(key);
    } else {
      byIdentity.set(key, preferRow(prev, row));
    }
  }
  const out: HarnessRow[] = [];
  for (let i = 0; i < order.length; i += 1) out.push(byIdentity.get(order[i]!)!);
  return out;
}

export function selectPostOnboardingRows(
  rows: readonly HarnessRow[],
  checking = false,
  health?: Readonly<Record<string, HarnessHealth | undefined>>,
  expanded = false,
): HarnessRow[] {
  const allowed: HarnessRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (!HIDDEN_HARNESSES.has(row.harness.toLowerCase())) allowed.push(row);
  }
  const curated = dedupeAgentRows(allowed);
  const rankByHarness = new Map<string, number>();
  const canonByHarness = new Map<string, string>();
  let hasAntigravity = false;
  for (let i = 0; i < curated.length; i += 1) {
    const harness = curated[i]!.harness;
    const canon = canonicalAgentKey(harness);
    canonByHarness.set(harness, canon);
    rankByHarness.set(harness, PRIMARY_ORDER[harness.toLowerCase()] ?? PRIMARY_ORDER[canon] ?? 99);
    if (canon === "antigravity") hasAntigravity = true;
  }
  if (!hasAntigravity) {
    const agyHealth = health?.antigravity;
    const agyLogin = agyHealth?.login?.trim();
    const fallbackRow: { -readonly [K in keyof HarnessRow]: HarnessRow[K] } = {
      harness: "antigravity",
      // l10n-allow: product name
      name: "Antigravity",
      mark: "gemini",
      status: fallbackAntigravityStatus(agyHealth, checking),
    };
    if (agyLogin) fallbackRow.login = agyLogin;
    if (INSTALL_COMMANDS.antigravity) fallbackRow.install = INSTALL_COMMANDS.antigravity;
    curated.push(fallbackRow);
    canonByHarness.set("antigravity", "antigravity");
    rankByHarness.set("antigravity", PRIMARY_ORDER.antigravity!);
  }

  const rankOf = (harness: string) => rankByHarness.get(harness) ?? primaryRank(harness);
  const ready: HarnessRow[] = [];
  const primary: HarnessRow[] = [];
  for (let i = 0; i < curated.length; i += 1) {
    const row = curated[i]!;
    if (row.status === "ready") ready.push(row);
    if (rankOf(row.harness) < 99) primary.push(row);
  }
  if (ready.length > 1) ready.sort((a, b) => rankOf(a.harness) - rankOf(b.harness));
  if (primary.length > 1) primary.sort((a, b) => rankOf(a.harness) - rankOf(b.harness));

  const picked: HarnessRow[] = [];
  const seen = new Set<string>();
  const add = (row: HarnessRow) => {
    const key = canonByHarness.get(row.harness) ?? canonicalAgentKey(row.harness);
    if (seen.has(key) || seen.has(row.harness)) return;
    seen.add(key);
    seen.add(row.harness);
    picked.push(row);
  };
  for (let i = 0; i < ready.length; i += 1) add(ready[i]!);
  for (let i = 0; i < primary.length; i += 1) add(primary[i]!);
  for (let i = 0; i < curated.length; i += 1) add(curated[i]!);

  const visible = picked.slice(0, 4);
  if (expanded) {
    for (let i = 4; i < picked.length; i += 1) {
      const row = picked[i]!;
      if (row.install || row.login) visible.push(row);
    }
  }
  if (visible.length > 1) {
    visible.sort((a, b) => {
      const rankDiff = (STATUS_RANK[a.status] ?? 9) - (STATUS_RANK[b.status] ?? 9);
      if (rankDiff !== 0) return rankDiff;
      return rankOf(a.harness) - rankOf(b.harness);
    });
  }
  return visible;
}
