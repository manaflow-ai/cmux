// A stage frame (frame.html): one variant of one entry, under the controls in its query. The shell
// shows these in iframes; the matrix runner screenshots them. Order matters: the clock, the
// language and the theme are in place before the page's own modules load, as the app has them
// before a page's first script runs.
import { installGalleryClock } from "../clock";
import { overPicture, readEnv, widthPx, SHELL_DEFAULT_BACKGROUND } from "../env";
import { readTunes } from "../../experiments/tunable";
import { readOptions } from "../options";
import type { GalleryEntry } from "../format";
import { errorText, readyEntries } from "../entryStore";
import { createFrameEntryStore } from "../registry";
import { watchStageErrors } from "./liveErrors";
import { appHostSeeThrough, appHostTheme, isAppHosted } from "./appHost";
import { DEFAULT_DARK_THEME, DEFAULT_LIGHT_THEME, themeIsDark, type GhosttyTheme } from "../theme/ghostty";
import { agentPaneTheme, diffAppearance, themeTokens, webThemePayload } from "../theme/web";
import { APP_ACCENTS, deriveAppTheme, type AppAccent } from "../../theme/appTheme";
import { lookTheme, schemeOf } from "../golden/look";
import themes from "virtual:cmux-gallery/themes";
import webThemeBootstrap from "virtual:cmux-gallery/web-theme";
import type { StageContext } from "./context";
import { emulateMedia } from "./media";
import { startGalleryLoad } from "./load";
import { installSystemFontStandIn } from "./systemFontStandIn";
import { setLastingGrace } from "../../ui/lasting";
import { setLinkDownSaidMs } from "../../agent-session/acpmux/afterDelay";
import "./frame.css";
import revision from "virtual:cmux-gallery/revision";
import entryIndex from "virtual:cmux-gallery/entry-index";
import { isSubpixelLayoutShift, resolveTarget, type LoadReport, type Shift } from "../play";
import { startBoxTracker } from "../shift";
import { collectInvariants, type Violation } from "../invariants";
import { installScrollingMarks } from "../../scrollers";

installGalleryClock();
// A fixture's lasting states (disconnected, offline) show at once, not after the pages' grace.
setLastingGrace(0);
// The same for a machine whose link is down: a fixture draws the state the pane says once the drop
// lasts (afterDelay.ts LINK_DOWN_SAID_MS, 10 s), not 10 s of the plain pane. A fixture of the quiet
// stretch itself passes its own bound (MachineLinkStatus `quietMs`).
setLinkDownSaidMs(0);

const params = new URLSearchParams(location.search);
const env = readEnv(params);
const root = document.documentElement;
const stageRoot = document.getElementById("root");
const sourceHint = params.get("source") || undefined;

// A frame can be opened directly while the shell is still loading unrelated gallery modules.
// Keep that wait explicit so a slow sibling never looks like a broken white page.
const requestedId = params.get("entry");
// Without the shell's source hint (a direct link, the mock app, the native preview), the build's
// entry index names the one file to load, so a stage never compiles the whole registry for one entry.
const indexedSource = requestedId ? entryIndex[requestedId] : undefined;
const entryStore = createFrameEntryStore(sourceHint ?? indexedSource);
if (requestedId && stageRoot) {
  stageRoot.textContent = `Loading ${requestedId}…`;
  stageRoot.className = "gallery-frame-loading";
}

function fail(message: string): never {
  root.dataset.galleryReady = "error";
  document.body.textContent = message;
  document.body.className = "gallery-frame-error";
  parent.postMessage({ type: "cmux-gallery-stage", status: "error", message }, "*");
  throw new Error(message);
}

const byName = new Map(themes.map((theme) => [theme.name, theme]));
const themeNamed = (name: string, fallback: string): GhosttyTheme =>
  byName.get(name) ?? byName.get(fallback) ?? fail(`No Ghostty theme named ${JSON.stringify(name)}`);

if (sourceHint && entryStore.getSnapshot().length === 0)
  fail(`No gallery entry source ${JSON.stringify(sourceHint)}. The link is stale; reopen it from the shell.`);

// A frame renders one requested entry. Resolve it as soon as that entry loads; a broken or slow
// sibling must never leave a valid stage blank while the shell is still auditing the full registry.
// A missing entry still falls back to the full settled list so the error can name the bad sources.
const indexedMatch = requestedId ? await entryStore.find(requestedId) : undefined;
// An index guess that does not hold the entry (its first literal id was another one) falls back to
// the whole registry.
const fullStore = !sourceHint && indexedSource && !indexedMatch?.entry ? createFrameEntryStore() : undefined;
const match = fullStore && requestedId ? await fullStore.find(requestedId) : indexedMatch;
const settled = match?.entry ? undefined : await (fullStore ?? entryStore).settled();
const entryState = match?.state ?? settled?.find((state) => state.entry?.id === requestedId);
// The live dev server: a save of this stage's entry file (or of any file, while it does not load)
// reloads this stage alone; compile errors in stage code show inside the stage (liveErrors.ts).
watchStageErrors(entryState?.path);
const entry: GalleryEntry =
  match?.entry ??
  (settled ? readyEntries(settled).find((candidate) => candidate.id === requestedId) : undefined) ??
  fail(
    [
      `No gallery entry ${JSON.stringify(requestedId)}.`,
      ...(settled ?? [])
        .filter((state) => state.status === "error")
        .map((state) => `\n${state.path} does not load:\n${errorText(state.error)}`),
    ].join("\n"),
  );
const variantName = params.get("variant") ?? Object.keys(entry.variants)[0]!;
if (!entry.variants[variantName]) fail(`No variant ${JSON.stringify(variantName)} in ${entry.id}`);

// The app's language: WebKit reports the app's preferred localizations as navigator.languages.
for (const key of ["languages", "language"] as const)
  Object.defineProperty(Navigator.prototype, key, {
    configurable: true,
    get: () => (key === "languages" ? [env.locale] : env.locale),
  });

// `host=app`: inside the app's own window (appHost.ts), the app's theme and backdrop, not the gallery's.
const appHosted = isAppHosted(params);
// A variant drawn under a whole look (golden/look.ts): its theme file for this scheme, over the env's theme.
const look = entry.variants[variantName]!.look?.schemes[schemeOf(env.colorScheme)];
const envTheme = themeNamed(env.theme, DEFAULT_DARK_THEME);
const theme =
  (appHosted ? appHostTheme() : undefined) ?? (look ? lookTheme(look, envTheme, (name) => byName.get(name)) : envTheme);
const accent: AppAccent =
  look?.accent && (APP_ACCENTS as readonly string[]).includes(look.accent)
    ? (look.accent as AppAccent)
    : (env.accent ?? "neutral");
const scheme = env.colorScheme === "auto" ? (themeIsDark(theme) ? "dark" : "light") : env.colorScheme;
// Pages that hold both sides (the diff and markdown appearance) get the theme on the side the
// window shows and the default on the other, as `theme = light:A,dark:B` would.
const pair =
  scheme === "dark"
    ? { dark: theme, light: themeNamed(DEFAULT_LIGHT_THEME, DEFAULT_LIGHT_THEME) }
    : { dark: themeNamed(DEFAULT_DARK_THEME, DEFAULT_DARK_THEME), light: theme };
const tokens = themeTokens(theme, accent);
// The background axis: over a picture the page is see-through, as over the user's in the app.
// In the app, see-through follows the app's own window (its page background is clear over a backdrop).
// A variant that only means something over a picture (a pinned line over a wallpaper) names one, or one per scheme;
// the env's own picture wins when the controls set one other than the shell's default painting (env.ts
// SHELL_DEFAULT_BACKGROUND), which every shell link names.
const asked = entry.variants[variantName]!.background;
const variantBackground = typeof asked === "object" ? asked[scheme] : asked;
const stageEnv =
  variantBackground && (!overPicture(env) || env.background === SHELL_DEFAULT_BACKGROUND)
    ? { ...env, background: variantBackground }
    : env;
const seeThrough = appHosted ? appHostSeeThrough() : overPicture(stageEnv);

// The app's web view answers these from its window and the system settings itself.
if (!appHosted)
  emulateMedia({
    "prefers-color-scheme": scheme,
    "prefers-reduced-motion": env.reducedMotion ? "reduce" : "no-preference",
    "prefers-contrast": env.highContrast ? "more" : "no-preference",
  });
// WebTheme: the app's document-start script, then its payload, as every cmux web view gets them.
// A classic script, as WKUserScript injects it.
// In the app, its own bootstrap and live payload are already in place and stay.
if (!appHosted) {
  const bootstrap = document.createElement("script");
  bootstrap.textContent = webThemeBootstrap;
  document.head.append(bootstrap);
  bootstrap.remove();
}
// Off a Mac, a face for the stack's Apple names, so text is not measured in the host's fallback.
if (!appHosted) installSystemFontStandIn();
if (!appHosted)
  (window as unknown as { cmuxTheme: { apply(payload: unknown): void } }).cmuxTheme.apply(
    webThemePayload(tokens, deriveAppTheme(theme, accent), seeThrough, {
      titleAreaTone: entry.variants[variantName]!.titleAreaTone ?? env.titleAreaTone,
    }),
  );
if (seeThrough && !appHosted) {
  const [{ applyGalleryBackground }, { default: metrics }] = await Promise.all([
    import("./background"),
    import("virtual:cmux-gallery/metrics"),
  ]);
  // The same window-mode test as the shell's stage (Stage.tsx): page entries sit in a real pane.
  const windowed = env.frame === "window" && entry.host !== "native" && entry.host !== "component";
  applyGalleryBackground(stageEnv, tokens, { windowed, metrics });
}
// Document scale and the chrome scale are separate. The app sets pageZoom for the former and
// this token for the latter; gallery exposes both so each sheet is reproducible.
// In the app, its page zoom and its own scale script (DesignSettings.interfaceScaleScript) set both.
if (!appHosted) {
  if (env.scale !== 1) root.style.zoom = String(env.scale);
  root.style.setProperty("--cmux-ui-scale", String(env.scale));
  root.style.setProperty("--cmux-interface-scale", String(env.interfaceScale));
  // Entries were imported before the token was set: chat sizing (chatWidth.ts) reads it again.
  window.dispatchEvent(new Event("cmux-ui-scale-change"));
}
// The load axis: the stage's main thread shares its frames with other work, from the first frame.
startGalleryLoad(env.load);
if (env.load) root.dataset.galleryLoad = env.load;
root.dataset.galleryEntry = entry.id;
root.dataset.galleryVariant = variantName;
// Every variant of the entry, for a tool that renders them all (scripts/gallery/proof-clip.mjs).
root.dataset.galleryVariants = Object.keys(entry.variants).join(",");
root.dataset.gallerySource = entryState?.path ?? "";
root.dataset.galleryEntryVersion = String(entryState?.version ?? "");
root.dataset.galleryRevision = revision.sha;

// An experiment's arm (the compare view's cells, the matrix runner's experiment cases): the page
// reads it through experimentArm(), and the harness controls every Web Animation it starts.
const experiment =
  entry.experiment && params.get("exp") === entry.experiment.definition.id ? entry.experiment : undefined;
const arm =
  experiment && params.get("arm") && Object.hasOwn(experiment.definition.arms, params.get("arm")!)
    ? params.get("arm")!
    : experiment?.definition.defaultArm;
const experimentRunner = experiment ? await import("./experimentRunner") : undefined;
if (experiment && arm) {
  globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, [experiment.definition.id]: arm };
  root.dataset.galleryArm = arm;
  experimentRunner!.installAnimationControl();
}

// Edited tunables (the stage's curve editors): the page reads them through tunableValue().
globalThis.cmuxTunables = { ...globalThis.cmuxTunables, ...readTunes(params.get("tune") ?? "") };
// The entry's changed options (options.ts): the component host applies them to the variant's props.
const optionValues = readOptions(params.get("opts") ?? "");

const log: { method: string; params?: unknown }[] = [];
(window as unknown as { cmuxGalleryLog: typeof log }).cmuxGalleryLog = log;
const context: StageContext = {
  env,
  theme,
  pair,
  tokens,
  agentTheme: agentPaneTheme(tokens, env.reducedMotion, seeThrough),
  appearance: diffAppearance(pair, { family: env.fontFamily || undefined, size: env.fontSize || undefined }),
  log: (method, params) => log.push({ method, params }),
  options: optionValues,
};

// The pages mark each scroller a wheel or scroll moves (pages/shared/pageHealth.ts), which shows a
// shown scroller's thumb only while it scrolls (Leo 2026-11-22: "the thumb only appears when it's
// relevant"); the stage does the same, or no gallery thumb could ever show.
installScrollingMarks(document);

if (stageRoot) {
  stageRoot.textContent = "";
  stageRoot.className = "";
}

function markReady(): void {
  if (window.cmuxGalleryPlayReport) root.dataset.galleryPlay = window.cmuxGalleryPlayReport.status;
  root.dataset.galleryReady = "1";
  parent.postMessage(
    {
      type: "cmux-gallery-stage",
      status: "ready",
      width: widthPx(env.width, entry.widths),
      source: entryState?.path,
      version: entryState?.version,
      revision: revision.sha,
    },
    "*",
  );
}

declare global {
  interface Window {
    cmuxGalleryLoadReport?: LoadReport;
    /** The design specs' geometry rules this stage breaks (invariants.ts); the runner reads it after its screenshot. */
    cmuxGalleryInvariants?: () => Violation[];
  }
}
window.cmuxGalleryInvariants = () => collectInvariants(document);

/**
 * Opening the stage, measured like a play step: the browser's layout-shift entries since navigation
 * and the tracked rows' boxes frame by frame (shift.ts), from before the mount until the play starts.
 * A surface draws its final layout in its first frame (design/motion-and-polish.md: "No flicker, no
 * layout shift"); the composer gap that jumps after load or the rail that grows in steps scores here.
 */
const loadShifts: Shift[] = [];
type ShiftEntry = PerformanceEntry & {
  value: number;
  sources?: { node?: Node; previousRect?: DOMRectReadOnly; currentRect?: DOMRectReadOnly }[];
};
const noteLoadShifts = (entries: PerformanceEntryList) => {
  for (const shift of entries as ShiftEntry[]) {
    const sources = shift.sources ?? [];
    if (isSubpixelLayoutShift(sources)) continue;
    loadShifts.push({
      value: shift.value,
      sources: sources.map(({ node }) =>
        node instanceof Element
          ? `${node.tagName.toLowerCase()}${typeof node.className === "string" && node.className ? `.${node.className.split(" ")[0]}` : ""}`
          : "#text",
      ),
    });
  }
};
const loadObserver = PerformanceObserver.supportedEntryTypes?.includes("layout-shift")
  ? new PerformanceObserver((list) => noteLoadShifts(list.getEntries()))
  : undefined;
loadObserver?.observe({ type: "layout-shift", buffered: true });
const loadBoxes = startBoxTracker(document, {
  extra: () => (entry.anchors ?? []).flatMap((target) => resolveTarget(document, target) ?? []),
});

function finishLoad(): void {
  if (window.cmuxGalleryLoadReport) return;
  noteLoadShifts(loadObserver?.takeRecords() ?? []);
  loadObserver?.disconnect();
  const boxes = loadBoxes.stop();
  window.cmuxGalleryLoadReport = {
    layoutShift: Math.round(loadShifts.reduce((sum, shift) => sum + shift.value, 0) * 1e5) / 1e5,
    shifts: loadShifts.slice(0, 24),
    boxShift: boxes.score,
    boxMoves: boxes.moves,
    boxFollow: boxes.follow,
    // The load declares nothing: a box that drew twice in one place and then moves is undeclared.
    ...(boxes.motion ? { undeclared: boxes.motion.undeclared, undeclaredMoves: boxes.motion.moves } : {}),
  };
}

/** The variant's play steps (play.ts), then ready: the state the stage shows is the played one. */
async function playThenReady(): Promise<void> {
  finishLoad();
  const variant = entry.variants[variantName];
  const play = variant?.play;
  if (play) {
    const { runPlay } = await import("./playRunner");
    const report = await runPlay(play, {
      anchors: entry.anchors,
      checks: { ...entry.checks, ...variant.checks },
    });
    window.cmuxGalleryPlayReport = report;
    parent.postMessage({ type: "cmux-gallery-play", report }, "*");
  }
  if (experiment && experimentRunner && arm) await experimentRunner.prepareExperiment(experiment, params, arm);
  markReady();
  if (experiment && experimentRunner) experimentRunner.announceReady(experiment);
}

/**
 * A stage that never goes still (a ticking or animated component) is ready after this many ms anyway. `?settle=MS`
 * shortens it for a tool that seeks the animations itself (scripts/gallery/proof-clip.mjs): without it every load
 * of such a stage waited the whole 4 s.
 */
const settleCapMs = Number(params.get("settle")) > 0 ? Number(params.get("settle")) : 4000;

/** Ready once the page has painted and its DOM has been still for a moment (fonts loaded). */
function markReadyWhenStill(): void {
  let timer = 0;
  const started = performance.now();
  const done = () => {
    observer.disconnect();
    // A play or experiment that throws (a module that fails to load mid-run) is the stage's error,
    // not a stage that never reports ready.
    playThenReady().catch((error: unknown) =>
      fail(
        `${entry.id}#${variantName} failed to play:\n${error instanceof Error ? (error.stack ?? error.message) : String(error)}`,
      ),
    );
  };
  const arm = () => {
    clearTimeout(timer);
    timer = window.setTimeout(done, performance.now() - started > settleCapMs ? 0 : Math.min(250, settleCapMs));
  };
  const waitForImages = async () => {
    const pending = [...document.images]
      .filter((image) => !image.complete || image.naturalWidth === 0)
      .map(
        (image) =>
          new Promise<void>((resolve) => {
            const finish = () => {
              image.removeEventListener("load", finish);
              image.removeEventListener("error", finish);
              resolve();
            };
            image.addEventListener("load", finish, { once: true });
            image.addEventListener("error", finish, { once: true });
            window.setTimeout(finish, 2000);
          }),
      );
    await Promise.all(pending);
    arm();
  };
  const observer = new MutationObserver(arm);
  observer.observe(document.body, { subtree: true, childList: true, attributes: true, characterData: true });
  void document.fonts.ready.then(waitForImages);
}

async function mount(): Promise<void> {
  // A font study pairing (`fontStudy`) applies to every page host, the chat and Settings alike; its
  // faces load before the page mounts, so the first frame draws in them. The URL's wins over the
  // variant's own (`fontStudy` in format.ts).
  const fontStudy = env.fontStudy || entry.variants[variantName]!.fontStudy;
  if (fontStudy) await import("../fontStudy/apply").then((study) => study.applyFontStudy(fontStudy));
  switch (entry.host) {
    case "agent-pane":
      return (await import("./agentPane")).mountAgentPane(entry.variants[variantName]!, context);
    case "markdown-page":
      return (await import("./pages")).mountMarkdownPage(entry.variants[variantName]!, context);
    case "diff-page":
      return (await import("./pages")).mountDiffPage(entry.variants[variantName]!, context);
    case "apps-page":
      return (await import("./pages")).mountAppsPage(entry.variants[variantName]!, context);
    case "cloud-page":
      return (await import("./pages")).mountCloudPage(entry.variants[variantName]!, context);
    case "changelog-page":
      return (await import("./pages")).mountChangelogPage(entry.variants[variantName]!, context);
    case "icon-picker-page":
      return (await import("./pages")).mountIconPickerPage(entry.variants[variantName]!, context);
    case "editor-page":
      return (await import("./pages")).mountEditorPage(entry.variants[variantName]!, context);
    case "history-page":
      return (await import("./pages")).mountHistoryPage(entry.variants[variantName]!, context);
    case "keybindings-page":
      return (await import("./pages")).mountKeybindingsPage(entry.variants[variantName]!, context);
    case "settings-page":
      return (await import("./pages")).mountSettingsPage(entry.variants[variantName]!, context);
    case "passwords-page":
      return (await import("./pages")).mountPasswordsPage(entry.variants[variantName]!, context);

    case "component":
      return (await import("./component")).mountComponent(entry, entry.variants[variantName]!, context);
    case "native":
      // Drawn by the DEBUG native gallery (CmuxNextGallery); its snapshots join the matrix index.
      document.body.textContent = `${entry.id}#${variantName} is a native view: open it in the cmux-next DEBUG gallery.`;
      document.body.className = "gallery-frame-native";
      return;
  }
}

// `cpu=N`: simulated main-thread contention for the whole stage (scripts.ts).
const cpuFactor = Number(params.get("cpu"));
if (cpuFactor > 1) void import("./scripts").then(({ simulateCpuContention }) => simulateCpuContention(cpuFactor));

// The stage is the surface alone, at the size its frame gives it (window mode sizes the frame to
// the pane the surface has in the app; nothing of the native window is drawn).
const start = mount().then(markReadyWhenStill);
start.catch((error: unknown) =>
  fail(
    `${entry.id}#${variantName} failed to mount:\n${error instanceof Error ? (error.stack ?? error.message) : String(error)}`,
  ),
);
