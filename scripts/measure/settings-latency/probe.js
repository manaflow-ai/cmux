// Settings input-to-visible latency probe, evaluated in the Settings page of a tagged cmux build
// (`cmux --app-socket SOCKET browser page eval "$(cat probe.js)"`). For every switch, menu,
// slider and radio the open pane draws, it makes the gesture a person makes and records:
//   domMs    gesture to the DOM showing the new value (null: it never did within WATCH_MS)
//   paintMs  gesture to the first frame after that DOM change
//   reverts  times the control showed its old value again afterwards (a flicker or a rollback)
// and, for the Text size rail, a burst of four steps 40 ms apart (the last must stay).
// It writes real settings: run it only in an isolated tagged build. Prints one JSON object.
(async () => {
  const WATCH_MS = 1500;
  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const frame = () => new Promise((resolve) => requestAnimationFrame(() => resolve(performance.now())));
  const keyOf = (element) => element.closest("[data-row-key]")?.getAttribute("data-row-key") ?? "?";
  const setNative = (element, value) =>
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(element), "value").set.call(element, value);

  /** Runs `gesture`, then watches `read()` until WATCH_MS: when it first equals `want`, and how
   * often it changes away from `want` after that. */
  async function watch(read, want, gesture) {
    const was = read();
    let domAt = null;
    let paintAt = null;
    let reverts = 0;
    let last = was;
    const start = performance.now();
    const check = () => {
      const now = read();
      if (domAt === null && now === want) {
        domAt = performance.now();
        void frame().then((at) => (paintAt = at));
      } else if (domAt !== null && last === want && now !== want) reverts += 1;
      last = now;
    };
    const observer = new MutationObserver(check);
    observer.observe(document.body, { subtree: true, attributes: true, childList: true, characterData: true });
    gesture();
    check();
    while (performance.now() - start < WATCH_MS) {
      await frame();
      check();
    }
    observer.disconnect();
    return {
      domMs: domAt === null ? null : +(domAt - start).toFixed(1),
      paintMs: paintAt === null ? null : +(paintAt - start).toFixed(1),
      reverts,
      was,
    };
  }

  const pane = location.hash || location.pathname;
  const rows = [];
  const done = new Set();
  for (const control of document.querySelectorAll("[data-row-key] button[role=switch]")) {
    if (control.disabled || done.has(keyOf(control))) continue;
    done.add(keyOf(control));
    const want = control.getAttribute("aria-checked") === "true" ? "false" : "true";
    const result = await watch(() => control.getAttribute("aria-checked"), want, () => control.click());
    rows.push({ pane, key: keyOf(control), kind: "switch", ...result });
    // Put it back so the sweep leaves the build as it found it.
    await watch(() => control.getAttribute("aria-checked"), result.was, () => control.click());
  }
  for (const control of document.querySelectorAll("[data-row-key] select.ui-select-native")) {
    if (control.disabled || done.has(keyOf(control))) continue;
    const pick = [...control.options].find((o) => !o.disabled && o.value !== control.value && o.value !== "__custom__");
    if (!pick) continue;
    done.add(keyOf(control));
    const change = (value) => () => {
      setNative(control, value);
      control.dispatchEvent(new Event("change", { bubbles: true }));
    };
    const result = await watch(() => control.value, pick.value, change(pick.value));
    rows.push({ pane, key: keyOf(control), kind: "menu", ...result });
    await watch(() => control.value, result.was, change(result.was));
  }
  for (const control of document.querySelectorAll("[data-row-key] input[type=range]")) {
    if (control.disabled || done.has(keyOf(control))) continue;
    done.add(keyOf(control));
    const min = Number(control.min);
    const max = Number(control.max);
    const span = max - min;
    const was = control.value;
    // A drag of 30 steps over 500 ms, then the release: the thumb must follow and stay.
    const steps = Array.from({ length: 30 }, (_, i) => String(min + (span * (i + 1)) / 30));
    const target = steps.at(-1);
    let worst = 0;
    for (const step of steps) {
      const at = performance.now();
      setNative(control, step);
      control.dispatchEvent(new Event("input", { bubbles: true }));
      const painted = await frame();
      worst = Math.max(worst, painted - at);
    }
    const result = await watch(
      () => String(Number(control.value)),
      String(Number(target)),
      () => control.dispatchEvent(new Event("change", { bubbles: true })),
    );
    rows.push({ pane, key: keyOf(control), kind: "slider", worstStepMs: +worst.toFixed(1), ...result });
    setNative(control, was);
    control.dispatchEvent(new Event("input", { bubbles: true }));
    control.dispatchEvent(new Event("change", { bubbles: true }));
    await sleep(300);
  }
  const groups = new Set();
  for (const control of document.querySelectorAll("[data-row-key] input[type=radio]")) {
    if (control.disabled || control.checked || groups.has(control.name)) continue;
    groups.add(control.name);
    const before = document.querySelector(`input[type=radio][name="${control.name}"]:checked`);
    const result = await watch(() => String(control.checked), "true", () => control.click());
    rows.push({ pane, key: keyOf(control), kind: "radio", ...result });
    if (before) await watch(() => String(before.checked), "true", () => before.click());
  }
  // Fast changes: four Text size steps 40 ms apart; the last must be the one that stays.
  let burst = null;
  const rail = [...document.querySelectorAll("input[type=radio][name=appearance-text-size]")];
  if (rail.length >= 4) {
    const original = rail.find((r) => r.checked);
    const picks = rail.filter((r) => r !== original).slice(0, 4);
    const last = picks.at(-1);
    const timeline = [];
    const start = performance.now();
    const observer = new MutationObserver(() => {
      const on = rail.findIndex((r) => r.checked);
      if (timeline.at(-1)?.on !== on) timeline.push({ at: +(performance.now() - start).toFixed(1), on });
    });
    observer.observe(document.body, { subtree: true, attributes: true, childList: true });
    for (const pick of picks) {
      pick.click();
      await sleep(40);
    }
    await sleep(WATCH_MS);
    observer.disconnect();
    burst = {
      steps: picks.map((p) => rail.indexOf(p)),
      final: rail.findIndex((r) => r.checked),
      wanted: rail.indexOf(last),
      timeline,
    };
    original?.click();
    await sleep(500);
  }
  return JSON.stringify({ pane, at: new Date().toISOString(), rows, burst });
})();
