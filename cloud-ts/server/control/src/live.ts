import type { ToControl } from "@cloud-ts/protocol";
import type { Control, Subscriber } from "./control.ts";

/** Handle one client socket message. Runtime-neutral: the Bun server and the edge object both call it. */
export function handleLive(control: Control, sub: Subscriber, m: ToControl) {
  switch (m.op) {
    case "sub":
      if (m.threadId === "*") return control.subscribeAll(sub);
      return control.subscribe(m.threadId, sub, m.since);
    case "unsub":
      return control.unsubscribe(m.threadId, sub);
    case "prompt":
      return void control.prompt(m.threadId, m.text).catch((e) => sub.send({ op: "error", message: e.message }));
    case "cancel":
      return control.cancel(m.threadId);
    case "permission":
      return control.permission(m.threadId, m.requestId, m.optionId);
    case "term.open": {
      const mach = control.getMachine(m.machineId);
      if (!mach || (sub.principal && mach.teamId && mach.teamId !== sub.principal.teamId)) return sub.send({ op: "error", message: "no machine" });
      return void control.termOpen(m.machineId, m.termId, m.cols, m.rows, sub);
    }
    case "term.input":
      return control.termInput(m.termId, m.data);
    case "term.resize":
      return control.termResize(m.termId, m.cols, m.rows);
    case "term.close":
      return control.termClose(m.termId);
    case "ext":
      return control.onClientExt(sub, m);
  }
}
