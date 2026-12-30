import {
  documentSessionListStore,
  SessionListStore,
  LIST_MAX_WANTS,
  type SessionListBatch,
  type SessionListKey,
} from "./store";
import { receiveSessionList, addSessionListHost, removeSessionListHost } from "./receiver";
import { chatRowsNamer } from "../rows/host";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

export type SessionListPost = (method: string, params: Record<string, unknown>) => Promise<unknown>;
export type SessionListOpen = { sid: string } | { fallen: string };
export type SessionListResult = { ok: true } | { ok: false; code: string };
export type SessionListPageRequest = {
  kind: "older" | "family" | "forks" | "folder";
  key?: SessionListKey;
  folder?: string;
  cold?: boolean;
};

export const SESSION_LIST_OFF = "list.off";
export const SESSION_LIST_LOST = "list.lost";
export const SESSION_LIST_LATE = "list.late";
export const SESSION_LIST_OPEN_MS = 250;

export const sessionListNamer = chatRowsNamer;

function refusalCode(error: unknown): string {
  const known = error as { code?: unknown; details?: { protocol?: unknown } } | null;
  if (
    known?.details?.protocol === "cmux.protocol.unknown_op" ||
    known?.code === "unsupported" ||
    known?.code === "list.unsupported"
  )
    return SESSION_LIST_OFF;
  if (typeof known?.code === "string" && known.code) return known.code;
  return SESSION_LIST_LOST;
}

const NOOP = () => {};
const OK_RESULT: SessionListResult = { ok: true };
const toOk = (): SessionListResult => OK_RESULT;
const toFailure = (error: unknown): SessionListResult => ({ ok: false, code: refusalCode(error) });

function pageParams(
  sid: string,
  request: Record<string, unknown>,
  kind: SessionListPageRequest["kind"],
): Record<string, unknown> {
  const params: Record<string, unknown> = { sid, kind };
  if (request.key && typeof request.key === "object") params.key = request.key;
  if (typeof request.folder === "string") params.folder = request.folder;
  if (typeof request.cold === "boolean") params.cold = request.cold;
  return params;
}

function validPageRequest(
  request: Record<string, unknown>,
  fallbackKind: string,
): SessionListPageRequest["kind"] | null {
  for (const field in request) {
    if (
      Object.prototype.hasOwnProperty.call(request, field) &&
      field !== "kind" &&
      field !== "key" &&
      field !== "folder" &&
      field !== "cold"
    ) {
      return null;
    }
  }
  const requested = request.kind === undefined ? fallbackKind : request.kind;
  if (requested !== "older" && requested !== "family" && requested !== "forks" && requested !== "folder") return null;
  return requested;
}

export class SessionListHost {
  readonly store: SessionListStore;
  private readonly post: SessionListPost;
  private readonly name: () => string;
  private readonly openSids = new Set<string>();
  answerMs = SESSION_LIST_OPEN_MS;

  constructor(post: SessionListPost, store = documentSessionListStore, name = sessionListNamer()) {
    this.post = post;
    this.store = store;
    this.name = name;
    addSessionListHost(this, post);
  }

  async open(view: "live" | "all" | "folders" = "all"): Promise<SessionListOpen> {
    const sid = this.name();
    this.store.open(sid);
    const start = Date.now();
    const waitMs = this.answerMs;
    let done = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: () => void = NOOP;
    const late = new Promise<typeof SESSION_LIST_LATE>((resolve) => {
      const finish = () => {
        if (done) return;
        done = true;
        timer = undefined;
        unsubscribe();
        resolve(SESSION_LIST_LATE);
      };
      const arm = (now = Date.now()) => {
        if (done || timer !== undefined || isPageHidden()) return;
        const remaining = Math.max(0, waitMs - Math.max(0, now - start));
        if (remaining === 0) {
          finish();
          return;
        }
        // timeout: bound list.open wait to SESSION_LIST_OPEN_MS before falling back (hibernates while hidden)
        timer = setTimeout(() => {
          timer = undefined;
          if (!done && !isPageHidden()) finish();
        }, remaining);
      };
      arm(start);
      if (!done) {
        unsubscribe = onPageVisibilityChange((hidden) => {
          if (hidden) {
            if (timer !== undefined) {
              clearTimeout(timer);
              timer = undefined;
            }
            return;
          }
          arm();
        });
      }
    });
    try {
      const reply = await Promise.race([this.post("list.open", { sid, view }), late]);
      if (reply === SESSION_LIST_LATE) {
        this.close(sid);
        return { fallen: SESSION_LIST_LATE };
      }
      if ((reply as { sid?: unknown } | null)?.sid !== sid) {
        this.close(sid);
        return { fallen: SESSION_LIST_OFF };
      }
      this.openSids.add(sid);
      return { sid };
    } catch (error) {
      this.store.close(sid);
      return { fallen: refusalCode(error) };
    } finally {
      done = true;
      unsubscribe();
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    }
  }

  close(sid: string): void {
    this.openSids.delete(sid);
    this.store.close(sid);
    void this.post("list.close", { sid }).catch(NOOP);
  }

  want(sid: string, keys: readonly SessionListKey[]): Promise<SessionListResult> {
    if (keys.length > LIST_MAX_WANTS || !this.store.has(sid)) return Promise.resolve({ ok: false, code: "list.limit" });
    return this.post("list.want", { sid, keys }).then(toOk, toFailure);
  }

  unwant(sid: string, keys: readonly SessionListKey[]): Promise<SessionListResult> {
    if (keys.length > LIST_MAX_WANTS || !this.store.has(sid)) return Promise.resolve({ ok: false, code: "list.limit" });
    return this.post("list.unwant", { sid, keys }).then(toOk, toFailure);
  }

  visible(shown: boolean): Promise<SessionListResult> {
    return this.post("list.visible", { shown }).then(toOk, toFailure);
  }

  /** Starts a page operation; wire continuation and question ids never enter this request. */
  page(sid: string, request: Record<string, unknown>, kind = "all"): Promise<string | SessionListResult> {
    const requestedKind = validPageRequest(request, kind);
    if (!requestedKind) return Promise.resolve({ ok: false, code: "list.request" });
    if (!this.store.has(sid)) return Promise.resolve({ ok: false, code: "list.sid" });
    const allowedKind = requestedKind;
    const id = this.name();
    try {
      this.store.questionAsked(sid, id, allowedKind);
    } catch {
      return Promise.resolve({ ok: false, code: "list.busy" });
    }
    return this.post("list.page", pageParams(sid, request, allowedKind)).then(
      (reply) => {
        const remote = typeof (reply as { id?: unknown })?.id === "string" ? (reply as { id: string }).id : id;
        this.store.renameQuestion(sid, id, remote);
        this.store.commit(sid);
        return remote;
      },
      (error) => {
        this.store.apply({ kind: "error", sid, id, code: refusalCode(error) });
        this.store.commit(sid);
        return { ok: false, code: refusalCode(error) };
      },
    );
  }

  next(sid: string, id: string): Promise<SessionListResult> {
    if (!this.store.has(sid)) return Promise.resolve({ ok: false, code: "list.sid" });
    return this.post("list.next", { sid, id }).then(toOk, toFailure);
  }

  closeQuestion(sid: string, id: string): Promise<SessionListResult> {
    if (!this.store.has(sid) || !this.store.closeQuestion(sid, id))
      return Promise.resolve({ ok: false, code: "list.sid" });
    return this.post("list.close", { sid, id }).then(toOk, toFailure);
  }

  receive(event: SessionListBatch): void {
    receiveSessionList(event);
  }

  dispose(): void {
    for (const sid of this.openSids) this.close(sid);
    removeSessionListHost(this);
  }
}
