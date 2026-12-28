import { describe, expect, test } from "bun:test";
import {
  answerClaim,
  claimAnswer,
  dismissAsk,
  dismissedAsks,
  resetAnswerClaims,
} from "../src/agent-session/acpmux/conversation/waitingAskStore";
import { isTakenOver, managerDrivingUntil, takeOverManaged } from "../src/agent-session/acpmux/managedBy";
import {
  forgetNewChatMode,
  newChatModeFor,
  rememberNewChatMode,
  resetNewChatModesForTests,
} from "../src/agent-session/acpmux/newChatMode";
import { storedProjectList, storeProjectList } from "../src/agent-session/acpmux/newtab/projectListStore";
import {
  rememberedRecentFolders,
  rememberRecentFolders,
  resetRecentProjectForTests,
} from "../src/agent-session/acpmux/newtab/recentProject";

function spyJsonParse() {
  const real = JSON.parse;
  let calls = 0;
  JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
    calls += 1;
    return real(...args);
  }) as typeof JSON.parse;
  return {
    get calls() {
      return calls;
    },
    reset() {
      calls = 0;
    },
    restore() {
      JSON.parse = real;
    },
  };
}

function makeMemoryStorage(): Storage {
  const map = new Map<string, string>();
  return {
    get length() {
      return map.size;
    },
    key: (index: number) => [...map.keys()][index] ?? null,
    getItem: (key: string) => (map.has(key) ? map.get(key)! : null),
    setItem: (key: string, value: string) => void map.set(key, value),
    removeItem: (key: string) => void map.delete(key),
    clear: () => map.clear(),
  };
}

function withLocalStorage(run: (store: Storage) => void) {
  const scope = globalThis as { localStorage?: Storage };
  const prev = scope.localStorage;
  const store = makeMemoryStorage();
  scope.localStorage = store;
  try {
    run(store);
  } finally {
    if (prev === undefined) delete scope.localStorage;
    else scope.localStorage = prev;
  }
}

describe("Wave 55 — Raw-string storage memoization and O(1) indexes across acpmux stores", () => {
  test("managedBy: O(1) memoized isTakenOver with write-through and 0-slice managerDrivingUntil", () => {
    const store = makeMemoryStorage();
    const parse = spyJsonParse();
    try {
      takeOverManaged("chat-1", store);
      parse.reset();
      for (let i = 0; i < 50; i += 1) {
        expect(isTakenOver("chat-1", store)).toBe(true);
        expect(isTakenOver("chat-other", store)).toBe(false);
      }
      expect(parse.calls).toBe(0);

      // External storage mutation invalidates raw-string cache automatically.
      store.setItem("cmux.acpmux.takenOver", JSON.stringify(["chat-2"]));
      expect(isTakenOver("chat-2", store)).toBe(true);
      expect(isTakenOver("chat-1", store)).toBe(false);
      expect(parse.calls).toBe(1);

      const manager = { kind: "chief" as const };
      const rows = [
        { kind: "user" as const, at: 1000 },
        { kind: "user" as const, at: 2000, from: "chief" as const },
      ];
      expect(managerDrivingUntil(manager, rows)).toBeGreaterThan(2000);
      expect(managerDrivingUntil(manager, [rows[1]!])).toBeUndefined();
    } finally {
      parse.restore();
    }
  });

  test("recentProject, projectListStore, and newChatMode memoize reads with write-through and clone isolation", () => {
    withLocalStorage((store) => {
      resetRecentProjectForTests();
      resetNewChatModesForTests();
      const parse = spyJsonParse();
      try {
        rememberRecentFolders({
          origin: "local",
          sessions: [{ sessionId: "s1", cwd: "/Users/dev/repo-a", updatedAt: 100 }] as unknown as Parameters<
            typeof rememberRecentFolders
          >[0]["sessions"],
        });
        parse.reset();
        for (let i = 0; i < 50; i += 1) {
          const folders = rememberedRecentFolders();
          expect(folders).toEqual(["/Users/dev/repo-a"]);
          folders.push("/mutated");
        }
        expect(parse.calls).toBe(0);

        const repoObj = { fullName: "org/repo-a", nested: { branch: "main" } };
        storeProjectList({ projects: ["/Users/dev/repo-a"], repos: { "/Users/dev/repo-a": repoObj } });
        repoObj.nested.branch = "mutated-input";
        parse.reset();
        for (let i = 0; i < 50; i += 1) {
          const loaded = storedProjectList()!;
          expect(loaded.projects).toEqual(["/Users/dev/repo-a"]);
          expect((loaded.repos["/Users/dev/repo-a"] as { nested: { branch: string } }).nested.branch).toBe("main");
          loaded.projects.push("/mutated");
          (loaded.repos["/Users/dev/repo-a"] as { nested: { branch: string } }).nested.branch = "mutated-read";
        }
        expect(parse.calls).toBe(0);

        rememberNewChatMode("local", "claude", "auto");
        parse.reset();
        for (let i = 0; i < 50; i += 1) {
          expect(newChatModeFor("local", "claude")).toBe("auto");
        }
        expect(parse.calls).toBe(0);
        forgetNewChatMode("local", "claude", "auto");
        parse.reset();
        expect(newChatModeFor("local", "claude")).toBeUndefined();
        expect(parse.calls).toBe(0);

        // External write invalidates projectListStore cache.
        store.setItem("cmux.acpmux.newTab.projects.v1", JSON.stringify({ projects: ["/Users/dev/repo-b"], repos: {} }));
        expect(storedProjectList()?.projects).toEqual(["/Users/dev/repo-b"]);
        expect(parse.calls).toBe(1);
      } finally {
        parse.restore();
        resetRecentProjectForTests();
        resetNewChatModesForTests();
      }
    });
  });

  test("waitingAskStore: stable cached dismissedAsks sets and O(1) answerClaim index", () => {
    withLocalStorage(() => {
      resetAnswerClaims();
      try {
        expect(dismissedAsks(undefined)).toBe(dismissedAsks("empty-chat"));
        const first = dismissAsk("chat-a", "100\u0000Approve?");
        expect(dismissedAsks("chat-a")).toBe(first);
        expect(first.has("100\u0000Approve?")).toBe(true);

        claimAnswer("100\u0000Approve?", "Yes", 500);
        claimAnswer("200\u0000Deploy?", "No", 600);
        expect(answerClaim("100\u0000Approve?")?.text).toBe("Yes");
        expect(answerClaim("200\u0000Deploy?")?.text).toBe("No");
        expect(answerClaim("missing")).toBeUndefined();
      } finally {
        resetAnswerClaims();
      }
    });
  });
});
