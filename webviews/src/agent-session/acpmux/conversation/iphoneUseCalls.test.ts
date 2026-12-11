// l10n-allow-file: test fixtures and the words the rows draw.
// iPhone Use titles (iphoneUseCalls.ts): which calls are iPhone Use, what a tap names, and that the
// words come from the pane's string table in the reader's language.
import { expect, test } from "bun:test";
import { translatorFor } from "../i18n";
import type { AcpmuxActivity } from "../model";
import { scriptCalls } from "./cmuxExec";
import { iphoneUseTitle, isIPhoneUseCall } from "./iphoneUseCalls";
import { mcpCall } from "./mcpCalls";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
const en = translatorFor("en");

const tool = (title: string, input: Record<string, unknown>, output?: string): Tool => ({
  id: title,
  title,
  kind: "other",
  status: output ? "completed" : "in_progress",
  inputSummary: JSON.stringify(input),
  ...(output ? { output } : {}),
});

function title(t: ReturnType<typeof translatorFor>, item: Tool): string | undefined {
  const call = mcpCall(item)!;
  return iphoneUseTitle(t, [call], [item], item.status === "in_progress");
}

test("ip.* in a script names only iPhone Use tools; comments, strings and other ip methods do not", () => {
  expect(scriptCalls('await ip.tap({x: 1, y: 2}); await ip.press_key({key: "return"});')).toEqual([
    "ip_tap",
    "ip_press_key",
  ]);
  expect(scriptCalls('// ip.tap()\nconst s = "ip.screenshot()"; ip.split("."); zip.tap();')).toEqual([]);
  expect(scriptCalls("await cu.click({}); await ip.screenshot({});")).toEqual(["cu_click", "ip_screenshot"]);
});

test("the cmux server's ip_ tools are iPhone Use under every name a harness gives them", () => {
  for (const name of ["mcp__cmux__ip_tap", "mcp__cmux-next__ip_tap", "mcp_cmux_ip_tap", "Run mcp_cmux_ip_tap"]) {
    const item = tool(name, { x: 1, y: 2 });
    const call = mcpCall(item);
    expect(call && isIPhoneUseCall(call, item)).toBe(true);
  }
  const other = tool("mcp__geo__ip_lookup", {});
  expect(isIPhoneUseCall(mcpCall(other)!, other)).toBe(false);
});

test("an element id that reads as a label names the tap; an opaque one does not", () => {
  expect(title(en, tool("mcp__cmux__ip_tap", { element: "Wi-Fi" }, "{}"))).toBe("Tapped “Wi-Fi” on iPhone");
  for (const element of ["e12", "12", "0.3.2", "ax-7", "3f2b8c1d-1111-2222-3333-444455556666"])
    expect(title(en, tool("mcp__cmux__ip_tap", { element }, "{}"))).toBe("Tapped on iPhone");
  // The result's label wins over the call's id, also inside an MCP envelope's text block.
  const envelope = JSON.stringify({
    content: [{ type: "text", text: JSON.stringify({ hit: { label: "General" } }) }],
  });
  expect(title(en, tool("mcp__cmux__ip_tap", { element: "e3" }, envelope))).toBe("Tapped “General” on iPhone");
});

test("long text is cut to one short line", () => {
  const text = "a much longer note than anyone would want to read in a transcript row\nsecond line";
  expect(title(en, tool("mcp__cmux__ip_type_text", { text }, "{}"))).toBe(
    "Typed “a much longer note than anyone would wa…” on iPhone",
  );
});

test("unknown keys and buttons fall back to the plain line; unknown tools to Used iPhone", () => {
  expect(title(en, tool("mcp__cmux__ip_press_key", { key: "hyper" }, "{}"))).toBe("Pressed a key on iPhone");
  expect(title(en, tool("mcp__cmux__ip_press_button", { button: "action" }, "{}"))).toBe(
    "Pressed a button on iPhone",
  );
  expect(title(en, tool("mcp__cmux__ip_rotate", {}, "{}"))).toBe("Used iPhone");
  expect(title(en, tool("mcp__cmux__ip_list_phones", {}))).toBe("Listing iPhones");
  expect(title(en, tool("mcp__cmux__ip_wait", {}, "{}"))).toBe("Waited for iPhone");
  expect(title(en, tool("mcp__cmux__ip_boot", {}))).toBe("Starting iPhone");
});

test("titles come from the string table in the reader's language", () => {
  const de = translatorFor("de");
  const ja = translatorFor("ja");
  const done = tool("mcp__cmux__ip_tap", { element: "Einstellungen" }, "{}");
  expect(title(de, done)).toBe("„Einstellungen“ auf dem iPhone getippt");
  expect(title(ja, done)).toBe("iPhoneで「Einstellungen」をタップしました");
  expect(title(de, tool("mcp__cmux__ip_press_key", { key: "return" }, "{}"))).toBe(
    "Zeilenschalter auf dem iPhone gedrückt",
  );
});
