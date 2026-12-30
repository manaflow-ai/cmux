import type { TermSeq, ToControl, TypedAt, TypedFrom } from "@cloud-ts/protocol";
import { type Control, type Subscriber, visibleTo } from "./control.ts";

/** A viewer's numbering of what it types, as far as it is one: nothing else of a client's goes along to the machine. */
const place = (n: unknown): n is number => typeof n === "number" && Number.isSafeInteger(n) && n >= 0;
const termSeq = (s: unknown): TermSeq | undefined => (Array.isArray(s) && typeof s[0] === "string" && s[0].length <= 64 && place(s[1]) ? [s[0], s[1]] : undefined);
/** As many names as one terminal remembers (`TypedOnce`). */
const ALSO_MAX = 16;
const viewerId = (w: unknown): w is string => typeof w === "string" && w.length > 0 && w.length <= 64;
function typedFrom(t: TypedFrom | undefined): TypedFrom | undefined {
  if (!t || !viewerId(t.w) || !place(t.from)) return undefined;
  const also = Array.isArray(t.also) ? t.also.slice(0, ALSO_MAX).filter(viewerId) : [];
  return { w: t.w, from: t.from, ...(t.known === true ? { known: true } : {}), ...(viewerId(t.instead) ? { instead: t.instead } : {}), ...(also.length ? { also } : {}) };
}
function typedAt(t: TypedAt | undefined): TypedAt | undefined {
  if (!t || !viewerId(t.w) || !place(t.at)) return undefined;
  return { w: t.w, at: t.at, age: place(t.age) ? t.age : 0, ...(t.again === true ? { again: true } : {}) };
}

/** Handle one client socket message. Runtime-neutral: the Bun server and the edge object both call it. */
export function handleLive(control: Control, sub: Subscriber, m: ToControl) {
  const refusal = m.op === "prompt" && typeof m.submissionId === "string" ? { threadId: m.threadId, submissionId: m.submissionId } : {};
  // Every thread op is scoped to the principal's team, and a terminal to the socket that opened it.
  const mine = (threadId: string) => {
    const t = control.getThread(threadId);
    if (t && visibleTo(sub.principal, t.teamId)) return true;
    sub.send({ op: "error", message: `no thread ${threadId}`, ...refusal });
    return false;
  };
  const myTerm = (termId: string) => control.termOwner(termId) === sub;
  switch (m.op) {
    case "sub":
      if (m.threadId === "*") return control.subscribeAll(sub);
      return control.subscribe(m.threadId, sub, m.since);
    case "unsub":
      return control.unsubscribe(m.threadId, sub);
    case "prompt":
      if (!mine(m.threadId)) return;
      return void control.prompt(m.threadId, m.text, {
        content: m.content, steer: m.steer, submissionId: m.submissionId, echoSubmissionId: true,
      }).catch((e) => sub.send({ op: "error", message: e.message, ...refusal }));
    case "cancel":
      if (!mine(m.threadId)) return;
      return control.cancel(m.threadId);
    case "permission":
      if (!mine(m.threadId)) return;
      return control.permission(m.threadId, m.requestId, m.optionId);
    case "config":
      if (!mine(m.threadId)) return;
      return void control.configure(m.threadId, m).catch((e) => sub.send({ op: "error", message: e.message }));
    case "answer":
      if (!mine(m.threadId)) return;
      return control.answer(m.threadId, m.requestId, m.action, m.content);
    case "unqueue":
      if (!mine(m.threadId)) return;
      return control.unqueue(m.threadId, m.promptId);
    case "term.open": {
      const mach = control.getMachine(m.machineId);
      if (!mach || !visibleTo(sub.principal, mach.teamId)) return sub.send({ op: "error", message: "no machine" });
      // The same person on another socket takes the terminal over: a client whose socket died opens its terminal
      // again on a new one, often before this side has seen the old socket close.
      if (!control.mayTakeTerm(m.termId, sub)) return sub.send({ op: "error", message: "terminal id taken" });
      // A chat named with it places the terminal; one the caller may not see places nothing (and says nothing).
      const chat = typeof m.threadId === "string" ? control.getThread(m.threadId) : undefined;
      return void control.termOpen(m.machineId, m.termId, m.cols, m.rows, sub, chat && visibleTo(sub.principal, chat.teamId) ? chat.id : undefined, typedFrom(m.typed), m.wake !== false, termSeq(m.has)).catch((e) => sub.send({ op: "error", message: (e as Error).message }));
    }
    case "term.input":
      if (!myTerm(m.termId)) return;
      return control.termInput(m.termId, m.data, typedAt(m.typed), m.wake !== false);
    case "term.resize":
      if (!myTerm(m.termId)) return;
      return control.termResize(m.termId, m.cols, m.rows, m.wake !== false);
    case "term.close":
      if (!myTerm(m.termId)) return;
      return control.termClose(m.termId);
    case "ext":
      return control.onClientExt(sub, m);
  }
}
