// cmux#59876: "/fork is unavailable in this chat and I can't do anything" while a turn ran.
// cmux#65863: /fork read "No matching commands" where /side still showed. /fork is now /side by
// another name: both fork the chat into a side chat beside it (`chat.side`), a working chat as it is
// now and an idle one through its latest finished turn, in every harness and place.
import { afterEach, expect, test } from "bun:test";
import type { CmuxCommandDeps } from "../src/agent-session/acpmux/pane/cmuxCommands";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { importWithDom } from "./support/importWithDom";

const { handleCmuxCommand } = await importWithDom(() => import("../src/agent-session/acpmux/pane/cmuxCommands"));
const { CMUX_COMMANDS } = await importWithDom(() => import("../src/agent-session/acpmux/cmuxCommands"));

const named = (name: string) => {
  const command = CMUX_COMMANDS.find((candidate) => candidate.name === name);
  if (!command) throw new Error(`no /${name} command`);
  return command;
};

const calls: { method: string; params: unknown }[] = [];
const actions = new Proxy(
  {},
  {
    get: (_target, method: string) => (params: unknown) => {
      calls.push({ method, params });
      return Promise.resolve({});
    },
  },
);

afterEach(() => {
  calls.length = 0;
  delete (globalThis as { window?: unknown }).window;
});

function run(
  name: string,
  snapshot: Partial<AcpmuxSnapshot>,
  forkSeq: number | undefined,
  args = "",
  place: { sideAvailable: boolean; tabForkable?: boolean } = { sideAvailable: true },
  files: Parameters<typeof handleCmuxCommand>[4] = [],
) {
  (globalThis as { window?: unknown }).window = { cmuxAcpmuxActions: actions };
  const deps = {
    snapshot: { rows: [], connection: "connected", canFork: true, ...snapshot } as AcpmuxSnapshot,
    forkSeq,
    commandState: () => ({
      summary: true,
      ...place,
      canContinue: true,
      sideSessions: true,
      session: true,
      isSideSession: false,
      targets: [],
    }),
    ignoreFailure: (result: Promise<unknown>) => void result.catch(() => undefined),
    t: (key: string) => key,
  } as unknown as CmuxCommandDeps;
  return handleCmuxCommand(deps, named(name), args, false, files);
}

for (const name of ["fork", "side"]) {
  test(`/${name} on a working chat forks it as it is now into a side chat, without waiting for the turn`, async () => {
    await run(name, { isWorking: true }, 7);
    expect(calls).toEqual([{ method: "chat.side", params: { live: true, splitRight: true } }]);
  });

  test(`/${name} on an idle chat forks through its latest finished turn into a side chat`, async () => {
    await run(name, { isWorking: false, rows: [{ kind: "turnSummary", seq: 7 }] as AcpmuxSnapshot["rows"] }, 7);
    expect(calls).toEqual([{ method: "chat.side", params: { throughSeq: 7, splitRight: true } }]);
  });

  test(`/${name} on a chat opened from its settled view forks through that view's turn end`, async () => {
    // The rows hold no turn end yet; `forkSeq` (the settled view's) stands in (cmuxterm-hq#9655).
    await run(name, { isWorking: false }, 5);
    expect(calls).toEqual([{ method: "chat.side", params: { throughSeq: 5, splitRight: true } }]);
  });

  test(`/${name} <prompt> sends the prompt to the side chat`, async () => {
    await run(name, { isWorking: true }, 7, "try another approach");
    expect(calls).toEqual([
      { method: "chat.side", params: { live: true, splitRight: true, prompt: "try another approach" } },
    ]);
  });
}

test("/fork and /side with nothing to fork yet say so instead of doing nothing", () => {
  for (const name of ["fork", "side"]) expect(run(name, { isWorking: false }, undefined)).toBe("notice.forkNothingYet");
  expect(calls).toEqual([]);
});

// Quick Chat's panel, a chat on a peer Mac: no side chat opens beside it, so a bare /fork or /side
// forks into a new chat tab, as /fork always did there (Fork Conversation's own fork).
const noSide = { sideAvailable: false, tabForkable: true };
for (const name of ["fork", "side"]) {
  test(`/${name} where no side chat opens forks a working chat into a new tab as it is now`, () => {
    expect(run(name, { isWorking: true }, 7, "", noSide)).toBe(true);
    expect(calls).toEqual([{ method: "chat.forkTo", params: {} }]);
  });

  test(`/${name} where no side chat opens forks an idle chat into a new tab through its latest turn`, () => {
    expect(run(name, { isWorking: false }, 7, "", noSide)).toBe(true);
    expect(calls).toEqual([{ method: "chat.fork", params: { throughSeq: 7 } }]);
  });

  test(`/${name} <prompt> where no side chat opens says so and forks nothing`, () => {
    expect(run(name, { isWorking: true }, 7, "a prompt", noSide)).toBe("composer.cmuxSideUnavailable");
    expect(run(name, { isWorking: true }, 7, "", { sideAvailable: false })).toBe("composer.cmuxSideUnavailable");
    expect(calls).toEqual([]);
  });
}

test("/side where no side chat opens keeps staged files and forks nothing", () => {
  const file = { id: "a1", name: "shot.png" } as unknown as NonNullable<
    Parameters<typeof handleCmuxCommand>[4]
  >[number];
  expect(run("side", { isWorking: true }, 7, "", noSide, [file])).toBe("composer.cmuxSideUnavailable");
  expect(calls).toEqual([]);
});
