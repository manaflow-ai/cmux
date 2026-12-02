// cmux-web-test-timeout: 240
// The real diff viewer in real engines (headless Chromium and WebKit from
// Playwright), over a 2,000-file patch with two 20,000-line files
// (test/browser/diff-virtualization.html, served by the webviews dev server):
// - @pierre/diffs CodeView keeps the mounted files and line rows bounded by
//   the viewport wherever the viewer is scrolled;
// - jump-to-file lands an unmounted file's header at the top;
// - collapsing a file from its stuck header keeps that header at the top;
// - the header bar toggles on a click anywhere, not on its controls and not
//   after a drag-select, and from the keyboard;
// - a file row click in the files tree expands (and scrolls to) a collapsed
//   file, collapses a file whose header is in place, and otherwise scrolls
//   only, sharing the header bar's collapsed state.
//
// The engines come from `playwright install chromium webkit`. Where they are
// not installed (the Linux CI image), the browser cases are skipped and say so.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import net from "node:net";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { stopDevServer } from "./support/devServer";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmDevServer } from "./support/warmDevServer";

await requireBrowserLane("diff-virtualization.test.ts", async () => {
  setDefaultTimeout(120_000);
  const webviews = path.resolve(import.meta.dir, "..");
  const engines: [string, BrowserType][] = [
    ["chromium", chromium],
    ["webkit", webkit],
  ];
  // An engine counts as installed when it launches.
  const installed: [string, BrowserType][] = [];
  for (const engine of engines) {
    try {
      const browser = await engine[1].launch({ headless: true });
      await browser.close();
      installed.push(engine);
    } catch {
      // Not installed here.
    }
  }
  if (installed.length < engines.length) {
    console.warn(
      `diff-virtualization: skipping ${engines
        .filter((engine) => !installed.includes(engine))
        .map(([name]) => name)
        .join(", ")} (run \`bunx playwright install chromium webkit\`)`,
    );
  }

  const VIEWPORT = { width: 1200, height: 800 };
  // CodeView renders the viewport plus its 200px overscroll on each side.
  const OVERSCROLL = 200;
  const LINE_HEIGHT = 20;
  // Twice the ideal window leaves room for hunk batching across the mounted files.
  const MAX_ROWS = Math.ceil((VIEWPORT.height + OVERSCROLL * 2) / LINE_HEIGHT) * 2;
  const MAX_FILES = 16;

  let server: ChildProcess | null = null;
  let base = "";

  beforeAll(async () => {
    if (installed.length === 0) {
      return;
    }
    const port = await new Promise<number>((resolve) => {
      const probe = net.createServer().listen(0, "127.0.0.1", () => {
        const { port } = probe.address() as net.AddressInfo;
        probe.close(() => resolve(port));
      });
    });
    server = spawn(path.join(webviews, "node_modules/.bin/vp"), ["dev", "--port", String(port), "--strictPort"], {
      cwd: webviews,
      stdio: ["ignore", "pipe", "pipe"],
    });
    base = `http://127.0.0.1:${port}`;
    await new Promise<void>((resolve, reject) => {
      const onData = (chunk: Buffer) => (String(chunk).includes(`${port}`) ? resolve() : undefined);
      server!.stdout!.on("data", onData);
      server!.stderr!.on("data", onData);
      server!.on("exit", (code) => reject(new Error(`dev server exited ${code}`)));
    });
    await warmDevServer(base, "/test/browser/diff-virtualization.html");
  }, 240_000);

  afterAll(() => {
    stopDevServer(server);
  });

  /** Mounted files and line rows, and how many of them lie outside the viewer. */
  function census() {
    let files = 0;
    let rows = 0;
    let nodes = 0;
    const count = (root: Document | ShadowRoot) => {
      for (const element of root.querySelectorAll("*")) {
        nodes += 1;
        if (element.shadowRoot) {
          count(element.shadowRoot);
        }
      }
    };
    count(document);
    for (const host of document.querySelectorAll("#viewer diffs-container")) {
      files += 1;
      rows += host.shadowRoot!.querySelectorAll("[data-line-index][data-line-type]:not([data-column-number])").length;
    }
    return { files, rows, nodes };
  }

  /**
   * Resolves once the viewer has painted three frames alike (its scroll position and height, and
   * every mounted header's place and state) with its pointer events back on: CodeView has rendered
   * the window, reconciled the measured heights, and ended the scroll that turned pointer events
   * off (it turns them back on 120 ms after the last scroll event).
   */
  async function quiet(page: Page) {
    await page.evaluate(
      () =>
        new Promise<void>((resolve) => {
          let last = "";
          let alike = 0;
          window.cmuxAfterPaint(() => {
            const root = document.querySelector(".code-view-root")!;
            const view = (window as any).__INSTANCE;
            const headers = Array.from(
              document.querySelectorAll(".file-header"),
              (header) =>
                `${header.getBoundingClientRect().top}:${header.querySelector(".file-header-caret")?.getAttribute("aria-expanded")}`,
            ).join();
            const now = `${root.scrollTop}/${root.scrollHeight}/${headers}`;
            alike = now === last ? alike + 1 : 0;
            last = now;
            if (alike < 2 || view.pointerEventsDisabled || view.scrollInteractionFixTimer != null) return true;
            resolve();
            return false;
          });
        }),
    );
  }

  /** The named file's header relative to the viewer top, once it is laid out and the viewer is quiet. */
  async function headerOffset(page: Page, name: string) {
    const find = (name: string) => {
      const viewer = document.querySelector(".code-view-root")!.getBoundingClientRect();
      const header = Array.from(document.querySelectorAll(".file-header")).find(
        (element) => element.querySelector(".file-header-name")?.textContent === name,
      );
      const rect = header?.getBoundingClientRect();
      if (header == null || rect == null || rect.height === 0) {
        return null;
      }
      return {
        offset: Math.round(rect.top - viewer.top),
        expanded: header.querySelector(".file-header-caret")?.getAttribute("aria-expanded") ?? null,
      };
    };
    // A file mounted by a jump, or laid out again after a collapse, renders its
    // header slot a few frames later.
    const laidOut = await page
      .waitForFunction(find, name, { timeout: 5_000 })
      .then(() => true)
      .catch(() => false);
    if (!laidOut) {
      return null;
    }
    await quiet(page);
    return page.evaluate(find, name);
  }

  /** The center of `selector` inside the named file's header. */
  async function pointIn(page: Page, name: string, selector: string) {
    await headerOffset(page, name);
    const point = await page.evaluate(
      ([name, selector]) => {
        const header = Array.from(document.querySelectorAll(".file-header")).find(
          (element) => element.querySelector(".file-header-name")?.textContent === name,
        );
        const rect = header?.querySelector(selector)?.getBoundingClientRect();
        return rect == null
          ? null
          : { x: rect.x + rect.width / 2, y: rect.y + rect.height / 2, left: rect.x, right: rect.right };
      },
      [name, selector],
    );
    if (point == null) {
      throw new Error(`no ${selector} in the ${name} header`);
    }
    return point;
  }

  async function clickIn(page: Page, name: string, selector: string) {
    const point = await pointIn(page, name, selector);
    await page.mouse.click(point.x, point.y);
    await quiet(page);
  }

  /** Clicks the files tree row of `name`, scrolling the tree's own list to it first. */
  /** Shows or hides the files list with its toggle, and waits for its motion to end. */
  async function setFilesShown(page: Page, shown: boolean) {
    const hidden = await page.evaluate(() => document.body.dataset.filesHidden === "true");
    if (hidden !== shown) return;
    await page.click("#files-toggle");
    await page.waitForFunction(
      (shown) =>
        document.body.dataset.filesHidden === String(!shown) &&
        !document.querySelector<HTMLElement>("#files-sidebar")?.dataset.filesMotion,
      shown,
    );
    await quiet(page);
  }

  async function clickTreeRow(page: Page, name: string, approximateRow: number) {
    await setFilesShown(page, true);
    for (let attempt = 0; attempt < 60; attempt += 1) {
      const point = await page.evaluate(
        ([name, approximateRow]) => {
          const all = (root: Document | ShadowRoot, out: Element[] = []) => {
            for (const element of root.querySelectorAll("*")) {
              out.push(element);
              if (element.shadowRoot) {
                all(element.shadowRoot, out);
              }
            }
            return out;
          };
          const elements = all(document);
          const row = elements.find(
            (element) =>
              element.getAttribute("data-type") === "item" &&
              element.getAttribute("data-item-path")?.endsWith(`/${name}`),
          );
          const rect = row?.getBoundingClientRect();
          if (rect != null && rect.height > 0 && rect.top > 140 && rect.bottom < innerHeight - 20) {
            return { x: rect.x + 40, y: rect.y + rect.height / 2 };
          }
          const list = elements.find((element) => element.getAttribute("data-file-tree-virtualized-scroll") === "true");
          if (list != null) {
            list.scrollTop = Math.max(0, Number(approximateRow) * 29 - 300);
          }
          return null;
        },
        [name, approximateRow] as const,
      );
      if (point != null) {
        await quiet(page);
        // The virtualized tree can lay out again while the pointer settles (a loaded WebKit on
        // CI): click only if the row is still under the point, else find it again.
        const still = await page.evaluate(
          ([name, x, y]) => {
            let hit = document.elementFromPoint(Number(x), Number(y));
            while (hit?.shadowRoot != null) {
              const inner = hit.shadowRoot.elementFromPoint(Number(x), Number(y));
              if (inner == null || inner === hit) break;
              hit = inner;
            }
            // Climb out of any shadow root inside the row (an icon element) to the row itself.
            for (let node: Element | null = hit; node != null;) {
              if (node.getAttribute("data-type") === "item") {
                return node.getAttribute("data-item-path")?.endsWith(`/${name}`) === true;
              }
              const root = node.getRootNode();
              node = node.parentElement ?? (root instanceof ShadowRoot ? root.host : null);
            }
            return false;
          },
          [name, point.x, point.y] as const,
        );
        if (!still) {
          continue;
        }
        await page.mouse.click(point.x, point.y);
        await quiet(page);
        return;
      }
      // The tree renders the rows it scrolled to on its next frame.
      await page.evaluate(() => window.cmuxPaintFrame().then(() => window.cmuxPaintFrame()));
    }
    throw new Error(`no tree row for ${name}`);
  }

  /** Jump to a file through the toolbar's jump-to-file palette, and wait for its header to land. The
   *  button shows while the files list is hidden (toolbar-model.ts jumpToFileShown). */
  async function jumpToFile(page: Page, name: string) {
    await setFilesShown(page, false);
    await page.click("button[aria-label='Jump to file']");
    await page.fill("input.jump-palette-input", name);
    await page.keyboard.press("Enter");
    await headerOffset(page, name);
  }

  async function scrollViewer(page: Page, top: number) {
    await page.evaluate((top) => {
      document.querySelector(".code-view-root")!.scrollTop = top;
    }, top);
    // CodeView renders the new window on the next frame and reconciles
    // measured heights on the one after.
    await quiet(page);
  }

  /** Pierre's CodeView instance (it publishes itself as `window.__INSTANCE`). */
  function topOf(page: Page, id: string) {
    return page.evaluate((id) => (window as any).__INSTANCE.getTopForItem(id) as number, id);
  }

  for (const [name, type] of engines) {
    describe.skipIf(!installed.some(([candidate]) => candidate === name))(`diff viewer in ${name}`, () => {
      let browser: Browser;
      let page: Page;

      beforeAll(async () => {
        browser = await type.launch({ headless: true });
        page = await browser.newPage({ viewport: VIEWPORT });
        await installPaintedFrames(page);
        const ready = () =>
          page.waitForFunction(() => document.getElementById("files-sidebar")?.dataset.fileCount === "2000", null, {
            timeout: 60_000,
          });
        // A fresh dev server optimizes dependencies on the first load and then
        // reloads the page once; load twice so the cases run on a settled page.
        await page.goto(`${base}/test/browser/diff-virtualization.html`);
        await ready();
        await page.waitForLoadState("networkidle");
        await page.goto(`${base}/test/browser/diff-virtualization.html`);
        await ready();
        await quiet(page);
      });

      afterAll(async () => {
        await browser?.close();
      });

      for (const action of ["cancel", "save"] as const) {
        test(`closing a comment draft with ${action} releases the gutter button`, async () => {
          const commentsPage = await browser.newPage({ viewport: VIEWPORT });
          try {
            await installPaintedFrames(commentsPage);
            await commentsPage.goto(`${base}/test/browser/diff-virtualization.html?fixture=comments`);
            await commentsPage.waitForFunction(
              () => document.getElementById("files-sidebar")?.dataset.fileCount === "1",
              null,
              { timeout: 60_000 },
            );
            await quiet(commentsPage);
            const gutter = commentsPage.locator('[data-column-number="4"]').first();
            const utility = commentsPage.locator("[data-utility-button]");
            const composer = commentsPage.locator(".comment-composer");
            // On CI the row is sometimes drawn again after the viewer settles, which drops the hover's +
            // (never shown, or detached under the press): a press that opened no composer hovers in again
            // and presses the + where it is drawn, as a person would, a few times before failing.
            for (let attempt = 1; ; attempt++) {
              await commentsPage.mouse.move(0, 0);
              await gutter.hover();
              const plus = await utility.boundingBox({ timeout: 2_000 }).catch(() => null);
              if (plus != null) await commentsPage.mouse.click(plus.x + plus.width / 2, plus.y + plus.height / 2);
              const opened = await composer.waitFor({ timeout: 2_000 }).then(
                () => true,
                () => false,
              );
              if (opened) break;
              if (attempt === 5) throw new Error("hovering line 4 and pressing its + opened no comment composer");
            }
            expect(await commentsPage.evaluate(() => (window as any).__INSTANCE.getSelectedLines())).not.toBeNull();
            // The pointer has left the gutter, just as when clicking the comment's footer.
            if (action === "save") await composer.locator("textarea").fill("Review this line.");
            await composer
              .getByRole("button", { name: action === "cancel" ? "Cancel" : "Comment", exact: true })
              .click();
            await composer.waitFor({ state: "detached" });
            expect(await commentsPage.evaluate(() => (window as any).__INSTANCE.getSelectedLines())).toBeNull();
            expect(await commentsPage.locator("[data-utility-button]").count()).toBe(0);
            expect(await commentsPage.locator(".comment-card").count()).toBe(action === "save" ? 1 : 0);
            // Normal hover still offers a new comment after the old selection is released.
            await commentsPage.locator('[data-column-number="5"]').first().hover();
            await commentsPage.locator("[data-utility-button]").waitFor({ state: "visible" });
          } finally {
            await commentsPage.close();
          }
        });
      }

      test("mounted files and line rows stay bounded by the viewport anywhere in the diff", async () => {
        const scrollHeight = await page.evaluate(() => document.querySelector(".code-view-root")!.scrollHeight);
        // 2,000 files are far taller than the viewport (each small file is ~600px).
        expect(scrollHeight).toBeGreaterThan(1_000_000);
        for (const fraction of [0, 0.0005, 0.25, 0.5, 0.9, 1]) {
          await scrollViewer(page, Math.round(scrollHeight * fraction));
          const mounted = await page.evaluate(census);
          expect(mounted.files).toBeGreaterThan(0);
          expect(mounted.files).toBeLessThanOrEqual(MAX_FILES);
          expect(mounted.rows).toBeLessThanOrEqual(MAX_ROWS);
          // The tree is virtualized too: the whole page stays in the low thousands.
          expect(mounted.nodes).toBeLessThan(12_000);
        }
      });

      test("jump-to-file lands an unmounted file's header at the top of the viewer", async () => {
        await scrollViewer(page, 0);
        expect(await page.evaluate(() => document.querySelector("#viewer")!.textContent?.includes("file1500.ts"))).toBe(
          false,
        );
        await jumpToFile(page, "file1500.ts");
        expect((await headerOffset(page, "file1500.ts"))?.offset).toBe(0);
        expect((await page.evaluate(census)).files).toBeLessThanOrEqual(MAX_FILES);
      });

      test("Cmd-= and Cmd-0 on a 2,000-file diff resize every row and keep jumps exact", async () => {
        /** A mounted change row's drawn height and font size. */
        const row = () =>
          page.evaluate(() => {
            for (const host of document.querySelectorAll("#viewer diffs-container")) {
              const line = host.shadowRoot?.querySelector<HTMLElement>("[data-line][data-line-type]");
              if (line != null && line.getBoundingClientRect().height > 0) {
                return { height: line.getBoundingClientRect().height, size: getComputedStyle(line).fontSize };
              }
            }
            return null;
          });
        const zoom = async (action: string, times = 1) => {
          for (let step = 0; step < times; step += 1) {
            expect(
              await page.evaluate((action) => window.__cmuxPerformDiffViewerNavigationAction!(action), action),
            ).toBe(true);
          }
          await quiet(page);
        };
        try {
          await scrollViewer(page, 0);
          expect(await row()).toEqual({ height: 20, size: "12px" });
          // Three steps up: 15 px code on 25 px rows (fontZoom.ts), in the rows and in CodeView's metrics.
          await zoom("diffViewerZoomIn", 3);
          expect(await row()).toEqual({ height: 25, size: "15px" });
          // Jumps use the declared row height: a file far below still lands exactly at the top.
          await jumpToFile(page, "file1500.ts");
          expect((await headerOffset(page, "file1500.ts"))?.offset).toBe(0);
          await scrollViewer(page, await topOf(page, "src/mod12/file1234.ts"));
          expect((await headerOffset(page, "file1234.ts"))?.offset).toBe(0);
          const mounted = await page.evaluate(census);
          expect(mounted.files).toBeLessThanOrEqual(MAX_FILES);
          expect(mounted.rows).toBeLessThanOrEqual(MAX_ROWS);
        } finally {
          // Cmd-0 goes back to the default, and the other cases see the default rows.
          await zoom("diffViewerZoomReset");
        }
        expect(await row()).toEqual({ height: 20, size: "12px" });
        await jumpToFile(page, "file0700.ts");
        expect((await headerOffset(page, "file0700.ts"))?.offset).toBe(0);
      });

      test("collapsing a file from its stuck header keeps that header at the top", async () => {
        await scrollViewer(page, 0);
        await clickIn(page, "huge1.ts", ".file-review-load");
        expect((await headerOffset(page, "huge1.ts"))?.expanded).toBe("true");
        // Deep inside the 20,000-line file: its header is stuck and few rows are mounted.
        const huge1Top = await topOf(page, "big/huge1.ts");
        await scrollViewer(page, huge1Top + 40_000);
        expect((await page.evaluate(census)).rows).toBeLessThanOrEqual(MAX_ROWS);
        expect(await headerOffset(page, "huge1.ts")).toEqual({ offset: 0, expanded: "true" });

        await clickIn(page, "huge1.ts", ".file-header-stats");
        expect(await headerOffset(page, "huge1.ts")).toEqual({ offset: 0, expanded: "false" });
        expect(Math.round(await page.evaluate(() => document.querySelector(".code-view-root")!.scrollTop))).toBe(
          Math.round(huge1Top),
        );

        // Expanding it again from the bar restores the file in place.
        await clickIn(page, "huge1.ts", ".file-header-spacer");
        expect(await headerOffset(page, "huge1.ts")).toEqual({ offset: 0, expanded: "true" });
      });

      test("the header bar toggles on a click anywhere, not after a drag-select or on its controls", async () => {
        // The header 200 px below the viewer's top: a drag-select at the very top edge autoscrolls
        // the viewer up (15 px in a run with the CPU throttled 4x), and the pointer leaves the name.
        await scrollViewer(page, (await topOf(page, "src/mod00/file0001.ts")) - 200);
        expect((await headerOffset(page, "file0001.ts"))?.expanded).toBe("true");

        // Drag across the file name: the path is selected and the file stays open.
        const name = await pointIn(page, "file0001.ts", ".file-header-name");
        await page.mouse.move(name.left + 1, name.y);
        await page.mouse.down();
        await page.mouse.move(name.right - 1, name.y, { steps: 8 });
        await page.mouse.up();
        await quiet(page);
        expect((await page.evaluate(() => window.getSelection()?.toString() ?? "")).trim()).not.toBe("");
        expect((await headerOffset(page, "file0001.ts"))?.expanded).toBe("true");

        // A plain click on the name toggles, even with that selection still there.
        await clickIn(page, "file0001.ts", ".file-header-name");
        expect((await headerOffset(page, "file0001.ts"))?.expanded).toBe("false");
        await clickIn(page, "file0001.ts", ".file-header-additions");
        expect((await headerOffset(page, "file0001.ts"))?.expanded).toBe("true");

        // The Viewed control keeps its own action (marking viewed collapses the file).
        await clickIn(page, "file0001.ts", ".file-review-viewed");
        expect(
          await page.evaluate(() =>
            Array.from(document.querySelectorAll(".file-header"))
              .find((element) => element.querySelector(".file-header-name")?.textContent === "file0001.ts")
              ?.querySelector(".file-review-viewed")
              ?.getAttribute("aria-pressed"),
          ),
        ).toBe("true");
        expect((await headerOffset(page, "file0001.ts"))?.expanded).toBe("false");
        await clickIn(page, "file0001.ts", ".file-review-viewed");

        // Keyboard: the caret is the bar's focusable toggle (the bar has no button role, which would hide its
        // controls from the accessibility tree).
        await page.evaluate(() =>
          Array.from(document.querySelectorAll<HTMLElement>(".file-header"))
            .find((element) => element.querySelector(".file-header-name")?.textContent === "file0001.ts")
            ?.querySelector<HTMLElement>(".file-header-caret")
            ?.focus(),
        );
        const before = (await headerOffset(page, "file0001.ts"))?.expanded;
        await page.keyboard.press("Enter");
        expect((await headerOffset(page, "file0001.ts"))?.expanded).not.toBe(before);
        await page.keyboard.press("Space");
        expect((await headerOffset(page, "file0001.ts"))?.expanded).toBe(before);
      });

      test("a file row in the tree expands, collapses in place, or scrolls, like its header bar", async () => {
        // Collapse an unmounted file from its bar, then go back to the top.
        await jumpToFile(page, "file1700.ts");
        await clickIn(page, "file1700.ts", ".file-header-spacer");
        expect((await headerOffset(page, "file1700.ts"))?.expanded).toBe("false");
        await scrollViewer(page, 0);
        expect(await page.evaluate(() => document.querySelector("#viewer")!.textContent?.includes("file1700.ts"))).toBe(
          false,
        );

        // Collapsed (and unmounted): the tree row expands it and scrolls it to the top.
        const row = 1700 + 2 + 2 + 17;
        await clickTreeRow(page, "file1700.ts", row);
        expect(await headerOffset(page, "file1700.ts")).toEqual({ offset: 0, expanded: "true" });
        // No jump once the expanded height is measured: the header holds still for 30 more frames.
        expect(
          await page.evaluate(
            (name) =>
              new Promise<number[]>((resolve) => {
                const offsets: number[] = [];
                window.cmuxAfterPaint(() => {
                  const viewer = document.querySelector(".code-view-root")!.getBoundingClientRect();
                  const header = Array.from(document.querySelectorAll(".file-header")).find(
                    (element) => element.querySelector(".file-header-name")?.textContent === name,
                  );
                  offsets.push(header == null ? NaN : Math.round(header.getBoundingClientRect().top - viewer.top));
                  if (offsets.length < 30) return true;
                  resolve(offsets);
                  return false;
                });
              }),
            "file1700.ts",
          ),
        ).toEqual(Array(30).fill(0));
        expect(await headerOffset(page, "file1700.ts")).toEqual({ offset: 0, expanded: "true" });

        // Expanded and in place: the tree row collapses it and the bar stays put.
        await clickTreeRow(page, "file1700.ts", row);
        expect(await headerOffset(page, "file1700.ts")).toEqual({ offset: 0, expanded: "false" });
        // The bar and the tree share the state: the bar expands it again.
        await clickIn(page, "file1700.ts", ".file-header-spacer");
        expect(await headerOffset(page, "file1700.ts")).toEqual({ offset: 0, expanded: "true" });

        // Expanded but elsewhere: the tree row scrolls to it only.
        await clickTreeRow(page, "file1690.ts", row - 10);
        expect(await headerOffset(page, "file1690.ts")).toEqual({ offset: 0, expanded: "true" });

        // The tree selection follows the file in view.
        await scrollViewer(page, await topOf(page, "src/mod03/file0300.ts"));
        // The selected row's path; with `want`, only once it is that one.
        const selected = (want: string | null) => {
          const find = (root: Document | ShadowRoot): string | null => {
            for (const element of root.querySelectorAll("*")) {
              if (element.hasAttribute("data-item-selected")) {
                return element.getAttribute("data-item-path");
              }
              if (element.shadowRoot) {
                const found = find(element.shadowRoot);
                if (found != null) {
                  return found;
                }
              }
            }
            return null;
          };
          const path = find(document);
          return want == null || path === want ? path : null;
        };
        // The tree moves its selection after the scroll; one that never follows fails below.
        await page.waitForFunction(selected, "src/mod03/file0300.ts", { timeout: 5_000 }).catch(() => {});
        expect(await page.evaluate(selected, null)).toBe("src/mod03/file0300.ts");
      });
    });
  }
});
