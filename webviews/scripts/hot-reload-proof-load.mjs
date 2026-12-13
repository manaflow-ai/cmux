// The proof's cold load (hot-reload-proof.mjs): Vite's dependency optimizer can bundle again while the
// agent pane first loads, and the entry's import then fails. These tell that failure apart and wait for
// the optimizer, as the gallery's warm-up does (test/support/galleryFrame.ts).

/** Whether a page error is a module import the browser could not fetch (the optimizer replaced it mid-load). */
export function isDynamicImportFailure(message) {
  return /Failed to fetch dynamically imported module|error loading dynamically imported module|Importing a module script failed/i.test(
    message ?? "",
  );
}

/** Until the dev server's requests are idle and its dependency optimizer has bundled all it found, or `left()` ms. */
export async function optimizerSettled(server, left) {
  const client = server.environments?.client;
  if (!client?.waitForRequestsIdle) return;
  const within = async (work) => {
    let timer;
    try {
      await Promise.race([work, new Promise((resolve) => (timer = setTimeout(resolve, left())))]);
    } finally {
      clearTimeout(timer);
    }
  };
  for (let round = 0; round < 20; round += 1) {
    await within(client.waitForRequestsIdle());
    const pending = Object.values(client.depsOptimizer?.metadata?.discovered ?? {})
      .map((dep) => dep.processing)
      .filter(Boolean);
    if (!pending.length) break;
    await within(Promise.all(pending));
  }
  await new Promise((resolve) => setImmediate(resolve));
}

/**
 * What the proof copies from the checkout: its own `sources` (whole directories, generated files
 * included) and every path cmux's web-bundle-key.py lists as a web build input that is not under one
 * of them. `inputs` are that script's `--inputs` lines; a `:(glob)` pathspec keeps its directory up
 * to the first wildcard. A webviews source that imports a new file outside these directories
 * (web/services/upstreamError.ts, #57479) is then copied too, rather than the copy's dev server
 * failing to resolve it and the page crashing (the hot-swap probe, 2026-11-29 02:03Z and 08:02Z).
 */
export function copiedSources(sources, inputs) {
  const paths = [...sources];
  for (const line of inputs) {
    let input = line.trim();
    if (!input) continue;
    const glob = input.match(/^:\(glob\)(.*)$/);
    if (glob) input = glob[1].split(/[*?[]/)[0].replace(/\/[^/]*$/, "");
    if (input.startsWith(":") || !input) continue;
    input = input.replace(/\/+$/, "");
    if (paths.some((have) => input === have || input.startsWith(`${have}/`))) continue;
    for (let i = paths.length - 1; i >= 0; i--) if (paths[i].startsWith(`${input}/`)) paths.splice(i, 1);
    paths.push(input);
  }
  return paths;
}
