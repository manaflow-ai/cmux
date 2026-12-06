# New Tab prediction: short-text completion and the predicted agent

Lawrence, 2026-12-05: "As you type, we predict what you want. 'gm' should obviously be gmail.com, 'go'
google.com. Three-letter stuff should go through history. Then condition on your history of decisions:
if you changed a prompt to Claude because you like Claude for these prompts, or to Codex, predict that."

## 1. Short text completes from history only

Code: `webviews/src/agent-session/acpmux/newtab/siteCompletion.ts`; the host sends `newTab.omnibar.sites`
(`AgentPaneOmnibar.sites(of:now:)`), at most 200 sites by host with typed and plain visit counts.

The page also keeps the hosts the person opened from New Tab (typed or picked) in its own localStorage
(`cmux.agentPane.typedSites`, at most 200): cmux's history keeps only a page's final address, so a typed
`gmail.com` is stored as `mail.google.com` and would never complete "gm". The two lists merge by host.

Rule, below `SHORT_INPUT_LENGTH` (3) characters: lowercase text with no space completes to the site
whose weight `(10 × typed + visits) × 0.5^(age / 30 days)` is above half the weight of every site that
starts with it and at least 1. A site with no typed visit needs 5 visits for one letter, 2 for two.
From 3 characters the rules before this change hold (recent pages, then the built-in top sites).
A space after the word, a capital, Backspace over the ghost (until the text changes) or a dismissed list
(Escape: the ghost hides with it, so Return asks as the screen shows) keeps the text a prompt. The site
opens over its latest visit's scheme (a local dev server stays http). The ghost shows only while the
field's text is the text the page computed it for, so Tab and Backspace act on what shows.

The host keeps the per-site sums cached in the browser history (`BrowserHistorySite`, summed again only
after a visit, an import or a removal), so a New Tab opening never walks every visit.

### How n was picked

Replay of one person's real browser history (Sep 24 to Dec 5, 2026), in time order: the model sees
only the visits before each event. Inputs: 506 typed visits to named hosts (6,350 typed visits to
bare IP addresses left out), 378 typed-text picks and 171 searches from the browser's own record of
what was typed, and 59,107 first prompts of agent chats (a prompt must never become an address).

- Prefix columns: for each typed visit, its host's first 1 to 6 characters: is the completion the
  site the person went to (right), another site (wrong, a ghost while typing) or none.
- Pick columns: the text the person actually submitted: a wrong completion there opens the wrong page.

| n | prefix right | prefix wrong | prefix none | typed picks right | wrong picks | searches given an address | first prompts given an address |
| --- | --- | --- | --- | --- | --- | --- | --- |
| before (top sites from 3, nothing shorter) | 1430 | 77 | 1197 | 149/378 | 2 | 7/171 | 0/59107 |
| 2 | 1758 | 156 | 790 | 210/378 | 2 | 7/171 | 0/59107 |
| **3 (picked)** | **2157** | 203 | 344 | **210/378** | 2 | 7/171 | 0/59107 |
| 4 | 2133 | 192 | 379 | 210/378 | 2 | 7/171 | 0/59107 |
| 5 | 2107 | 185 | 412 | 210/378 | 2 | 7/171 | 0/59107 |
| 6 | 2077 | 189 | 438 | 209/378 | 2 | 7/171 | 0/59107 |

Every n has the same 2 wrong picks and 7 searches given an address: all are 6 or more characters
long, the rules from before this change. Below 6 characters no n opens a wrong page, so n = 3 has
the most right completions. One-letter picks: 61 of 61 right. Before the lowercase rule, one first
prompt ("A") got an address; with it, none of 59,107. A 7-day or 90-day half-life scored the same or
worse than 30 days.

## 2. The predicted agent

Code: `webviews/src/agent-session/acpmux/newtab/harnessRouting.ts`. Each prompt sent from New Tab
teaches a small online logistic model (one weight row per agent, at most 3,000 weights, this page's
localStorage only, nothing sent anywhere). Features: the first three words by place and as a set, a
length band, a link, a pull request link, the folder's name, a 4-hour band of the day and the last
pick. After 12 picks, when another agent than the last pick has probability 0.6 or more, it is the
composer's preselected agent; the chips' hover names the reason (the first word, the folder, or
"prompts like this"). A pick on the page, a split's own start or shell mode always wins. A prompt is
learned once, when its chat starts (a held GitHub checkout learns when it sends; a refused send never),
against the pick in place when the page opened (never against a pick made on the page, which is the
answer), from the stored model (another page's picks stay).

Replay on 3,695 first prompts of Claude and Codex chats over 267 days (automation and repeated text
left out), predict then learn:

| Rule | Right |
| --- | --- |
| last pick (before this change) | 81.7% |
| naive Bayes, best setting | 73.0% |
| this model, threshold 0.55 | 87.0% |
| **this model, threshold 0.6** | **86.9%** (414 changes of the last pick, 73% of them right) |
| this model, threshold 0.8 | 85.5% (215 changes, 83% right) |

## 3. Keystroke cost

Both rules run on every key. Budget: p95 under 8 ms, kept as tests (`new-tab-short-completion.test.ts`
with 200 sites and 3,000 pages, `new-tab-harness-routing.test.ts`).
