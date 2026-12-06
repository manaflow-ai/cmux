# Text stats

The smallest plugin built on `cmux-extension-sdk/tools`: one definition
([src/plugin.ts](src/plugin.ts)) that cmux on the Mac and the Cloud service both load.

| Tool | Mac | Cloud |
| --- | --- | --- |
| `count` | agent tool `local_text_stats_count`, CLI `cmux text-stats count "some text"` | agent tool `local_text_stats_count` |
| `workspace_words` | palette action "Text Stats: Count Words in Workspace Titles" (posts a notification) | not offered (`hosts: ["mac"]`) |

```sh
cmux ext dev examples/extensions/text-stats     # install it and reload on save
cmux apps run local/text-stats count --text "two words"
```

`catalog.json` is generated from `src/plugin.ts`: `bun examples/extensions/text-stats/gen-catalog.ts`
(`--check` fails when it is stale). Design: [plugins-DESIGN.md](../../../plans/cmux-next/plugins-DESIGN.md).
