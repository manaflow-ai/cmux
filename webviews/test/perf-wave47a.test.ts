import { describe, expect, test } from "bun:test";
import {
  cloudClaudeTokenRejected,
  failureCopy,
  failureKind,
  failureVia,
  isTeamMachineSignIn,
  limitResetsAt,
  limitResetWords,
} from "../src/agent-session/acpmux/failureCopy";
import {
  classifyPickerUnavailable,
  hasSignedInEvidence,
  isTransportConnectError,
  launchSuffix,
  readableLaunchId,
  resolveEntryLogin,
} from "../src/agent-session/acpmux/modelPickerState";
import {
  githubFullName,
  githubReposFromReply,
  githubStatusFromReply,
  matchingRepos,
  type GitHubRepo,
} from "../src/agent-session/acpmux/githubRepos";
import { alignPaths, namesFile } from "../src/agent-session/acpmux/composer/intakeFiles";
import { appTryCommand, appTryMessage, appTryPrompt } from "../src/agent-session/acpmux/appTryCommand";
import {
  foldHome,
  insertRunChange,
  sessionStartLabels,
  sessionStartOf,
  type RunChange,
} from "../src/agent-session/acpmux/conversation/sessionStart";
import {
  hatCardKey,
  hatQuestionsShown,
  hatSeenKey,
  stackCardKeys,
  unseenHatQuestions,
} from "../src/agent-session/acpmux/question/hatSeen";
import {
  isCloudMoveTarget,
  movedDividerKind,
  movedFromRecord,
} from "../src/agent-session/acpmux/conversation/movedDividerModel";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { HatQuestion } from "../src/agent-session/acpmux/question/hatModel";

const mockT = ((key: string, vars?: Record<string, string>) =>
  vars ? `${key}:${JSON.stringify(vars)}` : key) as unknown as Parameters<typeof failureCopy>[0];

describe("Wave 47A — failureCopy.ts parity & edge cases", () => {
  test("classifies typed codes and router overrides accurately", () => {
    expect(failureKind("x", undefined, "daemon.login_session_ended")).toBe("login-ended");
    expect(failureKind("x", undefined, "model_not_found")).toBe("model-not-found");
    expect(failureKind("x", undefined, "subscription.no_supergrok_access")).toBe("no-supergrok-access");
    expect(failureKind("x", undefined, "USAGE.LIMIT")).toBe("usage-limit");
    expect(failureKind("x", undefined, "Account.Disabled")).toBe("account-disabled");
    expect(failureKind("free.rate limit hit", undefined, "insufficient_quota")).toBe("rate-limited");
    expect(failureKind("no credit left", undefined, "insufficient_quota")).toBe("no-credit");
    expect(failureKind("x", undefined, "team.cap_reached")).toBe("team-cap");
    expect(failureKind(undefined, undefined, undefined)).toBe("other");
  });

  test("classifies message kinds including URL stripping, tailscale boundaries, and sign-in precedence", () => {
    expect(failureKind("trust.pending on repo")).toBe("trust-pending");
    expect(failureKind("trust.untrusted folder")).toBe("trust-untrusted");
    expect(failureKind("needs a team account on this machine: run cr add codex")).toBe("no-team-account");
    expect(failureKind("Not enough cmux credits for this call")).toBe("needs-credits");
    expect(failureKind("write failed: ENOSPC no space left on device")).toBe("disk-full");
    expect(failureKind("Prompt is too long for context")).toBe("context-full");
    expect(failureKind("Your credit balance is too low")).toBe("no-credit");
    expect(failureKind("This organization has been disabled.")).toBe("account-disabled");
    expect(failureKind("You have hit your weekly limit · resets Nov 27, 7am (UTC)")).toBe("usage-limit");
    expect(failureKind("ExpiredTokenException: security token included in the request is expired")).toBe(
      "cloud-auth-expired",
    );
    expect(failureKind("subrouter gateway had no response within 1m0s (before the upstream call); retry")).toBe(
      "gateway-stalled",
    );
    expect(failureKind("Unknown model ID: gemini-4-neon")).toBe("model-not-found");
    expect(failureKind("HTTP 529 overloaded")).toBe("rate-limited");
    expect(failureKind("dial tcp mybox.ts.net:443: i/o timeout")).toBe("tailscale");
    // `.ts.net` inside a longer word must NOT trigger tailscale
    expect(failureKind("dial tcp host.ts.netbox:443: ECONNREFUSED")).toBe("unreachable");
    // HTTP 401 from tailnet host means tailnet reached it -> proxy-auth
    expect(failureKind("https://box.ts.net/v1 returned 401 unauthorized")).toBe("proxy-auth");
    // URL query `?error=ETIMEDOUT` stripped so it does not falsely read as unreachable
    expect(failureKind("HTTP 401 from https://api.anthropic.com/v1?error=ETIMEDOUT")).toBe("auth");
    expect(failureKind("stream disconnected before completion")).toBe("unreachable");
    expect(failureKind("failed to reload workspace requirements: invalid configuration at /tmp/c.toml:3:4")).toBe(
      "codex-config",
    );
    // Signed-out Claude CLI says both invalid API key and /login -> subscription-login on direct route
    expect(failureKind("Invalid API key · Please run /login")).toBe("subscription-login");
    // Same message through proxy stays invalid-key
    expect(failureKind("Invalid API key · Please run /login", { harness: "claude-sr" })).toBe("invalid-key");
    expect(failureKind("invalid_grant refreshing token", { harness: "claude-sr" })).toBe("subscription-login");
    expect(failureKind("agent process closed with SIGKILL")).toBe("agent-exited");
    expect(failureKind("failed to spawn claude: ENOENT")).toBe("spawn-failed");
    expect(failureKind("completely benign unknown text")).toBe("other");
  });

  test("extracts reset words, reset timestamps, failureVia, and cloud helpers", () => {
    expect(limitResetWords("You hit your limit · resets Nov 27, 7am (UTC). Next sentence")).toBe("Nov 27, 7am (UTC)");
    expect(limitResetWords("try again in 3h...  ")).toBe("3h");
    expect(limitResetWords("resets 5pm) trailing")).toBe("5pm");
    expect(limitResetWords("no reset here")).toBeUndefined();

    expect(limitResetsAt("Claude AI usage limit reached|1764000000")).toBe(1764000000);
    expect(limitResetsAt('{"resets_at": 1764001234}')).toBe(1764001234);
    expect(limitResetsAt('{"resetsAt": "2026-12-01T00:00:00Z"}')).toBe(
      Math.floor(Date.parse("2026-12-01T00:00:00Z") / 1000),
    );
    expect(limitResetsAt("no timestamp at all")).toBeUndefined();

    expect(failureVia("failed calling https://proxy.internal:8443/v1", undefined)).toBe("proxy.internal:8443");
    expect(failureVia("failed calling https://api.anthropic.com/v1", { harness: "claude-sr" })).toBe("subrouter");
    expect(failureVia("no url here", { harness: "claude-cr" })).toBe("CodeRouter");
    expect(failureVia("no url here", { harness: "claude" })).toBeUndefined();

    expect(
      cloudClaudeTokenRejected("setup-token oauth token has been revoked", {
        hostKind: "cloud",
        harness: "profiles/claude",
      }),
    ).toBe(true);
    expect(isTeamMachineSignIn("auth", { hostKind: "cloud", teamMachine: true, harness: "profiles/claude-work" })).toBe(
      true,
    );
    expect(
      failureCopy(mockT, "HTTP 401 unauthorized", { hostKind: "cloud", harness: "claude", terminalSignIn: true }),
    ).toContain("turn.failure.cloudSignInInTerminal");
    expect(failureCopy(mockT, undefined)).toBe("turn.failed");
  });
});

describe("Wave 47A — modelPickerState.ts parity & edge cases", () => {
  test("readableLaunchId and launchSuffix handle ASCII, case, separators, and limits", () => {
    expect(readableLaunchId("work_1-a")).toBe("work_1-a");
    expect(readableLaunchId("1work")).toBeUndefined();
    expect(readableLaunchId("")).toBeUndefined();
    expect(readableLaunchId("a".repeat(32))).toBe("a".repeat(32));
    expect(readableLaunchId("a".repeat(33))).toBeUndefined();

    expect(launchSuffix("claude-work")).toBe("work");
    expect(launchSuffix("CLAUDE__  team-1")).toBe("team-1");
    expect(launchSuffix("claude")).toBeUndefined();
    expect(launchSuffix("claude---")).toBeUndefined();
    expect(launchSuffix(`claude-${"x".repeat(33)}`)).toBeUndefined();
    expect(launchSuffix("unknown-agent-work")).toBeUndefined();
  });

  test("classifyPickerUnavailable and isTransportConnectError preserve precedence and bounded cache", () => {
    expect(classifyPickerUnavailable(undefined)).toBe("other");
    expect(classifyPickerUnavailable("   \t\n ")).toBe("other");
    expect(classifyPickerUnavailable("HTTP 503: OAuth token has expired")).toBe("unreachable");
    expect(classifyPickerUnavailable("HTTP 402 payment required")).toBe("billing");
    expect(classifyPickerUnavailable("spawn claude ENOENT")).toBe("cliMissing");
    expect(classifyPickerUnavailable("OAuth token has expired")).toBe("expired");
    expect(classifyPickerUnavailable("HTTP 401 unauthorized")).toBe("signIn");
    expect(classifyPickerUnavailable("unclassified glitch")).toBe("other");

    for (let i = 0; i < 300; i += 1) {
      expect(classifyPickerUnavailable(`unique error ${i} HTTP 402`)).toBe("billing");
    }

    expect(isTransportConnectError({ code: -32601, message: "ECONNREFUSED" })).toBe(false);
    expect(isTransportConnectError({ details: { reconnecting: true } })).toBe(true);
    expect(isTransportConnectError({ code: "native.not_connected" })).toBe(true);
    expect(isTransportConnectError({ data: { reason: "peer_unreachable" } })).toBe(true);
    expect(isTransportConnectError(new Error("socket hang up"))).toBe(true);
    expect(isTransportConnectError(new Error("HTTP 402 payment required"))).toBe(false);
  });

  test("hasSignedInEvidence and resolveEntryLogin avoid allocation without changing verdicts", () => {
    const entry = {
      id: "claude",
      ids: ["claude", "claude-sr"],
      acpmuxHarness: "claude",
      family: "claude",
      models: [],
      top: [],
    };
    expect(hasSignedInEvidence(entry, { harnessAuth: undefined })).toBe(true);
    expect(hasSignedInEvidence(entry, { harnessAuth: { claude: "signedOut", "claude-sr": "signedIn" } })).toBe(true);
    expect(hasSignedInEvidence(entry, { harnessAuth: { claude: "signedOut", "claude-sr": "expired" } })).toBe(false);
    expect(
      hasSignedInEvidence(entry, {
        harnessAuth: { claude: "signedOut" },
        harness: "claude-sr",
        sessionAuth: { state: "ready" } as never,
      }),
    ).toBe(true);

    expect(
      resolveEntryLogin(
        { ...entry, login: "claude login" },
        { signedOut: { "claude-sr": "sr login" }, catalog: [] },
        () => true,
      ),
    ).toBe("sr login");
    expect(
      resolveEntryLogin(
        { ...entry, login: "claude login" },
        { harnessAuth: { "claude-sr": "expired" }, catalog: [] },
        () => true,
      ),
    ).toBe("claude login");
    expect(
      resolveEntryLogin(
        { ...entry, login: "claude login", unavailable: "HTTP 402 payment required" },
        { catalog: [] },
        () => false,
      ),
    ).toBeUndefined();
  });
});

describe("Wave 47A — githubRepos.ts parity & edge cases", () => {
  test("matchingRepos filters multi-word queries and handles cache coherence", () => {
    const repos: GitHubRepo[] = [
      { fullName: "manaflow-ai/cmux", private: true, defaultBranch: "main" },
      { fullName: "manaflow-ai/cmux-infra", private: true, defaultBranch: "main" },
      { fullName: "acme/Web-App", private: false, defaultBranch: "main" },
    ];
    expect(matchingRepos(repos, "   ")).toEqual(repos);
    expect(matchingRepos(repos, "   ")).not.toBe(repos);
    expect(matchingRepos(repos, "MANAFLOW").map((r) => r.fullName)).toEqual([
      "manaflow-ai/cmux",
      "manaflow-ai/cmux-infra",
    ]);
    expect(matchingRepos(repos, "manaflow infra").map((r) => r.fullName)).toEqual(["manaflow-ai/cmux-infra"]);
    expect(matchingRepos(repos, "acme\tweb").map((r) => r.fullName)).toEqual(["acme/Web-App"]);

    repos[2] = { fullName: "manaflow-ai/extra-tool", private: false, defaultBranch: "main" };
    expect(matchingRepos(repos, "extra").map((r) => r.fullName)).toEqual(["manaflow-ai/extra-tool"]);
  });

  test("githubFullName matches 6-regex behavior on URLs, prefixes, .git, and rejects invalid names", () => {
    expect(githubFullName("manaflow-ai/cmux")).toBe("manaflow-ai/cmux");
    expect(githubFullName("  github:manaflow-ai/cmux  ")).toBe("manaflow-ai/cmux");
    expect(githubFullName("GITHUB:https://github.com/manaflow-ai/cmux.git")).toBe("manaflow-ai/cmux");
    expect(githubFullName("HTTP://GITHUB.COM/org1/repo_2.name.GIT")).toBe("org1/repo_2.name");
    expect(githubFullName("git@github.com:org1/repo-2.git")).toBe("org1/repo-2");
    expect(githubFullName("https://github.com/org1/repo///")).toBe("org1/repo");
    expect(githubFullName("https://github.com/org1/repo.git/")).toBe("org1/repo.git");
    expect(githubFullName("org1/.")).toBeUndefined();
    expect(githubFullName("org1/..")).toBeUndefined();
    expect(githubFullName("-badowner/repo")).toBeUndefined();
    expect(githubFullName(`${"a".repeat(40)}/repo`)).toBeUndefined();
    expect(githubFullName(`org/${"b".repeat(101)}`)).toBeUndefined();
    expect(githubFullName("org/sub/repo")).toBeUndefined();
    expect(githubFullName("")).toBeUndefined();
  });

  test("githubReposFromReply and githubStatusFromReply handle malformed and duplicate entries", () => {
    const parsed = githubReposFromReply({
      repos: [
        null,
        { full_name: "manaflow-ai/cmux", private: true, default_branch: "main" },
        { full_name: "manaflow-ai/cmux", private: false, default_branch: "dev" },
        { full_name: "invalid", private: false },
      ],
      truncated: true,
    });
    expect(parsed).toEqual({
      repos: [{ fullName: "manaflow-ai/cmux", private: true, defaultBranch: "main" }],
      truncated: true,
    });
    expect(githubStatusFromReply({ state: "ready", repos_scope: "all", account: "  octocat  " })).toEqual({
      state: "ready",
      reposScope: "all",
      account: "octocat",
    });
  });
});

describe("Wave 47A — composer/intakeFiles.ts parity & edge cases", () => {
  test("namesFile handles ASCII, trailing slashes, .zip folders, and NFC/NFD Unicode", () => {
    expect(namesFile("/Users/me/photo.png", "photo.png")).toBe(true);
    expect(namesFile("/Users/me/folder///", "folder.zip")).toBe(true);
    expect(namesFile("/Users/me/folder", "folder.zip")).toBe(true);
    expect(namesFile("photo.png", "photo.png")).toBe(true);
    expect(namesFile("/", ".zip")).toBe(true);
    expect(namesFile("/Users/me/cafe\u0301.png", "caf\u00e9.png")).toBe(true);
    expect(namesFile("/Users/me/caf\u00e9/", "cafe\u0301.zip")).toBe(true);
    expect(namesFile("/Users/me/photo.png", "other.png")).toBe(false);
    expect(namesFile("/Users/me/photo.png", "photo.png.tar")).toBe(false);
  });

  test("alignPaths preserves exact FIFO tie-breaking for duplicates and .zip collisions", () => {
    const prevWarn = console.warn;
    console.warn = () => {};
    try {
      const f = (name: string) => ({ name }) as unknown as File;
      const aligned1 = alignPaths(
        [f("a.zip"), f("a.zip"), f("missing.txt")],
        [
          { path: "/tmp/a/", folder: true },
          { path: "/tmp/a.zip", folder: false },
          undefined,
          { path: "/tmp/extra.txt", folder: false },
        ],
      );
      expect(aligned1.map((x) => x?.path)).toEqual(["/tmp/a/", "/tmp/a.zip", undefined]);

      const aligned2 = alignPaths(
        [f("a.zip"), f("a.zip")],
        [
          { path: "/tmp/a.zip", folder: false },
          { path: "/tmp/a/", folder: true },
          { path: "/tmp/extra.txt", folder: false },
        ],
      );
      expect(aligned2.map((x) => x?.path)).toEqual(["/tmp/a.zip", "/tmp/a/"]);

      const aligned3 = alignPaths(
        [f("caf\u00e9.png"), f("dir.zip")],
        [
          { path: "/tmp/other.txt", folder: false },
          { path: "/tmp/dir/", folder: true },
          { path: "/tmp/cafe\u0301.png", folder: false },
        ],
      );
      expect(aligned3.map((x) => x?.path)).toEqual(["/tmp/cafe\u0301.png", "/tmp/dir/"]);
    } finally {
      console.warn = prevWarn;
    }
  });
});

describe("Wave 47A — appTryCommand.ts parity & edge cases", () => {
  test("parses commands, PR hashes, verbs, quoted paths, and messages identically", () => {
    expect(appTryCommand("")).toBe("cmux app try status");
    expect(appTryCommand("   ")).toBe("cmux app try status");
    expect(appTryCommand("#71655")).toBe("cmux app try 71655");
    expect(appTryCommand("#123456")).toBe("cmux app try 123456");
    expect(appTryCommand("#abc")).toBe("cmux app try #abc");
    expect(appTryCommand("UNDO")).toBe("cmux app try undo");
    expect(appTryCommand("STATUS --dry-run")).toBe("cmux app try status --dry-run");
    expect(appTryCommand(`71655 --app "/Applications/cmux NIGHTLY 2.app" --stop`)).toBe(
      "cmux app try 71655 --app '/Applications/cmux NIGHTLY 2.app' --stop",
    );
    expect(appTryCommand(`71655 --from "Bob's cmux.app"`)).toBe("cmux app try 71655 --from 'Bob'\\''s cmux.app'");
    expect(appTryCommand("--dry-run")).toBeUndefined();
    expect(appTryCommand("71655 --app")).toBeUndefined();
    expect(appTryCommand("71655 --app --stop")).toBeUndefined();
    expect(appTryCommand("71655 extra")).toBeUndefined();
    expect(appTryCommand("71655 --unknown")).toBeUndefined();

    expect(appTryPrompt("#71655")).toContain("`cmux app try 71655`");
    expect(appTryMessage("/try")).toContain("`cmux app try status`");
    expect(appTryMessage("  /TRY\n  #71655 --extract  ")).toContain("`cmux app try 71655 --extract`");
    expect(appTryMessage("/trying 71655")).toBeUndefined();
    expect(appTryMessage("hello /try 71655")).toBeUndefined();
  });
});

describe("Wave 47A — conversation/sessionStart.ts parity & edge cases", () => {
  test("foldHome collapses home paths including trailing and repeated slashes", () => {
    expect(foldHome("/Users/leoli/Projects/cmux")).toBe("~/Projects/cmux");
    expect(foldHome("/Users/leoli")).toBe("~");
    expect(foldHome("/Users/leoli/")).toBe("~");
    expect(foldHome("/Users/leoli///")).toBe("~");
    expect(foldHome("/home/ubuntu/work//app//")).toBe("~/work/app");
    expect(foldHome("Users/leoli/app")).toBe("~/app");
    expect(foldHome("//Users//leoli//a//b/")).toBe("~/a/b");
    expect(foldHome("/Users")).toBe("/Users");
    expect(foldHome("/Users/")).toBe("/Users/");
    expect(foldHome("/tmp/work")).toBe("/tmp/work");
    expect(foldHome("/")).toBe("/");
    expect(foldHome("")).toBe("");
  });

  test("sessionStartOf, sessionStartLabels, and insertRunChange handle backfill and dedup", () => {
    const start = sessionStartOf(
      { _meta: { claude: { version: "2.1.40", model: "claude-opus-4-6" } } },
      { harness: "claude-sr2", cwd: "/Users/leoli/Projects/cmux" },
    );
    expect(start).toEqual({
      agent: "claude",
      version: "2.1.40",
      model: "claude-opus-4-6",
      harness: "claude-sr2",
      cwd: "/Users/leoli/Projects/cmux",
    });
    const labels = sessionStartLabels(start!, mockT);
    expect(labels.short).toContain("sessionStart.agent");
    expect(labels.short).toContain("sessionStart.routeShort.sr2");
    expect(labels.facts).toContain("~/Projects/cmux");

    const changes: RunChange[] = [];
    for (let i = 0; i < 24; i += 1) {
      expect(
        insertRunChange(changes, {
          seq: i * 10,
          at: i * 1000,
          start: {
            agent: "claude",
            version: "2.1.40",
            model: i % 2 === 0 ? "opus" : "sonnet",
            harness: "claude-sr2",
          },
        }),
      ).toBe(true);
    }
    expect(changes.length).toBe(24);
    expect(
      insertRunChange(changes, {
        seq: 240,
        at: 24000,
        start: { agent: "claude", version: "2.1.41", model: "sonnet", harness: "claude-sr2" },
      }),
    ).toBe(false);
    expect(
      insertRunChange(changes, {
        seq: 95,
        at: 9500,
        start: { agent: "claude", version: "2.1.40", model: "opus", harness: "claude-sr2" },
      }),
    ).toBe(true);
    expect(changes.some((c) => c.seq === 95)).toBe(true);
    expect(changes.some((c) => c.seq === 100)).toBe(false);
    expect(
      insertRunChange(changes, {
        seq: 95,
        at: 9500,
        start: { agent: "claude", version: "2.1.40", model: "opus", harness: "claude-sr2" },
      }),
    ).toBe(false);
  });
});

describe("Wave 47A — question/hatSeen.ts parity & edge cases", () => {
  test("preserves referential identity when unchanged and filters in one pass", () => {
    const questions = [
      { id: "q1", answerKey: "a1" },
      { id: "q2" },
      { id: "q3", answerKey: "a3" },
    ] as unknown as HatQuestion[];

    expect(unseenHatQuestions(questions, new Set(["other"]))).toBe(questions);
    expect(hatQuestionsShown(questions, new Set(["other"]), new Set(["other2"]))).toBe(questions);
    expect(unseenHatQuestions(questions, new Set([hatSeenKey(questions[1]!)]))).toEqual([questions[0], questions[2]]);
    expect(
      hatQuestionsShown(questions, new Set([hatSeenKey(questions[0]!)]), new Set([hatCardKey(questions[2]!)])),
    ).toEqual([questions[1]]);

    const empty = stackCardKeys([], undefined);
    expect(empty.size).toBe(0);
    expect(stackCardKeys([], undefined)).toBe(empty);
    const rows = [{ id: "r1", kind: "assistant" }] as unknown as AcpmuxRow[];
    expect(stackCardKeys(rows, undefined).size).toBe(1);
  });
});

describe("Wave 47A — conversation/movedDividerModel.ts parity & edge cases", () => {
  test("movedFromRecord, isCloudMoveTarget, and movedDividerKind handle case, whitespace, and Unicode", () => {
    expect(movedFromRecord({ to: "   " })).toBeUndefined();
    expect(
      movedFromRecord({
        to: "  Cloud  ",
        from: "  MacBook  ",
        machine: " cmux-1 ",
        why: "  ",
        undo: { mode: "  LOCAL " },
      }),
    ).toEqual({
      to: "Cloud",
      from: "MacBook",
      machine: "cmux-1",
      fromMode: "local",
    });
    expect(movedFromRecord({ to: "Studio", undo: { mode: { machine: "m1" } } })).toEqual({
      to: "Studio",
      fromMode: "machine",
    });

    expect(isCloudMoveTarget({ to: "cLoUd" })).toBe(true);
    expect(isCloudMoveTarget({ to: "Mac", machine: "cmux-vm-1" })).toBe(true);
    expect(isCloudMoveTarget({ to: "Mac" })).toBe(false);

    expect(movedDividerKind({ to: "Cloud" })).toBe("toCloud");
    expect(movedDividerKind({ to: "Mac", fromMode: "cloud" })).toBe("returned");
    expect(movedDividerKind({ to: "Mac", from: "CLOUD" })).toBe("returned");
    expect(movedDividerKind({ to: "Mac", from: "CMUX-vm-7" })).toBe("returned");
    expect(movedDividerKind({ to: "MacBook-Pro" }, "  macbook-pro  ")).toBe("returned");
    expect(movedDividerKind({ to: "Café-Mac" }, " café-mac ")).toBe("returned");
    expect(movedDividerKind({ to: "Studio-Mac", from: "MacBook-Pro" }, "MacBook-Pro")).toBe("toMachine");
  });
});
