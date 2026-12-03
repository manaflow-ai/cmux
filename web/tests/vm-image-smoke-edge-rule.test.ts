import { describe, expect, test } from "bun:test";
import { EDGE_RULE_CHECKS, EDGE_RULE_DOMAIN, edgeRuleChecks, edgeRuleCreateRules, edgeRuleFacts, edgeRuleGuestCommand, edgeRuleResolveProblems, excuseLiveFailing } from "../scripts/cmux-vm-image/smoke";
import { freestyleEdgeRules } from "../services/vms/drivers/freestyle";

function edgeClones(resolveGuest: (attempt: number) => { statusCode: number; stdout: string }) {
  const created: string[] = [];
  const deleted: string[] = [];
  const fs = { vms: {
    create: async ({ displayName }: { displayName: string }) => {
      const attempt = created.length;
      created.push(displayName);
      return { vmId: displayName, vm: {
        exec: async ({ command }: { command: string }) => {
          if (command.includes('echo "resolve-public: ')) return resolveGuest(attempt);
          return { statusCode: 0, stdout: "bind: refused test token" };
        },
        delete: async () => { deleted.push(displayName); },
      } };
    },
  } } as unknown as Parameters<typeof edgeRuleChecks>[0];
  const ledger = { record() {} } as Parameters<typeof edgeRuleChecks>[1];
  return { fs, ledger, created, deleted };
}

describe("smoke edge-rule clone", () => {
  test("its create carries the rule a gateway-mode create carries", () => {
    const product = freestyleEdgeRules([{ domain: EDGE_RULE_DOMAIN, destinationHost: "cmux-platform-development.debussy.workers.dev", headers: { "x-cmux-image-smoke": "edge-rule" } }]);
    expect(edgeRuleCreateRules()).toEqual(product!);
  });

  test("the guest command prints every fact it is judged on", () => {
    const command = edgeRuleGuestCommand();
    for (const key of ["resolve-public", "resolve-api", "resolve-edge", "resolv.conf", "resolved.conf.d", "resolvectl", "hosts", "resolved-journal"]) {
      expect(command).toContain(`echo "${key}: `);
    }
  });

  test("a clone that resolves both names passes", () => {
    const facts = edgeRuleFacts([
      "hosts-wait-s: 3",
      "resolve-public: 140.82.112.3    github.com ; ",
      "resolve-api: 2606:4700:3030::6815:1   cmux-api-development.debussy.workers.dev ; ",
      "resolve-edge: 10.0.0.1 coderouter.cmux.internal ; ",
    ].join("\n"));
    expect(facts["hosts-wait-s"]).toBe("3");
    expect(edgeRuleResolveProblems(facts)).toEqual([]);
  });

  test("a resolver that gives no answer fails it, naming the name", () => {
    const facts = edgeRuleFacts("resolve-public: FAILED rc=2 ; \nresolve-api: 104.21.1.1 cmux-api-development.debussy.workers.dev ; ");
    expect(edgeRuleResolveProblems(facts)).toEqual(["resolve-public: FAILED rc=2 ;"]);
    expect(edgeRuleResolveProblems({})).toEqual(["resolve-public: no answer", "resolve-api: no answer"]);
  });

  test("replaces a clone whose guest agent stopped responding before returning DNS evidence", async () => {
    const { fs, ledger, created, deleted } = edgeClones((attempt) => {
      if (attempt === 0) throw new Error("vm stopped responding: timed out reading from guest agent");
      return { statusCode: 0, stdout: "resolve-public: 140.82.112.3\nresolve-api: 104.21.1.1" };
    });
    const report: Parameters<typeof edgeRuleChecks>[4] = { checks: {}, pending: [] };
    const budget = { left: 1, unfinished: [] as string[] };
    await edgeRuleChecks(fs, ledger, "tag", "snapshot", report, { budget, backoffMs: 0 });

    expect(created).toEqual(["cmuxnp-dev-vmimg-tag-smoke-edge", "cmuxnp-dev-vmimg-tag-smoke-edger1"]);
    expect(deleted).toEqual(created);
    expect(budget.left).toBe(0);
    expect(budget.unfinished[0]).toContain("resolver exec: Error: vm stopped responding");
    expect(report.checks["edge-rule-resolve"].ok).toBe(true);
    expect(report.checks["edge-rule-bind-probe"].ok).toBe(true);
  });

  test("keeps a completed guest's DNS failure without using another clone", async () => {
    const { fs, ledger, created, deleted } = edgeClones(() => ({
      statusCode: 2, stdout: "resolve-public: FAILED rc=2\nresolve-api: 104.21.1.1",
    }));
    const report: Parameters<typeof edgeRuleChecks>[4] = { checks: {}, pending: [] };
    const budget = { left: 1, unfinished: [] as string[] };
    await edgeRuleChecks(fs, ledger, "tag", "snapshot", report, { budget, backoffMs: 0 });

    expect(created).toHaveLength(1);
    expect(deleted).toEqual(created);
    expect(budget).toEqual({ left: 1, unfinished: [] });
    expect(report.checks["edge-rule-resolve"]).toEqual({ ok: false, detail: "resolve-public: FAILED rc=2" });
  });

  describe("live-image control", () => {
    const failing = () => ({
      checks: {
        "edge-rule-resolve": { ok: false, detail: "resolve-public: FAILED rc=2 ;" },
        "edge-rule-bind-probe": { ok: false, detail: "FAIL bind-file-consumed" },
        "daemon-listening": { ok: true, detail: "ok" },
      },
      pending: [],
    });

    test("a failure the live image shares warns and no longer fails the smoke", () => {
      const report = failing();
      const warnings = excuseLiveFailing(report, { "edge-rule-resolve": { ok: false, detail: "live FAILED" }, "edge-rule-bind-probe": { ok: false, detail: "live FAIL" } });
      expect(warnings.map((w) => w.check)).toEqual([...EDGE_RULE_CHECKS]);
      expect(Object.values(report.checks).every((c) => c.ok)).toBe(true);
      expect(report.checks["edge-rule-resolve"].detail).toContain("already failing on the live image");
    });

    test("a failure the live image does not have still fails, as a regression", () => {
      const report = failing();
      const warnings = excuseLiveFailing(report, { "edge-rule-resolve": { ok: true, detail: "140.82.112.3 github.com" }, "edge-rule-bind-probe": { ok: false, detail: "live FAIL" } });
      expect(warnings.map((w) => w.check)).toEqual(["edge-rule-bind-probe"]);
      expect(report.checks["edge-rule-resolve"].ok).toBe(false);
      expect(report.checks["edge-rule-resolve"].detail).toContain("a regression");
    });

    test("no live result blocks, and other checks are never excused", () => {
      const report = failing();
      report.checks["daemon-listening"] = { ok: false, detail: "down" };
      expect(excuseLiveFailing(report, null)).toEqual([]);
      expect(report.checks["edge-rule-resolve"].ok).toBe(false);
      expect(report.checks["daemon-listening"].ok).toBe(false);
    });
  });
});
