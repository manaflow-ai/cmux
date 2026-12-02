import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import type { AgentKind, Effort, MachineSize, PermissionMode, RepoRef } from "@cloud-ts/protocol";

/** What the bridge keeps about one cmux chat: which Cloud v2 thread it is, and its picks. */
export type SessionRecord = {
  threadId?: string;
  agent: AgentKind;
  model?: string;
  effort?: Effort;
  mode: PermissionMode;
  size: MachineSize;
  /** The harness's other settings picked for this chat, by config id (e.g. fast mode). */
  config?: Record<string, string>;
  cwd?: string;
  repo?: RepoRef;
  createdAt: number;
};

/**
 * The chat-to-thread map, one JSON file. cmux names a chat by the id `session/new` answered,
 * before any thread exists (the thread is made with the first prompt), so the pairing is kept
 * here until the control plane can look a thread up by a client reference (see
 * docs/composer-integration.md, "needs from v2").
 */
export class SessionStore {
  private map: Record<string, SessionRecord> = {};
  constructor(private readonly path: string) {
    this.map = this.read();
  }
  private read(): Record<string, SessionRecord> {
    try {
      if (existsSync(this.path)) return JSON.parse(readFileSync(this.path, "utf8")) as Record<string, SessionRecord>;
    } catch {}
    return {};
  }
  get(id: string): SessionRecord | undefined {
    return this.map[id] ?? (this.map = { ...this.read(), ...this.map })[id];
  }
  put(id: string, r: SessionRecord) {
    // Another bridge process (cmux may run one per chat) may have written since this one read.
    this.map = { ...this.read(), ...this.map, [id]: r };
    mkdirSync(dirname(this.path), { recursive: true });
    const tmp = `${this.path}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(this.map), { mode: 0o600 });
    renameSync(tmp, this.path);
  }
}
