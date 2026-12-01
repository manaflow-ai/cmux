The Words tarball (`pierre-words-0.2.2-fork.4-7c04b7f1.tgz`) is a fork build of [pierrecomputer/pierre](https://github.com/pierrecomputer/pierre)'s `packages/words`, copied unchanged from upstream with the engine import (see `engine/UPSTREAM.md`). Its `package.json` inside the archive records the source commit. The fork adds opt-in options, all off by default so default output stays byte-identical to upstream:

- `singleTilde: false`: only `~~` strikes.
- `windowsPaths`: backslashes in Windows drive paths stay.
- `codeMeta`: code fence info after the language becomes `data-meta`.
- `sourcePositions`: `data-sourcepos` byte ranges on list items, links, images, code blocks, math and directives.
- `directives`: the named remark-directive text and leaf directives.
- `escapeHtml`: raw HTML renders as escaped text.
- `leadingWhitespace`: spaces typed at the start of paragraph lines show, in `data-leading-whitespace` spans.
- `texDelimiters`: with `math`, `\(…\)` and `\[…\]` are math, as cmux's llm-math reads them.
- `autolinkBoundaries`: end ASCII bare URLs before CJK/Arabic punctuation and keep trailing `_`/`~` when not closing emphasis.


Change it through the fork, never with a pnpm patch: the next tarball would drop the patch without a trace.
