// Folder trust, owned by acpmux. `acp.trust.get {cwd}` is a read-only projection: the level
// in Claude Code's `~/.claude.json` and Codex's `~/.codex/config.toml` for the folder, per
// harness, and the stricter of the two (or "unknown"). Those files each keep their one
// writer: `acp.trust.set {cwd, level}` records the decision in acpmux's own per-folder
// record; level "unknown" clears it, so each agent's own level answers again (Undo). Until
// the folder reads as trusted, acpmux refuses the pane's prompts there (`trust_gate.rs`).

import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export type TrustLevel = "trusted" | "untrusted" | "unknown";
export type HarnessTrust = { claude?: TrustLevel; codex?: TrustLevel };
/// `decided`: acpmux holds the user's own answer for the folder (an older acpmux and the mock
/// daemon leave it out).
/// The git repository that holds a folder (`root`, its main working tree), and whether the folder
/// is in a linked worktree of it: "Trust this repo" records `root`, which answers every worktree.
export type TrustRepo = { root: string; worktree: boolean };
/// `via`: the folder acpmux's decision was made for, when not this one (a parent folder, or a
/// worktree's repository): Undo forgets the decision there.
export type FolderTrust = {
  cwd: string;
  level: TrustLevel;
  harnesses?: HarnessTrust;
  decided?: boolean;
  /// Why no question was asked (an auto-trust rule: `root`, `org`): no person answered.
  auto?: string;
  via?: string;
  repo?: TrustRepo;
  /// The agent whose level acpmux's gate takes for the chat the read was made for (a read with
  /// its `sessionId`): `claude` for a launcher such as `claude-sr2`. That chat's own: never kept
  /// for the folder (`folderOnly`).
  family?: string;
};

/// `trust` without what belongs to the chat it was read for (`family`): what a folder keeps.
export function folderOnly(trust: FolderTrust): FolderTrust {
  if (trust.family === undefined) return trust;
  const { family: _family, ...folder } = trust;
  return folder;
}

export type TrustSource = {
  get(cwd: string): Promise<unknown>;
  set(cwd: string, level: TrustLevel): Promise<unknown>;
};

const TRUST_RANK: Record<TrustLevel, number> = { untrusted: 0, unknown: 1, trusted: 2 };
const NOOP = () => {};

function isTrustLevel(value: unknown): value is TrustLevel {
  return value === "trusted" || value === "untrusted" || value === "unknown";
}

/// A reply in the shape above, or undefined for anything else.
export function readTrust(value: unknown): FolderTrust | undefined {
  const reply = value as Partial<FolderTrust> | null;
  if (!reply || typeof reply.cwd !== "string" || !isTrustLevel(reply.level)) return undefined;
  const trust: FolderTrust = { cwd: reply.cwd, level: reply.level };
  const rawHarnesses = reply.harnesses as Record<string, unknown> | undefined;
  if (rawHarnesses) {
    let harnesses: HarnessTrust | undefined;
    const claude = rawHarnesses.claude;
    if (isTrustLevel(claude)) {
      harnesses = { claude };
    }
    const codex = rawHarnesses.codex;
    if (isTrustLevel(codex)) {
      if (harnesses === undefined) harnesses = { codex };
      else harnesses.codex = codex;
    }
    if (harnesses !== undefined) trust.harnesses = harnesses;
  }
  if (typeof reply.decided === "boolean") trust.decided = reply.decided;
  if (typeof reply.auto === "string" && reply.auto) trust.auto = reply.auto;
  if (typeof reply.via === "string" && reply.via) trust.via = reply.via;
  if (typeof reply.family === "string" && reply.family) trust.family = reply.family;
  const repo = reply.repo as Partial<TrustRepo> | null | undefined;
  if (repo && typeof repo.root === "string" && repo.root) {
    trust.repo = { root: repo.root, worktree: repo.worktree === true };
  }
  return trust;
}

/// Where the page keeps the last answer read per folder (useFolderTrustAsk.ts `knownTrust`): a JSON list of
/// `FolderTrust`, each under the spelling the chat asked with (`key`, else its `cwd`).
export const KEPT_TRUST_KEY = "cmux.agentPane.folderTrust.v1";

/// Whether a page that opens in `cwd` draws a trust card over its composer from its first frame on, by the kept
/// answers alone (`text`, the stored list): the kept answer for `cwd` is anything but trusted for every agent. No
/// kept answer is false: such a page draws no card until its own read answers. Asked by the New Tab boot frame
/// (newtab/boot.ts), which runs before the page and must not draw a composer where a card will push it from.
export function keptAnswerDrawsCard(text: string | null | undefined, cwd: string | undefined): boolean {
  if (!text || !cwd) return false;
  let saved: unknown;
  try {
    saved = JSON.parse(text);
  } catch {
    return false;
  }
  if (!Array.isArray(saved)) return false;
  for (const value of saved) {
    const trust = readTrust(value);
    if (!trust) continue;
    const key = (value as { key?: unknown }).key;
    if ((typeof key === "string" && key ? key : trust.cwd) !== cwd) continue;
    if (trust.level !== "trusted") return true;
    // No answer of the person's: each agent's own level answers (`sessionTrust`), and the boot frame knows no agent.
    if (trust.decided !== false || !trust.harnesses) return false;
    return (
      (trust.harnesses.claude !== undefined && trust.harnesses.claude !== "trusted") ||
      (trust.harnesses.codex !== undefined && trust.harnesses.codex !== "trusted")
    );
  }
  return false;
}

/// The folder's level for a chat with the agent `family`, as acpmux's trust gate reads it
/// (`trust::session_level`): the user's answer first; without one, that agent's own level
/// (Claude Code's or Codex's), else the stricter of both. The agent is the one acpmux named for the
/// chat when it did (`trust.family`: Claude for `claude-sr2`), else `family`: keyed by a launcher's
/// own family, a folder Claude trusts asked again for every alias (cmux#66062).
export function sessionTrust(trust: FolderTrust, family?: string): TrustLevel {
  if (trust.decided !== false) return trust.level;
  const agent = trust.family ?? family;
  const own = agent === "claude" || agent === "codex" ? trust.harnesses?.[agent] : undefined;
  return own ?? trust.level;
}

/// The stricter of two levels: untrusted over unknown over trusted.
export function stricterTrust(left: TrustLevel, right: TrustLevel): TrustLevel {
  return TRUST_RANK[left] <= TRUST_RANK[right] ? left : right;
}

/// How long the pane waits on a folder's trust before leaving it unasked.
export const TRUST_READ_TIMEOUT_MS = 1500;

/// The folder's trust, or undefined when the host can't say (no reply in time, a failed read):
/// a folder the pane can't read is never asked about.
export async function readFolderTrust(
  source: TrustSource,
  cwd: string,
  timeoutMs = TRUST_READ_TIMEOUT_MS,
): Promise<FolderTrust | undefined> {
  const setTimer = (fn: () => void, ms: number): ReturnType<typeof setTimeout> =>
    (typeof window !== "undefined" ? window.setTimeout(fn, ms) : setTimeout(fn, ms)) as ReturnType<typeof setTimeout>;
  const clearTimer = (id: ReturnType<typeof setTimeout>): void => {
    if (typeof window !== "undefined") window.clearTimeout(id as unknown as number);
    else clearTimeout(id);
  };
  const start = Date.now();
  let done = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe = NOOP;
  const late = new Promise<undefined>((resolve) => {
    const finish = () => {
      if (done) return;
      done = true;
      timer = undefined;
      unsubscribe();
      resolve(undefined);
    };
    const arm = (now = Date.now()) => {
      if (done || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, timeoutMs - Math.max(0, now - start));
      if (remaining === 0) {
        finish();
        return;
      }
      // timeout: bound folder trust read wait to timeoutMs (hibernates while hidden)
      timer = setTimer(finish, remaining);
    };
    arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimer(timer);
            timer = undefined;
          }
          return;
        }
        arm();
      });
    }
  });
  try {
    return readTrust(await Promise.race([source.get(cwd), late]));
  } catch {
    return undefined;
  } finally {
    done = true;
    unsubscribe();
    if (timer !== undefined) {
      clearTimer(timer);
      timer = undefined;
    }
  }
}

/// A folder the app made for a chat in no project (Do not work in a project): its workspace's
/// agent-home folder, a direct child of `~/Library/Application Support/cmux/agent-home`. acpmux
/// trusts it by construction (`trust.rs`, `made_by_cmux`), so the pane draws that answer on the
/// first frame instead of waiting on a read of the agents' settings files (`~/.claude.json`,
/// `~/.codex/config.toml`). The read still runs and replaces it, and acpmux's gate stays the
/// authority (Leo 2026-11-03: "the read defaults/the 'not working in a project' thing that should
/// all be instant").
const AGENT_HOME_FOLDER = /\/Library\/Application Support\/cmux\/agent-home\/[^/]+\/?$/;

/// acpmux's answer for `cwd` when it is an agent-home folder, else undefined.
export function agentHomeTrust(cwd: string): FolderTrust | undefined {
  return AGENT_HOME_FOLDER.test(cwd) ? { cwd, level: "trusted", decided: true } : undefined;
}
