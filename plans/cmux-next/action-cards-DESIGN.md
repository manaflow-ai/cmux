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
  the build runs (after a failure the line says why, and `Open` tries again);
- the whole card is the button. A click downloads the build if this Mac lacks it and opens it. A second click
  brings the running build to the front. No browser tab opens, and nothing opens in Home's dock: the build is
  its own app window.

A dev build link inside a sentence stays a link. Its click opens the build the same way (no browser tab).

In an agent chat or a terminal, a dev build link goes through the app's one link path (`CmuxAppLinks.open`, then
`HomeDevBuildLink.openClicked`): the opener's open route opens the build, and no browser tab opens. Shift-Command
(in Home too) still opens the link in the other browser, and a terminal's Option-click in the cmux browser. When the
opener lacks the route or is not running, the link opens where it went before; when it answers an error, the error
is logged (opening its page would start the same failed restore again). A Markdown file page still opens the link
as a web page.

## The same card in an agent chat

An agent chat (the React page) draws a dev build line that is only the link (`## [▶ Open dev build](...)`, a
heading or a paragraph) as the same card: `webviews/src/agent-session/acpmux/conversation/DevBuildCard.tsx`, on the
pane's own glass. The words are the app's, so both cards say the same:

- the cards on a page name their builds once per change of that set (`devBuild.watch {tags}`, at most 16, newest
  first); the answer carries their state now;
- the app keeps one hub for every agent page (`AgentPaneDevBuilds`, held by `AgentPaneAttentionTabs`). It watches
  the newest pages' builds, at most 8, through `HomeDevBuildFeed`, which streams each from the opener as Home does
  and puts each state in the words of Home's card;
- each change goes only to the pages that show that build (`devBuilds`, `{tag: state | null}`), at most once per
  turn per pane and never while the pane is hidden (`AgentPaneShownPushes`);
- the click is the link's own: `CmuxAppLinks` asks the opener, so no browser tab opens.

Home's cards keep their own client, so a build shown in Home and in a chat has two streams from the opener (a local
socket each, idle between events).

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

The dev build opener on the Mac (the program that answers the link, port 17320) has two routes for the card:

- `GET /_cmux-hq/builds/<tag>/events`: Server-Sent Events. The state now, then one event per change of state or
  whole percent, and one after each click.
- `POST /_cmux-hq/builds/<tag>/open`: opens the installed build (a running one comes to the front), or gets it
  and opens it when ready.

Home keeps one stream for each of the newest 8 cards, plus each card clicked while its download runs. A stream
that ends connects again after a pause of 1 s, doubling to 30 s, while its card is watched. An opener without
these routes refuses them (400, 404 or 405); the click then hands the link to the system as before.

## Looks (gallery: Debug > Action Card Gallery)

| Look | What it is | Pick |
| --- | --- | --- |
| Card | Glass card: glyph tile, title, tag and state, a glass button whose fill is the progress | **Default**: it names the tag, the PR and the state |
| Button | One wide glass button: the progress fills it, the PR number small at its end | For a narrow column |

Glass in the transcript is drawn into the row bitmap (Home hosts no live views): a translucent fill over what is
behind the transcript, a top sheen, a lit rim brightest along the top, a soft shadow, small-radius rectangles
(never capsules), and status colour only on a dot. Draw cost per card, measured by
`HomeActionCardTests.drawingACardCost` (1000 draws, every state and look, light and dark; logged, not a gate).
