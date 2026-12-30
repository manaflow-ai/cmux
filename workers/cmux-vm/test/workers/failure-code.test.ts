/** The word a failed provider delete is logged with: the provider's own code, never its text or an id. */
import { afterEach, expect, it, vi } from "vitest";
import { bearer } from "../support/endpoints.ts";
import { makeHarness } from "../support/harness.ts";
import { failureCode } from "../../src/upstream/live-http.ts";

afterEach(() => { vi.restoreAllMocks(); });

it("keeps the provider's code and nothing else of its answer", async () => {
  const of = (body: BodyInit | null) => failureCode(new Response(body, { status: 500 }));
  expect(await of(JSON.stringify({ code: "INTERNAL_ERROR", message: "vm vm-1234 is stuck" }))).toBe("INTERNAL_ERROR");
  expect(await of(JSON.stringify({ code: "vm-1234 is stuck", message: "x" }))).toBe("OTHER");
  expect(await of(JSON.stringify({ code: "VM_1234", message: "x" }))).toBe("OTHER");
  for (const body of [JSON.stringify({ message: "vm-1234" }), "<html>Bad gateway vm-1234</html>", "", null, "null"]) expect(await of(body)).toBe("UNREADABLE");
});

it("a failed delete's line names the code, and never the message or the machine", async () => {
  const lines: string[] = [];
  for (const method of ["log", "warn", "error", "info"] as const) vi.spyOn(console, method).mockImplementation((...args: unknown[]) => { lines.push(args.map(String).join(" ")); });
  const h = await makeHarness();
  const key = await h.addKey("team_alpha", ["vm:read", "vm:write"]);
  const vm = await (await h.request("/v1/vms", bearer(key), { method: "POST", body: {} })).json<{ id: string }>();
  h.upstream.fail("delete", 500, 1, { code: "INTERNAL_ERROR", message: "secret words about vm-1234" });
  expect((await h.request(`/v1/vms/${vm.id}`, bearer(key), { method: "DELETE" })).status).toBe(503);
  await h.dispose();
  const line = lines.find((l) => l.includes("cmux-vm upstream call failed") && l.includes("deleteVm")) ?? "";
  expect(line).toContain("code=INTERNAL_ERROR");
  expect(lines.join("\n")).not.toContain("secret words");
});
