// gallery health's base replay builds only the red entries (CMUX_GALLERY_ENTRIES, galleryEntrySubset): the whole
// gallery's 3,224 modules took ~80 s of every judged shard to replay a handful of states (2026-11-11). Only the
// registry glob's own imports become empty modules, so an entry another module imports is still built for it.
import { describe, expect, test } from "bun:test";
import path from "node:path";
import {
  ALL_GALLERY_INPUTS,
  FRAME_ONLY_GALLERY_INPUTS,
  FRAME_ONLY_NO_DIFF_WORKER_INPUTS,
  GALLERY_CSS_MODULE_ID,
  entrySubsetFiles,
  entrySubsetHosts,
  galleryBuildInputs,
  galleryEntrySubset,
  readEntryIndex,
  subsetNeedsAgentPaneCss,
  subsetNeedsDiffWorker,
} from "../dev-server/galleryHost";

const webviews = path.resolve(import.meta.dir, "..");
const registry = path.join(webviews, "src/gallery/registry.ts");
const index = readEntryIndex();
const file = (id: string) => path.join(webviews, index[id]!);

type Hooks = {
  resolveId: (this: unknown, source: string, importer: string | undefined, options: object) => Promise<unknown>;
  load: (id: string) => string | null;
};

function hooks(entries: string): Hooks {
  const plugin = galleryEntrySubset(entries) as unknown as Hooks;
  return plugin;
}

// What the bundler's own resolution answers: the file the import names, relative to its importer.
const context = {
  resolve: async (source: string, importer: string) => ({ id: path.resolve(path.dirname(importer), source) }),
};
const relative = (id: string) => path.relative(path.dirname(registry), file(id));

describe("gallery entry subset", () => {
  test("names the file of each entry asked for, and nothing for an entry the tree lacks", () => {
    const files = entrySubsetFiles(["agent-pane.transcript", "agent-pane.long-report", "no-such.entry"]);
    expect(files).toEqual(new Set([file("agent-pane.transcript"), file("agent-pane.long-report")]));
  });

  test("an entry that embeds the mock app builds every entry, which the mock app loads by id", () => {
    expect(index["font-study.screen"]).toBeDefined();
    expect(entrySubsetFiles(["agent-pane.transcript", "font-study.screen"])).toBeUndefined();
  });

  test("the registry's import of an entry left out loads as an empty module; a kept one resolves as usual", async () => {
    const { resolveId, load } = hooks("agent-pane.transcript");
    const kept = await resolveId.call(context, relative("agent-pane.transcript"), registry, {});
    expect(kept).toEqual({ id: file("agent-pane.transcript") });
    const skipped = (await resolveId.call(context, relative("agent-pane.long-report"), registry, {})) as string;
    expect(skipped.startsWith("\0")).toBe(true);
    expect(load(skipped)).toBe("export default undefined;");
    expect(load(file("agent-pane.transcript"))).toBeNull();
  });

  test("an entry file another module imports is still built for that importer", async () => {
    const { resolveId } = hooks("agent-pane.transcript");
    const importer = path.join(webviews, "src/agent-session/acpmux/cloudErgonomics/states.tsx");
    expect(await resolveId.call(context, "../CloudStartView.gallery.tsx", importer, {})).toBeNull();
  });

  test("unset, empty or a mock-app entry: every entry is built", async () => {
    for (const entries of ["", " , ", "font-study.screen"]) {
      const { resolveId } = hooks(entries);
      expect(await resolveId.call(context, relative("agent-pane.long-report"), registry, {})).toBeNull();
    }
  });

  test("pure component subset stubs unreachable ./pages and ./agentPane hosts in frame/main.ts", async () => {
    const frameMain = path.join(webviews, "src/gallery/frame/main.ts");
    const ids = "agent-pane.computer-use-preview,agent-pane.elevation-card,agent-pane.glass-toolbar";
    const files = entrySubsetFiles(ids.split(","))!;
    expect(entrySubsetHosts(files)).toEqual(new Set(["component"]));
    expect(subsetNeedsDiffWorker(files)).toBe(false);

    const { resolveId, load } = hooks(ids);
    const pages = (await resolveId.call(context, "./pages", frameMain, {})) as string;
    const agentPane = (await resolveId.call(context, "./agentPane", frameMain, {})) as string;
    expect(pages.startsWith("\0")).toBe(true);
    expect(agentPane.startsWith("\0")).toBe(true);
    expect(load(pages)).toBe("export {};");
    expect(load(agentPane)).toBe("export {};");
    expect(await resolveId.call(context, "./component", frameMain, {})).toBeNull();
  });

  test("agent-pane subset keeps ./agentPane and stubs ./pages; page subset keeps ./pages", async () => {
    const frameMain = path.join(webviews, "src/gallery/frame/main.ts");
    const apFiles = entrySubsetFiles(["agent-pane.transcript"])!;
    expect(entrySubsetHosts(apFiles)).toEqual(new Set(["agent-pane"]));
    const apHooks = hooks("agent-pane.transcript");
    expect(await apHooks.resolveId.call(context, "./agentPane", frameMain, {})).toBeNull();
    const apPages = (await apHooks.resolveId.call(context, "./pages", frameMain, {})) as string;
    expect(apPages.startsWith("\0")).toBe(true);

    const pageId = Object.keys(index).find(
      (id) => index[id]!.includes("pages/settings/") || id.startsWith("pages.settings"),
    )!;
    expect(pageId).toBeDefined();
    const pageFiles = entrySubsetFiles([pageId])!;
    expect(entrySubsetHosts(pageFiles)).toEqual(new Set(["pages"]));
    expect(subsetNeedsDiffWorker(pageFiles)).toBe(true);
    const pageHooks = hooks(pageId);
    expect(await pageHooks.resolveId.call(context, "./pages", frameMain, {})).toBeNull();
  });

  test("galleryBuildInputs respects CMUX_GALLERY_FRAME_ONLY and fails closed on mock-app or page subsets", () => {
    expect(galleryBuildInputs("agent-pane.glass-toolbar", "0")).toEqual({ ...ALL_GALLERY_INPUTS });
    expect(galleryBuildInputs("agent-pane.glass-toolbar", undefined)).toEqual({ ...ALL_GALLERY_INPUTS });
    expect(galleryBuildInputs("agent-pane.glass-toolbar", "1")).toEqual({ ...FRAME_ONLY_NO_DIFF_WORKER_INPUTS });
    expect(galleryBuildInputs("font-study.screen", "1")).toEqual({ ...ALL_GALLERY_INPUTS });
    expect(galleryBuildInputs("", "1")).toEqual({ ...FRAME_ONLY_GALLERY_INPUTS });
    const pageId = Object.keys(index).find(
      (id) => index[id]!.includes("pages/settings/") || id.startsWith("pages.settings"),
    )!;
    expect(galleryBuildInputs(pageId, "1")).toEqual({ ...FRAME_ONLY_GALLERY_INPUTS });
  });

  test("registry.ts transform replaces import.meta.glob with only the kept entries", () => {
    const plugin = galleryEntrySubset("agent-pane.glass-toolbar") as unknown as {
      transform: { handler: (code: string, id: string) => { code: string } | null };
    };
    const sample = 'const loaders = import.meta.glob("../**/*.gallery.{ts,tsx}", { import: "default" });';
    const out = plugin.transform.handler(sample, registry);
    expect(out).not.toBeNull();
    expect(out!.code).toContain("GlassToolbar.gallery.tsx");
    expect(out!.code).not.toContain("import.meta.glob");
    expect(out!.code).not.toContain("ElevationCard.gallery.tsx");
  });

  test("pages.onboarding subset skips diff-worker, pages, agentPane, and agent-pane.css", async () => {
    const files = entrySubsetFiles(["pages.onboarding"])!;
    expect(files.size).toBe(1);
    expect(entrySubsetHosts(files)).toEqual(new Set(["component"]));
    expect(subsetNeedsDiffWorker(files)).toBe(false);
    expect(subsetNeedsAgentPaneCss(files)).toBe(false);
    expect(galleryBuildInputs("pages.onboarding", "1")).toEqual({ ...FRAME_ONLY_NO_DIFF_WORKER_INPUTS });

    const { resolveId, load } = hooks("pages.onboarding");
    const frameMain = path.join(webviews, "src/gallery/frame/main.ts");
    const componentHost = path.join(webviews, "src/gallery/frame/component.tsx");
    const cssStub = (await resolveId.call(context, GALLERY_CSS_MODULE_ID, componentHost, {})) as string;
    expect(cssStub.startsWith("\0")).toBe(true);
    expect(cssStub.endsWith(".css")).toBe(false);
    expect(load(cssStub)).toBe("export {};");
    expect(((await resolveId.call(context, "./pages", frameMain, {})) as string).startsWith("\0")).toBe(true);
    expect(((await resolveId.call(context, "./agentPane", frameMain, {})) as string).startsWith("\0")).toBe(true);
  });

  test("pane: true component entry still requires agent-pane.css", () => {
    const paneComponentId = Object.keys(index).find((id) => {
      const p = path.join(webviews, index[id]!);
      const src = Bun.file(p).size > 0 ? require("node:fs").readFileSync(p, "utf8") : "";
      return /\bexport\s+default\s+componentEntry\b/.test(src) && /\bpane\s*:\s*true\b/.test(src);
    });
    expect(paneComponentId).toBeDefined();
    const files = entrySubsetFiles([paneComponentId!])!;
    expect(subsetNeedsAgentPaneCss(files)).toBe(true);
  });
});
