import type { HarnessHealth } from "../harnessHealthNoticeModel";
import { INSTALL_COMMANDS, type HarnessRow, type HarnessStatus } from "../harnesses/harnessRows";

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

export const HIDDEN_HARNESSES = new Set(["chief", "unii", "cloud-v2", "gemini"]);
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

export function selectPostOnboardingRows(rows: readonly HarnessRow[], checking = false): HarnessRow[] {
  const curated = rows.filter((row) => !HIDDEN_HARNESSES.has(row.harness));
  const hasAntigravity = curated.some((row) => row.harness === "antigravity");
  const withAntigravity: HarnessRow[] = hasAntigravity
    ? curated
    : [
        ...curated,
        {
          harness: "antigravity",
          // l10n-allow: product name
          name: "Antigravity",
          mark: "gemini",
          status: checking ? "checking" : "notInstalled",
          ...(INSTALL_COMMANDS.antigravity ? { install: INSTALL_COMMANDS.antigravity } : {}),
        },
      ];

  const ready = withAntigravity.filter((row) => row.status === "ready");
  const primary = withAntigravity.filter((row) => row.harness in PRIMARY_ORDER);
  const picked: HarnessRow[] = [];
  const seen = new Set<string>();
  const add = (row: HarnessRow) => {
    if (seen.has(row.harness)) return;
    seen.add(row.harness);
    picked.push(row);
  };
  for (const row of ready) add(row);
  for (const row of [...primary].sort((a, b) => (PRIMARY_ORDER[a.harness] ?? 99) - (PRIMARY_ORDER[b.harness] ?? 99))) {
    add(row);
  }
  for (const row of withAntigravity) add(row);

  return picked.slice(0, 4).sort((a, b) => {
    const rankDiff = (STATUS_RANK[a.status] ?? 9) - (STATUS_RANK[b.status] ?? 9);
    if (rankDiff !== 0) return rankDiff;
    return (PRIMARY_ORDER[a.harness] ?? 99) - (PRIMARY_ORDER[b.harness] ?? 99);
  });
}
