---
name: cmux-code-mode
description: "Discover cmux operations progressively instead of loading a large tool list."
---

# cmux code mode

Use cmux's catalog-backed help before guessing an operation:

```sh
cmux help <area>
cmux docs search "<what you need to do>"
```

`cmux help` shows the operations for an area. `cmux docs search` returns the
matching operation names, classes, selectors, fields, and result types. Read
only the relevant entries, then invoke the normal `cmux` CLI command.

## In a NEXT agent chat or native MCP client

The normal `cmux mcp serve` advertises one code-mode tool, `cmux_exec`.
Pass JavaScript as its `script` argument: an async function body that
returns the result. Discover an operation with `cmux.docs` inside that body:

```js
return await cmux.docs("workspace_list");
```

The answer contains `tools` with names, descriptions and input schemas,
plus `more` with additional matching names. Prefer an exact tool name
when you know it. `cmux_docs` remains callable for older clients; it is
not a second advertised tool in this mode. `cmux mcp serve --all-tools`
is the separate full-list mode.

Combine related calls in one `cmux_exec` script and inspect the result
before deciding what to do next. For example, read only workspace IDs
and names:

```js
const result = await cmux.workspace_list({});
return result.items.map(({ id, name }) => ({ id, name }));
```

The embedded JavaScript engine has no filesystem, network or timer access.
Calls use the server's existing tool permissions. A failed call can throw
after earlier calls have succeeded; read the reported calls before
retrying. An error's `cmux` field can carry its state and idempotency key.

## Standalone scripts and the separate runner

`cmux run script.ts` runs a TypeScript file using the generated Node
client; `cmuxArgs` contains arguments after the script path. This runner
uses Bun and a locked-down Linux sandbox and fails closed when the sandbox
is unavailable.

The separate `cmux-code-mode-mcp` executable advertises `cmux_docs` and
`cmux_exec` and uses that TypeScript runner. Its execution tool accepts
`script` and optional `timeout_ms`. It is distinct from NEXT's native
`cmux mcp serve` and embedded JavaScript engine. Use the contract of the
server actually configured in the client; do not treat the two runtimes
or their script formats as interchangeable.
