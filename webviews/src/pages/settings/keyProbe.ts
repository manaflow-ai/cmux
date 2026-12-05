// Measurement-only (side-branch builds, never landed): per typed key in a page, the main-thread work
// it caused (busy_ms), its longest block (block_ms) and key down to the end of the first frame that
// shows its last DOM change (results_ms). On when the route has `keyprobe=1`. Each settled key
// appends a sample to <html data-key-probe> (JSON) and bumps data-key-probe-count, which
// `debug.page query` / `wait` read.
type Pending = { t0: number; lastMutation: number; busy: number; block: number; frameEnds: number[] };

export function installKeyProbe(doc: Document = document): void {
  const html = doc.documentElement;
  const samples: object[] = [];
  let pending: Pending | null = null;
  let quiet = 0;
  new MutationObserver(() => {
    if (pending) pending.lastMutation = performance.now();
  }).observe(doc.body, { subtree: true, childList: true, attributes: true, characterData: true });
  // The page's clock step: WebKit coarsens performance.now() outside cross-origin isolation, so an
  // idle ping can read one step; only a delay past 1.5 steps (and 0.25 ms) counts as busy.
  let quantum = Number.POSITIVE_INFINITY;
  for (let tries = 0; tries < 5; tries++) {
    const a = performance.now();
    let b = performance.now();
    while (b === a) b = performance.now();
    quantum = Math.min(quantum, b - a);
  }
  const threshold = Math.max(0.25, quantum * 1.5);
  html.dataset.keyProbeQuantum = String(quantum) + (typeof (globalThis as { requestIdleCallback?: unknown }).requestIdleCallback === "function" ? " ric" : " no-ric");
  const channel = new MessageChannel();
  let sentAt = 0;
  const send = () => {
    sentAt = performance.now();
    channel.port2.postMessage(0);
  };
  channel.port1.onmessage = () => {
    const delay = performance.now() - sentAt;
    if (pending && delay > threshold) {
      pending.busy += delay;
      pending.block = Math.max(pending.block, delay);
    }
    if (pending) send();
  };
  const frame = () => {
    const p = pending;
    if (!p) return;
    const phases = (globalThis as { __kpPhases?: unknown[] }).__kpPhases;
    if (phases && phases.filter((e) => (e as unknown[])[0] === "raf").length < 6) phases.push(["raf", Math.round((performance.now() - p.t0) * 100) / 100]);
    const after = new MessageChannel();
    after.port1.onmessage = () => p.frameEnds.push(performance.now());
    after.port2.postMessage(0);
    const moving = doc.getAnimations().some((animation) => animation.playState === "running");
    const drawn = p.frameEnds.some((end) => end > p.lastMutation);
    quiet = !moving && drawn && performance.now() - p.lastMutation > 50 ? quiet + 1 : 0;
    if (quiet >= 3) {
      pending = null;
      samples.push({
        busy_ms: Math.round(p.busy * 100) / 100,
        block_ms: Math.round(p.block * 100) / 100,
        phases: (globalThis as { __kpPhases?: unknown[] }).__kpPhases ?? [],
        results_ms: Math.round(((p.frameEnds.find((end) => end > p.lastMutation) ?? p.lastMutation) - p.t0) * 100) / 100,
      });
      html.dataset.keyProbe = JSON.stringify(samples);
      html.dataset.keyProbeCount = String(samples.length);
      return;
    }
    requestAnimationFrame(frame);
  };
  const start = (event: Event) => {
    if (pending) return;
    pending = { t0: event.timeStamp, lastMutation: 0, busy: 0, block: 0, frameEnds: [] };
    (globalThis as { __kpT0?: number }).__kpT0 = event.timeStamp;
    (globalThis as { __kpPhases?: unknown[] }).__kpPhases = [["key", Math.round((performance.now() - event.timeStamp) * 100) / 100]];
    quiet = 0;
    send();
    requestAnimationFrame(frame);
  };
  doc.addEventListener("keydown", start, true);
  doc.addEventListener("beforeinput", start, true);
  html.dataset.keyProbeCount = "0";
}
