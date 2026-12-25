import { rmSync } from "node:fs";
import { homedir, hostname } from "node:os";
import { basename, join } from "node:path";
import type { AgentKind, MachineSize, ThreadInfo } from "@cloud-ts/protocol";
import type {
  BackBeginResponse,
  MoveAction,
  MoveActionNotice,
  MoveChat,
  MoveChatNotice,
  MoveManifest,
  MovePolicy,
  PresenceRequest,
  PresenceResponse,
  ReadyRequest,
  ReadyResponse,
  RegisterChatRequest,
  ToCloudRequest,
  ToCloudResponse,
} from "@cloud-ts/protocol/ext/move";
import { MOVE_NS } from "@cloud-ts/protocol/ext/move";
import type { ModelCredentials } from "@cloud-ts/protocol/ext/model-route";
import type { CloudClient, LiveSocket } from "./index.ts";
import { CloudError } from "./index.ts";
import type { BlobIO } from "./move-git.ts";
import {
  MoveError,
  applySnapshot,
  downloadFile,
  findTranscript,
  haves,
  makeBundle,
  markSynced,
  repoRoot,
  restoreTranscript,
  scratchDir,
  snapshot,
  uploadFile,
  uploadTranscript,
} from "./move-git.ts";

// The local half of Move to Cloud / Bring Back / AutoCloud, for the person's computer. It runs
// git in the chat's folder and reads or writes the harness's transcript, so it needs a
// Node-compatible runtime with `git` on PATH (unlike index.ts, which also runs in a browser).
//
//   const { thread } = await moveToCloud(client, { cwd, agent: "claude", agentSessionId });
//   …the chat continues on the machine…
//   await bringBack(client, thread.id);   // the folder and the transcript are local again

export { MoveError } from "./move-git.ts";
export type { MoveAction, MoveChat, MovePolicy } from "@cloud-ts/protocol/ext/move";

/** A harness session on this computer. */
export type LocalSession = {
  cwd: string;
  agent: AgentKind;
  /** The harness's own session id (Claude Code's session id, Codex's rollout id). */
  agentSessionId: string;
  title?: string;
  /** Where the harness keeps its files; default the person's home. */
  home?: string;
  /** Names this computer; default its host name. */
  hostId?: string;
};

/** Runs `work` as the named step of a move; the caller times it (a move's per-step times). */
export type MoveStep = <T>(name: string, work: () => Promise<T>) => Promise<T>;
const direct: MoveStep = (_name, work) => work();

export type MoveToCloudOpts = {
  /** Names each stage of the move, for whoever times it. */
  step?: MoveStep;
  /** false: only store a copy Cloud can take over from if this computer goes away (a checkpoint). */
  activate?: boolean;
  size?: MachineSize;
  machineId?: string;
  model?: string;
  /** Sent once the session is loaded in Cloud, e.g. to continue a turn that was cut. */
  prompt?: string;
  home?: string;
  hostId?: string;
  /** The person's model login for the chat's agent, sent with the move as a start sends it. */
  credentials?: ModelCredentials;
  /** Called with the chat right before Cloud is asked to take it: from here on Cloud may have it. */
  asking?: (chat: MoveChat) => void;
  /** When Cloud's answer is lost: the waits (ms) before each time it is asked where the chat is. */
  askAgain?: number[];
};

export type MoveToCloudResult = {
  chat: MoveChat;
  thread: ThreadInfo | null;
  /** Untracked files left on this computer (they look like secrets, or are too big). */
  skipped: string[];
  /** Bytes of the bundle sent; 0 when Cloud already had every commit. */
  bundleBytes: number;
};

export type BringBackOpts = {
  /** Names each stage of the move, for whoever times it. */
  step?: MoveStep;
  cwd?: string;
  home?: string;
  /** Apply even when the folder changed since the chat left (the old state is kept under a backup ref). */
  force?: boolean;
  /** Stop a running turn instead of refusing. */
  interrupt?: boolean;
  /** The chat as Cloud answered it just now (the policy call the move makes first): no second read. */
  chat?: MoveChat;
};

export type BringBackResult = {
  chat: MoveChat;
  /** A commit with the folder as it was before, when it differed; see `git log <ref>`. */
  backupRef: string | null;
  /** Transcript files written for the local harness. */
  transcript: string[];
  agentSessionId: string;
  cwd: string;
};

export function blobs(client: CloudClient): BlobIO {
  // As every other call goes (`client.raw`): with the team and the build space beside the token. Sent with the
  // token alone, a chunk was refused (401) by a backend that tells a dev build's account by its build space,
  // and no folder was ever copied there.
  const sent = (what: string, r: Promise<Response>) =>
    r.catch((e) => {
      throw e instanceof CloudError ? new CloudError(e.status, `chunk ${what} failed (${e.status}${e.message ? `: ${e.message}` : ""})`, e.noRoute, e.refusal) : e;
    });
  return {
    missing: (shas) => client.call<{ missing: string[] }>("POST", "/v1/move/blobs/missing", { shas }).then((r) => r.missing),
    async put(sha, data) {
      await sent("upload", client.raw("PUT", `/v1/move/blobs/${sha}`, data));
    },
    async get(sha) {
      return new Uint8Array(await (await sent("download", client.raw("GET", `/v1/move/blobs/${sha}`))).arrayBuffer());
    },
  };
}

const ASK_AGAIN = [0, 1_000, 2_000, 4_000, 8_000, 15_000];

/** Where Cloud says a chat runs. "unclear" is never a no: no answer, an error, or a chat it may be starting. */
export type Whereabouts = { place: "cloud"; chat: MoveChat & { threadId: string } } | { place: "local"; chat: MoveChat } | { place: "unclear"; why: string };

/**
 * Asks Cloud where a chat runs. Only its own clear word counts: in Cloud with a thread, or here with no move of it
 * running and no turn in its thread. A 404 is unclear too: another account's login reads the same.
 */
export async function whereabouts(client: CloudClient, id: string): Promise<Whereabouts> {
  try {
    const { chat, action } = await getChat(client, id);
    if (chat.place === "cloud" && chat.threadId) return { place: "cloud", chat: { ...chat, threadId: chat.threadId } };
    if (chat.place !== "local") return { place: "unclear", why: "Cloud names no thread for it" };
    if (action.reason === "a move is running") return { place: "unclear", why: action.reason };
    // Cloud makes the thread first and says "cloud" last: one that is at work may be this chat.
    if (chat.threadId) {
      const thread = await client.thread(chat.threadId).catch((e) => {
        if (e instanceof CloudError && e.status === 404 && !e.noRoute) return undefined;
        throw e;
      });
      if (thread && (thread.status === "starting" || thread.status === "working")) return { place: "unclear", why: "its thread in Cloud is at work" };
    }
    return { place: "local", chat };
  } catch (e) {
    return { place: "unclear", why: (e as Error).message };
  }
}

/** Cloud itself turned the move down before it began: a refusal in its words, not one about a chat it has or takes now. */
const turnedDown = (e: unknown): boolean => e instanceof CloudError && [400, 401, 402, 403, 404, 413, 422].includes(e.status);

/** Tell Cloud about a local chat (idempotent), e.g. to set its policy before any move. */
export function registerChat(client: CloudClient, s: LocalSession, policy?: MovePolicy) {
  const body: RegisterChatRequest = { agent: s.agent, agentSessionId: s.agentSessionId, title: s.title, policy, localCwd: s.cwd, hostId: s.hostId ?? hostname() };
  return client.call<{ chat: MoveChat; action: MoveAction }>("POST", "/v1/move/chats", body);
}

/** A chat by its id or its thread's id, with what the client should do for it now. */
export function getChat(client: CloudClient, id: string) {
  return client.call<{ chat: MoveChat; action: MoveAction }>("GET", `/v1/move/chats/${id}`);
}

export function listChats(client: CloudClient) {
  return client.call<{ chats: MoveChat[] }>("GET", "/v1/move/chats").then((r) => r.chats);
}

/** here: runs on this computer. auto: here while it is awake, in Cloud while it is away. cloud: stays in Cloud. */
export function setPolicy(client: CloudClient, id: string, policy: MovePolicy) {
  return client.call<{ chat: MoveChat; action: MoveAction }>("PUT", `/v1/move/chats/${id}/policy`, { policy });
}

/** Probe the target Cloud machine and harness before the local harness is stopped. */
export async function readyForMove(client: CloudClient, target: LocalSession | string, o: { size?: MachineSize; machineId?: string } = {}): Promise<ReadyResponse> {
  const { chat, s } = await resolveLocal(client, target, o);
  const body: ReadyRequest = { agent: s.agent, size: o.size, machineId: o.machineId };
  return client.call<ReadyResponse>("POST", `/v1/move/chats/${chat.id}/ready`, body);
}

async function resolveLocal(client: CloudClient, target: LocalSession | string, o: { home?: string; hostId?: string }): Promise<{ chat: MoveChat; s: LocalSession }> {
  if (typeof target !== "string") return { chat: (await registerChat(client, { ...target, hostId: target.hostId ?? o.hostId })).chat, s: target };
  const { chat } = await getChat(client, target);
  if (!chat.localCwd) throw new MoveError("not_a_repo", "Cloud does not know this chat's folder on this computer; pass the local session");
  return { chat, s: { cwd: chat.localCwd, agent: chat.agent, agentSessionId: chat.agentSessionId, title: chat.title, home: o.home, hostId: chat.hostId ?? undefined } };
}

/**
 * Move a local chat to Cloud: the branch, the staged and unstaged changes, the untracked files
 * .gitignore lets through and the harness transcript go up, a machine restores them and
 * resumes the same harness session. The folder on this computer is not changed. A repeat move
 * sends only what Cloud lacks. Stop the local harness for this session before calling, and
 * leave it stopped once this resolves.
 *
 * `target` is a local session, or the id of a chat or thread that has been in Cloud before.
 */
export async function moveToCloud(client: CloudClient, target: LocalSession | string, o: MoveToCloudOpts = {}): Promise<MoveToCloudResult> {
  const step = o.step ?? direct;
  const { chat, s } = await step("register", () => resolveLocal(client, target, o));
  const home = s.home ?? o.home ?? homedir();
  const io = blobs(client);
  const files = findTranscript(s.agent, home, s.cwd, s.agentSessionId);
  if (!files.length) throw new MoveError("no_transcript", `no ${s.agent} transcript for session ${s.agentSessionId} under ${home}`);
  // The harness is stopped, so the transcript is final: it goes up while the folder is snapshotted, bundled
  // and sent (the two share nothing but the connection).
  const transcriptUp = step("upload_transcript", () => uploadTranscript(io, files));
  transcriptUp.catch(() => {});
  const tmp = scratchDir();
  try {
    // Cloud's answer about what it has does not depend on the snapshot, so they run together.
    const [snap, remote] = await Promise.all([
      step("snapshot", () => snapshot(s.cwd)),
      step("haves", () => client.call<{ haves: string[] }>("POST", `/v1/move/chats/${chat.id}/haves`, {})),
    ]);
    const bundlePath = await step("bundle", () => makeBundle(snap, remote.haves, join(tmp, "out.bundle")));
    const bundle = bundlePath ? await step("upload_folder", () => uploadFile(io, bundlePath)) : null;
    const transcript = await transcriptUp;
    const { root, subdir, ...g } = snap;
    const manifest: MoveManifest = { v: 1, agent: s.agent, agentSessionId: s.agentSessionId, repoName: basename(root), subdir, git: { ...g, bundle }, transcript };
    const body: ToCloudRequest = {
      manifest,
      activate: o.activate,
      size: o.size,
      machineId: o.machineId,
      model: o.model,
      prompt: o.prompt,
      localCwd: s.cwd,
      hostId: s.hostId ?? o.hostId ?? hostname(),
      ...(o.credentials && o.activate !== false ? { credentials: o.credentials } : {}),
    };
    // A chat that was in Cloud before goes on in its thread: the thread gets the login again first, the way a
    // client replaces one (a control plane that restarted holds none). A backend with no model route has no such call.
    if (o.credentials && o.activate !== false && chat.threadId)
      await step("login", () => client.call("PUT", `/v1/model-route/threads/${chat.threadId}/credentials`, o.credentials).catch(() => undefined));
    if (o.activate !== false) o.asking?.(chat);
    const r = await step("to_cloud", () =>
      client.call<ToCloudResponse>("POST", `/v1/move/chats/${chat.id}/to-cloud`, body).catch(async (e) => {
        // The answer can be lost after Cloud took the chat over. Then the move is done: the caller would start the
        // local harness again, and the chat would go on in both places (bringBack asks the same way).
        if (o.activate === false || turnedDown(e)) throw e;
        let now: Whereabouts = { place: "unclear", why: (e as Error).message };
        for (const wait of o.askAgain ?? ASK_AGAIN) {
          if (wait) await new Promise((r) => setTimeout(r, wait));
          now = await whereabouts(client, chat.id);
          if (now.place !== "unclear") break;
        }
        if (now.place === "local") throw e;
        if (now.place === "unclear") throw new MoveError("unclear", `Cloud has not said whether it has this chat now (${now.why}). It is held here and Cloud is asked again until it says`);
        return { chat: now.chat, thread: await client.thread(now.chat.threadId) } satisfies ToCloudResponse;
      }),
    );
    // What went up is now the state both sides share: the base of the next move either way.
    if (r.thread) await markSynced(root, snap);
    return { chat: r.chat, thread: r.thread, skipped: snap.skipped, bundleBytes: bundle?.size ?? 0 };
  } finally {
    // Never leave the transcript upload running after the move's answer (a failed move resumes the local harness).
    await transcriptUp.catch(() => {});
    rmSync(tmp, { recursive: true, force: true });
  }
}

/** Store a copy of a local chat without moving it, so Cloud can take over if this computer goes away. */
export function checkpoint(client: CloudClient, s: LocalSession, o: Omit<MoveToCloudOpts, "activate"> = {}) {
  return moveToCloud(client, s, { ...o, activate: false });
}

/**
 * Bring a chat back from Cloud: the machine's branch, changes and untracked files replace the
 * local folder's, the transcript lands where the local harness reads it, and the machine's
 * session stops. Afterwards resume the harness locally with `agentSessionId` in `cwd`.
 *
 * Refuses with MoveError "conflict" (nothing changed) when the local folder is not as the
 * chat left it, unless `force`. The previous local state is kept under a backup ref.
 */
export async function bringBack(client: CloudClient, id: string, o: BringBackOpts = {}): Promise<BringBackResult> {
  const step = o.step ?? direct;
  const chat = o.chat ?? (await step("register", () => getChat(client, id))).chat;
  const cwd = o.cwd ?? chat.localCwd;
  if (!cwd) throw new MoveError("not_a_repo", "Cloud does not know this chat's folder on this computer; pass cwd");
  const home = o.home ?? homedir();
  const { root } = await repoRoot(cwd);
  const io = blobs(client);
  for (let attempt = 0; ; attempt++) {
    const begin = await step("begin", async () => client.call<BackBeginResponse>("POST", `/v1/move/chats/${chat.id}/back/begin`, { haves: await haves(root), interrupt: o.interrupt }));
    const m = begin.manifest;
    const tmp = scratchDir();
    let backupRef: string | null = null;
    let transcript: string[] = [];
    try {
      let bundle: string | null = null;
      if (m.git.bundle) await step("download_folder", () => downloadFile(io, m.git.bundle!, (bundle = join(tmp, "in.bundle"))));
      backupRef = (await step("apply_folder", () => applySnapshot(root, m.git, bundle, { force: o.force }))).backupRef;
      transcript = await step("restore_transcript", () => restoreTranscript(io, m.agent, home, cwd, m.transcript));
    } catch (e) {
      await client.call("POST", `/v1/move/chats/${chat.id}/back/abort`, { transferId: begin.transferId }).catch(() => {});
      throw e;
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
    try {
      const done = await step("commit", () => client.call<{ chat: MoveChat }>("POST", `/v1/move/chats/${chat.id}/back/commit`, { transferId: begin.transferId }));
      return { chat: done.chat, backupRef, transcript, agentSessionId: m.agentSessionId, cwd };
    } catch (e) {
      // The chat went on in Cloud while the copy travelled: fetch the newer state once more.
      // What was just applied is the synced state, so the second apply is clean.
      if (e instanceof CloudError && e.status === 409 && attempt === 0 && /went on in Cloud/.test(e.message)) continue;
      // Another mover of this chat (AutoCloud's handoff on a waking computer, or a second move) brought
      // it here first: its begin replaced this copy ("no such copy to finish") or its commit already
      // landed it ("does not run in Cloud"); chat move readback runs 49103734711 and 49142754637. The
      // chat runs here, which is what this move asked for.
      if (e instanceof CloudError && e.status === 409) {
        const now = await getChat(client, chat.id).catch(() => null);
        if (now?.chat.place === "local") return { chat: now.chat, backupRef, transcript, agentSessionId: m.agentSessionId, cwd };
      }
      throw e;
    }
  }
}

/**
 * Report this computer's state (call it every `renewMs`, and with "sleeping" right before
 * sleep). The answer lists what to do now for each chat: move_to_cloud, bring_back,
 * wait_turn_end, or stop_local (Cloud took the chat over while this computer was away).
 */
export function presence(client: CloudClient, req: PresenceRequest) {
  return client.call<PresenceResponse>("POST", "/v1/move/presence", req);
}

/**
 * Report presence and carry out the moves it asks for. `sessions` are the chats running on
 * this computer; `stopLocal` must stop a session's local harness (it is called before a chat
 * moves to Cloud, and when Cloud already took it over).
 */
export async function handoff(
  client: CloudClient,
  a: { hostId: string; state: "awake" | "sleeping"; sessions: (LocalSession & { chatId: string; working?: boolean })[]; stopLocal(chatId: string): void | Promise<void>; home?: string },
): Promise<{ action: MoveAction; error?: string }[]> {
  const r = await presence(client, { hostId: a.hostId, state: a.state, chats: a.sessions.map((s) => ({ id: s.chatId, working: s.working })) });
  const out: { action: MoveAction; error?: string }[] = [];
  for (const action of r.actions) {
    try {
      const s = a.sessions.find((x) => x.chatId === action.chatId);
      if (action.action === "stop_local") await a.stopLocal(action.chatId);
      else if (action.action === "move_to_cloud" && s) {
        // Probe first, then freeze the local harness and transfer the final snapshot to that machine.
        const ready = await readyForMove(client, { ...s, hostId: a.hostId }, {});
        await a.stopLocal(action.chatId);
        await moveToCloud(client, { ...s, hostId: a.hostId }, { machineId: ready.machineId, home: a.home, prompt: s.working ? "Continue." : undefined });
      } else if (action.action === "bring_back") await bringBack(client, action.chatId, { home: a.home });
      out.push({ action });
    } catch (e) {
      out.push({ action, error: (e as Error).message });
    }
  }
  return out;
}

/**
 * Ask for live notices about the person's chats on this socket: a changed record, or something
 * to do now (a turn ended in Cloud and the chat should come home). Ask again after a reconnect.
 */
export function watchMoves(live: LiveSocket): Promise<unknown> {
  return live.ext(MOVE_NS, "watch");
}

/** Route a live message to callbacks; call it from the onMessage of a socket that watches. */
export function onMoveMessage(m: { op: string; ns?: string; type?: string; body?: unknown }, on: { chat?(n: MoveChatNotice): void; action?(n: MoveActionNotice): void }) {
  if (m.op !== "ext" || m.ns !== MOVE_NS) return false;
  if (m.type === "chat") on.chat?.(m.body as MoveChatNotice);
  else if (m.type === "action") on.action?.(m.body as MoveActionNotice);
  return true;
}
