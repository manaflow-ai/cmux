// The agent pane host: the real pane entry (acpmux/mount.tsx, so AcpmuxApp under its boundary and
// the desktop layer) on a stand-in for the app's pane bridge (`webkit.messageHandlers.agentSession`
// plus `window.cmuxAcpmuxBridge`). `ready` answers the state's host fields with the `preview`
// transport, which runs no client; the state's snapshot then arrives through `receive`, as the
// app's own snapshot does. The theme goes through `applyTheme` (AgentPaneTheme.swift's values) and
// the font through `applyCustomization` (the user's agent pane theme.css), the app's own inputs.
import type { AgentPaneVariant } from "../format";
import type { StageContext } from "./context";
import { installChipHost } from "./chips";
import { installPaneStrings } from "./paneStrings";
import { resetSummaryCards } from "../../agent-session/acpmux/summary/cardState";
import { setChatDisplay } from "../../agent-session/acpmux/chatDisplay";
import { prepareMockTransport } from "../../agent-session/acpmux/mockTransport";
import { setPreviewComposerLook } from "../../agent-session/acpmux/composerLook";
import { lookComposerLook, lookDisplay, schemeOf } from "../golden/look";

type Message = { id?: string; method?: string; params?: Record<string, unknown> };

/** The user stylesheet a font control writes: the pane's own type variables. */
export function agentPaneFontCSS(font: string, size: number): string {
  const rules: string[] = [];
  if (font) rules.push(`--cv-font: ${font};`, `--agent-host-font-family: ${font};`);
  if (size) {
    const lineHeight = Math.round(size * 1.625 * 100) / 100;
    rules.push(
      `--cv-font-size: ${size}px;`,
      `--cv-line-height: ${lineHeight}px;`,
      `--cv-base-font-size: ${size}px;`,
      `--cv-base-line-height: ${lineHeight}px;`,
    );
  }
  return rules.length ? `:root { ${rules.join(" ")} }` : "";
}

/** `editors.list` for a variant that names none: Zed by default, then two others (folderActions.ts). */
export const GALLERY_EDITORS = {
  default: { id: "zed", name: "Zed" },
  others: [
    { id: "vscode", name: "Visual Studio Code" },
    { id: "cursor", name: "Cursor" },
  ],
};

const UPLOAD_STEPS = new Set(["chat.upload.begin", "chat.upload.chunk", "chat.upload.finish", "chat.upload.cancel"]);

/** A variant under a whole look (golden/look.ts) as the app would push it: the setup's `agentPane.*`
 * settings under the variant's display, its agent-pane/theme.css after the font's stylesheet, its
 * composer look, and the theme file's agent pane surface as the pane's page. */
function withLook(state: AgentPaneVariant, context: StageContext): AgentPaneVariant & { userCSS: string } {
  const fontCSS = agentPaneFontCSS(context.env.fontFamily, context.env.fontSize);
  const look = state.look;
  if (!look) return { ...state, userCSS: fontCSS };
  const page = look.schemes[schemeOf(context.env.colorScheme)].surfaces?.agentPane;
  return {
    ...state,
    // A setup's own agentPane.composerLook, after a registry entry's pick (looks.json).
    composerLook:
      state.composerLook ?? look.composerLook ?? (lookComposerLook(look) as AgentPaneVariant["composerLook"]),
    display: { ...lookDisplay(look), ...state.display },
    theme: { ...(page && { pageBackground: page, surfaceBackground: page }), ...state.theme },
    userCSS: [fontCSS, look.themeCSS ?? ""].filter(Boolean).join("\n"),
  };
}

export async function mountAgentPane(variant: AgentPaneVariant, context: StageContext): Promise<void> {
  const state = withLook(variant, context);
  await installPaneStrings();
  installChipHost(state.chipHost);
  resetSummaryCards();
  setPreviewComposerLook(state.composerLook);
  // Only the gallery's mock daemon reads these. Clear them between staged variants, so one
  // capture's negative auth cannot leak into the next fixture.
  Object.assign(globalThis, {
    cmuxAcpmuxMockHarnesses: state.mockHarnesses,
    cmuxAcpmuxMockHarnessHealth: state.mockHarnessHealth,
    cmuxAcpmuxMockNative: state.native,
    cmuxAcpmuxMockSessionAuth: state.mockSessionAuth,
    cmuxAcpmuxMockCapabilities: state.mockCapabilities,
    cmuxAcpmuxMockTrustPending: state.mockTrustPending,
    cmuxAcpmuxMockStart: state.mockStart,
  });
  const snapshot = structuredClone(state.snapshot);
  if (state.recording) {
    const { rowsFromRecording } = await import("../fixtures/recording");
    const { harness } = state.recording;
    snapshot.rows = await rowsFromRecording(await state.recording.events(), harness);
    if (snapshot.summary) snapshot.summary = { ...snapshot.summary, harness, family: harness };
    snapshot.sessions = snapshot.sessions.map((entry) => ({ ...entry, harness }));
  }
  const answer = (value: unknown) => ({ ok: true, value });
  // The app's staged upload (cloudUploads.ts: begin, base64 chunks, finish, cancel), so a pasted
  // file goes through the path the app runs. A variant that answers or delays a step in `native` /
  // `nativeDelayMs` takes it over (a refused begin is an older host: the pane uses `chat.upload`).
  // A finished file's path is the one the variant's `chat.upload` fixture gives its name, else one
  // under the gallery's Chat Uploads.
  const uploads = new Map<string, { name: string; size: number; received: number; index: number }>();
  const batches = new Map<string, { files: { name?: unknown; size?: unknown }[]; next: number }>();
  const fixturePath = (name: string): string | undefined => {
    const legacy = state.native?.["chat.upload"] as { uploads?: { name?: unknown; path?: unknown }[] } | undefined;
    const path = legacy?.uploads?.find((upload) => upload.name === name)?.path;
    return typeof path === "string" ? path : undefined;
  };
  const stageUpload = (message: Message): unknown => {
    const method = message.method ?? "";
    if (!UPLOAD_STEPS.has(method)) return undefined;
    const taken = Object.hasOwn(state.native ?? {}, method) || Object.hasOwn(state.nativeDelayMs ?? {}, method);
    if (taken) return undefined;
    const params = message.params ?? {};
    if (method === "chat.upload.begin") {
      const name = String(params.name ?? "");
      const size = Number(params.size ?? 0);
      // A paste of several files: the first begin names them all (`batch`) and gets a batch token;
      // each later file presents it and must be the manifest's next entry, as the host checks.
      let batchToken: string | undefined;
      if (Array.isArray(params.batch)) {
        if (params.batchToken !== undefined) return null;
        batchToken = `gallery-batch-${batches.size}`;
        batches.set(batchToken, { files: params.batch as { name?: unknown; size?: unknown }[], next: 0 });
      }
      const batch = batches.get(batchToken ?? String(params.batchToken ?? ""));
      if (params.batchToken !== undefined && !batch) return null;
      if (batch) {
        const expected = batch.files[batch.next++];
        if (expected?.name !== name || expected?.size !== size) return null;
      }
      const index = uploads.size;
      const token = `gallery-upload-${index}-${name}`;
      uploads.set(token, { name, size, received: 0, index });
      return { token, size, chunkSize: 256 * 1024, ...(batchToken ? { batchToken } : {}) };
    }
    const token = String(params.token ?? "");
    const upload = uploads.get(token);
    if (!upload) return null;
    if (method === "chat.upload.chunk") {
      if (Number(params.offset) !== upload.received) return null;
      upload.received += atob(String(params.data ?? "")).length;
      return { offset: upload.received };
    }
    if (method === "chat.upload.finish" && upload.received === upload.size)
      return {
        path:
          fixturePath(upload.name) ??
          `/Users/dev/Library/Application Support/cmux/Chat Uploads/1/${upload.index}/${upload.name}`,
      };
    return null;
  };
  const deliver = () => {
    const bridge = window.cmuxAcpmuxBridge;
    if (!bridge) return;
    bridge.applyTheme({ ...context.agentTheme, ...state.theme });
    bridge.applyCustomization({ themeCSS: state.userCSS });
    // The chat's look as the app's `display` push sends it (none: the default look).
    setChatDisplay(state.display ?? {});
    bridge.applyWorkflowLabs?.(state.workflowLabs !== false);
    const query = new URLSearchParams(location.search);
    const script = query.get("script");
    const slot = query.get("slot");
    if (!script && !slot) {
      bridge.receive(structuredClone(snapshot));
      return;
    }
    // `slot=` (an extension's renderer) and `script=` (the chat on a loop): scripts.ts, through the
    // same `receive`.
    void import("./scripts").then(({ applySlot, playScript }) => {
      const base = applySlot(slot, snapshot);
      window.cmuxAcpmuxBridge?.receive(structuredClone(base));
      if (!script || scriptStarted) return;
      scriptStarted = true;
      playScript(script, base, (next) => window.cmuxAcpmuxBridge?.receive(next), { loop: query.get("loop") !== "0" });
    });
  };
  let scriptStarted = false;
  const next = (method: string | undefined) => {
    const after =
      method && state.afterCall && Object.hasOwn(state.afterCall, method) ? state.afterCall[method] : undefined;
    // In a task after the answer, as the app's transport sends a snapshot.
    if (after) setTimeout(() => window.cmuxAcpmuxBridge?.receive(structuredClone(after)), 0);
  };
  const handle = (message: Message) => {
    context.log(message.method ?? "?", message.params);
    next(message.method);
    switch (message.method) {
      case "ready":
        // The snapshot follows the answer, as the app's transport sends it: in a task after the
        // pane has read the answer (a new chat or New Tab page resets its snapshot right then).
        setTimeout(deliver, 0);
        return answer({ protocolVersion: 1, transport: "preview", machineName: "This Mac", ...state.ready });
      case "project.list":
      case "file.search":
        return answer(state.native?.[message.method] ?? []);
      default: {
        // The editors this Mac has (folderActions.ts): a variant's own list, else three installed.
        if (message.method === "editors.list" && !Object.hasOwn(state.native ?? {}, message.method))
          return answer(GALLERY_EDITORS);
        const staged = stageUpload(message);
        if (staged !== undefined) return answer(staged);
        // A New Tab page's host answers its context at once, before `ready` (AgentPaneNavigation,
        // adoption.ts `useEarlyNewTabContext`), so the page's first screen is New Tab. Answering
        // nothing here settled the page as a chat: it drew the chat composer until `ready` carried
        // `newTab`, then the composer jumped 406 px down (gallery-health load move, every New Tab state).
        if (message.method === "newTab.context" && !Object.hasOwn(state.native ?? {}, "newTab.context"))
          return answer(state.ready && "newTab" in state.ready ? { newTab: state.ready.newTab } : null);
        const fixture = state.native?.[message.method ?? ""];
        const value = (typeof fixture === "function" ? fixture(message.params) : fixture) ?? null;
        // `{ nativeError: {code, userMessage?} }` answers as the app's refusal of the call.
        if (value && typeof value === "object" && "nativeError" in value)
          return { ok: false, error: (value as { nativeError: unknown }).nativeError };
        return answer(value);
      }
    }
  };
  const stubWebkit = {
    messageHandlers: {
      agentSession: {
        // A stand-in, not the app: the pane's flicker detector (acpmux/flickerLog.ts) stays off.
        standIn: true,
        postMessage: (message: Message) => {
          const reply = handle(message);
          const delay = state.nativeDelayMs?.[message.method ?? ""];
          return delay ? new Promise((resolve) => setTimeout(() => resolve(reply), delay)) : Promise.resolve(reply);
        },
      },
    },
  };
  // In a real WKWebView (the native view shell) `window.webkit` is the host's own namespace and
  // may not take an assignment: shadow it on the window instead, so the pane talks to this stand-in.
  try {
    (window as unknown as { webkit: unknown }).webkit = stubWebkit;
  } catch {}
  if ((window as unknown as { webkit?: unknown }).webkit !== stubWebkit)
    Object.defineProperty(window, "webkit", { value: stubWebkit, configurable: true, writable: true });
  document.documentElement.dataset.cmuxWebviewKind = "acpmux-agent-session";
  // Before the pane's scripts run, as AgentPaneTunables.documentScript sets them in the app.
  for (const [name, value] of Object.entries(state.documentAttributes ?? {}))
    document.documentElement.setAttribute(`data-${name}`, value);
  if (state.experiments) globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, ...state.experiments };
  // The desktop layer first (the pane's mount.tsx imports it): it inserts desktop.css and the liquid
  // glass (ui/glass/glass.css) on their own, and the pane's sheet, which holds them in the shipped
  // order ahead of the pane's own sheets, must come after so a surface's rules outrank `.ui-glass`
  // as they do in the app.
  await import("../../pages/shared/desktop");
  await import("virtual:cmux-gallery/agent-pane.css");
  await import("katex/dist/katex.min.css");
  // Mock pages need their daemon before mounting: the ready reply schedules the fixture
  // snapshot, which must not paint while the mock transport's chunk is still loading.
  if (state.ready?.transport === "mock") prepareMockTransport(await import("../../agent-session/acpmux/mock"));
  // Settings > Advanced > Experiments switches on, as the app's `applyExperiments` push sends them.
  if (state.experimentSwitches)
    (await import("../../experiments/switches")).setExperimentSwitches(state.experimentSwitches);
  // Opened before the chat binds: the first chat's own choice (a new pane starts with it closed).
  if (state.sessionInfoOpen)
    (await import("../../agent-session/acpmux/session-info/sessionInfoState")).setSessionInfoOpen(true);
  const { mountAcpmux } = await import("../../agent-session/acpmux/mountModel");
  // Static chat previews already have their final snapshot. Do not first mount an empty shell
  // and simulate a network delivery of data we hold. Scenes specifying a handshake, New Tab
  // context or a delayed host still exercise the normal asynchronous startup.
  const initialChat =
    !state.ready && !state.nativeDelayMs?.ready && !state.native?.["newTab.context"]
      ? { snapshot: structuredClone(snapshot), machineName: "This Mac", workflowLabs: state.workflowLabs }
      : undefined;
  if (initialChat) {
    const { applyPaneTheme, applyPaneThemeCSS } = await import("../../agent-session/acpmux/paneTheme");
    applyPaneTheme({ ...context.agentTheme, ...state.theme });
    applyPaneThemeCSS(state.userCSS);
    setChatDisplay(state.display ?? {});
  }
  // mount.tsx imports some pane sheets itself (styles.css, diffTokens.css, composerFooterShared.css,
  // #26126). The app's bundle drops those imports and ships each sheet once in dev.tsx's order, but
  // here each lands as a second copy after the pane's sheet, so styles.css's base rules outranked the
  // later sheets' (the quiet row took the bar's 10 px padding back). The pane's sheet goes last again,
  // after every copy, so the shipped order wins.
  const paneSheet = document.querySelector('style[data-vite-dev-id$="/agent-pane.virtual.css"]');
  if (paneSheet) document.head.append(paneSheet);
  mountAcpmux(initialChat);
}
