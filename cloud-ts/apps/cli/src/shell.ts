import type { FromControl, ToControl } from "@cloud-ts/protocol";
import { EXIT, OpError } from "../../../packages/client/src/ops.ts";

// `cloud-ts machine shell`: an interactive terminal on a machine over the live socket. At a
// terminal: raw mode, window resizes follow, and Enter ~ . detaches (as in ssh). With piped
// stdin the bytes are passed through and end-of-input closes the shell.

export async function shell(o: { baseUrl: string; token?: string; machineId: string; quiet?: boolean }): Promise<number> {
  const u = new URL("/v1/live", o.baseUrl.replace(/^http/, "ws"));
  if (o.token) u.searchParams.set("token", o.token);
  const termId = `t_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`;
  const tty = !!process.stdin.isTTY;
  const size = () => ({ cols: process.stdout.columns || 80, rows: process.stdout.rows || 24 });
  const ws = new WebSocket(u);
  const send = (m: ToControl) => ws.readyState === WebSocket.OPEN && ws.send(JSON.stringify(m));
  const b64 = (d: Uint8Array) => Buffer.from(d).toString("base64");

  return new Promise<number>((resolve, reject) => {
    let done = false;
    const onResize = () => send({ op: "term.resize", termId, ...size() });
    // Escape state: `~` right after a newline is held until the next byte says what it was.
    let atLineStart = true;
    let held = false;
    const onData = (chunk: Buffer) => {
      if (!tty) return void send({ op: "term.input", termId, data: b64(chunk) });
      const out: number[] = [];
      for (const b of chunk) {
        if (held) {
          held = false;
          if (b === 0x2e) {
            send({ op: "term.close", termId });
            return finish(0, "\r\ndetached\r\n");
          }
          if (b !== 0x7e) out.push(0x7e); // "~~" sends one "~"
          out.push(b);
        } else if (atLineStart && b === 0x7e) held = true;
        else out.push(b);
        atLineStart = b === 0x0d || b === 0x0a;
      }
      if (out.length) send({ op: "term.input", termId, data: b64(Uint8Array.from(out)) });
    };
    const onEnd = () => send({ op: "term.input", termId, data: b64(Uint8Array.of(0x04)) });
    const finish = (code: number, note?: string, err?: Error) => {
      if (done) return;
      done = true;
      process.stdout.off("resize", onResize);
      process.stdin.off("data", onData);
      process.stdin.off("end", onEnd);
      if (tty) process.stdin.setRawMode(false);
      process.stdin.pause();
      if (note && tty && !o.quiet) process.stderr.write(note);
      ws.close();
      err ? reject(err) : resolve(code);
    };

    ws.onopen = () => {
      send({ op: "term.open", machineId: o.machineId, termId, ...size() });
      if (tty) {
        process.stdin.setRawMode(true);
        if (!o.quiet) process.stderr.write("connected; Enter ~ . detaches\r\n");
      }
      process.stdin.on("data", onData);
      process.stdin.on("end", onEnd);
      process.stdin.resume();
      process.stdout.on("resize", onResize);
    };
    ws.onmessage = (e) => {
      const m = JSON.parse(String(e.data)) as FromControl;
      if (m.op === "term.data" && m.termId === termId) process.stdout.write(Buffer.from(m.data, "base64"));
      else if (m.op === "term.exit" && m.termId === termId) finish(m.code ?? 0);
      else if (m.op === "error") finish(1, undefined, new OpError("shell.refused", m.message, m.message === "no machine" ? EXIT.notFound : EXIT.failed));
    };
    ws.onerror = () => finish(1, undefined, new OpError("server.unreachable", `cannot reach ${o.baseUrl}`, EXIT.unreachable));
    ws.onclose = () => finish(EXIT.unreachable, "\r\nconnection lost\r\n");
  });
}
