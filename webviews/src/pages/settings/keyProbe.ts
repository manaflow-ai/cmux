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
  html.dataset.keyProbeQuantum = String(quantum);
  const channel = new MessageChannel();
  let sentAt = 0;
  const send = () => {
    sentAt = performance.now();
    channel.port2.postMessage(0);
  };
  let pings = 0;
  const marks: unknown[][] = [];
  const mark = (name: string, ...rest: unknown[]) => {
    if (pending && marks.length < 40) marks.push([name, Math.round((performance.now() - pending.t0) * 100) / 100, ...rest]);
  };
  (globalThis as { __kpMark?: (name: string) => void }).__kpMark = mark;
  for (const type of ["keypress", "beforeinput", "input", "keyup"])
    doc.addEventListener(type, (event) => event.isTrusted && mark("ev:" + type), true);
  channel.port1.onmessage = () => {
    const delay = performance.now() - sentAt;
    if (pending && pings < 8) {
      pings += 1;
      mark("ping", Math.round(delay * 100) / 100);
    }
    if (pending && delay > threshold) {
      pending.busy += delay;
      pending.block = Math.max(pending.block, delay);
    }
    if (pending) send();
  };
  const frame = () => {
    const p = pending;
    if (!p) return;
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
        phases: marks.splice(0),
        results_ms: Math.round(((p.frameEnds.find((end) => end > p.lastMutation) ?? p.lastMutation) - p.t0) * 100) / 100,
        layout: layoutNow(),
      });
      html.dataset.keyProbe = JSON.stringify(samples);
      html.dataset.keyProbeCount = String(samples.length);
      return;
    }
    requestAnimationFrame(frame);
  };
  const start = (event: Event) => {
    if (pending || !event.isTrusted) return;
    pings = 0;
    marks.length = 0;
    pending = { t0: event.timeStamp, lastMutation: 0, busy: 0, block: 0, frameEnds: [] };
    mark("key");
    requestAnimationFrame(() => mark("raf"));
    quiet = 0;
    send();
    requestAnimationFrame(frame);
  };
  // The page's speed now: a fixed piece of script, timed every 3 s while no key is pending. A
  // process the system moved to slower cores runs it several times slower; the bench groups its
  // sessions by it (data-key-probe-calib, ms, newest last).
  const calib: number[] = [];
  const calibrate = () => {
    if (!pending) {
      const t0 = performance.now();
      let x = 0;
      for (let i = 0; i < 2_000_000; i++) x += Math.sqrt(i) * 1.000001;
      calib.push(Math.round((performance.now() - t0) * 10) / 10 + (x < 0 ? 1 : 0));
      if (calib.length > 40) calib.shift();
      html.dataset.keyProbeCalib = JSON.stringify(calib);
    }
    setTimeout(calibrate, 3000);
  };
  setTimeout(calibrate, 3000);
  doc.addEventListener("keydown", start, true);
  doc.addEventListener("beforeinput", start, true);
  html.dataset.keyProbeCount = "0";
}

// Where the sidebar's boxes sit once a key settled (read after its sample closed, so outside its
// window): the category list's height and whether it shows, and the first result's top and height
// from the sidebar's top, in CSS px.
function layoutNow(): object {
  const sidebar = document.querySelector(".settings > .sidebar")?.getBoundingClientRect();
  const list = document.querySelector<HTMLElement>(".sidebar .section-list");
  const first = document.querySelector("[data-sidebar-search-results] [data-search-index]")?.getBoundingClientRect();
  const top = sidebar?.top ?? 0;
  return {
    list_h: list ? Math.round(list.getBoundingClientRect().height * 10) / 10 : null,
    list_hidden: list?.hidden ?? null,
    first_top: first ? Math.round((first.top - top) * 10) / 10 : null,
    first_h: first ? Math.round(first.height * 10) / 10 : null,
  };
}
