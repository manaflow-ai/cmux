// Lawrence 2026-12-05: "If I type 'gm' it should obviously be gmail.com; 'go' -> google.com. Three
// letter stuff should probably just go through history." Short text completes only from the person's
// own visits (siteCompletion.ts): the leading site by typed-weighted, aging visits, when it clearly
// leads, never for a capital or a space (a sentence), never from the built-in top sites. The site
// leads the rows (Return opens it) and the field draws its rest dimmed after the caret.
import { describe, expect, test } from "bun:test";
import { EMPTY_OMNIBAR, omnibarContext, type OmnibarContext } from "../src/agent-session/acpmux/omnibar";
import { ghostSuffix, screenRows, type ScreenRow } from "../src/agent-session/acpmux/newtab/screenModel";
import {
  HALF_LIFE_MS,
  mergedSites,
  type OmnibarSite,
  readTypedSites,
  SHORT_INPUT_LENGTH,
  siteCompletion,
  withTypedSite,
  writeTypedSites,
} from "../src/agent-session/acpmux/newtab/siteCompletion";

const NOW = Date.UTC(2026, 11, 5, 20);
const DAY = 86_400_000;
const site = (host: string, typed: number, visits: number, daysAgo = 1): OmnibarSite => ({
  host,
  typed,
  visits,
  last: NOW - daysAgo * DAY,
});
/// A history like the person's: mail and search typed often, a few sites visited by links only.
const SITES: OmnibarSite[] = [
  site("gmail.com", 40, 60),
  site("google.com", 25, 300),
  site("github.com", 30, 500),
  site("gist.github.com", 0, 6, 3),
  site("news.ycombinator.com", 12, 20),
  site("netflix.com", 0, 1),
  { ...site("localhost:5173", 9, 40), http: true },
  site("linear.app", 9, 40),
  site("reddit.com", 0, 3, 200),
];

describe("siteCompletion: which site short text completes to", () => {
  const table: [text: string, expected: string | undefined, why: string][] = [
    ["gm", "gmail.com", "the one site starting gm"],
    ["go", "google.com", "the one site starting go"],
    ["gi", "github.com", "github.com's weight leads gist.github.com's"],
    ["ne", "news.ycombinator.com", "netflix.com, one link visit, does not count"],
    ["n", "news.ycombinator.com", "one letter: typed visits lead"],
    ["g", undefined, "one letter: gmail, google and github split the weight, none leads"],
    ["l", undefined, "localhost and linear weigh the same: no guess"],
    ["lo", "localhost:5173", "only localhost starts lo"],
    ["re", undefined, "three link visits 200 days ago weigh less than one fresh visit"],
    ["Gm", undefined, "a capital starts a sentence"],
    ["GO", undefined, "a capital starts a sentence"],
    ["g m", undefined, "a space is a sentence"],
    ["gma", undefined, "three letters: the full rules rank it (screenRows)"],
    ["zz", undefined, "no site"],
    ["", undefined, "nothing typed"],
  ];
  for (const [text, expected, why] of table) {
    test(`${JSON.stringify(text)} → ${expected ?? "none"} (${why})`, () => {
      expect(siteCompletion(text, SITES, NOW)).toBe(expected);
    });
  }

  test("the history-only length is the replay's n", () => {
    expect(SHORT_INPUT_LENGTH).toBe(3);
  });

  test("a typed visit outweighs ten link visits; a month halves a site's weight", () => {
    expect(siteCompletion("ex", [site("example.com", 1, 0), site("exa.mple", 0, 9)], NOW)).toBe("example.com");
    const old = { host: "ab.example", typed: 0, visits: 10, last: NOW - 2 * HALF_LIFE_MS };
    const fresh = { host: "abc.example", typed: 0, visits: 3, last: NOW };
    // 10 visits two half-lives old weigh 2.5: 3 fresh ones lead them, 2 do not.
    expect(siteCompletion("ab", [old, fresh], NOW)).toBe("abc.example");
    expect(siteCompletion("ab", [old, { ...fresh, visits: 2 }], NOW)).toBe("ab.example");
  });

  test("the host's list is read with its bounds", () => {
    const read = omnibarContext({
      sites: [
        { host: "WWW.Gmail.com", typed: 2, visits: 3, last: 5 },
        { host: "a b" },
        7,
        { host: "localhost:3000", http: true },
      ],
    });
    expect(read?.sites).toEqual([
      { host: "gmail.com", typed: 2, visits: 3, last: 5 },
      { host: "localhost:3000", typed: 0, visits: 0, last: 0, http: true },
    ]);
    expect(omnibarContext({})?.sites).toBe(undefined);
  });
});

const ask = { harness: "claude", agent: "Claude Code" };
const rowsFor = (text: string, fields: Partial<OmnibarContext> = {}, extra: { refused?: string } = {}) =>
  screenRows(text, { omnibar: { ...EMPTY_OMNIBAR, sites: SITES, ...fields }, ask, now: NOW, ...extra });
const top = (rows: ScreenRow[]) => rows[0];

describe("screenRows: the completed site leads and the field ghosts its rest", () => {
  const table: [text: string, lead: string, ghost: string][] = [
    ["gm", "open gmail.com", "ail.com"],
    ["go", "open google.com", "ogle.com"],
    ["lo", "open localhost:5173", "calhost:5173"],
    ["g", "ask", ""],
    ["gm ", "ask", ""],
    ["go to the store and buy milk", "ask", ""],
    ["Go", "ask", ""],
  ];
  for (const [text, lead, ghost] of table) {
    test(`${JSON.stringify(text)}: ${lead}, ghost ${JSON.stringify(ghost)}`, () => {
      const rows = rowsFor(text);
      const first = top(rows);
      expect(first?.type === "open" ? `open ${first.text}` : first?.type).toBe(lead);
      expect(ghostSuffix(text, rows)).toBe(ghost);
    });
  }

  test("an http-only site opens over http, any other over https", () => {
    expect(top(rowsFor("lo"))).toMatchObject({ type: "open", url: "http://localhost:5173" });
    expect(top(rowsFor("gm"))).toMatchObject({ type: "open", url: "https://gmail.com" });
  });

  test("a visited page of that site gives the row its title", () => {
    const rows = rowsFor("gm", { history: [{ url: "https://gmail.com/", title: "Gmail" }] });
    expect(top(rows)).toMatchObject({ type: "history", url: "https://gmail.com/", title: "Gmail" });
    expect(ghostSuffix("gm", rows)).toBe("ail.com");
  });

  test("Backspace over the ghost (refused) keeps the text a prompt", () => {
    const rows = rowsFor("gm", {}, { refused: "gm" });
    expect(top(rows)?.type).toBe("ask");
    expect(ghostSuffix("gm", rows)).toBe("");
  });

  test("no sites from the host: short text completes nothing, as before", () => {
    expect(top(rowsFor("go", { sites: undefined }))?.type).toBe("ask");
  });

  test("three letters keep the full rules: visited pages, then the top sites", () => {
    const rows = rowsFor("red", { sites: [] });
    expect(rows.some((row) => row.type === "open" && row.text === "reddit.com")).toBe(true);
  });
});

describe("typed sites: what the person typed, not where it redirected", () => {
  test("gmail.com typed twice completes 'gm' though the browser kept only mail.google.com", () => {
    const history = [site("mail.google.com", 0, 80), site("google.com", 0, 300)];
    expect(siteCompletion("gm", history, NOW)).toBe(undefined);
    const typed = withTypedSite(withTypedSite([], "gmail.com", NOW - DAY), "www.gmail.com", NOW);
    expect(typed).toEqual([{ host: "gmail.com", typed: 2, visits: 2, last: NOW }]);
    expect(siteCompletion("gm", mergedSites(history, typed), NOW)).toBe("gmail.com");
  });

  test("a site opened over http is kept as http; the later visit's scheme stands", () => {
    const typed = withTypedSite([], "localhost:3000", NOW, true);
    expect(typed).toEqual([{ host: "localhost:3000", typed: 1, visits: 1, last: NOW, http: true }]);
    expect(mergedSites([site("localhost:3000", 0, 5, 3)], typed)[0]?.http).toBe(true);
    expect(mergedSites([site("localhost:3000", 0, 5, 0)], [{ ...typed[0]!, last: NOW - 2 * DAY }])[0]?.http).toBe(
      undefined,
    );
  });

  test("counts add per host and the later visit stands", () => {
    const merged = mergedSites([site("github.com", 1, 10, 3)], [site("github.com", 2, 2, 1), site("linear.app", 1, 1)]);
    expect(merged).toEqual([site("github.com", 3, 12, 1), site("linear.app", 1, 1)]);
  });

  test("the store keeps at most 200 hosts, newest first, and survives a bad value", () => {
    const items = new Map<string, string>();
    const store = {
      getItem: (key: string) => items.get(key) ?? null,
      setItem: (key: string, value: string) => void items.set(key, value),
    };
    let sites: OmnibarSite[] = [];
    for (let index = 0; index < 250; index += 1) sites = withTypedSite(sites, `site${index}.example`, NOW + index);
    writeTypedSites(sites, store);
    const read = readTypedSites(store);
    expect(read.length).toBe(200);
    expect(read[0]!.host).toBe("site249.example");
    items.set("cmux.agentPane.typedSites", "{bad");
    expect(readTypedSites(store)).toEqual([]);
  });
});

describe("keystroke cost", () => {
  test("p95 under 8 ms with 200 sites and 3,000 pages (each key ranks again)", () => {
    const sites = Array.from({ length: 200 }, (_, index) => site(`site${index}.example`, index % 7, index * 3));
    const history = Array.from({ length: 3000 }, (_, index) => ({ url: `https://page${index}.example/a/${index}` }));
    const omnibar = { ...EMPTY_OMNIBAR, sites: [...SITES, ...sites], history };
    const keys = ["g", "gm", "gma", "gmai", "s", "si", "sit", "go to", "go to the"];
    const times: number[] = [];
    for (let round = 0; round < 40; round += 1)
      for (const text of keys) {
        const start = performance.now();
        const rows = screenRows(text, { omnibar, ask, now: NOW });
        ghostSuffix(text, rows);
        times.push(performance.now() - start);
      }
    times.sort((a, b) => a - b);
    expect(times[Math.floor(times.length * 0.95)]!).toBeLessThan(8);
  });
});
