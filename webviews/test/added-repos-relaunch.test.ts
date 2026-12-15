// A GitHub repository added as a project (Add project… → GitHub) stays in the folder menu's recent list after a
// relaunch or an update. Agent pages run in an in-memory profile, so their localStorage ends with the launch: each
// add goes to the app too (`newTab.remember` `addedRepo`), and the app's copy seeds the next launch's pages
// (`lastPicks.addedRepos`, or `addedRepos` in a chat page's `newTab.cloudPick` reply).
import { afterEach, beforeAll, expect, test } from "bun:test";

const store = new Map<string, string>();
const posted: Array<Record<string, unknown>> = [];
beforeAll(() => {
  const scope = globalThis as Record<string, unknown>;
  scope.localStorage = {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => void store.set(key, value),
    removeItem: (key: string) => void store.delete(key),
    clear: () => store.clear(),
  };
  scope.window = {
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
    cmuxAcpmuxActions: {
      "newTab.remember": (params: Record<string, unknown>) => {
        posted.push(params);
        return Promise.resolve({});
      },
    },
  };
});

const repos = () => import("../src/agent-session/acpmux/addedRepos");

afterEach(async () => {
  (await repos()).forgetAddedRepos();
  posted.length = 0;
});

/// A relaunch: the page's storage is gone.
function relaunch() {
  store.clear();
}

test("an added repository is sent to the app", async () => {
  const { rememberAddedRepo } = await repos();
  rememberAddedRepo({ fullName: "austin/new-thing", private: true }, 1_000);
  expect(posted).toEqual([{ addedRepo: { fullName: "austin/new-thing", private: true, at: 1_000 } }]);
});

test("the app's copy brings the added repositories back after a relaunch", async () => {
  const { rememberAddedRepo, readAddedRepos, seedAddedRepos } = await repos();
  rememberAddedRepo({ fullName: "austin/older", private: false }, 1_000);
  rememberAddedRepo({ fullName: "austin/new-thing", private: true }, 2_000);
  const appCopy = posted.map((params) => params.addedRepo);
  relaunch();
  (await repos()).forgetAddedRepos();
  expect(readAddedRepos()).toEqual([]);

  seedAddedRepos(appCopy);
  expect(readAddedRepos()).toEqual([
    { fullName: "austin/new-thing", private: true, at: 2_000 },
    { fullName: "austin/older", private: false, at: 1_000 },
  ]);
});

test("a repository this launch used more recently keeps its newer time", async () => {
  const { rememberAddedRepo, readAddedRepos, seedAddedRepos } = await repos();
  rememberAddedRepo({ fullName: "austin/app", private: false }, 5_000);
  seedAddedRepos([
    { fullName: "Austin/App", private: false, at: 1_000 },
    { fullName: "austin/other", private: false, at: 3_000 },
  ]);
  expect(readAddedRepos().map((repo) => [repo.fullName, repo.at])).toEqual([
    ["austin/app", 5_000],
    ["austin/other", 3_000],
  ]);
});

test("a malformed app copy seeds nothing", async () => {
  const { readAddedRepos, seedAddedRepos } = await repos();
  seedAddedRepos("nope");
  seedAddedRepos([{ fullName: "no-slash", at: 1 }, { fullName: "a/b" }, null]);
  expect(readAddedRepos()).toEqual([]);
});
