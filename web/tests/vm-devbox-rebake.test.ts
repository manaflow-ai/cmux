import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  REBAKE_INPUTS,
  REBAKE_INPUT_EXEMPT,
  REBAKE_SLUG_PREFIX,
  listAllSnapshots,
  pruneSelection,
  rebakeVersionOfRow,
  rebakeInputFiles,
  rebakeInputsKey,
  rebakeVersion,
  rebakeVersionOfSlug,
  settledAwaiting,
  type SnapshotRow,
} from "../scripts/devbox-rebake";
import { DERIVE_MAX_RETRIED_ROWS, isFreestyleStartRetryable, DEVBOX_BAKE_DOWNLOAD_STEP_BUDGET_MS, DEVBOX_BAKE_STEP_BUDGET_MS, devboxAgentPins, devboxBakeStepBudgetMs, devboxBubblewrapInstallCommand, deriveRowFailureAction, isFreestyleGuestUnresponsive, isFreestyleTransient, readDevboxAwaitingRebake, repoRoot, retryFreestyleOverload, startAnsweringVm, type DevboxAwaitingRebake } from "../scripts/devbox-image-common";

const here = path.dirname(fileURLToPath(import.meta.url));
// Bun's YAML parser; web/tests are typed by tests/bun-test.d.ts, which has no Bun global.
const { YAML } = (globalThis as unknown as { Bun: { YAML: { parse(text: string): unknown } } }).Bun;
const digest = "08eaadaaff2d2bae9b06f0ab85925fcbbfc8b35eea8da89088b58ea92842b0ee";

describe("rebakeVersion", () => {
  test("sorts by time and names the commit and the inputs", () => {
    const version = rebakeVersion(new Date("2026-10-27T22:05:09Z"), "4c2a4dc7c40abcdef0123", digest);
    expect(version).toBe("202610272205-4c2a4dc7c4-08eaadaaff2d");
    const later = rebakeVersion(new Date("2026-10-28T01:00:00Z"), "0000000000", digest);
    expect([later, version].sort()).toEqual([version, later]);
  });
});

describe("rebakeVersionOfSlug", () => {
  test("strips the size suffix and ignores snapshots the rebake did not make", () => {
    const v = "202610272205-4c2a4dc7c4-08eaadaaff2d";
    expect(rebakeVersionOfSlug(`${REBAKE_SLUG_PREFIX}${v}`)).toBe(v);
    for (const size of ["sm", "md", "lg", "lgx", "xl", "2xl"]) {
      expect(rebakeVersionOfSlug(`${REBAKE_SLUG_PREFIX}${v}-${size}`)).toBe(v);
    }
    expect(rebakeVersionOfSlug("cmux-devbox")).toBeNull();
    expect(rebakeVersionOfSlug("cmux-devbox-agents-1014b-md")).toBeNull();
    expect(rebakeVersionOfSlug(null)).toBeNull();
  });
});

describe("pruneSelection", () => {
  const versions = ["202610010000-aaaaaaaaaa-111111111111", "202610020000-bbbbbbbbbb-222222222222", "202610030000-cccccccccc-333333333333"];
  const snapshots: SnapshotRow[] = [
    ...versions.flatMap((v, i) => [
      { id: `sh-${i}-bake`, slug: `${REBAKE_SLUG_PREFIX}${v}` },
      { id: `sh-${i}-md`, slug: `${REBAKE_SLUG_PREFIX}${v}-md` },
    ]),
    { id: "sh-hand", slug: "cmux-devbox-agents-1014b-md" },
    { id: "sh-noslug", slug: null },
  ];

  test("keeps the newest versions, every manifest row (default or demoted) and every snapshot it did not make", () => {
    const manifest = { images: [{ imageId: "sh-0-md", defaultForKind: false }] } as never;
    const doomed = pruneSelection(snapshots, [manifest], 1).map((row) => row.id);
    expect(doomed.sort()).toEqual(["sh-0-bake", "sh-1-bake", "sh-1-md"]);
    expect(pruneSelection(snapshots, [manifest], 3)).toEqual([]);
  });

  test("refuses a keep below one", () => {
    expect(() => pruneSelection(snapshots, [{ images: [] }], 0)).toThrow();
  });

  test("a rebake snapshot that lost its slug is still pruned, by the slug its display name carries", () => {
    const [old, , newest] = versions;
    const rows: SnapshotRow[] = [
      // the bake's slug moved to a later snapshot (--replace-slug blanks the old holder)
      { id: "sh-lost-bake", slug: "", displayName: `cmux devbox ${REBAKE_SLUG_PREFIX}${old} (epoch 2026-09-01-r3, abcdef0123)` },
      // a size whose slug collided and was never assigned
      { id: "sh-lost-md", slug: null, displayName: `cmux devbox ${REBAKE_SLUG_PREFIX}${old}-md (4 vCPU · 8192 MiB · 40960 MiB)` },
      { id: "sh-new", slug: `${REBAKE_SLUG_PREFIX}${newest}` },
      // never the rebake's: a hand bake's name, a pointer slug, an unnamed snapshot
      { id: "sh-hand", slug: null, displayName: "cmux devbox cmux-devbox-agents-1014b-md (4 vCPU · 8192 MiB · 40960 MiB)" },
      { id: "sh-pointer", slug: "cmux-devbox", displayName: `cmux devbox ${REBAKE_SLUG_PREFIX}${old} (epoch 2026-09-01-r3, abcdef0123)` },
      { id: "sh-unnamed", slug: null, displayName: null },
    ];
    expect(rebakeVersionOfRow(rows[0])).toBe(old);
    expect(rebakeVersionOfRow(rows[1])).toBe(old);
    expect(rebakeVersionOfRow(rows[4])).toBeNull();
    expect(pruneSelection(rows, [{ images: [] }], 1).map((row) => row.id).sort()).toEqual(["sh-lost-bake", "sh-lost-md"]);
    // a manifest row is kept, slug or not
    const manifest = { images: [{ imageId: "sh-lost-md", defaultForKind: false }] } as never;
    expect(pruneSelection(rows, [manifest], 1).map((row) => row.id)).toEqual(["sh-lost-bake"]);
  });
});

describe("listAllSnapshots", () => {
  test("reads every page", async () => {
    const all = Array.from({ length: 250 }, (_, i) => ({ id: `sh-${i}`, slug: null }));
    const seen: number[] = [];
    const rows = await listAllSnapshots(async ({ limit, offset }) => {
      seen.push(offset);
      return { snapshots: all.slice(offset, offset + limit), totalCount: all.length };
    });
    expect(rows.length).toBe(250);
    expect(seen).toEqual([0, 100, 200]);
  });
});

describe("settledAwaiting", () => {
  const pending: DevboxAwaitingRebake = { layers: "desktop", schema: 2, baked: "28fce1e49495", current: digest };
  const problem = `freestyle-x: baked from devbox sources 28fce1e49495… (schema 2), this checkout's desktop sources are ${digest.slice(0, 12)}…; promote a new bake`;

  test("keeps an entry while its drift remains and drops it once a promotion baked it", () => {
    expect(settledAwaiting([pending], [problem])).toEqual([pending]);
    expect(settledAwaiting([pending], [])).toEqual([]);
  });

  test("awaiting-rebake.json parses", () => {
    readDevboxAwaitingRebake();
  });
});

describe("rebake inputs", () => {
  const files = rebakeInputFiles();
  const paths = new Set(files.map((file) => file.path));

  test("cover the image sources and nothing a promotion writes", () => {
    for (const required of [
      "web/services/vms/images/devbox/Dockerfile",
      "web/services/vms/images/devbox/cmux-prompt-sync",
      "web/services/vms/images/devbox/cmux-vm-kind-sync",
      "web/services/vms/images/shell/cmux-shell.sh",
      "web/scripts/build-devbox-freestyle.ts",
    ]) {
      expect(paths.has(required)).toBe(true);
    }
    for (const written of ["web/services/vms/images/manifest.json", "web/services/vms/images/awaiting-rebake.json", "web/services/vms/images/devbox/README.md"]) {
      expect(paths.has(written)).toBe(false);
    }
    expect(rebakeInputsKey(files)).toMatch(/^[0-9a-f]{64}$/);
  });

  test("cover the whole relative-import closure of the bake script and its shared module", () => {
    const seen = new Set<string>();
    const todo = ["web/scripts/build-devbox-freestyle.ts", "web/scripts/devbox-image-common.ts"];
    while (todo.length > 0) {
      const file = todo.pop()!;
      if (seen.has(file)) continue;
      seen.add(file);
      if (!file.endsWith(".ts")) continue;
      const text = readFileSync(path.join(repoRoot, file), "utf8");
      for (const match of text.matchAll(/from "(\.{1,2}\/[^"]+)"/g)) {
        const base = path.relative(repoRoot, path.resolve(path.dirname(path.join(repoRoot, file)), match[1]));
        const resolved = [base, `${base}.ts`, `${base}/index.ts`].find((candidate) => existsSync(path.join(repoRoot, candidate)));
        if (resolved) todo.push(resolved);
      }
    }
    const uncovered = [...seen].filter((file) => !paths.has(file) && !(file in REBAKE_INPUT_EXEMPT)).sort();
    expect(uncovered).toEqual([]);
    for (const exempt of Object.keys(REBAKE_INPUT_EXEMPT)) expect(seen.has(exempt)).toBe(true);
  });

  test("are exactly the rebake workflow's push paths", () => {
    const workflow = YAML.parse(readFileSync(path.join(here, "../../.github/workflows/cloud-devbox-image-rebake.yml"), "utf8")) as {
      on: { push: { paths: string[] } };
      concurrency: { "cancel-in-progress": boolean };
      jobs: { rebake: { if: string } };
    };
    expect(workflow.on.push.paths).toEqual([
      ...REBAKE_INPUTS.include,
      ...REBAKE_INPUTS.exclude.map((glob) => `!${glob}`),
      "web/scripts/devbox-rebake.ts",
      ".github/workflows/cloud-devbox-image-rebake.yml",
      "web/scripts/promote-devbox-image.ts",
      "web/scripts/verify-devbox-image.ts",
      "web/scripts/devbox-agent-launch.ts",
      "web/scripts/devbox-agent-launch.py",
      "web/scripts/check-devbox-image-reachable.ts",
      "web/services/vms/images/rebake-state.json",
    ]);
    expect(workflow.concurrency["cancel-in-progress"]).toBe(false);
    // The account and the devbox-rebake/* PRs are shared: one canonical branch bakes.
    expect(workflow.jobs.rebake.if).toContain("github.ref == 'refs/heads/feat-cmux-next'");
  });
});

describe("startAnsweringVm", () => {
  // Rebake run 46136757635: the second verify machine started, then its first exec hung and the
  // SDK's background poll threw a TimeoutError, failing a bake whose first machine had passed.
  const timedOut = new DOMException("The operation timed out.", "TimeoutError");
  const nonResponsive = Object.assign(new Error("vm stopped responding: timed out reading from guest agent"), { status: 409, code: "VM_NON_RESPONSIVE" });

  test("a guest that stops answering is deleted and a fresh machine started", async () => {
    let started = 0;
    const deleted: string[] = [];
    const { vm, ready } = await startAnsweringVm(
      "t",
      async () => `vm-${(started += 1)}`,
      async (v) => {
        if (v === "vm-1") throw timedOut;
        if (v === "vm-2") throw nonResponsive;
        return 703;
      },
      async (v) => { deleted.push(v); },
    );
    expect(vm).toBe("vm-3");
    expect(ready).toBe(703);
    expect(deleted).toEqual(["vm-1", "vm-2"]);
  });

  test("an image fault rethrows at once, and unanswering guests stop at the attempt bound", async () => {
    const imageFault = new Error("freestyle: baked cmux-tui daemon did not come up by itself");
    let started = 0;
    const deleted: string[] = [];
    await expect(startAnsweringVm("t", async () => `vm-${(started += 1)}`, async () => { throw imageFault; }, async (v) => { deleted.push(v); })).rejects.toBe(imageFault);
    expect(deleted).toEqual(["vm-1"]);
    started = 0;
    deleted.length = 0;
    await expect(startAnsweringVm("t", async () => `vm-${(started += 1)}`, async () => { throw timedOut; }, async (v) => { deleted.push(v); }, 2)).rejects.toBe(timedOut);
    expect(deleted).toEqual(["vm-1", "vm-2"]);
  });

  test("only a timeout or VM_NON_RESPONSIVE counts as an unanswering guest", () => {
    expect(isFreestyleGuestUnresponsive(timedOut)).toBe(true);
    expect(isFreestyleGuestUnresponsive(nonResponsive)).toBe(true);
    expect(isFreestyleGuestUnresponsive(Object.assign(new Error("name taken"), { status: 409, code: "CONFLICT" }))).toBe(false);
    expect(isFreestyleGuestUnresponsive(new Error("exit 1"))).toBe(false);
  });
});

describe("retryFreestyleOverload", () => {
  const overloaded = Object.assign(new Error("infrastructure overloaded: VM start capacity queue wait expired"), { status: 429, code: "INFRASTRUCTURE_OVERLOADED" });

  test("asks again after a 429 overload and returns the VM", async () => {
    let calls = 0;
    const vm = await retryFreestyleOverload("t", async () => {
      calls += 1;
      if (calls < 3) throw overloaded;
      return "vm-1";
    }, 1_000, 1);
    expect(vm).toBe("vm-1");
    expect(calls).toBe(3);
  });

  test("rethrows any other error at once", async () => {
    let calls = 0;
    const other = Object.assign(new Error("bad snapshot"), { status: 400 });
    await expect(retryFreestyleOverload("t", async () => { calls += 1; throw other; }, 1_000, 1)).rejects.toBe(other);
    expect(calls).toBe(1);
  });

  test("gives up with the overload once the budget is spent", async () => {
    let calls = 0;
    await expect(retryFreestyleOverload("t", async () => { calls += 1; throw overloaded; }, 30, 10)).rejects.toBe(overloaded);
    expect(calls).toBeGreaterThan(1);
  });

  test("asks again after a 409 VM_NON_RESPONSIVE start, and rethrows other 409s", async () => {
    // Rebake run 46028301324 attempt 3: the verify's second vms.create answered 409 VM_NON_RESPONSIVE.
    const nonResponsive = Object.assign(new Error("vm stopped responding: timed out reading from guest agent"), { status: 409, code: "VM_NON_RESPONSIVE" });
    let calls = 0;
    const vm = await retryFreestyleOverload("t", async () => {
      calls += 1;
      if (calls < 2) throw nonResponsive;
      return "vm-2";
    }, 1_000, 1);
    expect(vm).toBe("vm-2");
    expect(calls).toBe(2);
    const conflict = Object.assign(new Error("name taken"), { status: 409, code: "CONFLICT" });
    calls = 0;
    await expect(retryFreestyleOverload("t", async () => { calls += 1; throw conflict; }, 1_000, 1)).rejects.toBe(conflict);
    expect(calls).toBe(1);
  });

  test("asks again after a 5xx start, and rethrows a 4xx", async () => {
    // Rebake runs 46168557029 and 46169870249: vms.create answered 503 INTERNAL_ERROR.
    const internal = Object.assign(new Error("Internal server error"), { status: 503, code: "INTERNAL_ERROR" });
    let calls = 0;
    const vm = await retryFreestyleOverload("t", async () => {
      calls += 1;
      if (calls < 2) throw internal;
      return "vm-3";
    }, 1_000, 1);
    expect(vm).toBe("vm-3");
    expect(calls).toBe(2);
    expect(isFreestyleStartRetryable(Object.assign(new Error("bad request"), { status: 400 }))).toBe(false);
  });

  test("an ask that outlasts the budget in Freestyle's queue is still asked again", async () => {
    // Rebake run 46028301324: the verify start sat ten minutes in the capacity queue, then 429.
    let calls = 0;
    const vm = await retryFreestyleOverload("t", async () => {
      calls += 1;
      if (calls < 3) {
        await new Promise((resolve) => setTimeout(resolve, 40));
        throw overloaded;
      }
      return "vm-1";
    }, 30, 5);
    expect(vm).toBe("vm-1");
    expect(calls).toBe(3);
  });

  test("with isFreestyleTransient asks again after a 500, as a resize needs, and still rethrows a 4xx", async () => {
    // Rebake run 45889121287: POST /v5/vms/ID/resize answered 500 INTERNAL_ERROR once.
    const internal = Object.assign(new Error("Internal server error"), { status: 500, code: "INTERNAL_ERROR" });
    let calls = 0;
    const ok = await retryFreestyleOverload("t", async () => {
      calls += 1;
      if (calls < 2) throw internal;
      return "resized";
    }, 1_000, 1, isFreestyleTransient);
    expect(ok).toBe("resized");
    expect(calls).toBe(2);
    const bad = Object.assign(new Error("bad size"), { status: 400 });
    expect(isFreestyleTransient(bad)).toBe(false);
    expect(isFreestyleTransient(overloaded)).toBe(true);
    await expect(retryFreestyleOverload("t", async () => { throw internal; }, 1_000, 1)).rejects.toBe(internal);
  });
});

describe("deriveRowFailureAction", () => {
  test("a 429 row always waits for its solo retry", () => {
    const overload = Object.assign(new Error("overloaded"), { status: 429 });
    expect(deriveRowFailureAction(overload, 0)).toBe("defer");
    expect(deriveRowFailureAction(overload, DERIVE_MAX_RETRIED_ROWS + 3)).toBe("defer");
  });

  test("a row lost to a guest flake retries alone, up to the cap", () => {
    // Rebake 46094043731: 2xl's daemon wait came back empty on the verify VM.
    const flake = new Error("2xl: cmux-tui daemon did not come up on the derived snapshot sh-x: ");
    for (let retried = 0; retried < DERIVE_MAX_RETRIED_ROWS; retried += 1) {
      expect(deriveRowFailureAction(flake, retried)).toBe("defer");
    }
    // Every row failing is a regression, not a flake: the ladder fails fast.
    expect(deriveRowFailureAction(flake, DERIVE_MAX_RETRIED_ROWS)).toBe("fail");
  });

  test("the derive ladder asks the policy rather than retrying 429s alone", () => {
    const derive = readFileSync(path.join(here, "..", "scripts", "derive-devbox-sizes.ts"), "utf8");
    expect(derive).toContain('deriveRowFailureAction(error, retriedRows) === "defer"');
  });
});

describe("devboxBakeStepBudgetMs", () => {
  test("a downloading step waits out a slow mirror; a local step keeps the short bound", () => {
    // Rebake 46141534980: `agents` (npm install, usually ~45 s) took 304 s and
    // failed 4 s past the flat 300 s with every agent installed.
    const agents = `npm install -g --foreground-scripts ${devboxAgentPins().map((pin) => `'${pin.spec}'`).join(" ")} && echo agents-pinned`;
    for (const command of [
      agents,
      "apt-get update -q && apt-get install -y --no-install-recommends ffmpeg",
      "curl -fsSL -o /tmp/chrome.deb https://dl.google.com/x.deb && apt-get install -y /tmp/chrome.deb",
      devboxBubblewrapInstallCommand("https://example.invalid/bubblewrap-0.11.0.tar.xz", "0".repeat(64), "0.11.0"),
      "wget -q https://example.invalid/x",
    ]) expect(devboxBakeStepBudgetMs(command)).toBe(DEVBOX_BAKE_DOWNLOAD_STEP_BUDGET_MS);
    for (const command of ["mkdir -p /etc/codex", "sleep 30", "bash -n /etc/cmux/agent-config.sh && echo ok", "echo curling-iron", "grep -q npm-install-log /x"]) {
      expect(devboxBakeStepBudgetMs(command)).toBe(DEVBOX_BAKE_STEP_BUDGET_MS);
    }
    expect(DEVBOX_BAKE_DOWNLOAD_STEP_BUDGET_MS).toBeGreaterThan(3 * DEVBOX_BAKE_STEP_BUDGET_MS - 1);
  });

  test("the bake hands every step its own budget and names it on a timeout", () => {
    const bake = readFileSync(path.join(repoRoot, "web/scripts/build-devbox-freestyle.ts"), "utf8");
    expect(bake).toContain("devboxBakeStepBudgetMs(command)");
    expect(bake).not.toContain("budgetMs: STEP_TIMEOUT_MS");
    expect(bake).toContain("(its ${budgetMs / 1000} s budget ran out)");
  });
});
