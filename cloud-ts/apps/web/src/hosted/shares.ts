import type { StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import { useCapabilities } from "../api/capabilities.ts";
import { del, get, invalidate, post, put, type Resource, type Result, useResource } from "../api/http.ts";
import { scopeTeam, scopeUser } from "../scope.ts";
import { addPending, applyAll, emptyTranscript, type Transcript } from "../transcript.ts";
import { useSession } from "./state.ts";

// Sharing one chat with one person of the team. A chat is private until its creator shares it:
// "view" reads it, "prompt" also sends messages, which run on the creator's machine as the creator.
// The server decides every time; this only asks. A shared chat is never saved in this browser.
//
//   creator    GET /v1/threads/:id/shares, PUT and DELETE /v1/threads/:id/shares/:user
//   teammate   GET /v1/shared/threads, POST /v1/shared/threads/:share/prompt, socket /v1/shared/threads/:share/live

export type Access = "view" | "prompt";
export type Share = { id: string; user: string; access: Access; createdAt: number; updatedAt: number };
export type SharedThread = Pick<ThreadInfo, "id" | "title" | "status" | "agent" | "model" | "createdAt" | "lastSeq"> & { share: { owner: string; access: Access; sharedAt: number } };
export type Member = { id: string; name: string | null };

/** The server has sharing on. Off, there is no button, no list and no request. */
export const useSharing = (): boolean => useCapabilities().data?.features.chatShares === true;

export const useShares = (thread: string, on: boolean): Resource<{ shares: Share[] }> => useResource(on ? `shares:${thread}` : null, () => get<{ shares: Share[] }>(`/v1/threads/${encodeURIComponent(thread)}/shares`), 10_000);
export const useSharedWithMe = (on: boolean): Resource<{ threads: SharedThread[]; incomplete?: boolean }> => useResource(on ? "shared" : null, () => get<{ threads: SharedThread[]; incomplete?: boolean }>("/v1/shared/threads"), 15_000);

const shareUrl = (thread: string, user: string) => `/v1/threads/${encodeURIComponent(thread)}/shares/${encodeURIComponent(user)}`;
async function changed<T>(thread: string, answer: Promise<Result<T>>): Promise<Result<T>> {
  const r = await answer;
  invalidate(`shares:${thread}`);
  return r;
}
export const shareWith = (thread: string, user: string, access: Access) => changed(thread, put<{ share: Share }>(shareUrl(thread, user), { access }));
export const stopSharing = (thread: string, user: string) => changed(thread, del<{ ok: boolean }>(shareUrl(thread, user)));

/** The people of this team (`more`: the list is cut), and a name for each: the id where there is no name. */
export function useMembers(on: boolean): Resource<{ members: Member[]; more: boolean }> & { nameOf(user: string): string } {
  const { account, team } = useSession();
  const r = useResource(on ? "members" : null, () => get<{ members: Member[]; more: boolean }>(`/auth/members?team=${encodeURIComponent(team)}`), 60_000);
  return { ...r, nameOf: (user) => (user === account.user.id ? "You" : (r.data?.members.find((m) => m.id === user)?.name || user)) };
}

export type SharedState =
  | "opening"
  | "open"
  | "closed"
  /** The creator stopped sharing, or the chat is gone. */
  | "ended"
  /** This person is no longer in the team. */
  | "left"
  /** The team asks for its own sign-in again (SSO). The rest of the page may still work. */
  | "sign-in";

type Said =
  | { op: "snapshot"; thread: SharedThread; events: StoredEvent[] }
  | { op: "event"; e: StoredEvent }
  | { op: "thread"; thread: SharedThread }
  | { op: "pong" }
  | { op: "error"; message: string };

const ENDED = 4404;
/** This person left the team, or the chat's creator did: the socket does not say which. */
const SOMEBODY_LEFT = 4403;
/** A team's SSO that ran out. It is a 403: a 401 ends the page's whole session (main.tsx). */
export const SIGN_IN_AGAIN = "not_signed_in";
/** A 403 that says this person is not in the team, or has no role in it that opens a chat. */
const NOT_IN_TEAM = ["cloud_team_switching", "auth.forbidden"];
const PING_MS = 30_000;
/** Two pings without an answer: the network went away without a word. */
const QUIET_MS = 75_000;

/** A chat somebody shared with this person, live, in memory only. */
export class SharedChat {
  thread: SharedThread | null = null;
  state: SharedState = "opening";
  loaded = false;
  readonly transcript: Transcript = emptyTranscript();
  private ws: WebSocket | null = null;
  private closes = 0;
  private heard = 0;
  private timer: ReturnType<typeof setTimeout> | undefined;
  private readonly ping: ReturnType<typeof setInterval>;
  private done = false;

  constructor(
    readonly share: string,
    private readonly origin: string,
    private readonly changed: () => void,
    private readonly retryMs: (closes: number) => number,
  ) {
    this.dial();
    this.ping = setInterval(() => {
      if (this.state !== "open") return;
      if (Date.now() - this.heard > QUIET_MS) this.drop();
      else this.ws?.send('{"op":"ping"}');
    }, PING_MS);
  }

  private get path() {
    return `/v1/shared/threads/${encodeURIComponent(this.share)}`;
  }

  private set(state: SharedState) {
    this.state = state;
    if (!this.done) this.changed();
  }

  private dial() {
    const url = new URL(`${this.origin.replace(/^http/, "ws")}${this.path}/live`);
    url.searchParams.set("since", String(this.transcript.lastSeq));
    const team = scopeTeam();
    if (team) url.searchParams.set("team", team);
    const user = scopeUser();
    if (user) url.searchParams.set("as", user);
    const ws = new WebSocket(url);
    this.ws = ws;
    let opened = false;
    ws.onopen = () => {
      if (this.ws !== ws) return;
      opened = true;
      this.heard = Date.now();
      this.set("open");
    };
    ws.onmessage = (e) => {
      if (this.ws !== ws) return;
      this.heard = Date.now();
      this.closes = 0;
      this.receive(JSON.parse(String(e.data)) as Said);
    };
    ws.onclose = (e) => {
      if (this.ws === ws) void this.lost(e.code, opened);
    };
  }

  private receive(m: Said) {
    if (m.op === "snapshot" || m.op === "event") applyAll(this.transcript, m.op === "event" ? [m.e] : m.events);
    if (m.op === "snapshot" || m.op === "thread") this.thread = m.thread;
    if (m.op === "snapshot") this.loaded = true;
    if (m.op !== "pong") this.changed();
  }

  /** Takes a socket that went quiet as closed: its own close event may be minutes away. */
  private drop() {
    const ws = this.ws;
    this.ws = null;
    ws?.close();
    void this.lost(0, true);
  }

  private async lost(code: number, opened: boolean) {
    this.ws = null;
    if (code === ENDED) return this.stop("ended");
    this.set("closed");
    if (!opened || code === SOMEBODY_LEFT) {
      // A browser does not say why a socket was refused. The same share over HTTP does.
      const r = await get(this.path);
      if (this.done) return;
      if (!r.ok && r.status === 404) return this.stop("ended");
      if (!r.ok && r.code === SIGN_IN_AGAIN) return this.stop("sign-in");
      if (!r.ok && r.status === 403 && NOT_IN_TEAM.includes(r.code ?? "")) return this.stop("left");
    }
    this.timer = setTimeout(() => this.dial(), this.retryMs(++this.closes));
  }

  private stop(state: SharedState) {
    this.close();
    // What was shared goes from the screen with the share.
    this.thread = null;
    Object.assign(this.transcript, emptyTranscript());
    this.state = state;
    this.changed();
  }

  /** Sends a message to the creator's agent. Returns what went wrong, if anything did. */
  async prompt(text: string): Promise<{ error: string; code?: string } | undefined> {
    addPending(this.transcript, text);
    const sent = this.transcript.items.at(-1)!;
    this.changed();
    const r = await post(`${this.path}/prompt`, { text });
    if (r.ok) return undefined;
    const at = this.transcript.items.findIndex((i) => i.key === sent.key && i.k === "user" && i.pending);
    if (at >= 0) {
      this.transcript.items.splice(at, 1);
      for (const [id, i] of this.transcript.tools) if (i > at) this.transcript.tools.set(id, i - 1);
    }
    if (!this.done && r.code === SIGN_IN_AGAIN) this.stop("sign-in");
    else if (!this.done) this.changed();
    return { error: r.error, code: r.code };
  }

  close() {
    this.done = true;
    clearTimeout(this.timer);
    clearInterval(this.ping);
    const ws = this.ws;
    this.ws = null;
    ws?.close();
  }
}
