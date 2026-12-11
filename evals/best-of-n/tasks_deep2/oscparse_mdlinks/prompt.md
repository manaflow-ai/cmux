## `oscparse.py`

Fix the OSC stream parser in `oscparse.py`.

Bug report: "After `cd ~/src/cmux` the sidebar sometimes keeps showing the old directory. It happens when a read
from the PTY ends right after the ESC of the ST terminator, so the shell's `ESC ] 7;file://mac/Users/leo/src/cmux
ESC \` arrives as `...cmux ESC` and then `\$ ` in the next chunk: no Cwd event at all, and a stray `\$ ` shows up."

Contract. One `OscParser` reads one stream, chunk by chunk. The events must not depend on where the stream is cut
into chunks: feeding it in any pieces yields the same events, in the same order, as feeding it in one piece, except
that the text may be divided among `Text` events differently (adjacent `Text` events concatenate to the same
string). Nothing is decided before the bytes that decide it have arrived. Everything else (which sequences become
which events, what counts as text) stays as the module docstring and `decode_osc` define it.

Two more rules. An ESC inside an OSC body that does not begin ST ends that OSC with no event (the OSC is dropped),
and the ESC then starts whatever follows it as it would anywhere else, so `ESC ] 7;x ESC ] 133;A BEL` yields only
`Prompt("A")`. And panes stream fast: parsing stays linear and cheap: 8 MB of ordinary output (text with color
escapes) fed in 64 KiB reads parses in under 0.4 s, so it cannot inspect every byte in Python.

## `mdlinks.py`

Fix code handling in `mdlinks.py`, the markdown link helpers used by the chat pane and the README renderer.

Bug report: "We render READMEs with `rewrite_links` to turn relative links into GitHub URLs. It also rewrote an
example inside a fenced code block: the README shows a shell snippet
`curl -o out.md [docs](https://github.com/acme/app/blob/main/docs/guide.md)` that originally said `[docs](docs/guide.md)`."

Contract: every function treats code exactly as the module docstring defines it (CommonMark code spans and fenced
code blocks), and nothing inside code is ever reported, counted or rewritten as a link, an image or an autolink,
while everything outside code is handled as it is today. `code_ranges` returns exactly the code in a document
under that definition, each span or block once, from its opening backticks or fence line through its closing
backticks or fence line (or the end of the document).

A second report: "Opening a long agent transcript freezes the chat pane." Each function must run in about
O(n log n) for a document of n characters: on a 400 KB document with 10,000 code spans and 10,000 links,
`find_links`, `all_urls`, `rewrite_links` and `code_ranges` together take well under 2 s. Fence indentation is
exactly as the docstring says: an opening or closing fence line may be indented at most 3 spaces, and a line
indented 4 or more is never a fence (its backticks are then ordinary text or code-span runs).
