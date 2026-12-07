# Chat cards

A chat card is a small piece of UI an agent puts in a reply instead of a raw link or a Markdown table: a
Screen Sharing card, a page preview, a compare of pictures, or a question with buttons. The agent writes a
fenced block whose info string is `cmux-card` and whose body is one JSON object:

````markdown
```cmux-card
{"card":"screen","machine":"cmux-lawrence-2"}
```
````

`cmux chat card ...` writes the fence (and checks it), so an agent never writes the JSON by hand:

```sh
cmux chat card screen cmux-lawrence-2
cmux chat card preview http://localhost:5173/settings --title "Settings page"
cmux chat card compare --columns Before,After --row "Light=/tmp/b-light.png,/tmp/a-light.png" --row "Dark=/tmp/b-dark.png,/tmp/a-dark.png"
cmux chat card question "Buy Mobbin for the design gallery?" --reason money --option "Buy it=buy Mobbin" --option "Skip=skip Mobbin"
cmux chat send --to chief --text "$(cmux chat card screen cmux-lawrence-2)"
```

## Where cards draw

| Client | What it shows |
|---|---|
| Mac Home transcript (the Chief chat) | The card (MessagesLabHome `HomeCardRowProvider`) |
| iPhone Chief chat | The card's Markdown (`ChiefChatCardFallback.swift`) |
| Agent chat pane (React) | The card's Markdown (`conversation/chatCard.ts`) |
| Anything else | The fence as code |

A client that cannot draw a kind shows its **fallback**, Markdown derived from the card: a link line, a
picture table, or the question in bold with the replies that answer it. A reader never sees the JSON.

A body that breaks a rule below is not a card: the fence stays code as written.

## Kinds

Every text field is one line, trimmed, never empty. The body is at most 16 KiB.

### `screen`: Screen Sharing

| Field | |
|---|---|
| `machine` | The machine's name (letters, digits, `.`, `_`, `-`; 1 to 63): an SSH alias, a tailnet or a Bonjour name |
| `address` | Optional. Where Screen Sharing connects, when the name is not the address (letters, digits, `.`, `-`, `:`) |
| `note` | Optional. One short line (140) |

The card shows the machine, whether it answers on the Screen Sharing port (a 3-second TCP connect, no
login), and **Open**, which opens `vnc://HOST` in macOS Screen Sharing with the person's own saved connection.
Without `address`, HOST is the SSH alias's `HostName` (`ssh -G`, which only reads the config), else the name.

Fallback: `Screen Sharing: [cmux-lawrence-2](vnc://cmux-lawrence-2)`.

### `preview`: a page

| Field | |
|---|---|
| `url` | `http` or `https` with a host |
| `title` | Optional (80). The page's host when absent |
| `note` | Optional (140) |

The card shows the page's thumbnail (taken off screen in a private web view with no cookies), its title and
host, and **Open**, which opens the page beside the chat as any link in Home does, never in the focused pane.
A click on the thumbnail shows it larger in place, and again smaller. A page on this computer (`localhost`,
`127.0.0.1`, `::1`) loads on sight; a page elsewhere loads only after a click on **Show Preview**, as a link
card's preview does, so reading a message never makes a request to a site the sender picked.

Fallback: `[title](url)`.

### `compare`: pictures side by side

| Field | |
|---|---|
| `title` | Optional (80) |
| `columns` | 2 to 4 names (40 each): `["Before","After"]`, `["A","B","C"]` |
| `rows` | 1 to 6 of `{"label": "Light", "shots": [...]}`, one shot per column: an absolute path, `file:///` or `https` URL |

The card is its picture table, the before-and-after table Home already draws: each row's pictures side by
side, a click opens the pair large, side by side, flipped or with a slider.

Fallback: that table, `| | Before | After |` and one `| Light | ![Light · Before](…) | ![Light · After](…) |` row
per look.

### `question`: a choice with buttons

| Field | |
|---|---|
| `id` | The asker's id for it (letters, digits, `.`, `_`, `-`; 64) |
| `question` | One line (300) |
| `reason` | `money`, `legal`, `destructive`, `credential` or `setup` |
| `options` | 2 to 4 of `{"label": "Buy it", "reply": "buy Mobbin", "style": "destructive"}`; `reply` defaults to `label`, replies differ, no backticks |

A click sends the option's reply as the person's message: the asker reads the answer as it reads any reply.
The card then says what was chosen.

Questions are rare by design. An agent decides everything else itself and names the default it picked in its
report; a question card is only for money, legal, destructive and credential choices and the one-time setup
questions, and any other `reason` is refused. A chat has at most one open question: the newest question card
is open until the person writes after it, and a newer question replaces the older ones before any reply
(CmuxHomeCore `ChatCardQuestionState`).

Fallback: `**Buy Mobbin for the design gallery?**` and ``Reply `buy Mobbin` or `skip Mobbin`.``

## One schema

`schemas/chat-card/vectors.json` holds the bodies, which are refused (and by which field), and each card's
fallback. Every implementation reads it in its tests:

- CmuxHomeCore `Cards/` (Mac and iPhone): `ChatCardVectorTests`
- webviews `conversation/chatCard.ts`: `chatCard.test.ts`
- cmux-tui `cli/chat_send/card.rs`: `chat_send/card/tests.rs`

A change to a rule changes the vectors first, then each implementation.
