// Text stats: one plugin definition that cmux on the Mac and the Cloud service both load.
// It only imports `cmux-extension-sdk/tools` (host-neutral), so the same file runs in the Mac's
// app host (src/main.ts) and in Cloud's tool server, which imports this module as is.
import { definePlugin, defineTool } from "cmux-extension-sdk/tools"

export interface TextStats {
  words: number
  lines: number
  characters: number
}

/** Words are runs of letters, digits, `'` or `-`; characters are Unicode code points. */
export function textStats(text: string): TextStats {
  const words = text.match(/[\p{L}\p{N}][\p{L}\p{N}'-]*/gu)?.length ?? 0
  const lines = text === "" ? 0 : text.split(/\r\n|\r|\n/).length
  return { words, lines, characters: [...text].length }
}

/** An agent tool and a CLI verb, on the Mac and in Cloud: `cmux text-stats count "some text"`. */
export const count = defineTool<{ text: string }, TextStats>({
  name: "count",
  title: "Count Words",
  docs: "Count the words, lines and characters of a text.",
  input: {
    type: "object",
    additionalProperties: false,
    required: ["text"],
    properties: { text: { type: "string", maxLength: 100_000, description: "The text to count." } },
  },
  output: {
    type: "object",
    properties: { words: { type: "integer" }, lines: { type: "integer" }, characters: { type: "integer" } },
  },
  cli: { positional: ["text"] },
  run: ({ text }) => textStats(text),
})

/**
 * A palette action (Mac only: it reads workspaces and posts a notification there): counts the
 * words in your workspace titles and shows the result as a cmux notification.
 */
export const notifyWorkspaceWords = defineTool<Record<string, never>, TextStats & { workspaces: number }>({
  name: "workspace_words",
  title: "Text Stats: Count Words in Workspace Titles",
  docs: "Count the words in the titles of your workspaces and show the result as a notification.",
  input: { type: "object", additionalProperties: false, properties: {} },
  risk: "mutate-own",
  palette: true,
  hosts: ["mac"],
  run: async (_args, ctx) => {
    const workspaces = await ctx.call<Array<{ name: string }>>("workspace.list", {})
    const titles = workspaces.map((w) => w.name).join("\n")
    const stats = { ...textStats(titles), workspaces: workspaces.length }
    await ctx.call("notification.create", {
      title: "Text stats",
      body: `${stats.words} words in ${stats.workspaces} workspace titles`,
    })
    return stats
  },
})

export const plugin = definePlugin({ id: "local/text-stats", version: "0.1.0", tools: [count, notifyWorkspaceWords] })
