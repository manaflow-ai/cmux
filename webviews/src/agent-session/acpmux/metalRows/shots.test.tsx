// l10n-allow-file: test fixtures.
// The pictures a call returned or wrote, small at its line's end and whole under it once it is open, as the page's own rows have
// them (conversation/ToolVisualPreview.tsx, ToolRow.tsx), and the pages a search read (WebSources.tsx).
import { afterEach, expect, test } from "bun:test";
import { call, says } from "../../../../test/support/metalCalls";
import { png } from "../../../../test/support/metalMarkdown";
import {
  metalRowsHarness,
  openAll,
  type HarnessOptions,
  type MetalRowsHarness,
} from "../../../../test/support/metalRowsHarness";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import { SimBuilder } from "../sim/script";
import { MOUNTED_CAPTURES, NEAR } from "./RowSource";
import type { MetalRow } from "./schema";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

const returns = (...pictures: string[]) => ({
  content: pictures.map((src) => {
    const [, mimeType, data] = /^data:([^;]+);base64,(.*)$/.exec(src)!;
    return { type: "content", content: { type: "image", mimeType, data } };
  }),
});
const served = { title: "mcp__garden__draw", kind: "other", _meta: { claude: { tool: "mcp__garden__draw" } } };

/** What the page's viewer was opened on. */
const viewed: (readonly [src: string, alt: string, path?: string])[] = [];

/** A chat with what `calls` adds to it, its turn's head open. */
async function chat(calls: (b: SimBuilder) => void, options: HarnessOptions = {}): Promise<MetalRowsHarness> {
  viewed.length = 0;
  const b = new SimBuilder("shots", "calls with pictures").prompt("Draw the beds.");
  calls(b);
  const scenario = b.say("There they are.").turnEnd().build();
  const around = (transcript: React.ReactNode) => (
    <ImageViewerContext.Provider value={(...shown) => void viewed.push(shown)}>
      {transcript}
    </ImageViewerContext.Provider>
  );
  open = await metalRowsHarness(scenario, { markdown: true, around, ...options });
  await open.at(scenario.steps.length - 1);
  const head = open.app.rows.find(({ k, toggle }) => k === "head" && toggle)!;
  await open.press(head.id, head.toggle);
  return open;
}
const lines = () => open!.app.rows.filter(({ k }) => k === "line");
const row = (id: string): MetalRow => open!.app.rows.find((one) => one.id === id)!;

test("a returned picture is small at the end of its call's line and whole under it once that is open, and opens the viewer", async () => {
  const [north, south] = [png(40, 30), png(20, 60)];
  const pane = await chat((b) => {
    call(b, "own", { title: "Draw both beds", kind: "other" }, returns(north, south));
    b.say("And the garden's own.");
    call(b, "served", served, returns(south));
  });
  for (const [{ id, label, toggle, pictures }, drawn] of [
    [lines()[0]!, [north, south]],
    [lines()[1]!, [south]],
  ] as const) {
    const small = { src: "", id: expect.any(String), alt: label, press: expect.stringMatching(/^pic:/) };
    expect(pictures).toEqual([{ ...small, w: drawn[0] === north ? 40 : 20, h: drawn[0] === north ? 30 : 60 }]);
    const name = pictures![0]!.id!;
    const [answer] = await pane.pictures([name]);
    expect(answer!.pic).toMatchObject({ id: name, data: drawn[0]! });
    await pane.press(id, pictures![0]!.press);
    expect(viewed.splice(0)).toEqual([[drawn[0]!, label!, undefined]]);
    expect(row(id).open).toBeUndefined();

    await pane.press(id, toggle);
    expect(row(id).open).toBe(true);
    expect(row(id).pictures!.map(({ alt, w, h }) => [alt, w, h])).toEqual(
      drawn.map((src) => ["", ...(src === north ? [40, 30] : [20, 60])]),
    );
    for (const { press } of row(id).pictures!) await pane.press(id, press);
    expect(viewed.splice(0)).toEqual(drawn.map((src) => [src, "", undefined]));
    await pane.press(id, toggle);
    expect(row(id).pictures).toEqual(pictures);
  }
});

test("a read's picture stands at its line's end, and the line opens to nothing", async () => {
  await chat((b) => call(b, "read", { title: "Read plot.png", kind: "read" }, returns(png(8, 8))));
  const [line] = lines();
  expect(line!.pictures).toHaveLength(1);
  expect(line!.toggle).toBeUndefined();
});

test("a file a call wrote is asked about once its line is near, and one that is not there keeps only its room", async () => {
  const [plot, gone] = ["/garden/shots/plot.png", "/garden/shots/gone.png"];
  const inspected: string[] = [];
  const pane = await chat(
    (b) => {
      b.tool("draw beds", { output: `wrote ${plot}\nwrote ${gone}\n` });
      b.say("Once more.");
      b.tool("draw again", { output: `wrote ${gone}\n` });
    },
    {
      host: (method, params) => {
        if (method === "image.load") return { src: png(16, 9) };
        if (method !== "link.inspect") return undefined;
        const paths = params.paths as string[];
        inspected.push(...paths);
        return {
          paths: Object.fromEntries(
            paths.map((path) => [path, { place: path === gone ? "missing" : "root", folder: false }]),
          ),
        };
      },
    },
  );
  const [both, one] = lines();
  expect(both).toMatchObject({ asks: true, pictures: [{ src: plot, alt: both!.label, as: "wait" }] });
  expect(inspected).toEqual([]);
  for (const { id } of [both!, one!]) await pane.press(id, NEAR);
  expect(inspected.sort()).toEqual([gone, plot]);
  expect(row(both!.id)).not.toHaveProperty("asks");
  expect(row(both!.id).pictures).toEqual([{ src: plot, alt: both!.label, path: plot }]);
  expect(row(one!.id).pictures).toEqual([{ src: gone, alt: one!.label, as: "none" }]);

  await openAll(pane);
  expect(row(both!.id).pictures!.map(({ src, alt }) => [src, alt])).toEqual([[plot, ""]]);
  expect(row(one!.id).pictures).toEqual([{ src: gone, alt: "", as: "none" }]);
  await pane.press(both!.id, `picture:${plot}`);
  expect(viewed).toEqual([[png(16, 9), "", plot]]);
});

test("a search's pages stand under its line, over what it said, and open to a list whose links open", async () => {
  const links = ["almanac", "seeds"].map((name) => ({ title: `The ${name}`, url: `https://${name}.example/today` }));
  const browsed: unknown[] = [];
  const pane = await chat(
    (b) =>
      call(
        b,
        "search",
        { title: '"when to sow"', kind: "fetch" },
        says(`Links: ${JSON.stringify(links)}\n\nSow after the last frost.`),
      ),
    { host: (method, params) => void (method === "browser.openIn" && browsed.push(params.url)) },
  );
  const [line] = lines();
  const under = () => {
    const { rows } = pane.app;
    const from = rows.findIndex(({ id }) => id === line!.id) + 1;
    const to = rows.findIndex(({ k }, at) => at >= from && k === "text");
    return rows.slice(from, to);
  };
  const [sources, ...none] = under();
  expect(none).toEqual([]);
  expect(sources!.label).toContain("almanac.example");
  await pane.press(line!.id, line!.toggle);
  expect(under().map(({ id, k }) => [id === sources!.id ? "sources" : k, k])).toEqual([
    ["sources", "note"],
    ["result", "result"],
  ]);
  expect(under()[1]!.text).toBe("Sow after the last frost.");

  await pane.press(sources!.id, sources!.toggle);
  const page = under().find(({ label }) => label?.includes("The seeds"))!;
  await pane.press(page.id, page.toggle);
  expect(browsed).toEqual([links[1]!.url]);
});

test("a call far over the chat's end opens on a press, as one near it does", async () => {
  const pane = await chat((b) => {
    for (let at = 0; at < MOUNTED_CAPTURES + 3; at += 1) {
      call(b, `draw-${at}`, served, says(`Bed ${at}.`));
      b.say(`That was bed ${at}.`);
    }
  });
  for (const { id, toggle } of [lines()[0]!, lines()[1]!, lines().at(-1)!]) {
    await pane.press(id, toggle);
    expect(row(id).open).toBe(true);
  }
  expect(lines().filter((line) => line.open)).toHaveLength(3);
});
