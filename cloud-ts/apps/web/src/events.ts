import { apiFetch } from "./api/http.ts";

// A server's event stream read with `fetch`. The browser's own EventSource cannot name the team
// in a header, and the hosted app must.

/** The data of each event in `text`, and what is left of an event that has not ended. */
export function readEvents(text: string): { data: string[]; rest: string } {
  const blocks = text.replaceAll("\r\n", "\n").split("\n\n");
  const rest = blocks.pop() ?? "";
  const data = blocks.flatMap((block) => {
    const lines = block.split("\n").filter((l) => l.startsWith("data:"));
    return lines.length ? [lines.map((l) => l.slice(5).replace(/^ /, "")).join("\n")] : [];
  });
  return { data, rest };
}

/** Calls back for each event until the returned function is called. Asks again, slower each time, when the stream ends. */
export function watchEvents(url: string, onData: (data: string) => void): () => void {
  const stop = new AbortController();
  void (async () => {
    for (let tries = 0; !stop.signal.aborted; tries++) {
      try {
        const r = await apiFetch(url, { signal: stop.signal });
        if (r.status >= 400 && r.status < 500) return; // asking again changes nothing
        const reader = r.ok ? r.body?.pipeThrough(new TextDecoderStream()).getReader() : undefined;
        for (let rest = ""; reader; ) {
          const { value, done } = await reader.read();
          if (done) break;
          const read = readEvents(rest + value);
          rest = read.rest;
          for (const d of read.data) {
            tries = 0;
            onData(d);
          }
        }
      } catch {
        // The connection ended.
      }
      if (!stop.signal.aborted) await new Promise((r) => setTimeout(r, Math.min(30_000, 1000 * 2 ** tries)));
    }
  })();
  return () => stop.abort();
}
