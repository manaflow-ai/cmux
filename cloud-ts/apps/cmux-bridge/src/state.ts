import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import type { AgentKind, Effort, InferenceMode, MachineSize, PermissionMode, RepoRef } from "@cloud-ts/protocol";

/** What the bridge keeps about one cmux chat: which Cloud v2 thread it is, and its picks. */
export type SessionRecord = {
  threadId?: string;
  agent: AgentKind;
  model?: string;
  /** Persist the route the person chose, even if the provider's offer changes before the next prompt. */
  inferenceMode?: InferenceMode;
  /** True for a shared source, false for unmarked history, absent on an undecided draft.
   * A model pick can change the draft's route but never the source's history. */
  sharedHistory?: boolean;
  effort?: Effort;
  mode: PermissionMode;
  size: MachineSize;
  /** The harness's other settings picked for this chat, by config id (e.g. fast mode). */
  config?: Record<string, string>;
  cwd?: string;
  repo?: RepoRef;
  /** The composer's Cloud options for the start (extras.ts): an environment, a snapshot, variables. */
  start?: {
    environmentId?: string;
    snapshot?: string;
    env?: Record<string, string>;
    envRefs?: Record<string, string>;
    noFolder?: boolean;
    /** A machine of the person's picked for the start (machines.ts), and the folder on it to start in. */
    machineId?: string;
    machineCwd?: string;
  };
  /**
   * Set on a fork of a Cloud chat (`session/fork`): the chat and thread it was forked from, and the last event
   * of that thread the fork holds. A fork starts on its parent's machine, in its folder there (`start.machineId`,
   * `start.machineCwd`); every other new chat gets a machine of its own.
   */
  forkOf?: { session: string; threadId: string; seq: number };
  /** Set when the chat shows a moved chat's thread (moves.ts): Cloud v2's id for that chat. */
  movedChat?: string;
  /** cmux's own id for the chat (the agent daemon's ACPMUX_SESSION_ID), which outlives this id: see bridge.ts `rejoin`. */
  chat?: string;
  /** True when `chat` came from an explicit `_meta.acpmux.chatId` (not inherited shell env), so `rejoin` can run even without `<restored_transcript>`. */
  chatBound?: boolean;
  createdAt: number;
};

/**
 * The chat-to-thread map, one JSON file. cmux names a chat by the id `session/new` answered,
 * before any thread exists (the thread is made with the first prompt), so the pairing is kept
 * here until the control plane can look a thread up by a client reference (see
 * docs/composer-integration.md, "needs from v2").
 */
export class SessionStore {
  /** Last merged view of the file (other processes' keys always come from disk). */
  private map: Record<string, SessionRecord> = {};
  /** Keys written by this process; used only to heal a key lost to a concurrent write race, never to overwrite a newer disk entry. */
  private readonly owned = new Set<string>();
  private writeSeq = 0;

  constructor(private readonly path: string) {
    this.map = this.read() ?? {};
  }

  private read(): Record<string, SessionRecord> | null {
    if (!existsSync(this.path)) return {};
    try {
      const parsed = JSON.parse(readFileSync(this.path, "utf8")) as unknown;
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        return parsed as Record<string, SessionRecord>;
      }
    } catch {}
    return null;
  }

  /** Fresh view from disk; disk always wins for keys it holds so concurrent bridges never clobber each other's updates. */
  private refresh(): Record<string, SessionRecord> {
    const disk = this.read();
    if (disk === null) return this.map;
    const merged: Record<string, SessionRecord> = { ...disk };
    for (const key of this.owned) {
      if (!(key in merged) && this.map[key]) merged[key] = this.map[key]!;
    }
    this.map = merged;
    return merged;
  }

  /** The chat that shows a thread (the newest, when a moved chat has had more than one). */
  byThread(threadId: string): { id: string; record: SessionRecord } | undefined {
    const map = this.refresh();
    const found = Object.entries(map)
      .filter(([, r]) => r.threadId === threadId)
      .sort((a, b) => b[1].createdAt - a[1].createdAt)[0];
    return found ? { id: found[0], record: found[1] } : undefined;
  }

  /** Another bridge can start this very session. Only a restored chat can also use an earlier session. */
  started(id: string, restoredChat?: string): { id: string; record: SessionRecord } | undefined {
    const map = this.refresh();
    const exact = map[id];
    if (exact?.threadId) return { id, record: exact };
    if (!restoredChat) return undefined;
    const found = Object.entries(map)
      .filter(([, r]) => r.chat === restoredChat && r.threadId)
      .sort((a, b) => b[1].createdAt - a[1].createdAt)[0];
    return found ? { id: found[0], record: found[1] } : undefined;
  }

  get(id: string): SessionRecord | undefined {
    return this.refresh()[id];
  }

  put(id: string, r: SessionRecord) {
    // Another bridge process (cmux runs one per chat) may have written other sessions since this one read:
    // keep disk's latest copy of every other session and update only `id`.
    const base = this.refresh();
    // A late pick from an open draft cannot turn an already started session back into a draft.
    if (!r.threadId && base[id]?.threadId) return;
    const merged: Record<string, SessionRecord> = { ...base, [id]: r };
    this.owned.add(id);
    this.map = merged;
    mkdirSync(dirname(this.path), { recursive: true });
    const tmp = `${this.path}.${process.pid}.${++this.writeSeq}.tmp`;
    writeFileSync(tmp, JSON.stringify(merged), { mode: 0o600 });
    renameSync(tmp, this.path);
  }
}
