# The Metal transcript's differential check

The same records drive React's transcript and the Metal one, and what each draws is compared after every record.

## Running it

`scripts/cmux-next/metal-transcript-diff.sh fleet [SHA]` runs the whole check at a pushed commit. It submits six
fleet steps at once, so a slow one holds up no other:

- **React, on Linux.** `cmux-ci test -- 'cd webviews && bun test test/metal-diff.test.ts'`. Every fixed chat and
  24 seeded ones render through the page's row components without an error, the same way twice.
- **The comparison, on Macs.** Five `cmux-ci run` steps of `scripts/ci/run-swift-testing-suites.sh`, one a suite
  (`CMUX_SWIFT_TEST_SUITES=AgentPaneMetalDiff…`). Each Swift case starts this folder's driver
  (`webviews/scripts/metal-diff.ts`) and replays what the driver asks for. The cases are split this way:
  - fixtures: 4 shards;
  - seeds 0 to 319: 16 shards of 20.

A case fails with the driver's report. The report lists each class of difference with:

- the first chat, step (record) and layout it showed at;
- the first differing entry, React's and Metal's;
- its smallest chat. That chat is also printed as `METALDIFF-MIN <class> <json>`; save the JSON under
  `webviews/test/fixtures/metal-diff/` to keep it as a fixture.

## How it works

The driver (`check.ts`) takes one chat at a time:

1. **React.** `react.ts` replays the chat's records through `AcpmuxDirectClient.replay` and `turnViewFrom`, one
   record a step, after App.tsx's own row shaping at the default level (Normal). No fold is opened: rows draw as
   for a reader who clicked nothing. Each step renders every row through `defaultRegistry` in jsdom and reads the
   entries from the DOM.
2. **Metal.** The Swift side (`AgentPaneMetalDiffTests`) feeds the same records as `_acpmux/event` frames through
   `AgentPaneMetalFeed` into a real `MetalTranscriptNSView`, at three layouts:
   - wide: 900 pt;
   - narrow: 320 pt;
   - resized: 900 pt, then 320 pt from the middle step on.

   After every step it sends back the view's items: each with its title, status, text, and the text its blocks
   draw. It also sends the frame's geometry faults (below).
3. **Cold.** The same records as one `_acpmux/events` page, against React's last step.
4. **Compare.** `compare.ts` names both sides' rows in shared words:
   - prompt, received, image;
   - reply (and whether its words start with a space);
   - tool (first line of its command or title, failed, open), group (React's "Ran 3 commands");
   - fold (label, numbers as `#`, open);
   - the running turn's rows: `working` ("Working for #s"), `thinking-live`, `typing`;
   - footer, failure (the card's sentence). Then it aligns them. Each difference gets a class:
   - `text`, `open`, `failed` or `leading-space` `<kind>`: the same row differs in that;
   - `missing <kind>` / `extra <kind>`: one side has a row the other lacks;
   - `order <kind>`: the row is there, at another place;
   - `geometry <fault> <kind>`;
   - a `cold` prefix for the cold page.
   A difference between rows counts when it outlives its record: it is still there after the next record, or
   it is at the chat's end. One that the next record settles is one half drawing a change a record later (React
   draws a turn's footer at `turn_end`, the Metal half at `turn_result`). Those are counted as lags and logged,
   not failed.
5. **Shrink.** Each class is shrunk with `streams.ts` `shrinks`, at only the layout it showed at, until no smaller
   chat shows it.

### Geometry faults

Checked on every frame:

- `overlap` or `gap`: a block's slot in the height index is not its laid-out height, so the next block draws over
  it or a band opens;
- `placement`: the next block is not one slot under;
- `overflow`: a text line's baseline outside the block's height (text drawn over the next block);
- `spill`: a rectangle, icon or picture outside the block's height;
- `blank`: more than 96 pt with no ink between two inked blocks (the presenter's largest gap is about 65);
- `foot`: following the bottom, but the blocks end above the viewport's foot.

### What is compared, and what is left out

Left out on purpose:

- rows inside a closed fold;
- Metal items that draw nothing.

Text is compared with spaces, ASCII punctuation and controls removed: markdown's marks and the two layouts' line
breaks differ by design.

### The chats

- **Seeds.** `streams.ts` `generate` makes chats with:
  - interrupted replies: a person's message mid-reply, the reply going on under the same message;
  - turns another agent's message started, and its messages mid-turn;
  - very long one-line commands and 50 to 320 line heredocs, some failed, their output streamed;
  - unclosed code fences, tables, pictures;
  - deltas cut inside multi-byte characters' graphemes and markdown tokens.
- **Fixtures.** `fixtures.ts` lists:
  - two invented Codex chats in the shapes of the dogfood chat the Metal side broke on;
  - the shrunk failures in `webviews/test/fixtures/metal-diff/`;
  - the simulator's scenarios;
  - recorded chats under `webviews/test/fixtures/`, each cut at 400 records.

## What it cannot see

- How rows look: colour, font, icons, spacing within the presenter's gaps.
- What a hover or click does.
- Image pixels.
- React's layout heights, since jsdom lays nothing out.
