// Invalidation property for the per-chat disclosure naming indexes (#83574 drops only the indexes
// of the chat a change touched, and keeps at most SESSION_LIMIT of them): after ANY sequence of
// open/close choices, folds closing, chat resets and session evictions, `choicesNaming` answers what
// an index built fresh from the stored choices answers, for every chat and view.
//
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
// FC_NUM_RUNS raises the run count (PR CI: 200; the scheduled job sets more).
import { afterAll, beforeAll, expect, test } from "bun:test";
import fc from "fast-check";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { TranscriptDisclosureProvider } from "./transcriptDisclosure";
import {
  choicesNaming,
  DEFAULT_SESSION,
  forgetInsideTurn,
  resetTranscriptDisclosure,
  useRowDisclosure,
} from "./transcriptDisclosureModel";
import { settleReact } from "../../../../test/support/domTeardown";

const numRuns = Number(process.env.FC_NUM_RUNS ?? 200) || 200;
const STORAGE_KEY = "cmux.acpmux.transcriptDisclosure";

// Chats whose ids prefix one another ("a" and "ab", a chat and its "#view"s), the default chat, and
// enough others to push sessions past SESSION_LIMIT (40).
const CHATS = ["a", "ab", "b", DEFAULT_SESSION, ...Array.from({ length: 42 }, (_, i) => `n${i}`)];
const SESSIONS = [...CHATS, "a#thinking", "a#verbose", "ab#thinking"];
const CALLS = ["c", "d", "c:1"];
const IDS = SESSIONS.flatMap((session) => CALLS.map((call) => `${session}/${call}`));

/// `choicesNaming` with no cache: the index built from the stored choices (as the pre-#83574 code
/// rebuilt it after every change).
function freshNaming(chat: string, ids: readonly string[]): string {
  const stored = JSON.parse(dom!.window.localStorage.getItem(STORAGE_KEY) ?? "{}") as Record<
    string,
    Record<string, boolean>
  >;
  const index = new Map<string, string>();
  for (const [id, session] of Object.entries(stored)) {
    if (id !== chat && !id.startsWith(`${chat}#`)) continue;
    const view = id.slice(chat.length);
    for (const [key, value] of Object.entries(session))
      for (const part of new Set(key.split(":"))) {
        if (part === "") continue;
        const entry = `${view}${key}=${value ? 1 : 0}`;
        const before = index.get(part);
        index.set(part, before === undefined ? entry : `${before},${entry}`);
      }
  }
  let out = "";
  for (const id of ids) {
    const found = index.get(id);
    if (found !== undefined) out += out === "" ? found : `;${found}`;
  }
  return out;
}

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const setters = new Map<string, (open: boolean) => void>();

function Call({ id }: { id: string }) {
  const [, setOpen] = useRowDisclosure(id);
  setters.set(id, setOpen);
  return null;
}

beforeAll(async () => {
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
  await act(async () => {
    root = createRoot(dom!.window.document.getElementById("root")!);
    root.render(
      <>
        {SESSIONS.map((session) => (
          <TranscriptDisclosureProvider key={session} sessionId={session}>
            {CALLS.map((call) => (
              <Call key={call} id={`${session}/${call}`} />
            ))}
          </TranscriptDisclosureProvider>
        ))}
      </>,
    );
  });
});

afterAll(async () => {
  if (root) await act(async () => root!.unmount());
  resetTranscriptDisclosure();
  await settleReact();
  dom?.window.close();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
});

type Op =
  | { kind: "set"; id: string; open: boolean }
  | { kind: "forget"; chat: string; ids: string[] }
  | { kind: "reset"; chat: string }
  | { kind: "read"; chat: string };

const chat = fc.constantFrom(...CHATS.slice(0, 6), "a#thinking");
const op: fc.Arbitrary<Op> = fc.oneof(
  {
    weight: 8,
    arbitrary: fc.record({ kind: fc.constant("set" as const), id: fc.constantFrom(...IDS), open: fc.boolean() }),
  },
  {
    weight: 2,
    arbitrary: fc.record({
      kind: fc.constant("forget" as const),
      chat,
      ids: fc.subarray(
        IDS.filter((id) => !id.startsWith("n")),
        { minLength: 1, maxLength: 4 },
      ),
    }),
  },
  { weight: 1, arbitrary: fc.record({ kind: fc.constant("reset" as const), chat }) },
  {
    weight: 4,
    arbitrary: fc.record({ kind: fc.constant("read" as const), chat: fc.constantFrom(...CHATS, "a#thinking") }),
  },
);

/// Every chat and view the run may read, each asked about every call id (warms their indexes).
const READ = [...CHATS.slice(0, 6), "a#thinking", "n41"];
function expectAllFresh(): void {
  for (const each of READ) expect(choicesNaming(each, IDS)).toBe(freshNaming(each, IDS));
}

test("choicesNaming equals a fresh index after any sequence of disclosure edits", async () => {
  await fc.assert(
    fc.asyncProperty(fc.array(op, { minLength: 1, maxLength: 40 }), async (ops) => {
      await act(async () => resetTranscriptDisclosure());
      for (const step of ops) {
        switch (step.kind) {
          case "set":
            await act(async () => setters.get(step.id)!(step.open));
            break;
          case "forget":
            await act(async () => forgetInsideTurn(step.chat, new Set(step.ids)));
            break;
          case "reset":
            await act(async () => resetTranscriptDisclosure(step.chat));
            break;
          case "read":
            expect(choicesNaming(step.chat, IDS)).toBe(freshNaming(step.chat, IDS));
            break;
        }
        expectAllFresh();
      }
    }),
    { numRuns },
  );
});
