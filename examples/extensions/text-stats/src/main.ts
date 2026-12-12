// The Mac's entry: the app host calls these exports (catalog.json names them). They check input
// against the tool's schema, then run the shared definition in src/plugin.ts.
import { macExports } from "cmux-extension-sdk/tools"
import { plugin } from "./plugin.ts"

const exports = macExports(plugin)
export const tool_count = exports.tool_count
export const tool_workspace_words = exports.tool_workspace_words
