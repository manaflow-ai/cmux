// The iPhone Use tools the cmux MCP server lists (`ip_<action>`, `ip.<action>(…)` in a `cmux_exec`
// script), without their prefix. cmuxExec.ts reads a script's `ip.` calls against this list, so an
// unrelated `ip` value's method (`ip.split(".")`) is never taken for one.
export const IPHONE_USE_ACTIONS: ReadonlySet<string> = new Set([
  "list_phones",
  "status",
  "screenshot",
  "get_ui_tree",
  "tap",
  "double_tap",
  "long_press",
  "swipe",
  "drag",
  "type_text",
  "press_key",
  "press_button",
  "open_url",
  "launch_app",
  "boot",
  "wait",
  "batch",
]);
