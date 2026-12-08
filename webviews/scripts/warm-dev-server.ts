// Compiles a fresh dev server's pages before the app is pointed at it (scripts/cmux-next/web-overlay.sh).
// The server answers its index pages in about a second, but compiles each module on its first request:
// about 4,300 for the agent pane and the pages, a minute or more on a cold cache. An app pointed at it
// earlier reloads every open chat and page onto that and shows them loading the whole time.
//
//   bun scripts/warm-dev-server.ts http://127.0.0.1:PORT [--timeout-s N] [entry ...]
//
// Fetches each entry, then every root-relative module it imports, as a page would. Exits 0 when the
// graph is compiled; 1 when a module fails or the deadline passes (the caller decides what then).

// Root-relative specifiers in Vite's served JavaScript: static and dynamic imports and re-exports.
const IMPORT =
  /(?:import|export)\s*(?:[^'"`;]*?from\s*)?["'](\/[^"'/][^"']*)["']|import\(\s*["'](\/[^"'/][^"']*)["']\s*\)/g;

export function importsOf(code: string): string[] {
  const found: string[] = [];
  for (const match of code.matchAll(IMPORT)) found.push((match[1] ?? match[2]) as string);
  return found;
}

async function warm(base: string, entries: string[]): Promise<{ modules: number; failed: string[] }> {
  const seen = new Set(entries);
  const queue = [...entries];
  const failed: string[] = [];
  while (queue.length > 0) {
    const batch = queue.splice(0, 24);
    await Promise.all(
      batch.map(async (path) => {
        const response = await fetch(base + path).catch(() => null);
        if (!response?.ok) {
          failed.push(`${response?.status ?? "no answer"} ${path}`);
          return;
        }
        for (const next of importsOf(await response.text())) {
          if (!seen.has(next)) {
            seen.add(next);
            queue.push(next);
          }
        }
      }),
    );
  }
  return { modules: seen.size, failed };
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  const base = (args.shift() ?? "").replace(/\/$/, "");
  let timeoutS = 240;
  const entries: string[] = [];
  while (args.length > 0) {
    const arg = args.shift() as string;
    if (arg === "--timeout-s") timeoutS = Number(args.shift());
    else entries.push(arg);
  }
  if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(base) || !(timeoutS > 0)) {
    console.error("usage: warm-dev-server.ts http://127.0.0.1:PORT [--timeout-s N] [entry ...]");
    process.exit(2);
  }
  // What the app opens first after `cmux live start`: the agent pane, then the React pages and the editor.
  if (entries.length === 0)
    entries.push("/src/agent-session/acpmux/dev.tsx", "/src/pages/settings/main.tsx", "/src/pages/editor/main.tsx");

  const started = Date.now();
  // The deadline's timer is cleared once the warm-up ends: a pending timer keeps bun running, so a warm-up
  // done in seconds still exited only at the deadline, and every `cmux app try .` waited the full 240 s
  // (cmux34, 2026-12-02: "compiled 4632 modules in 0.4 s", exit at 5:00 with --timeout-s 300).
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<"timeout">((resolve) => {
    timer = setTimeout(() => resolve("timeout"), timeoutS * 1000);
  });
  const result = await Promise.race([warm(base, entries), deadline]);
  clearTimeout(timer);
  const seconds = ((Date.now() - started) / 1000).toFixed(1);
  if (result === "timeout") {
    console.error(`dev server still compiling after ${timeoutS} s`);
    process.exit(1);
  }
  if (result.failed.length > 0) {
    console.error(
      `dev server: ${result.failed.length} of ${result.modules} modules failed in ${seconds} s: ${result.failed.slice(0, 3).join(", ")}`,
    );
    process.exit(1);
  }
  console.log(`dev server compiled ${result.modules} modules in ${seconds} s`);
  process.exit(0);
}
