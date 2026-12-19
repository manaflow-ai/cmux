// Local file:// links and absolute/file:// local images in the Markdown viewer:
// - file:///... and file://localhost/... links classify as "file" / "markdown" (never "unsafe"),
//   resolve cleanly without "Not found" or red broken underlines, and open through the host
//   (including .html/.htm previews and outside-folder links confirmed by the host).
// - Absolute local image paths (/Users/.../anim.gif) and file:///... image URLs route through
//   the host's assetBase (?path=...) so local PNGs/GIFs render inline while path traversal and
//   unsafe schemes stay blocked.
import { afterEach, beforeAll, describe, expect, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { TextSelection } from "@milkdown/kit/prose/state";
import { JSDOM } from "jsdom";
import { markdownAsset, markdownFiles } from "../dev-server/markdownHost";
import type { MarkdownEditor as Editor, MarkdownEditorHost } from "../src/pages/markdown/editor";
import {
  MARKDOWN_OPEN_LINK_OP,
  MARKDOWN_RESOLVE_LINKS_OP,
  parseFileURL,
  resolveImageURL,
} from "../src/pages/markdown/host";
import { htmlPreview } from "../src/pages/markdown/htmlPreview";
import type { LinkHost } from "../src/pages/markdown/linkEditing";
import { LinkRouter } from "../src/pages/markdown/linkRouter";
import { parseLink, type ResolvedLink } from "../src/pages/markdown/links";

let dom: JSDOM;
let MarkdownEditor: typeof Editor;

beforeAll(async () => {
  dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
  const scope = globalThis as Record<string, unknown>;
  for (const key of [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Node",
    "Element",
    "getComputedStyle",
    "MutationObserver",
    "DOMParser",
    "Text",
    "requestAnimationFrame",
    "KeyboardEvent",
    "MouseEvent",
    "Event",
  ])
    scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const rects = () => Object.assign([box()], { item: () => box() });
  for (const prototype of [dom.window.Range.prototype, dom.window.Element.prototype] as unknown as Array<
    Record<string, unknown>
  >) {
    prototype.getClientRects = rects;
    prototype.getBoundingClientRect = box;
  }
  ({ MarkdownEditor } = await import("../src/pages/markdown/editor"));
});

const editors: Editor[] = [];
const tempDirs: string[] = [];
afterEach(async () => {
  for (const editor of editors.splice(0)) await editor.destroy();
  document.body.replaceChildren();
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

describe("parseFileURL and parseLink for file:// links", () => {
  test("parses local file:// URLs into file and markdown links with decoded paths and anchors", () => {
    expect(parseFileURL("file:///Users/demo/artifacts/side-by-side-dark.html")).toBe(
      "/Users/demo/artifacts/side-by-side-dark.html",
    );
    expect(parseFileURL("file:///Users/demo/my%20folder/a+b.htm?v=1#dark")).toBe("/Users/demo/my folder/a+b.htm");
    expect(parseFileURL("file://localhost/Users/demo/notes.md#heading")).toBe("/Users/demo/notes.md");
    expect(parseFileURL("FILE:///Users/demo/doc.MD")).toBe("/Users/demo/doc.MD");

    expect(parseLink("file:///Users/demo/artifacts/side-by-side-dark.html")).toEqual({
      kind: "file",
      href: "file:///Users/demo/artifacts/side-by-side-dark.html",
      path: "/Users/demo/artifacts/side-by-side-dark.html",
      anchor: "",
    });
    expect(parseLink("file:///Users/demo/artifacts/guide.md#overview")).toEqual({
      kind: "markdown",
      href: "file:///Users/demo/artifacts/guide.md#overview",
      path: "/Users/demo/artifacts/guide.md",
      anchor: "overview",
    });
  });

  test("keeps remote file:// hosts, malformed file:// URLs, and other dangerous schemes unsafe", () => {
    for (const href of [
      "file://otherhost/etc/passwd",
      "file://user:pass@localhost/Users/demo/a.html",
      "file://localhost:8080/Users/demo/a.html",
      "file://",
      "file:///Users/demo/bad%00.html",
      "file:///Users/demo/%ZZ.html",
      "javascript:alert(1)",
      "data:text/html,<b>x</b>",
      "vbscript:msgbox",
      "ssh://host",
    ]) {
      expect(parseFileURL(href)).toBeNull();
      expect(parseLink(href).kind).toBe("unsafe");
    }
  });
});

describe("LinkRouter for file:// links", () => {
  function makeRouter(resolvedMap: Record<string, ResolvedLink>) {
    const calls: Array<{ op: string; params: unknown }> = [];
    const navigated: Array<{ path: string; anchor: string }> = [];
    const client = {
      call: async (op: string, params: unknown) => {
        calls.push({ op, params });
        if (op === MARKDOWN_RESOLVE_LINKS_OP) return { links: resolvedMap };
        return {};
      },
    };
    const router = new LinkRouter({
      store: {
        getState: () => ({ config: { path: "/Users/demo/artifacts/motion_previews_gifs.md" } }),
        navigate: async (targetPath: string, anchor: string) => {
          navigated.push({ path: targetPath, anchor });
          return { path: targetPath, anchor, scroll: 0 };
        },
        go: async () => null,
        reload: async () => false,
      } as never,
      client: client as never,
      resolver: { get: (p) => resolvedMap[p] },
      scrollToAnchor: () => false,
      scroll: { get: () => 0, set: () => {} },
    });
    return { router, calls, navigated };
  }

  test("opens an existing file:// .html link through cmux.markdown.openLink", async () => {
    const htmlPath = "/Users/demo/artifacts/side-by-side-dark.html";
    const href = `file://${htmlPath}`;
    const { router, calls, navigated } = makeRouter({
      [htmlPath]: { exists: true, path: htmlPath, kind: "file" },
    });

    await router.follow(href);

    expect(navigated).toEqual([]);
    expect(calls).toEqual([
      {
        op: MARKDOWN_OPEN_LINK_OP,
        params: {
          path: "/Users/demo/artifacts/motion_previews_gifs.md",
          href,
          kind: "file",
          target: htmlPath,
        },
      },
    ]);
  });

  test("navigates in-place for an existing in-folder file:// .md link", async () => {
    const mdPath = "/Users/demo/artifacts/other.md";
    const { router, calls, navigated } = makeRouter({
      [mdPath]: { exists: true, path: mdPath, kind: "markdown" },
    });

    await router.follow(`file://${mdPath}#details`);

    expect(calls).toEqual([]);
    expect(navigated).toEqual([{ path: mdPath, anchor: "details" }]);
  });

  test("does not open a missing in-folder file:// link", async () => {
    const missing = "/Users/demo/artifacts/missing.html";
    const { router, calls } = makeRouter({
      [missing]: { exists: false, path: missing },
    });

    await router.follow(`file://${missing}`);

    expect(calls).toEqual([]);
  });

  test("routes outside-folder file:// links (both .html and .md) through openLink for host confirmation", async () => {
    const outsideHTML = "/Users/demo/other/preview.html";
    const outsideMD = "/Users/demo/other/notes.md";
    const { router, calls, navigated } = makeRouter({
      [outsideHTML]: { exists: false, outside: true, path: outsideHTML },
      [outsideMD]: { exists: false, outside: true, path: outsideMD },
    });

    await router.follow(`file://${outsideHTML}`);
    await router.follow(`file://${outsideMD}`);

    expect(navigated).toEqual([]);
    expect(calls).toEqual([
      {
        op: MARKDOWN_OPEN_LINK_OP,
        params: {
          path: "/Users/demo/artifacts/motion_previews_gifs.md",
          href: `file://${outsideHTML}`,
          kind: "file",
          target: outsideHTML,
        },
      },
      {
        op: MARKDOWN_OPEN_LINK_OP,
        params: {
          path: "/Users/demo/artifacts/motion_previews_gifs.md",
          href: `file://${outsideMD}`,
          kind: "file",
          target: outsideMD,
        },
      },
    ]);
  });
});

describe("resolveImageURL for absolute and file:// local images", () => {
  const ASSET_BASE = "cmux-page://cmux.markdown/__asset/token-123/";

  test("resolves absolute local paths and file:// URLs through assetBase ?path=", () => {
    expect(resolveImageURL("/Users/demo/artifacts/motion.gif", ASSET_BASE)).toBe(
      `${ASSET_BASE}?path=${encodeURIComponent("/Users/demo/artifacts/motion.gif")}`,
    );
    expect(resolveImageURL("file:///Users/demo/artifacts/my%20shot+1.png?v=2#top", ASSET_BASE)).toBe(
      `${ASSET_BASE}?path=${encodeURIComponent("/Users/demo/artifacts/my shot+1.png")}`,
    );
    expect(resolveImageURL("file://localhost/Users/demo/artifacts/anim.webp", ASSET_BASE)).toBe(
      `${ASSET_BASE}?path=${encodeURIComponent("/Users/demo/artifacts/anim.webp")}`,
    );
    expect(resolveImageURL("relative/shot.png", ASSET_BASE)).toBe(`${ASSET_BASE}relative/shot.png`);
  });

  test("rejects traversal, remote file:// hosts, protocol-relative URLs, unsafe schemes, and missing assetBase", () => {
    for (const src of [
      "/Users/demo/../etc/passwd.png",
      "/Users/demo/%2e%2e/secret.png",
      "file:///Users/demo/%2e%2e/secret.png",
      "file://otherhost/Users/demo/shot.png",
      "//cdn.example/shot.png",
      "javascript:alert(1)",
      "../secret.png",
      "/",
    ]) {
      expect(resolveImageURL(src, ASSET_BASE)).toBe("");
    }
    expect(resolveImageURL("/Users/demo/artifacts/motion.gif", undefined)).toBe("");
  });
});

describe("MarkdownEditor file:// link ergonomics and local image rendering", () => {
  async function mount(markdown: string, resolved: Record<string, ResolvedLink>, readOnly = false) {
    const root = document.createElement("div");
    document.body.append(root);
    const opened: string[] = [];
    const requested: string[] = [];
    const ASSET_BASE = "cmux-page://cmux.markdown/__asset/tok/";
    const links: LinkHost = {
      resolved: (p) => resolved[p],
      requestLinks: (paths) => requested.push(...paths),
      linkLabel: (key) => key,
    };
    const imageURL = (src: string) => resolveImageURL(src, ASSET_BASE);
    const host: MarkdownEditorHost = {
      openLink: (href) => opened.push(href),
      imageURL,
      htmlPreview: (html) => htmlPreview(html, imageURL),
      label: (key) => key,
      links,
    };
    const editor = new MarkdownEditor({ root, host, readOnly });
    editors.push(editor);
    await editor.create();
    editor.load(markdown);
    return { root, editor, opened, requested, ASSET_BASE };
  }

  test("valid file:// .html links are not broken, show opensFile in bubble, refresh in place, and open on click", async () => {
    const htmlPath = "/Users/demo/artifacts/side-by-side-dark.html";
    const missingPath = "/Users/demo/artifacts/missing.html";
    const outsidePath = "/Users/demo/other/demo.html";
    const resolved: Record<string, ResolvedLink> = {};
    const { root, editor, opened, requested } = await mount(
      `[Side by side](file://${htmlPath}) and [Missing](file://${missingPath}) and [Outside](file://${outsidePath})\n`,
      resolved,
    );

    expect(requested).toContain(htmlPath);
    expect(requested).toContain(missingPath);
    expect(requested).toContain(outsidePath);

    // Put caret on first link while still checking, then resolve asynchronously and refresh.
    const view = editor.editorView()!;
    let firstPos = -1;
    view.state.doc.descendants((node, pos) => {
      if (firstPos < 0 && node.isText && node.text?.includes("Side by side")) firstPos = pos + 2;
      return firstPos < 0;
    });
    editor.focus();
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, firstPos)));
    expect(editor.overlays.getState().bubble?.info.state).toBe("checking");

    resolved[htmlPath] = { exists: true, path: htmlPath, kind: "file" };
    resolved[missingPath] = { exists: false, path: missingPath };
    resolved[outsidePath] = { exists: false, outside: true, path: outsidePath };
    editor.refreshLinks();

    // Open bubble updated in place without moving the caret.
    const bubble = editor.overlays.getState().bubble;
    expect(bubble?.info.state).toBe("ok");
    expect(bubble?.info.target).toBe(htmlPath);
    expect(bubble?.info.detail).toBe("opensFile · followHint");

    // Clicking the URL in the bubble follows the file:// link.
    bubble?.open();
    expect(opened).toEqual([`file://${htmlPath}`]);

    // Only the missing sibling link gets .md-link-broken; valid and outside links stay clean.
    const anchors = [...root.querySelectorAll("a[href]")];
    expect(anchors).toHaveLength(3);
    expect(anchors[0]!.closest(".md-link-broken") ?? anchors[0]!.querySelector(".md-link-broken")).toBeNull();
    expect(anchors[1]!.closest(".md-link-broken") ?? anchors[1]!.querySelector(".md-link-broken")).not.toBeNull();
    expect(anchors[2]!.closest(".md-link-broken") ?? anchors[2]!.querySelector(".md-link-broken")).toBeNull();

    // Cmd-click directly follows the link in editable mode.
    anchors[0]!.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, metaKey: true }));
    expect(opened).toEqual([`file://${htmlPath}`, `file://${htmlPath}`]);
  });

  test("keeps javascript: and remote file:// schemes neutralized in rendered DOM anchors", async () => {
    const { root } = await mount("[bad](javascript:alert(1)) and [remote](file://otherhost/etc/passwd)\n", {});
    const anchors = [...root.querySelectorAll("a[href]")];
    expect(anchors).toHaveLength(2);
    expect(anchors[0]!.getAttribute("href")).toBe("");
    expect(anchors[1]!.getAttribute("href")).toBe("");
  });

  test("plain click follows a file:// link in read-only mode", async () => {
    const htmlPath = "/Users/demo/artifacts/side-by-side-dark.html";
    const { root, opened } = await mount(
      `[Preview](file://${htmlPath})\n`,
      { [htmlPath]: { exists: true, path: htmlPath, kind: "file" } },
      true,
    );
    const anchor = root.querySelector("a[href]")!;
    anchor.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
    expect(opened).toEqual([`file://${htmlPath}`]);
  });

  test("renders absolute local and file:// images in Markdown and raw HTML through assetBase", async () => {
    const gifPath = "/Users/demo/artifacts/demo.gif";
    const pngPath = "/Users/demo/artifacts/shot.png";
    const { root, ASSET_BASE } = await mount(
      `![motion](${gifPath})\n\n<div>\n<img src="file://${pngPath}" alt="raw">\n</div>\n`,
      {},
    );
    const imgs = [...root.querySelectorAll("img:not(.ProseMirror-separator)")];
    expect(imgs.map((img) => img.getAttribute("src"))).toEqual([
      `${ASSET_BASE}?path=${encodeURIComponent(gifPath)}`,
      `${ASSET_BASE}?path=${encodeURIComponent(pngPath)}`,
    ]);
  });
});

describe("dev-server markdownHost absolute link and asset resolution", () => {
  test("resolves in-folder absolute links and assets while marking out-of-root absolute links outside", () => {
    const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "cmux-md-host-")));
    tempDirs.push(dir);
    const doc = path.join(dir, "motion.md");
    const html = path.join(dir, "side-by-side-dark.html");
    const gif = path.join(dir, "preview.gif");
    fs.writeFileSync(doc, "# Motion\n");
    fs.writeFileSync(html, "<h1>Preview</h1>\n");
    fs.writeFileSync(gif, Buffer.from("GIF89a"));

    const files = markdownFiles(dir, "motion.md");
    expect(files.target(doc, html)).toEqual({ exists: true, path: html, kind: "file" });
    expect(files.target(doc, "/etc/passwd")).toEqual({ exists: false, outside: true, path: "/etc/passwd" });
    expect(markdownAsset(doc, gif)).toEqual({ file: gif, contentType: "image/gif" });
    expect(markdownAsset(doc, "/etc/passwd")).toBeUndefined();
  });
});
