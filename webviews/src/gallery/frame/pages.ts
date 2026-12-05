// Page hosts: the real page entry (src/pages/markdown/main.tsx, src/pages/diff/main.tsx) on an
// in-page cmuxPage host (test/latency/mock-host.ts, the latency harness's) that answers the page's
// ops from the state's data. The config carries the look the app sends: the Ghostty theme pair
// and the code font (`appearance`), and for markdown the `markdown` settings (font family, size).
import { HostError, installMockHost, type HostOp } from "../../../test/latency/mock-host";
import type { DiffCommentRecord } from "../../comments/types";
import type { PageClient } from "../../pages/shared/pageClient";
import { AppsOps, OPEN_ACTION } from "../../pages/apps/types";
import { sampleApps, MockAppsProvider } from "../../pages/apps/mockProvider";
import { NewTabOps } from "../../pages/apps/UseAsNewTab";
import type { PortForward } from "../../pages/cloud/ops";
import { CloudOps, ACTION_RUN as CLOUD_ACTION_RUN, PAGE_COMMAND as CLOUD_PAGE_COMMAND } from "../../pages/cloud/ops";
import { MockCloudProvider } from "../../pages/cloud/mockProvider";
import { sampleTraceList, sampleTraces } from "../../pages/cloud/startTraceFixtures";
import { ACTION_RUN as CHANGELOG_ACTION_RUN, ChangelogOps } from "../../pages/changelog/types";
import { MockChangelogProvider } from "../../pages/changelog/mockProvider";
import { PAINT_AFTER_NAME } from "../../pages/shared/paintGate";
import { diffViewerLabelsFor, diffViewerLanguage, loadDiffViewerLabels } from "../../labels";
import type {
  AppsPageVariant,
  ChangelogPageVariant,
  CloudPageVariant,
  DiffFixtureFile,
  DiffPageVariant,
  EditorPageVariant,
  MarkdownPageVariant,
} from "../format";
import { addPseudoLocales, isPseudo, pseudoText } from "../pseudo";
import type { StageContext } from "./context";
import {
  EDITOR_CHANGES,
  EDITOR_CONFIG_OP,
  EDITOR_EDITED_OP,
  EDITOR_LOOK,
  EDITOR_OPEN_LINK_OP,
  EDITOR_OPEN_OP,
  EDITOR_RECENTS_OP,
  EDITOR_SAVE_OP,
  EDITOR_SET_PREFERENCE_OP,
  type EditorConfig,
  type EditorFile,
} from "../../pages/editor/host";

const hash = (text: string) => {
  let value = 5381;
  for (let index = 0; index < text.length; index += 1) value = (value * 33) ^ text.charCodeAt(index);
  return `h${(value >>> 0).toString(16)}`;
};

export async function mountMarkdownPage(state: MarkdownPageVariant, context: StageContext): Promise<void> {
  // The page reads its tables once, as it loads: the pseudo-locales go in first.
  for (const table of [
    (await import("../../pages/markdown/generated/strings.json")).default,
    (await import("../../viewer-empty/generated/strings.json")).default,
  ])
    addPseudoLocales(table as unknown as Record<string, Record<string, string>>);
  const files = new Map<string, { text: string; hash: string }>();
  if (state.text !== null) files.set(state.path, { text: state.text, hash: hash(state.text) });
  for (const [path, text] of Object.entries(state.files ?? {})) files.set(path, { text, hash: hash(text) });
  const settings = { ...state.settings } as Record<string, unknown>;
  if (context.env.fontFamily || context.env.fontSize)
    settings.font = {
      ...(settings.font as object | undefined),
      ...(context.env.fontFamily && { family: context.env.fontFamily }),
      ...(context.env.fontSize && { size: context.env.fontSize }),
    };
  // The app keeps a file's table column widths with the file (`cmux.markdown.setTableWidths`, its
  // xattr) and sends them back in the config. Here the tab's session storage stands in, so the
  // widths outlive a reload of the frame as they outlive a reopen in the app.
  const widthsKey = (path: string) => `cmux.gallery.markdown.tableWidths:${path}`;
  const tableWidths = (path: string): unknown => {
    try {
      return JSON.parse(sessionStorage.getItem(widthsKey(path)) ?? "null");
    } catch {
      return null;
    }
  };
  const config = (path: string) => {
    const file = files.get(path);
    if (!file) throw new HostError("cmux.markdown.not_found", path);
    return {
      path,
      text: file.text,
      hash: file.hash,
      tableWidths: tableWidths(path),
      readOnly: state.readOnly === true,
      githubRepository: state.githubRepository,
      assetBase: "/__gallery/none/",
      libBase: "/__gallery/none/",
      settings,
      themeCSS: state.themeCSS ?? "",
      appearance: context.appearance,
    };
  };
  const dir = state.path.replace(/[^/]*$/, "");
  const host = installMockHost(
    {
      "cmux.markdown.config": () => {
        if (state.disconnected) throw new HostError("cmux.protocol.closed", "the markdown owner is unavailable");
        return state.text === null ? { pick: true, appearance: context.appearance } : config(state.path);
      },
      "cmux.markdown.open": (params: { path: string }) => config(params.path),
      "cmux.markdown.read": () => {
        const file = files.get(state.path);
        return file ? { text: file.text, hash: file.hash } : { deleted: true };
      },
      "cmux.markdown.save": (params: { path: string; text: string }) => {
        const next = { text: params.text, hash: hash(params.text) };
        files.set(params.path, next);
        return { hash: next.hash };
      },
      "cmux.markdown.rename": (params: { path: string; name: string }) => {
        const trimmed = params.name.trim();
        if (!trimmed || trimmed.includes("/") || trimmed === "." || trimmed === "..") {
          throw new HostError("cmux.markdown.rename_failed", "invalid file name");
        }
        const slash = params.path.lastIndexOf("/");
        const folder = slash >= 0 ? params.path.slice(0, slash + 1) : "";
        const oldName = slash >= 0 ? params.path.slice(slash + 1) : params.path;
        const ext = oldName.includes(".") ? oldName.slice(oldName.lastIndexOf(".")) : ".md";
        const finalName = trimmed.includes(".") ? trimmed : `${trimmed}${ext}`;
        const nextPath = `${folder}${finalName}`;
        if (nextPath !== params.path) {
          if (files.has(nextPath)) throw new HostError("cmux.markdown.rename_exists", finalName);
          const entry = files.get(params.path);
          if (entry) {
            files.delete(params.path);
            files.set(nextPath, entry);
          }
          state.path = nextPath;
        }
        return { path: nextPath };
      },
      "cmux.markdown.resolveLinks": (params: { paths: string[] }) => ({
        links: Object.fromEntries(
          params.paths.map((path) => {
            const target = path.startsWith("/") ? path : `${dir}${path.replace(/^\.\//, "")}`;
            return [path, { exists: files.has(target), path: target, kind: "markdown" }];
          }),
        ),
      }),
      "cmux.markdown.listFiles": () => ({ entries: [...files.keys()].map((path) => path.slice(dir.length)) }),
      "cmux.markdown.loadRemoteImages": () => ({ remoteImageBase: "/__gallery/none/" }),
      "cmux.markdown.openLink": () => null,
      // A Run button or Run all opens a terminal or a chat in the app; the gallery opens nothing.
      "cmux.markdown.runBlock": () => ({}),
      "cmux.markdown.runAll": () => ({}),
      "cmux.markdown.setTableWidths": (params: { path: string; value: unknown }) => {
        try {
          if (params.value) sessionStorage.setItem(widthsKey(params.path), JSON.stringify(params.value));
          else sessionStorage.removeItem(widthsKey(params.path));
        } catch {
          // Refused storage only loses the widths on the next reload.
        }
        return null;
      },
      "cmux.markdown.recents": () => ({
        items: Object.keys(state.files ?? {}).map((path, index) => ({
          path,
          openedAt: Date.now() - index * 3_600_000,
        })),
      }),
    },
    ["cmux.markdown.changes", "cmux.markdown.look", "cmux.page.command"],
  );
  host.delayMs = 0;
  const root = document.documentElement;
  root.dataset.cmuxPage = "markdown";
  root.dataset.cmuxWebviewKind = "markdown";
  await import("../../pages/markdown/main");
  // Cmd-F as the app sends it, once the editor has drawn the document.
  const query = state.find;
  if (query) {
    const started = Date.now();
    const openFind = () => {
      if (document.querySelector(".md-doc [contenteditable]") || Date.now() - started > 4_000)
        host.emit("cmux.page.command", { command: "find", text: query });
      else requestAnimationFrame(openFind);
    };
    requestAnimationFrame(openFind);
  }
}

function filePatch(file: DiffFixtureFile): string {
  const before = file.before === undefined ? [] : file.before.replace(/\n$/, "").split("\n");
  const after = file.after === undefined ? [] : file.after.replace(/\n$/, "").split("\n");
  const head =
    file.before === undefined
      ? `diff --git a/${file.path} b/${file.path}\nnew file mode 100644\n--- /dev/null\n+++ b/${file.path}\n`
      : file.after === undefined
        ? `diff --git a/${file.path} b/${file.path}\ndeleted file mode 100644\n--- a/${file.path}\n+++ /dev/null\n`
        : `diff --git a/${file.path} b/${file.path}\n--- a/${file.path}\n+++ b/${file.path}\n`;
  // One hunk over the whole file: every line kept, removed or added (a line-level LCS).
  const rows: string[] = [];
  const table = Array.from({ length: before.length + 1 }, () => Array.from({ length: after.length + 1 }, () => 0));
  for (let i = before.length - 1; i >= 0; i -= 1)
    for (let j = after.length - 1; j >= 0; j -= 1)
      table[i]![j] =
        before[i] === after[j] ? table[i + 1]![j + 1]! + 1 : Math.max(table[i + 1]![j]!, table[i]![j + 1]!);
  let i = 0;
  let j = 0;
  while (i < before.length || j < after.length) {
    if (i < before.length && j < after.length && before[i] === after[j]) {
      rows.push(` ${before[i]}`);
      i += 1;
      j += 1;
    } else if (j < after.length && (i >= before.length || table[i]![j + 1]! >= table[i + 1]![j]!)) {
      rows.push(`+${after[j]}`);
      j += 1;
    } else {
      rows.push(`-${before[i]}`);
      i += 1;
    }
  }
  const start = (lines: string[]) => (lines.length ? 1 : 0);
  return `${head}@@ -${start(before)},${before.length} +${start(after)},${after.length} @@\n${rows.join("\n")}\n`;
}

export function diffPatch(state: DiffPageVariant): string {
  return state.patch ?? (state.files ?? []).map(filePatch).join("");
}

export async function mountDiffPage(state: DiffPageVariant, context: StageContext): Promise<void> {
  await import("../../styles.css");
  if (state.experiments) globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, ...state.experiments };
  const repo = state.repoRoot ?? "/Users/you/src/app";
  const token = "gallery";
  const patch = diffPatch(state);
  const patchPath = `/__patch/${token}/1.patch`;
  const realFetch = window.fetch.bind(window);
  window.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
    const url = new URL(
      typeof input === "string" ? input : input instanceof URL ? input.href : input.url,
      location.href,
    );
    if (url.pathname === patchPath)
      return Promise.resolve(new Response(patch, { headers: { "Content-Type": "text/x-diff" } }));
    return realFetch(input, init);
  }) as typeof fetch;
  // Ordinary gallery locales exercise the same host-free catalog as the app.
  // Pseudo-locales retain a protocol override so synthetic text remains a gallery concern.
  if (isPseudo(context.env.locale)) await loadDiffViewerLabels(diffViewerLanguage([context.env.locale]));
  const labels = isPseudo(context.env.locale)
    ? Object.fromEntries(
        Object.entries(diffViewerLabelsFor(diffViewerLanguage([context.env.locale]))).map(([key, text]) => [
          key,
          pseudoText(text, context.env.locale as "en-XA"),
        ]),
      )
    : undefined;
  const source = { kind: "branch", repoRoot: repo, baseRef: state.baseRef ?? "main" };
  const prefs: Record<string, unknown> = {};
  let comments: DiffCommentRecord[] = [...(state.comments ?? [])];
  const sessionOpened = () => ({
    type: "sessionOpened",
    value: {
      sessionId: "gallery",
      patch: { id: patchPath, mediaType: "text/x-diff", byteLength: patch.length, revision: 1 },
      source,
      generatedPaths: [],
    },
  });
  const host = installMockHost(
    {
      "cmux.diff.config": () => ({
        payload: {
          title: state.title ?? "Changes",
          transport: { kind: "page", endpoint: "", protocolVersion: 1 },
          capabilityToken: token,
          sessionSource: source,
          repoRoot: repo,
          branchBaseRef: source.baseRef,
          sourceOptions: state.sourceOptions,
          layout: state.layout ?? "split",
          layoutSource: "default",
          appearance: context.appearance,
          labels,
          commentsSend: state.commentsSend,
          reviewBrief: state.reviewBrief != null,
        },
        ops: [
          "cmux.diff.comments",
          ...(state.fingerprintError ? ["cmux.diff.git.fingerprint"] : []),
          ...(state.reviewBrief != null ? ["cmux.diff.brief"] : []),
          ...(state.summaries ? ["cmux.diff.summary", "cmux.diff.summaryCheck"] : []),
        ],
      }),
      "cmux.diff.protocolHandshake": () => ({
        type: "handshake",
        value: { protocolVersion: 1, capabilities: ["sessions", "branches"] },
      }),
      "cmux.diff.sessionOpen": async () => {
        if (state.mode === "loading") return await new Promise<never>(() => {});
        if (state.mode === "error")
          throw new HostError(
            state.openError?.code ?? "cmux.diff.open_failed",
            state.openError?.message ?? "git diff failed: not a git repository.",
          );
        return sessionOpened();
      },
      "cmux.diff.git.fingerprint": () => {
        if (state.fingerprintError) throw new HostError(state.fingerprintError.code, state.fingerprintError.message);
        return { fingerprint: hash(patch) };
      },
      "cmux.diff.brief": () => state.reviewBrief,
      "cmux.diff.summaryCheck": () =>
        state.summaries && "refused" in state.summaries
          ? { ready: false, reason: state.summaries.refused }
          : { ready: true, harness: "claude" },
      "cmux.diff.summary": async (params: unknown) => {
        const summaries = state.summaries;
        if (!summaries || "refused" in summaries) throw new Error("no summaries");
        const patch = String((params as { patch?: unknown } | null)?.patch ?? "");
        const hit = Object.entries(summaries.sentences).find(([needle]) => patch.includes(needle));
        await new Promise((resolve) => setTimeout(resolve, summaries.delayMs ?? 0));
        if (!hit) throw new Error("no sentence");
        return { text: hit[1], key: "gallery", cached: false };
      },
      "cmux.diff.sessionClose": () => ({ type: "sessionClosed" }),
      "cmux.diff.branchList": () => ({
        type: "branches",
        value: {
          groups: state.branchGroups ?? [
            { id: "suggested", label: "Suggested", rows: [{ ref: "main", label: "main", current: true }] },
          ],
        },
      }),
      "cmux.diff.comments": (params: { method: string; params: Record<string, unknown> }) => {
        if (params.method === "viewedFiles.list") return { files: [] };
        if (params.method === "viewerPrefs.get") return { preferences: prefs };
        if (params.method === "comments.list")
          return state.commentsReview ? { comments, review: state.commentsReview } : { comments };
        if (params.method === "comments.save") {
          const input = params.params.comment as DiffCommentRecord;
          const now = new Date(0).toISOString();
          const saved = { ...input, id: input.id ?? `gallery-${comments.length + 1}`, createdAt: now, updatedAt: now };
          comments = [...comments.filter((entry) => entry.id !== saved.id), saved];
          return { comment: saved };
        }
        if (params.method === "comments.delete") comments = comments.filter((entry) => entry.id !== params.params.id);
        if (params.method === "comments.send") {
          const ids = new Set(params.params.ids as string[]);
          comments = comments.filter((entry) => !ids.has(entry.id));
        }
        // Post to GitHub, answered as the host passes the daemon's answer on (`in_body`).
        if (params.method === "comments.post") {
          const ids = params.params.ids as string[];
          comments = comments.filter((entry) => !ids.includes(entry.id));
          const url = `${state.commentsReview?.url ?? "https://github.com/acme/net/pull/1"}#pullrequestreview-1`;
          return { url, posted: ids.length, in_body: 0, cleared: ids };
        }
        return {};
      },
    },
    ["cmux.diff.events", "cmux.diff.languages"],
  );
  host.delayMs = 0;
  const root = document.documentElement;
  root.dataset.cmuxPage = "diff";
  root.dataset.cmuxWebviewKind = "diff";
  await import("../../pages/diff/main");
}

function pageOps(
  provider: PageClient,
  operations: readonly string[],
  state: {
    mode?: "loading" | "error";
    firstOperation: string;
    error?: { code: string; message: string };
  },
): Record<string, HostOp> {
  let firstFailure = true;
  return Object.fromEntries(
    operations.map((operation) => [
      operation,
      async (params: unknown) => {
        if (state.mode === "loading" && operation === state.firstOperation) return await new Promise<never>(() => {});
        if (state.mode === "error" && operation === state.firstOperation && firstFailure) {
          firstFailure = false;
          throw new HostError(
            state.error?.code ?? "cmux.page.failed",
            state.error?.message ?? "The sample host failed.",
          );
        }
        return provider.call(operation, params);
      },
    ]),
  );
}

function clickLater(selector: string): void {
  setTimeout(() => document.querySelector<HTMLElement>(selector)?.click(), 80);
}

export async function mountAppsPage(state: AppsPageVariant, _context: StageContext): Promise<void> {
  const provider = new MockAppsProvider(JSON.parse(JSON.stringify(state.data)) as ReturnType<typeof sampleApps>);
  if (state.detailError) {
    provider.failNext(AppsOps.catalogGet, new HostError(state.detailError.code, state.detailError.message));
  }
  const host = installMockHost(
    pageOps(
      provider,
      [
        ...Object.values(AppsOps),
        OPEN_ACTION.op,
        NewTabOps.get,
        NewTabOps.set,
        "cmux.page.connection",
        "cmux.page.command",
      ],
      {
        mode: state.mode === "normal" ? undefined : state.mode,
        firstOperation: AppsOps.catalogList,
        error: state.error,
      },
    ),
    [AppsOps.watch, "cmux.page.connection", "cmux.page.command"],
  );
  host.delayMs = 0;
  if (state.hash) location.hash = state.hash;
  document.documentElement.dataset.cmuxPage = "apps";
  document.documentElement.dataset.cmuxWebviewKind = "apps";
  await import("../../pages/apps/main");
  if (state.action === "install") clickLater(".apps-button.primary");
}

export async function mountCloudPage(state: CloudPageVariant, _context: StageContext): Promise<void> {
  const provider = new MockCloudProvider({ signedIn: state.signedIn ?? true, unsupported: [] });
  provider.machines = JSON.parse(JSON.stringify(state.machines));
  provider.snapshots = JSON.parse(JSON.stringify(state.snapshots));
  if (state.ports) provider.edge.forwards = JSON.parse(JSON.stringify(state.ports)) as PortForward[];
  if (state.maxActive !== undefined) provider.account.plan.max_active = state.maxActive;
  // The list stays down: the sheet reads it again on its own, so a one-time failure would heal at once.
  if (state.snapshotsFail) provider.failAlways = CloudOps.snapshotList;
  if (state.retention) provider.retention = JSON.parse(JSON.stringify(state.retention));
  if (state.machinesCap !== undefined) provider.machinesCap = state.machinesCap;
  if (state.freeUp) provider.freeUp = state.freeUp;
  if (state.idle) provider.idle = [...state.idle];
  if (state.retentionForbidden) provider.retentionForbidden = true;
  if (state.spendCap) provider.spendCap = { ...state.spendCap };
  if (state.memberBudget) provider.memberBudget = { ...state.memberBudget };
  if (state.startTraces) {
    const now = Date.now();
    provider.startTraces = { list: sampleTraceList(now), traces: sampleTraces(now) };
  }
  // The page reads auth again on its own after a failure: an error frame keeps failing, or it heals at once.
  if (state.mode === "error") provider.failAlways = CloudOps.authStatus;
  if (state.pool) provider.pool = { ...state.pool };
  if (state.spendLimitForbidden) provider.spendLimitForbidden = true;
  if (state.surge) provider.surge = JSON.parse(JSON.stringify(state.surge));
  if (state.paymentPastDue !== undefined) provider.paymentPastDue = state.paymentPastDue;
  if (state.planId) provider.account.plan.plan_id = state.planId;
  if (state.usage !== undefined)
    provider.usage = typeof state.usage === "string" ? state.usage : structuredClone(state.usage);
  const operations = pageOps(provider, [...Object.values(CloudOps), CLOUD_ACTION_RUN, CLOUD_PAGE_COMMAND], {
    mode: state.mode === "normal" || state.mode === "error" ? undefined : state.mode,
    firstOperation: CloudOps.authStatus,
    error: state.error,
  });
  if (state.pendingAction) {
    const pendingOp =
      state.pendingAction === "forward"
        ? CloudOps.portForward
        : state.pendingAction === "close"
          ? CloudOps.portClose
          : CLOUD_ACTION_RUN;
    const pending = operations[pendingOp];
    operations[pendingOp] = async (params, context) => {
      if (state.pendingAction === "browser" && (params as { action?: string }).action !== "browser.tab.open")
        return pending(params, context);
      return await new Promise<never>(() => undefined);
    };
  }
  const host = installMockHost(operations, [
    CloudOps.machineWatch,
    CloudOps.fileTransferChanged,
    CloudOps.authWatch,
    "cmux.page.connection",
    CLOUD_PAGE_COMMAND,
  ]);
  host.delayMs = 0;
  document.documentElement.dataset.cmuxPage = "cloud";
  document.documentElement.dataset.cmuxWebviewKind = "cloud";
  document.documentElement.dataset.cloudMachinesLayout = state.layout ?? "rows";
  document.documentElement.dataset.cloudSpendLimit = state.pool || state.spendLimitSwitch ? "on" : "off";
  if (state.hash) location.hash = state.hash;
  await import("../../pages/cloud/main");
  if (state.action === "select-machine") clickLater(".cloud-machine");
  if (state.action === "create") clickLater(".cloud-create-button");
  if (state.action === "get") clickLater(".cloud-store-get");
  if (state.action === "create-at-cap") {
    clickLater(".cloud-create-button");
    setTimeout(() => document.querySelector<HTMLElement>(".cloud-create-submit")?.click(), 320);
  }
  if (state.action === "cleanup-team") {
    setTimeout(() => {
      const team = document.querySelector<HTMLDetailsElement>(".cloud-cleanup-team");
      if (team) team.open = true;
    }, 240);
  }
  // The first row's Resume (a paused machine): a start the spending cap or the member's budget refuses.
  if (state.action === "resume") clickLater(".cloud-machine-toggle");
  if (state.action === "ports-pending") {
    clickLater(".cloud-machine");
    setTimeout(() => {
      const input = document.querySelector<HTMLInputElement>(".cloud-forward-port");
      if (input && state.pendingAction === "forward") {
        const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set;
        setter?.call(input, "3000");
        input.dispatchEvent(new Event("input", { bubbles: true }));
        document.querySelector<HTMLElement>(".cloud-forward-add")?.click();
      } else {
        document
          .querySelector<HTMLElement>(
            state.pendingAction === "browser" ? ".cloud-forward-browser" : ".cloud-forward-close",
          )
          ?.click();
      }
    }, 320);
  }
  if (state.action === "ports-shared") {
    clickLater(".cloud-machine");
    setTimeout(() => document.querySelector<HTMLElement>(".cloud-forward-share")?.click(), 320);
  }
}

export async function mountChangelogPage(state: ChangelogPageVariant, _context: StageContext): Promise<void> {
  const provider = new MockChangelogProvider(JSON.parse(JSON.stringify(state.notes)), state.current);
  // Every changelog operation the page calls (its reels too), as the app's host serves them.
  const host = installMockHost(
    pageOps(provider, [...Object.values(ChangelogOps), CHANGELOG_ACTION_RUN], {
      mode: state.mode === "normal" ? undefined : state.mode,
      firstOperation: ChangelogOps.list,
      error: state.error,
    }),
    [],
  );
  host.delayMs = 0;
  if (state.route) history.replaceState(null, "", state.route);
  document.documentElement.dataset.cmuxPage = "changelog";
  document.documentElement.dataset.cmuxWebviewKind = "changelog";
  await showAfterPaintHold(() => import("../../pages/changelog/main"));
}

/**
 * Mounts a page that holds its first frame (pages/shared/paintGate.ts `holdFirstPaint`) and shows
 * it once that hold settles, as the app's host does (PagePaintProbe, PanePaintHold): the reader's
 * first frame is the page with its first screen's data in. Without it the stage painted the
 * loading placeholders whenever the mock host's replies (a timer each) came after the first
 * frame, and the days under them moved as the notes arrived: pages.changelog#sheet scored 0 in one
 * render and 0.248 in the next. Hidden with `display: none` (no boxes, so nothing it lays out
 * meanwhile counts as a shift; a section sizes nothing, so each day near the viewport, and those
 * under it, load their notes at once); the page's own 400 ms bound still shows a late page.
 */
async function showAfterPaintHold(mount: () => Promise<unknown>): Promise<void> {
  const root = document.getElementById("root");
  const display = root?.style.display ?? "";
  if (root) root.style.display = "none";
  try {
    await mount();
    await (window as unknown as Record<string, unknown>)[PAINT_AFTER_NAME];
  } finally {
    if (root) root.style.display = display;
  }
}

const never = (): Promise<never> => new Promise(() => undefined);

function fixtureHash(text: string): string {
  let value = 2166136261;
  for (let index = 0; index < text.length; index += 1) value = Math.imul(value ^ text.charCodeAt(index), 16777619);
  return `gallery-${(value >>> 0).toString(16)}`;
}

function editorError(state: EditorPageVariant): HostError | undefined {
  switch (state.error) {
    case "network":
      return new HostError("cmux.protocol.closed", "the editor owner is unavailable");
    case "permission":
      return new HostError("cmux.editor.read_only", "the file is not writable");
    case "not-found":
      return new HostError("cmux.editor.not_found", "the file does not exist");
    case "not-file":
      return new HostError("cmux.editor.not_file", "the path is a folder");
    case "too-large":
      return new HostError("cmux.editor.too_large", "the file is too large to open");
    default:
      return undefined;
  }
}

function editorConfig(
  file: EditorFile,
  state: EditorPageVariant,
  context: StageContext,
  recoveredText?: string,
): EditorConfig {
  return {
    ...file,
    ...(recoveredText !== undefined ? { recoveredText } : {}),
    size: file.size ?? file.text.length,
    settings: state.settings,
    appearance: context.appearance,
    themeCSS: "",
  };
}

export async function mountEditorPage(state: EditorPageVariant, context: StageContext): Promise<void> {
  const path = state.path ?? "/Users/you/src/atlas-web/src/main.ts";
  const text = state.text ?? 'export const greeting = "hello from the gallery";\n';
  const files = new Map<string, EditorFile>();
  const base: EditorFile = {
    path,
    text,
    hash: state.hash ?? fixtureHash(text),
    size: state.size ?? text.length,
    readOnly: state.readOnly,
    readOnlyReason: state.readOnlyReason,
  };
  files.set(path, base);
  for (const [filePath, file] of Object.entries(state.files ?? {})) files.set(filePath, file);
  for (const recent of state.recents ?? [])
    if (!files.has(recent.path))
      files.set(recent.path, {
        path: recent.path,
        text: "// Recent gallery file\n",
        hash: fixtureHash(recent.path),
        size: 22,
      });
  const failure = editorError(state);
  const host = installMockHost(
    {
      [EDITOR_CONFIG_OP]: () => {
        if (state.loading) return never();
        if (failure) throw failure;
        if (state.path === undefined && state.text === undefined && !state.files) return { pick: true };
        return editorConfig(base, state, context, state.recoveredText);
      },
      [EDITOR_OPEN_OP]: (params: { path: string }) => {
        const file = files.get(params.path);
        if (!file) throw new HostError("cmux.editor.not_found", "the file does not exist");
        return editorConfig(file, state, context);
      },
      [EDITOR_SAVE_OP]: (params: { path: string; text: string; baseHash: string | null }) => {
        const current = files.get(params.path);
        if (current && current.hash !== params.baseHash)
          throw new HostError("cmux.editor.conflict", "the file changed on disk", {
            hash: current.hash,
            text: current.text,
          });
        if (state.readOnly) throw new HostError("cmux.editor.read_only", "the file is not writable");
        const next = { path: params.path, text: params.text, hash: fixtureHash(params.text), size: params.text.length };
        files.set(params.path, next);
        host.emit(EDITOR_CHANGES, { path: params.path, hash: next.hash, text: next.text });
        return { hash: next.hash };
      },
      [EDITOR_SET_PREFERENCE_OP]: () => ({}),
      [EDITOR_RECENTS_OP]: () => ({
        items: state.recents ?? [
          { path, name: path.split("/").pop(), openedAt: Date.now() },
          ...Array.from({ length: 8 }, (_, index) => ({
            path: `/Users/you/src/atlas-web/src/feature-${index + 1}/module.ts`,
            openedAt: Date.now() - (index + 1) * 86_400_000,
          })),
        ],
        home: "/Users/you",
      }),
      ["cmux.editor.chooseFile"]: () => ({ path }),
      [EDITOR_OPEN_LINK_OP]: () => null,
      [EDITOR_EDITED_OP]: () => null,
    },
    [EDITOR_CHANGES, EDITOR_LOOK, "cmux.page.command"] as const,
  );
  host.delayMs = 0;
  const root = document.documentElement;
  root.dataset.cmuxPage = "editor";
  root.dataset.cmuxWebviewKind = "editor";
  await import("../../pages/editor/main");
  if (state.conflict) {
    const emitConflict = () => {
      host.emit(EDITOR_CHANGES, {
        path,
        hash: state.conflict!.hash,
        text: state.conflict!.text,
        deleted: state.conflict!.deleted,
      });
    };
    const started = Date.now();
    const waitForView = () => {
      const editor = (window as unknown as { __cmuxEditor?: { view?: () => unknown } }).__cmuxEditor;
      if (editor?.view?.() || Date.now() - started > 4_000) emitConflict();
      else window.setTimeout(waitForView, 100);
    };
    waitForView();
  }
}

// These pages already have protocol-faithful mock providers. Keep their mutations and streams.
export { mountSettingsPage, mountPasswordsPage } from "./settingsPasswords";

export { mountHistoryPage, mountKeybindingsPage } from "./historyKeybindings";

export { mountIconPickerPage } from "./iconPicker";
