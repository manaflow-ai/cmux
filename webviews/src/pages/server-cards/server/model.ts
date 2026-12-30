// What the server surfaces derive from the app's status: the pairing code's shape, the health order,
// the overall line and the panel's facts. Pure, so the tests pin each rule; the views only draw them.
import type { HealthAlert, HealthSeverity, ServerSnapshot, ServerStatus } from "./types";

// MARK: - Pairing code

const ALPHABET = new Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ");
const SEPARATORS = new Set(["-", " ", "‐", "‑", "–", "—"]);

/** Pairing code rules (the app's PairingCode): 8 Crockford base32 symbols, shown `XXXX-XXXX`, case
 * insensitive, `O` reads as `0` and `I`/`L` as `1`. */
export const PairingCode = {
  /** `7KQ4M2XD` → `7KQ4-M2XD`; other lengths unchanged. */
  display(code: string): string {
    return code.length === 8 ? `${code.slice(0, 4)}-${code.slice(4)}` : code;
  },

  /** Canonical symbols of what a person typed; symbols outside the alphabet stay. */
  normalize(input: string): string {
    let out = "";
    for (const character of input.toUpperCase()) {
      if (SEPARATORS.has(character)) continue;
      out += character === "O" ? "0" : character === "I" || character === "L" ? "1" : character;
    }
    return out;
  },

  isComplete(input: string): boolean {
    const code = PairingCode.normalize(input);
    if (code.length !== 8) return false;
    for (let i = 0; i < 8; i += 1) {
      if (!ALPHABET.has(code[i]!)) return false;
    }
    return true;
  },

  /** What the code field shows while typing: normalized, at most 8 symbols, a dash after the fourth. */
  editing(input: string): string {
    let code = "";
    const upper = input.toUpperCase();
    for (const ch of upper) {
      if (SEPARATORS.has(ch)) continue;
      const mapped = ch === "O" ? "0" : ch === "I" || ch === "L" ? "1" : ch;
      if (!ALPHABET.has(mapped)) continue;
      code += mapped;
      if (code.length === 8) break;
    }
    return code.length > 4 ? `${code.slice(0, 4)}-${code.slice(4)}` : code;
  },
};

// MARK: - Health order

const RANK: Record<HealthSeverity, number> = { info: 0, warning: 1, critical: 2 };

export function isOpen(alert: HealthAlert): boolean {
  return alert.resolvedAt === undefined;
}

function byCheck(a: HealthAlert, b: HealthAlert): number {
  return a.check < b.check ? -1 : a.check > b.check ? 1 : 0;
}

function urgency(a: HealthAlert, b: HealthAlert): number {
  if (a.severity !== b.severity) return RANK[b.severity] - RANK[a.severity];
  if (a.raisedAt !== b.raisedAt) return b.raisedAt - a.raisedAt;
  return byCheck(a, b);
}

export interface ChecklistRow {
  check: string;
  /** The open alert; absent when the check passes. */
  alert?: HealthAlert;
}

export const HealthOrdering = {
  /** Open alerts: critical, warning, info; newest first within a severity; check id breaks ties. */
  open(alerts: readonly HealthAlert[]): HealthAlert[] {
    const out: HealthAlert[] = [];
    for (let i = 0; i < alerts.length; i += 1) {
      const alert = alerts[i]!;
      if (isOpen(alert)) out.push(alert);
    }
    if (out.length > 1) out.sort(urgency);
    return out;
  },

  /** One row per check: checks with an open alert first (urgency order), then the passing checks in
   * their reported order. Resolved alerts never show here. */
  checklist(checks: readonly string[], alerts: readonly HealthAlert[]): ChecklistRow[] {
    const seen = new Set<string>();
    const rows: ChecklistRow[] = [];
    for (const alert of HealthOrdering.open(alerts)) {
      if (seen.has(alert.check)) continue;
      seen.add(alert.check);
      rows.push({ check: alert.check, alert });
    }
    for (const check of checks) {
      if (seen.has(check)) continue;
      seen.add(check);
      rows.push({ check });
    }
    return rows;
  },

  /** Every alert, newest event first (a resolve counts at its resolve time). */
  timeline(alerts: readonly HealthAlert[]): HealthAlert[] {
    const out = alerts.slice();
    if (out.length <= 1) return out;
    return out.sort((a, b) => {
      const ta = a.resolvedAt ?? a.raisedAt;
      const tb = b.resolvedAt ?? b.raisedAt;
      return ta !== tb ? tb - ta : byCheck(a, b);
    });
  },

  /** The most urgent open severity; undefined when every check passes. */
  worst(alerts: readonly HealthAlert[]): HealthSeverity | undefined {
    let worst: HealthSeverity | undefined;
    for (const alert of alerts) {
      if (isOpen(alert) && (worst === undefined || RANK[alert.severity] > RANK[worst])) worst = alert.severity;
    }
    return worst;
  },
};

// MARK: - Overall and the panel's facts

export type ServerOverall =
  | { kind: "unavailable" }
  | { kind: "off" }
  | { kind: "unpaired" }
  | { kind: "pairing" }
  | { kind: "serving" }
  | { kind: "attention"; severity: HealthSeverity };

const OVERALL_UNAVAILABLE: ServerOverall = { kind: "unavailable" };
const OVERALL_OFF: ServerOverall = { kind: "off" };
const OVERALL_UNPAIRED: ServerOverall = { kind: "unpaired" };
const OVERALL_PAIRING: ServerOverall = { kind: "pairing" };
const OVERALL_SERVING: ServerOverall = { kind: "serving" };

/** The overall line, most important state first. */
export function overallOf(status: Pick<ServerStatus, "connection" | "snapshot">): ServerOverall {
  const { connection, snapshot } = status;
  if (connection.state !== "connected" || !snapshot) return OVERALL_UNAVAILABLE;
  if (!snapshot.enabled) return OVERALL_OFF;
  if (snapshot.pairing.state === "unpaired") return OVERALL_UNPAIRED;
  if (snapshot.pairing.state === "pairing") return OVERALL_PAIRING;
  const worst = HealthOrdering.worst(snapshot.alerts);
  if (worst !== undefined && worst !== "info") return { kind: "attention", severity: worst };
  return OVERALL_SERVING;
}

export function roleState(snapshot: ServerSnapshot, role: string) {
  for (let i = 0; i < snapshot.roles.length; i += 1) {
    const entry = snapshot.roles[i]!;
    if (entry.role === role) return entry.state;
  }
  return "off";
}

/** Used share of a database's quota, 0...1 (0 without a quota). */
export function usage(database: { sizeBytes: number; quotaBytes: number }): number {
  return database.quotaBytes > 0 ? Math.min(Math.max(database.sizeBytes / database.quotaBytes, 0), 1) : 0;
}

/** Values the panel layouts share. */
export function panelFacts(snapshot: ServerSnapshot) {
  let hostedCount = 0;
  let running = 0;
  let appsTroubled = false;
  for (let i = 0; i < snapshot.appServers.length; i += 1) {
    const app = snapshot.appServers[i]!;
    if (!app.holdsLease) continue;
    hostedCount += 1;
    if (app.state === "running") running += 1;
    else if (app.state === "crashloop") appsTroubled = true;
  }
  let databaseBytes = 0;
  for (let i = 0; i < snapshot.databases.length; i += 1) {
    databaseBytes += snapshot.databases[i]!.sizeBytes;
  }
  const issues: HealthAlert[] = [];
  for (let i = 0; i < snapshot.alerts.length; i += 1) {
    const alert = snapshot.alerts[i]!;
    if (isOpen(alert) && alert.severity !== "info") issues.push(alert);
  }
  if (issues.length > 1) issues.sort(urgency);
  return {
    appsValue: hostedCount === 0 ? "–" : `${running}/${hostedCount}`,
    appsTroubled,
    databaseBytes,
    hasDatabases: snapshot.databases.length > 0,
    /** Open warnings and criticals (info alerts do not count against health). */
    issues,
    worstIssue: issues.length > 0 ? issues[0]!.severity : undefined,
  };
}
