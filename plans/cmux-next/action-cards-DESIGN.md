# Action cards: rich cards in Home from links in an agent's Markdown

Status: first kind (dev builds) in a PR to `feat-cmux-next`, label `lane:polish`, not merged until Lawrence
dogfoods it. Asked 2026-12-06: "when i click open dev build, ideally it opens to the right; but lowkey it would
be even nicer if it was like a beautiful liquid glass button; that i can just click and has loading indicator with
% updating, so like if u can generate UIs that would be sick".

## What it does

Every agent report ends with a line like `## [▶ Open dev build](<the cmux hq tag opener's link for the tag>)`.
In Home's transcript that line is now a glass card:

- the title (`PR #74371 dev build`, or `Dev build`), the tag and the state (`Not downloaded`, `Downloading 37% ·
  129 MB / 349 MB`, `Preparing`, `Opened`, or why it failed);
- one glass button whose fill is the download progress. Its word is `Open`, then the percent, then `Show` once
  the build runs, or `Retry` after a failure;
- the whole card is the button. A click downloads the build if this Mac lacks it and opens it. A second click
  brings the running build to the front. No browser tab opens, and nothing opens in Home's dock: the build is
  its own app window.

A dev build link inside a sentence stays a link. Its click opens the build the same way (no browser tab).

## The one renderer

`HomeActionCard` is a small model (kind, id, link, label, state, look) and `HomeActionCardRowProvider` is the one
renderer for every kind. A new kind adds:

1. a recognizer in `HomeActionCards.card(label:url:)` that turns its link into a card;
2. a client that keeps the card's state live and runs its click.

The fields follow the Chief widgets schema (chief-widgets-DESIGN.md on #75522: title, subtitle, symbol, one
primary action, progress), so when that schema lands, a Chief widget's "Dev build to try" card and this card are
one card: the widget gallery's renderer draws `HomeActionCard` for that use case, or this provider draws the
widget's progress block. Until then the dev build card stays the only card made from a link.

## Live state, no polling

The cmux hq tag opener (cmuxterm-hq `tools/cmux-hq`) has two routes for the card:

- `GET /_cmux-hq/builds/<tag>/events`: Server-Sent Events. The state now, then one event per change of state or
  whole percent, pushed by the opener's restore store.
- `POST /_cmux-hq/builds/<tag>/open` with `X-Cmux-Hq-Control: open-build`: opens the installed build (a running
  one comes to the front), or downloads it and opens it when ready.

Both refuse requests from outside web pages. Home keeps one stream for each of the newest 8 cards, plus each card
clicked while its download runs; a stream that ends is opened again by the next refresh or click. An older opener
without these routes answers 404, and the click then hands the link to the system as before.

## Looks (gallery: Debug > Action Card Gallery)

| Look | What it is | Pick |
| --- | --- | --- |
| Card | Glass card: glyph tile, title, tag and state, a glass button whose fill is the progress | **Default**: it names the tag, the PR and the state |
| Button | One wide glass button: the progress fills it, the PR number small at its end | For a narrow column |

Glass in the transcript is drawn into the row bitmap (Home hosts no live views): a translucent fill over what is
behind the transcript, a top sheen, a lit rim brightest along the top, a soft shadow, small-radius rectangles
(never capsules), and status colour only on a dot. Draw cost per card, measured by
`HomeActionCardTests.drawingACardCostsUnderAMillisecond` (1000 draws, every state and look, light and dark).
