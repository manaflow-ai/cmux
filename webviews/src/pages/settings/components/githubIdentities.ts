// The GitHub card's rows, one per identity. The host joins the GitHub App and gh's logins into
// `github.identities` (GitHubConnections+Identities.swift); this is only the fallback for an older host.
import type { AccountRowWire } from "../../shared/signIn/accountSignIn";
import type { GitHubConnectionState, GitHubIdentity } from "../ops";

/** The card's rows: the host's joined identities, else (an older host) each listed entry as its own row. */
export function githubIdentities(
  github: GitHubConnectionState | undefined,
  cliRows: readonly AccountRowWire[],
): GitHubIdentity[] {
  if (github?.identities) return github.identities;
  const out: GitHubIdentity[] = [];
  for (let i = 0; i < cliRows.length; i += 1) {
    const cli = cliRows[i]!;
    out.push({ id: cli.id, login: cli.name, default: cli.default && cli.signedIn, cli, app: null });
  }
  const connections = github?.connections;
  if (connections) {
    for (let i = 0; i < connections.length; i += 1) {
      const app = connections[i]!;
      out.push({ id: app.id, login: app.account, default: false, cli: null, app });
    }
  }
  return out;
}

type GitHubConnectionRow = GitHubConnectionState["connections"][number];

/**
 * Collapses duplicate GitHub App rows referencing the same installation (`accountKey`, or identical
 * active rows on older hosts without `accountKey`), preferring an active/owned/newer entry.
 */
export function dedupeGitHubConnections(connections: readonly GitHubConnectionRow[]): GitHubConnectionRow[] {
  const result: GitHubConnectionRow[] = [];
  const indexByKey = new Map<string, number>();
  for (const row of connections) {
    const rawKey = row.accountKey?.trim().toLowerCase();
    const key = rawKey
      ? `key:${rawKey}`
      : row.canReconfigure
        ? `active:${row.account.trim().toLowerCase()}|${row.status}|${row.canDisconnect ? "1" : "0"}|${[...row.permissions].sort().join(",")}`
        : null;
    if (!key) {
      result.push(row);
      continue;
    }
    const existingIndex = indexByKey.get(key);
    if (existingIndex === undefined) {
      indexByKey.set(key, result.length);
      result.push(row);
      continue;
    }
    const existing = result[existingIndex]!;
    if (Boolean(row.canReconfigure) !== Boolean(existing.canReconfigure)) {
      if (row.canReconfigure) result[existingIndex] = row;
      continue;
    }
    if (row.canDisconnect !== existing.canDisconnect) {
      if (row.canDisconnect) result[existingIndex] = row;
      continue;
    }
    result[existingIndex] = row;
  }
  return result;
}
