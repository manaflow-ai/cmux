// The reader's open and close choices are kept past a row's unmount (useRowDisclosure), so a long
// session's store must stay bounded: 600 choices per chat and view, the least recently set going
// first, and 40 chats and views in all (transcriptDisclosureModel.ts DISCLOSURE_LIMIT, SESSION_LIMIT).
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { TranscriptDisclosureProvider } from "./transcriptDisclosure";
import {
  choicesNaming,
  forgetInsideTurn,
  resetTranscriptDisclosure,
  useRowDisclosure,
} from "./transcriptDisclosureModel";
import { settleReact } from "../../../../test/support/domTeardown";

const STORAGE_KEY = "cmux.acpmux.transcriptDisclosure";
let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  resetTranscriptDisclosure();
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const setters = new Map<string, (open: boolean) => void>();
function Call({ id }: { id: string }) {
  const [, setOpen] = useRowDisclosure(id);
  setters.set(id, setOpen);
  return null;
}

async function mount(sessions: Record<string, string[]>) {
  dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "localStorage", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  resetTranscriptDisclosure();
  setters.clear();
  await act(async () => {
    root = createRoot(dom!.window.document.getElementById("root")!);
    root.render(
      <>
        {Object.entries(sessions).map(([session, ids]) => (
          <TranscriptDisclosureProvider key={session} sessionId={session}>
            {ids.map((id) => (
              <Call key={id} id={`${session}/${id}`} />
            ))}
          </TranscriptDisclosureProvider>
        ))}
      </>,
    );
  });
}

const stored = (): Record<string, Record<string, boolean>> =>
  JSON.parse(dom!.window.localStorage.getItem(STORAGE_KEY) ?? "{}");

test("a long session keeps its latest 600 choices, the least recently set going first", async () => {
  const ids = Array.from({ length: 700 }, (_, at) => `c${at}`);
  await mount({ long: ids });
  await act(async () => {
    for (const id of ids) setters.get(`long/${id}`)!(true);
    // The first call set again: it is recent now, and stays.
    setters.get("long/c0")!(false);
  });
  const keys = Object.keys(stored().long ?? {});
  expect(keys).toHaveLength(600);
  expect(keys).toContain("row:long/c0");
  expect(keys).toContain("row:long/c699");
  // The oldest ones the reader did not touch again are gone: they draw at their default.
  expect(keys).not.toContain("row:long/c1");
  expect(keys).not.toContain("row:long/c100");
  expect(keys).toContain("row:long/c101");
});

test("choices are kept for at most 40 chats and views", async () => {
  const sessions = Object.fromEntries(Array.from({ length: 45 }, (_, at) => [`chat${at}`, ["c"]]));
  await mount(sessions);
  await act(async () => {
    for (const session of Object.keys(sessions)) setters.get(`${session}/c`)!(true);
  });
  const chats = Object.keys(stored());
  expect(chats).toHaveLength(40);
  expect(chats).not.toContain("chat0");
  expect(chats).toContain("chat44");
});

test("a chat's disclosure edits leave other chats' naming indexes warm", async () => {
  await mount({ a: ["c"], "a#thinking": ["c"], b: ["c"] });
  await act(async () => {
    setters.get("a/c")!(true);
    setters.get("a#thinking/c")!(true);
    setters.get("b/c")!(true);
  });
  expect(choicesNaming("a", ["a/c", "a#thinking/c"])).toBe("row:a/c=1;#thinkingrow:a#thinking/c=1");
  expect(choicesNaming("b", ["b/c"])).toBe("row:b/c=1");
  let unrelatedBuilds = 0;
  const readOther = () => {
    const set = Map.prototype.set;
    Map.prototype.set = function (this: Map<unknown, unknown>, key: unknown, value: unknown) {
      if (key === "b/c" && value === "row:b/c=1") unrelatedBuilds += 1;
      return set.call(this, key, value);
    };
    try {
      expect(choicesNaming("b", ["b/c"])).toBe("row:b/c=1");
    } finally {
      Map.prototype.set = set;
    }
  };
  for (let i = 0; i < 20; i += 1) {
    await act(async () => setters.get("a/c")!(i % 2 === 0));
    expect(choicesNaming("a", ["a/c"])).toBe(`row:a/c=${i % 2 === 0 ? 1 : 0}`);
    readOther();
  }
  await act(async () => setters.get("a#thinking/c")!(false));
  expect(choicesNaming("a", ["a#thinking/c"])).toBe("#thinkingrow:a#thinking/c=0");
  await act(async () => setters.get("a#thinking/c")!(true));
  await act(async () => forgetInsideTurn("a", new Set(["a#thinking/c"])));
  expect(choicesNaming("a", ["a#thinking/c"])).toBe("");
  readOther();
  expect(unrelatedBuilds).toBe(0);
});

test("evicting a stored view also invalidates its chat's naming index", async () => {
  const sessions = Object.fromEntries(
    ["old#thinking", ...Array.from({ length: 40 }, (_, i) => `new-${i}`)].map((session) => [session, ["c"]]),
  );
  await mount(sessions);
  await act(async () => setters.get("old#thinking/c")!(true));
  expect(choicesNaming("old", ["old#thinking/c"])).toBe("#thinkingrow:old#thinking/c=1");
  await act(async () => {
    for (let i = 0; i < 40; i += 1) setters.get(`new-${i}/c`)!(true);
  });
  expect(choicesNaming("old", ["old#thinking/c"])).toBe("");
  expect(choicesNaming("new-39", ["new-39/c"])).toBe("row:new-39/c=1");
  await act(async () => resetTranscriptDisclosure("new-39"));
  expect(choicesNaming("new-39", ["new-39/c"])).toBe("");
});

test("cached naming indexes are bounded even when chats have no choices", async () => {
  await mount({ kept: ["c"] });
  await act(async () => setters.get("kept/c")!(true));
  expect(choicesNaming("kept", ["kept/c"])).toBe("row:kept/c=1");
  for (let i = 0; i < 40; i += 1) expect(choicesNaming(`empty-${i}`, ["c"])).toBe("");
  let builds = 0;
  const set = Map.prototype.set;
  Map.prototype.set = function (this: Map<unknown, unknown>, key: unknown, value: unknown) {
    if (key === "kept/c" && value === "row:kept/c=1") builds += 1;
    return set.call(this, key, value);
  };
  try {
    expect(choicesNaming("kept", ["kept/c"])).toBe("row:kept/c=1");
    expect(choicesNaming("kept", ["kept/c"])).toBe("row:kept/c=1");
    expect(builds).toBe(1);
  } finally {
    Map.prototype.set = set;
  }
});
