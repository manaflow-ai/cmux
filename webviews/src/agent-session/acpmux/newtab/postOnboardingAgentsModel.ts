import { type HarnessHealth, needsLogin } from "../harnessHealthNoticeModel";
import { INSTALL_COMMANDS, type HarnessRow, type HarnessStatus } from "../harnesses/harnessRows";
import { agentKey } from "../../shared/agentKey";

export function indexHealthRows(rows: readonly unknown[] | undefined): Record<string, HarnessHealth> {
  const out: Record<string, HarnessHealth> = {};
  if (!rows) return out;
  for (const row of rows) {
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
  const lowerIds = new Set(rows.map((row) => row.harness.toLowerCase()));
  const byIdentity = new Map<string, HarnessRow>();
  const byName = new Map<string, string>();
  const order: string[] = [];

  for (const row of rows) {
    const id = row.harness.toLowerCase();
    const dash = id.indexOf("-");
    const base = dash > 0 ? id.slice(0, dash) : undefined;
    // Collapse secondary/transport profiles (opencode-v2, codex-acp, codex-app-server, claude-sr)
    // into their base agent when both exist or share the same display name.
    const identity =
      base && (lowerIds.has(base) || base in PRIMARY_ORDER)
        ? base
        : canonicalAgentKey(id) in PRIMARY_ORDER
          ? canonicalAgentKey(id)
          : id;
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
  return order.map((key) => byIdentity.get(key)!);
}

export function selectPostOnboardingRows(
  rows: readonly HarnessRow[],
  checking = false,
  health?: Readonly<Record<string, HarnessHealth | undefined>>,
  expanded = false,
): HarnessRow[] {
  const curated = dedupeAgentRows(rows.filter((row) => !HIDDEN_HARNESSES.has(row.harness.toLowerCase())));
  const hasAntigravity = curated.some((row) => canonicalAgentKey(row.harness) === "antigravity");
  const agyHealth = health?.antigravity;
  const withAntigravity: HarnessRow[] = hasAntigravity
    ? curated
    : [
        ...curated,
        {
          harness: "antigravity",
          // l10n-allow: product name
          name: "Antigravity",
          mark: "gemini",
          status: fallbackAntigravityStatus(agyHealth, checking),
          ...(agyHealth?.login?.trim() ? { login: agyHealth.login.trim() } : {}),
          ...(INSTALL_COMMANDS.antigravity ? { install: INSTALL_COMMANDS.antigravity } : {}),
        },
      ];

  const ready = withAntigravity
    .filter((row) => row.status === "ready")
    .sort((a, b) => primaryRank(a.harness) - primaryRank(b.harness));
  const primary = withAntigravity
    .filter((row) => primaryRank(row.harness) < 99)
    .sort((a, b) => primaryRank(a.harness) - primaryRank(b.harness));
  const picked: HarnessRow[] = [];
  const seen = new Set<string>();
  const add = (row: HarnessRow) => {
    const key = canonicalAgentKey(row.harness);
    if (seen.has(key) || seen.has(row.harness)) return;
    seen.add(key);
    seen.add(row.harness);
    picked.push(row);
  };
  for (const row of ready) add(row);
  for (const row of primary) add(row);
  for (const row of withAntigravity) add(row);

  const visible = picked.slice(0, 4);
  if (expanded) visible.push(...picked.slice(4).filter((row) => row.install || row.login));
  return visible.sort((a, b) => {
    const rankDiff = (STATUS_RANK[a.status] ?? 9) - (STATUS_RANK[b.status] ?? 9);
    if (rankDiff !== 0) return rankDiff;
    return primaryRank(a.harness) - primaryRank(b.harness);
  });
}
