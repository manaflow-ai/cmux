// l10n-allow-file: test fixtures.
import { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, test } from "bun:test";
import { call } from "../../../../test/support/metalCalls";
import { DOT, png } from "../../../../test/support/metalMarkdown";
import { metalRowsHarness, openAll, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import {
  installMessageMenuReporter,
  openReportedImage,
  setMessageMenuSource,
  takeReportedPicture,
} from "../conversation/messageMenu";
import { TranscriptDisclosureProvider } from "../conversation/transcriptDisclosure";
import { SimBuilder, type SimScenario } from "../sim/script";
import { rowKind } from "../virtualTranscriptModel";
import type { MetalRow } from "./schema";

let open: MetalRowsHarness | undefined;
const undo: (() => void)[] = [];
afterEach(async () => {
  await open?.close();
  open = undefined;
  for (const back of undo.splice(0)) back();
});

type Report = Record<string, unknown> | null;

/** What the page's viewer was opened on. */
const viewed: string[] = [];
const viewer = (transcript: React.ReactNode) => (
  <ImageViewerContext.Provider value={(src) => void viewed.push(src)}>{transcript}</ImageViewerContext.Provider>
);

/** A chat with a message, a command, a changed file and a reply of code, a link and a picture, all of it open; and what
 * the menu is told of. */
async function chat() {
  const b = new SimBuilder("menu", "a chat to right-click in").prompt("Water the ferns.");
  b.tool("fill can", { output: "full\n" });
  const content = [{ type: "diff", path: "/garden/beds.txt", oldText: "dry\n", newText: "wet\n" }];
  call(b, "edit-1", { title: "Edit beds.txt", kind: "edit" }, { content });
  b.say(`See [the almanac](https://example.com/almanac).\n\n\`\`\`sh\nfill can\n\`\`\`\n\n![A dot](${DOT})`);
  return reported(b.turnEnd().build());
}

/** `scenario` to its end, all of it open, and what the menu is told of. */
async function reported(scenario: SimScenario) {
  viewed.length = 0;
  open = await metalRowsHarness(scenario, { markdown: true, around: viewer });
  const reports: Report[] = [];
  const handler = { postMessage: (body: unknown) => void reports.push(body as Report) };
  undo.push(installMessageMenuReporter(document, () => handler));
  setMessageMenuSource((rowId) => {
    const row = open!.rows().find(({ id, kind }) => id === rowId && (kind === "user" || kind === "assistant"));
    return row && { rowId, text: row.text ?? "" };
  });
  undo.push(() => setMessageMenuSource(undefined));
  await open.at(scenario.steps.length - 1);
  await openAll(open);
  return { scenario, reports };
}

/** What the page reports of a right-click on the first `selector` of each of `on`, in the rows as React draws them. */
async function onPage(scenario: SimScenario, reports: Report[], on: readonly string[]): Promise<Report[]> {
  const { defaultRegistry } = await import("../rows/registry");
  const page = document.body.appendChild(document.createElement("section"));
  const root = createRoot(page);
  await act(async () =>
    root.render(
      <TranscriptDisclosureProvider sessionId={scenario.sessionId}>
        {open!.rows().map((row) => {
          const Row = defaultRegistry[rowKind(row)];
          return (
            <article key={row.id} data-row-id={row.id}>
              {Row && <Row row={row} sessionId={scenario.sessionId} expanded onToggleActivity={() => {}} />}
            </article>
          );
        })}
      </TranscriptDisclosureProvider>,
    ),
  );
  const said = on.map((selector) => {
    const spot = page.querySelector(selector);
    if (!spot) throw new Error(`the page has no ${selector}`);
    spot.dispatchEvent(new window.MouseEvent("contextmenu", { bubbles: true }));
    return reports.pop()!;
  });
  await act(async () => root.unmount());
  page.remove();
  return said;
}

const one = (found: (row: MetalRow) => boolean) => open!.app.rows.find(found)!;

test("a right-click in the app reports what one on the page's own row does", async () => {
  const { scenario, reports } = await chat();
  const reply = one(({ k, md }) => k === "text" && md !== undefined);
  const command = one(({ cmd }) => cmd !== undefined);
  const file = one(({ k }) => k === "diff");
  const code = String(reply.md!.findIndex(({ b }) => b === "c"));
  // A plain link has no press of its own: the app names it by where it goes.
  const link = `link:${/"href":"([^"]*)"/.exec(JSON.stringify(reply.md))![1]!}`;
  const spots: [string, Record<string, unknown>][] = [
    [".cv-user__bubble", { id: one(({ k }) => k === "prompt").id }],
    [".cv-reply p", { id: reply.id, at: "0" }],
    [".cv-codeblock", { id: reply.id, at: code }],
    [".cv-reply a[href]", { id: reply.id, at: "0", press: link }],
    [".cv-shell", { id: command.id, at: "" }],
    [".cv-edit-diff [data-path], .cv-edit-diff[data-path]", { id: file.id, at: "" }],
    [".cv-worked", { id: one(({ k }) => k === "head").id }],
  ];
  const page = await onPage(
    scenario,
    reports,
    spots.map(([selector]) => selector),
  );
  const app: Report[] = [];
  for (const [, menu] of spots) {
    await open!.say({ menu });
    app.push(reports.pop()!);
  }
  expect(app).toEqual(page);
  expect(app[2]).toMatchObject({ rowId: reply.id, part: { code: "fill can", codeLanguage: "sh" } });
  expect(app[4]).toEqual({ part: { command: "fill can", output: "full" } });
  expect(app.at(-1)).toBeNull();

  // Selected words stand for what is under them, but for a link.
  await open!.say({ menu: { id: reply.id, at: code, selected: " fill " } });
  expect(reports.pop()).toEqual({ rowId: reply.id, text: expect.any(String), selection: "fill" });
  await open!.say({ menu: { id: reply.id, press: link, selected: "almanac" } });
  expect(reports.pop()).toMatchObject({ selection: "almanac", part: { link: "https://example.com/almanac" } });
  // A row that went.
  await open!.say({ menu: { id: "gone" } });
  expect(reports).toEqual([null]);
});

test("a right-click on a picture a call returned is on that picture, small on its line or whole under it", async () => {
  const b = new SimBuilder("menu-shots", "a chat with a call's picture").prompt("Draw the beds.");
  const data = png(40, 30);
  const content = [
    { type: "content", content: { type: "image", mimeType: "image/png", data: data.slice(data.indexOf(",") + 1) } },
  ];
  call(
    b,
    "draw",
    { title: "mcp__garden__draw", kind: "other", _meta: { claude: { tool: "mcp__garden__draw" } } },
    { content },
  );
  const { reports } = await reported(b.say("There they are.").turnEnd().build());
  const line = () => one(({ k, pictures }) => k === "line" && pictures !== undefined);
  for (const isOpen of [true, undefined] as const) {
    expect(line().open).toBe(isOpen);
    await open!.say({ menu: { id: line().id, press: line().pictures![0]!.press } });
    expect(reports.pop()).toEqual({ openImage: true, image: true });
    await act(async () => expect(openReportedImage()).toBe(true));
    expect(viewed.splice(0)).toEqual([data]);
    expect(takeReportedPicture()).toEqual({ src: data, name: isOpen ? "" : line().label! });
    await open!.press(line().id, line().toggle);
  }
});
