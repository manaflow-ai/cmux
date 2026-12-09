import { EXIT, OpError } from "../../../packages/client/src/ops.ts";
import { StreamClient, TermSession } from "../../../packages/client/src/streams.ts";

// `cloud-ts machine shell`: an interactive terminal on a machine. It is a viewer of a terminal
// of the terminals feature: bytes travel as binary frames on the live socket, with no JSON or
// base64 on the way. At a terminal: raw mode, window resizes follow, and Enter ~ . ends it (as
// in ssh). With piped stdin the bytes are passed through and end-of-input closes the shell.

/** The live socket, open; an error when the server cannot be reached. */
export async function dial(o: { baseUrl: string; token?: string }): Promise<StreamClient> {
  const client = new StreamClient({ baseUrl: o.baseUrl, token: o.token, reconnect: false });
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<"late">((res) => (timer = setTimeout(() => res("late"), 10_000)));
  // Without reconnect a refused socket never opens; ask the server over HTTP to tell why.
  const refused = fetch(new URL("/v1/health", o.baseUrl)).then(
    () => new Promise<"late">(() => {}),
    () => "late" as const,
  );
  const r = await Promise.race([client.ready(), late, refused]);
  clearTimeout(timer);
  if (r === "late") {
    client.close();
    throw new OpError("server.unreachable", `cannot reach ${o.baseUrl}`, EXIT.unreachable);
  }
  return client;
}

export async function shell(o: { baseUrl: string; token?: string; machineId: string; quiet?: boolean }): Promise<number> {
  const client = await dial(o);
  const termId = `t_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`;
  const tty = !!process.stdin.isTTY;
  const size = () => ({ cols: process.stdout.columns || 80, rows: process.stdout.rows || 24 });

  return new Promise<number>((resolve, reject) => {
    let done = false;
    let started = false;
    const onResize = () => void session.resize(size().cols, size().rows);
    // Escape state: `~` right after a newline is held until the next byte says what it was.
    let atLineStart = true;
    let held = false;
    const onData = (chunk: Buffer) => {
      if (!tty) return session.write(chunk);
      const out: number[] = [];
      for (const b of chunk) {
        if (held) {
          held = false;
          if (b === 0x2e) {
            void session.kill().catch(() => {});
            return finish(0, "\r\ndetached\r\n");
          }
          if (b !== 0x7e) out.push(0x7e); // "~~" sends one "~"
          out.push(b);
        } else if (atLineStart && b === 0x7e) held = true;
        else out.push(b);
        atLineStart = b === 0x0d || b === 0x0a;
      }
      if (out.length) session.write(Uint8Array.from(out));
    };
    const onEnd = () => session.write(Uint8Array.of(0x04));
    const finish = (code: number, note?: string, err?: Error) => {
      if (done) return;
      done = true;
      process.stdout.off("resize", onResize);
      process.stdin.off("data", onData);
      process.stdin.off("end", onEnd);
      if (tty) process.stdin.setRawMode(false);
      process.stdin.pause();
      if (note && tty && !o.quiet) process.stderr.write(note);
      // Let a last kill request leave before the socket goes.
      setTimeout(() => client.close(), 50);
      err ? reject(err) : setTimeout(() => resolve(code), 60);
    };
    const start = () => {
      if (started) return;
      started = true;
      if (tty) {
        process.stdin.setRawMode(true);
        if (!o.quiet) process.stderr.write("connected; Enter ~ . detaches\r\n");
      }
      process.stdin.on("data", onData);
      process.stdin.on("end", onEnd);
      process.stdin.resume();
      process.stdout.on("resize", onResize);
    };
    const session = new TermSession(
      client,
      { machineId: o.machineId, termId, ...size(), create: true },
      {
        data: (bytes, ack) => void process.stdout.write(bytes, () => ack()),
        exit: (code) => finish(code ?? 0),
        state(s, detail) {
          if (s === "attached") start();
          else if (s === "disconnected") finish(EXIT.unreachable, "\r\nconnection lost\r\n");
          else if (s === "error") {
            const missing = /no such machine|not found/.test(detail ?? "");
            finish(1, undefined, new OpError(missing ? "machine.not_found" : "shell.refused", detail ?? "the terminal closed", missing ? EXIT.notFound : EXIT.failed));
          }
        },
      },
    );
  });
}
