# Toggle Terminal and Chat

One keystroke and one visible control swap the same live agent session between its terminal and its chat.

Leo, 2026-11-12: "we do want the option for people to just say like, okay, we can toggle it, like from the
terminal into the GUI, or vice versa, back and forth, right? Like that's the whole joy of the thing. That's
our sauce right there."

Gallery: `design/terminal-chat-toggle-gallery.html` (variants 1 to 4, on the terminal face and the chat face,
light and dark, plain and over a wallpaper). Stills: `design/terminal-chat-toggle-gallery/`.

## References

From the design references repository (private: ids only).

- `claude/live/code-home-after-login`: a two-icon Chat | Code segmented toggle at the top of the window. It is the
  closest prior art for one session in two modes.
- `cmux/live/agent-pane-search-ask-toggle`: our own Search | Ask segmented control, the house look of a two-state
  switch.
- `cmux/live/tabs-panels-toolbar-toggled-highlight` and `cmux/live/pane-toolbar-vertical-ellipsis-spacing`: the
  pane's top-right icon row; a toggled tool sits on a rounded fill.
- `cmux/live/toolbar-horizontal-ellipsis-square-padding`: square padding for every toolbar tool.
- `cmux/live/tabs-top-right-buttons-shift`: the trailing area must not move through tab changes.
- `cmux/live/sidebar-transcript-gui-layout`: a GUI experience rather than a terminal-style TUI.

## Model

- A **pair** is a terminal tab and a View Only chat tab (acpmux `watch`) of the same Claude Code or Codex session,
  in the same pane.
- A swap is a tab selection. Both views stay parked in the pane (`PaneContentView+Parking`), so nothing reloads or
  resizes and the chat's scroll is kept.
- Whether a tab is half of a pair is the Rust route's answer (`cmux-window-rules` `tabs::terminal_chat_toggle`)
  for the facts the action builds (`TerminalChatHandler.facts`). A refusal (`notAgentTab`, `noSession`,
  `unsupportedHarness`) shows no control. Every other answer (to chat, to terminal, resume in a terminal, a
  hand-off in progress, busy) shows it, so the control appears exactly where the key acts.
- From a chat no terminal runs, the action stops the chat's run, opens the harness's resume command in a new
  terminal, and replaces the stopped chat with a View Only chat of that session right after the terminal. That
  one hand-off loads the chat once. Every swap after it is a tab selection.

## Hand-off: a conversation one process runs

Claude Code and Codex write a transcript acpmux reads, so their terminal and chat are two live views of one
session (the pair above). Antigravity keeps a conversation in a database that only its own process reads, so its
terminal and its chat hand the conversation over and never share it. The rule is Rust's (`cmux-window-rules`
`tabs::terminal_chat_toggle`: `takes_over`, `cuts_turn`, `stops_work`) and the hand-off is acpmux's
(`hub/terminal_owner.rs`, `hub/release_to_watch.rs`, `hub/load_history.rs`).

- **Switch to Chat** on the terminal: acpmux ends the terminal's agent, then the chat loads the conversation and
  shows the turns the terminal ran. acpmux sends the terminate signal only to the process the app names, only
  when it runs the agent's own program, and never to a process acpmux started.
- **One tab, two faces** (user, 2026-12-03: "replace the chat tab with the terminal tab and vice versa"). A
  conversation one process runs has one tab. Switch to Terminal puts the terminal in the chat's place and the
  chat's tab closes. Switch to Chat puts the chat in the terminal's place and the terminal's tab closes.
- **Claude Code and Codex get the same one tab** (user, 2026-12-03: "make sure that this works for different
  harnesses, codex and claude too"), for the terminal a hand-off opened in its chat's place (Rust:
  `own_terminal`). Their chat can follow a terminal, so a switch on the terminal never asks and never cuts a turn:
  - Switch to Terminal on the chat: as above. The chat's tab closes once the terminal runs the conversation
    (the chat's run `watching`: the one signal every harness gives, the `via` and `held` tags depend on the
    harness and on a setting); the chat's run stays and follows it.
  - Switch to Chat on that terminal, agent idle: the chat takes the conversation over (acpmux ends the terminal's
    agent first, `endsTerminal`), its tab takes the terminal's cell and the terminal's tab closes.
  - Switch to Chat on that terminal, agent mid-turn or running a process it started: nothing ends. The chat's
    tab comes back right after the terminal and follows the turn live (the pair above). The next switch on the
    idle terminal makes it one tab again; Switch to Terminal on that chat closes the chat's tab.
  - While both tabs show, the terminal reads as itself (its agent's own session name, the terminal icon): two
    tabs with one name and one mark do not tell which is which.
  - Take Over in that chat, or a reply typed there, goes through the app when a terminal of this app runs the
    conversation (the page asks `pane.tabState` for `terminalRuns`; the action's `mode: chat`, Rust:
    `asks_back`). The app ends the terminal's agent, with the question when a turn runs, and the terminal's tab
    closes. acpmux's own take over knows nothing of the terminal: it found the conversation "still open in
    another process" and offered Fork It or Open Anyway. A conversation no terminal of this app runs keeps
    acpmux's own take over.
  - A terminal the person started is taken over the same way (user 2026-12-04: "it should simply replace the
    terminal/chat with the opposite"): see "Switch to Chat on a terminal the person opened" below.
- **What counts as work below a terminal's agent** (acpmux `terminal_owner.rs` `work_below`): a child process in
  another session than the agent's. A command the agent runs for the person is detached from the agent's
  terminal (measured 2026-12-03: Antigravity 1.5.23 gives it a terminal of its own, Claude Code 2.1 and Codex
  0.173 give it none). A tool server stays in the agent's session. The first rule compared process groups, and
  Codex gives each tool server its own group: an idle Codex terminal always read as one with work, so its chat
  never took the conversation back.
- **The terminal runs the chat's model** (acpmux `resume_model_argv`). Codex and Antigravity resume a
  conversation on their default model, so the resume command carries the chat's model and effort (`codex
  resume ID -m M -c model_reasoning_effort=E`, `agy --conversation ID --model M --effort E`). Claude Code
  keeps the conversation's model itself.
- **A terminal at its own shell has no agent to end.** A terminal restored after a relaunch keeps its agent's
  last report (idle), with only its shell in front. Switch to Chat there named the shell to acpmux, which
  refused it (`terminal.not_agent`): a dead end. Now the chat takes the conversation with no process named;
  acpmux still ends the agent it recorded at the hand-off, if that one runs.
- **The tab changes its content, the strip does not move** (user, 2026-12-03: "a more seamless change of tabs,
  right now there is a quick tab that opens as a terminal"). In both directions the new tab takes the old tab's
  cell in one strip update (`NewTabSlot.placing(replacing:)`, the path a New Tab page uses when it turns into a
  terminal): no second tab, no open animation, no close animation. Measured before: Switch to Chat showed two
  cells for about 170 ms (one grows in, one shrinks out).
  - The cell keeps the conversation's title (`TerminalChatTabs.faces`, read by the one title rule). A new
    terminal read as a new shell for about 1 s (its folder, the terminal icon) until its agent reported. Now it
    reads as the chat does, with the terminal agent's mark, while its agent runs there; if the hand-off fails,
    or when the agent is over, it reads as itself. The title is the chat's title now (its run's lane),
    so a title made after the switch shows too. Claude Code names its terminal session itself
    (`claude-1-jolly-pony` for a chat named "claude one"): with the first rule the tab changed its name about
    a second after the switch, and back at the next one.
  - At Switch to Chat the terminal's agent ends first, and its title fell back to its folder for the frames
    before the chat came. Now the terminal reads as it did at the switch until the chat's tab takes its cell.
  - The icon changes once, at the swap: the chat's mark, or the same mark on the terminal's rounded square.
  - The new terminal has its look before its tab is in the strip (`newTerminalTab` `whenMade`), so its first
    frame is the conversation's, and a rename of the tab starts from the title it shows.
  - Nothing of the terminal's cell changes between Switch to Chat and its close (`TerminalChatTabs.freezes`):
    its agent ends then, which marks a terminal's tab, and the mark showed for the frames before the chat came.
  - The chat's tab opens as a stand-in that the real tab replaces about 40 ms later. Both take the terminal's
    cell (`NewTabSuccession.order`): the stand-in is the terminal's successor, and the real tab the stand-in's.
  - A chat that runs a turn keeps its tab beside the new terminal until the turn ends. The terminal reads as
    itself until then, and takes the chat's look when the chat's tab closes.
- **Switch to Terminal** on the chat: the chat's agent stops and a new terminal resumes the conversation. The
  chat's run stays in acpmux.
  - An idle chat (no turn, and no background work or work the person agreed to stop in the sheet): the terminal opens in the chat's slot and the chat's tab closes
    in the same step, so the strip never shows two tabs. If the resume line ends there without the conversation (it was refused), or the terminal closes
    first, the chat's tab comes back right after it at once. A shell that tells nothing of its commands gets
    60 s instead.
  - A chat that runs a turn, or background work nobody agreed to stop (a scripted run without `confirm`): the terminal opens right after the chat and waits for it. The
    chat's tab closes once the terminal holds the conversation (acpmux's `held: terminal`), not before, so the
    person sees the turn end where it started.
- **Switch to Chat** on that terminal: acpmux ends the terminal's agent and the chat's run takes the
  conversation back. Then the chat's tab opens in the terminal's place and the terminal's tab closes. A refused
  switch changes nothing: the terminal keeps the conversation and its tab.
- **The chat's tab comes before its agent has loaded the conversation.** Antigravity's own agent takes up to
  6 s to load a conversation (measured, 1.5.23). The chat's tab takes the terminal's place as soon as acpmux
  has taken the conversation from the terminal (the run is no longer held), and the chat shows its own loading
  state. Before that point a refusal can still come, so nothing moves earlier.
- **The hand-off's terminal always closes at Switch to Chat** (user, 2026-12-03: "we also need to make sure we
  delete the old tab"), also when its agent quit there before and it is back at its shell, and when it has no
  shell (it exited, or its daemon did): then there is no process to end, and the chat comes back in its place.
  Reopen Last Closed Tab brings a closed tab back.
- **Switch to Chat on a terminal the person opened** (the person started the agent there by hand) replaces it too
  (user 2026-12-04: "it should simply replace the terminal/chat with the opposite"). The switch asks for the
  conversation (Rust: `asks_back`), so the chat takes it over: the terminal's agent ends, with the question when
  a turn runs, and the chat opens in the terminal's place. The terminal's tab, with its shell and scrollback,
  closes once its agent is over (`TerminalChatRules.agentOver`). A refused adopt leaves the terminal running the
  conversation, with the chat beside it saying why. Reopen Last Closed Tab brings back the tab, not its process.
  Before, the chat opened beside the terminal as a View Only watch and the terminal kept the agent.
  - The terminal stays out of the strip from the chat's first frame until it closes (`NewTabSlot.Hold`), and
    shows again when it stays. Before, it came back beside the chat for the seconds the take over ran.
  - Claude Code and Codex: the chat opens as the terminal's watch first, then takes over (acpmux ends a
    terminal on adopt only where one process runs the conversation). A terminal whose agent is already over
    has nothing to watch: its chat adopts the conversation and the terminal closes at once.
  - The terminal closes only when its daemon's read agrees that no agent runs (`runsNoAgent`), not on a report
    that went away alone.
  - Work below (`terminal.works_below`) still opens the chat beside the terminal, with no question.
  - Open Terminal as Chat (the CLI's, MCP's) asks for nothing: it leaves the terminal and its agent running.
  - A terminal of another machine (this Mac's acpmux cannot end its agent: `hands_over` false) still shows its
    chat beside it as a View Only watch.
- **The agent quits by itself in the hand-off's terminal:** the chat's run takes the conversation back with no
  gesture. The terminal stays at its shell with its Switch to Chat row, which puts the chat in its place.
- **A held chat goes to its hand-off's terminal.** The terminal counts as the conversation's terminal while the
  chat is held, also when its agent names no session (Antigravity reports only its process until its first
  hook). A held chat whose terminal is in no tab here offers no Switch to Terminal: acpmux refuses a second
  resume while the first terminal's agent runs (`adopt.live`), so the chat takes the conversation back first
  (the banner's Switch to Chat).
- **Switch to Chat while the terminal still waits for the chat's turn** (`acpmux resume-here` is in front):
  nothing was handed over yet, so nothing is taken. The app interrupts the wait (Ctrl-C, written only while
  `acpmux` is the program in front), the chat shows as it is, and the waiting terminal closes.
- **A hand-off whose terminal is gone hands nothing over.** The release waits in acpmux for the chat's turn. When
  the process that asked for it is gone by then (interrupted, or its tab closed), acpmux ends the release with
  `watch.requester_gone` and does not stop the chat's agent. Without this the chat's agent stopped for a
  terminal that no longer existed, and the chat loaded its conversation again for no reason.
- **The app remembers which terminal a hand-off opened** (`AgentTabs.terminalHolders`, in the app's defaults),
  so the one-tab rule holds after a restart. A terminal whose agent reported no session yet is known by that
  record, so its Switch to Chat row is there from its first frame.
- **Work the terminal's agent started** (user, 2026-12-03: "consider background tasks here too/running
  tasks"). Before acpmux ends a terminal's agent it reads the agent's child processes. A child in another
  process group than the agent's is work the agent runs (a dev server, a build): Antigravity gives each
  command its own terminal, so its own group. acpmux refuses the switch with `terminal.works_below` and
  signals nothing. The app asks with the sheet, and the confirmed switch passes `stopsWork`. A child in the
  agent's own group is part of the agent (a tool server on pipes) and is not work, whenever it started:
  Antigravity 1.5.23 starts `cmux mcp serve` at its first turn, so a rule by start time asked after every
  turn typed in the terminal.
- **A chat that shows while a terminal holds its conversation** (opened again from the history, or another
  window) shows "Running in a terminal" with a Switch to Chat button, and takes no prompt. The button, and a
  reply typed there, take the conversation back (the action's `mode: chat`). This goes one way only: it never
  opens a terminal. It runs Switch to Chat from the terminal that reports the session, with that terminal's
  question. When no terminal reports it yet, acpmux ends the terminal agent it recorded at the hand-off
  (`endsOwner`).
- **A reply typed in that chat** is sent on the same key press. The take back checks for the person's gesture
  and leaves its grant to the prompt. acpmux admits the prompt after the conversation loaded, so the turns the
  terminal ran show above it.
- **A terminal that ran the conversation beside a chat** (resumed there by hand, nothing handed over): Switch to
  Chat ends its agent, and the chat's idle agent loads the conversation again, so the chat shows those turns.
- **A refused switch** says why in the person's language, by acpmux's reason: the agent did not stop, the
  terminal's program in front is not the agent, or another program still runs the conversation.
- **The agent in the terminal quits by itself:** the chat takes the conversation back with no gesture. A
  switch from that terminal afterwards shows the chat and ends nothing: the daemon reports the agent done and
  the terminal is back at its shell (both, never one alone), and a chat that already runs its conversation
  answers with nothing to take (`watch.not_watching`), which is no failure.
- **The terminal names its conversation from the start.** Antigravity fires no hook until its first turn, so
  a resumed terminal would report only its process (`pid:<n>`). `acpmux resume-here` sends the harness's
  `session-start` hook itself before the harness starts (the release answer's `resume.report`), so the
  terminal reports the conversation like any hooked agent and switches back by its own row and by the key.
- **A terminal agent that has reported no session** (found by its screen only, before any hook) offers no
  switch: a process marker is not a session id, and acpmux adopts none.
- **Nothing ends for a conversation that cannot open.** An adopt that names the terminal's agent looks the
  conversation up first. A wrong id is refused with the agent still running. A take over also looks for another
  program that runs the conversation before it ends the terminal's agent: when one does (`adopt.live`), the
  agent keeps running. The terminal's agent itself, and its process tree, is not "another program".
- **Only the app names the process acpmux ends.** The terminal's agent goes to acpmux as
  `_meta.acpmux.endsTerminal`, beside `adopt`. The Swift host writes that key into the page's `session/new`
  (`AcpmuxPathPolicy.stampEndsTerminal`), from the tab's seed. The page never gets the value and cannot send
  it: the host removes what a page wrote there or inside `adopt`, and the page policy drops unknown keys. A
  page script can so name no process for acpmux to signal.
- **Which process is the agent.** acpmux ends a process only when its command runs the harness's own program:
  the first word of its command line, or the script a runtime runs (`node`, `bun`, `deno`, a shell). A
  program that only has the harness's name among its arguments (`vim agy`, `less notes/agy`) is not the agent.
- **What a waiting terminal prints.** The conversation a terminal shows while it waits for the chat's turn is
  printed without control characters (tab and new line stay), so a message cannot write an escape sequence
  into the person's terminal.
- **One take over at a time.** A second Switch to Chat on a conversation before the first has its answer (the
  menu twice, the menu and the banner) does nothing.
- **A chat that already runs its conversation closes no terminal that runs a program.** A hand-off's terminal
  whose agent quit still names its conversation, so Switch to Chat shows there. The chat has the conversation
  already (`watch.not_watching`, or `terminal.not_agent` where one process runs a conversation). The terminal's
  tab goes only when it is back at its shell. With a program in front (an editor, an agent the person started
  there), the chat shows beside the terminal and nothing ends. The chat's tab also comes early only for a run
  that was held before the call (`TerminalChatRules.taken`).
- **Switch to Terminal closes the chat's tab only when a terminal runs the conversation:** a held chat (acpmux
  says so), or the chat that follows the terminal its own hand-off opened, once that terminal's daemon says
  that a program runs there (one local read after the terminal shows, 1 s at most). A Claude Code or Codex
  terminal can keep the session's report at its bare shell (an app restart keeps the record, and no fact of the
  tab says that its agent is gone). The chat keeps its tab then, beside that shell (`TerminalChatRules.closesChat`).
- **A hand-off's terminal is a tab of one machine.** The record keeps the tab's machine with its id. A forked
  workspace keeps its tab ids on another machine, and a same-id tab there is not the conversation's terminal.
- **A failed hand-off leaves no look behind.** When the daemon makes the terminal and then refuses the typed
  line, the new shell does not read as the chat. A chat's tab that the daemon refuses puts the terminal's look
  back. A chat tab the person closed while the terminal's agent ended comes back in the terminal's place.
- **A chat shows its terminal only while that terminal holds the conversation** (the chat's `held` fact, from
  acpmux's `held: terminal` tag). A terminal can keep the report of a conversation after its agent ended (an
  app restart keeps the record). The chat runs the conversation then, so Switch to Terminal resumes it in a new
  terminal and never shows the old shell.
- **One process, also for a conversation started by hand.** A chat is not released while another program
  already runs its conversation (a terminal resumed by hand): the release is refused, and Switch to Chat on that
  terminal is the way to move it.
- **A name the person gave the terminal wins.** A terminal that reads as its chat still shows a name the person
  gave its tab (Rename Tab), as every tab does.
- **The hand-off terminal's tab is named after the chat.** `acpmux resume-here` sets the terminal's title to
  the chat's title as its first step, before it prints the history, else to the harness's command. The tab never shows the typed
  resume line.
- **A terminal that is still there is used again.** The hand-off's terminal can outlive its hand-off (its agent
  quit by itself, or another view took the conversation back). Switch to Terminal runs the resume line again in
  that terminal, when it is back at its own shell: its daemon reads
  what runs there first and writes only while that shell is still in front (`send-expect-foreground-v1`). A
  terminal that runs another program, a closed one, or a daemon that does not answer in 1 s gets a new terminal.
  While a terminal holds the conversation, the chat's toggle shows that terminal first, before any other that
  still reports the session.
- **A hand-off whose terminal no longer runs it is over.** The agent quit there by itself and the chat took the
  conversation back, or the resume was refused there. No fact of the tab says so, so the chat's Switch to
  Terminal asks the terminal's daemon what runs in it. Until the chat is held, a hand-off's terminal runs
  `acpmux resume-here` (it waits for the chat's turn). Anything else in front, the shell too, ends the hand-off:
  its record is dropped and the switch resumes the conversation again, in that terminal when it is at its shell,
  else in a new one. While the resume still waits, the switch shows that terminal, as any second Toggle during a
  hand-off does. Not while the chat is held, and not before the resume line ran to its end (next
  point).
- **A slow shell is not a failed hand-off.** A new shell reads its start files before it runs the typed resume
  line: about 1 s, but 13 s and more on a Mac under load (measured at load 64). The first rule read time: a
  hand-off whose terminal showed its shell after 10 s was over, and after 20 s the chat's tab came back. On the
  loaded Mac both passed while the line still waited. The chat came back, a second switch opened a second
  terminal, the first one took the conversation, and the second printed acpmux's refusal. Now the app reads a
  fact: the shell's own mark that a command finished since the line was typed (the shell integration's,
  `TerminalSurfaceModel.lastCommand`). The line becomes the agent, so it ends only when the resume was refused or
  the agent is over. Until then a second switch shows the terminal and types nothing. A shell without the
  integration gives no mark, and gets 60 s.
- **A refused resume says what a terminal can do.** For a conversation another process runs, acpmux's own words
  name a chat's ways on ("fork it, or open it anyway"). The terminal says: "this conversation already runs in
  another terminal or app (pid N). Quit it there, then switch again."
- **The terminal shows the conversation once.** The harness draws its own conversation when it resumes
  (checked on Antigravity 1.5.23 with a conversation its own agent wrote), so an idle chat's hand-off prints
  nothing first: the release answers inside 600 ms and the harness starts. A release that waits (a turn,
  background work) shows the conversation meanwhile: prompts with the prompt mark (`> `), replies as plain text,
  a tool as one dim line, the running turn under it, and none of the hub's own records. When the release
  answers, `acpmux resume-here` clears the screen and the scrollback, so the harness's own drawing is the only
  copy. A refused release keeps what the terminal shows and says why under it.
  A conversation file that Antigravity cannot load (a copied `.db`, for one) starts empty in the terminal and
  fails `session/load` in the chat: tests need a conversation the real agent wrote.
- **The terminal shows what the person typed, and nothing cmux added** (user, 2026-12-03: "make sure not to
  leak system prompt"). Antigravity draws each message as it was sent, so cmux's rules, chat guidance and
  "where you are" card (about 6 KB) showed under the first prompt when they went in the first message. For
  Antigravity they go with `session/new` as its system prompt addition
  (`_meta.antigravity.systemPrompt.append`, `context_inventory::SESSION_SYSTEM_PROMPT`). `agy` keeps the
  addition with the conversation: a `session/load` and a resume in a terminal have it again (checked on
  1.5.23: a new process answers from it after a load with no addition). acpmux records the agent session
  that carried the rules (`cmux_rules_session`), so they go once, and a session this chat did not make (a
  conversation taken from a terminal) gets them in its next message, as before. A pooled session carries the
  rules of its key. A chat made before this keeps its rules in its first message. Not covered: a block that
  belongs to one message (a folder's instruction file for another harness, an attachment list, a tool note)
  still goes in that message, and shows in the terminal.
- **The hand-off reads as a hand-off in the terminal.** The chat's agent is set idle before it ends, so the
  conversation's journal says `stopped`, never "agent exited unexpectedly". The resume line clears the screen
  and its scrollback first, so the terminal starts with the conversation, not with the command that opened it.
- **The chat's banner goes when the conversation comes back.** A row patch that removes a field reaches the
  page with that field as `null`, as a whole row has it (`chatDeltas.ts`), so "Running in a terminal" leaves a
  visible chat at once.
- **Switch to Terminal shows on every chat a terminal can resume**, also one no terminal runs yet (user,
  2026-12-02). It is the tab's right-click row and the chat menu's row.

A switch asks first only when it would lose work, with the app's sheet (`DestructiveConfirmation`, over the chat's
tab when the chat asks):

| Switch | The sheet shows when | What stops |
| --- | --- | --- |
| Switch to Chat (hand-off) | the terminal's agent runs a turn | that turn; the work it did so far stays in the conversation |
| Switch to Chat (hand-off) | the terminal's agent still runs a process it started | the agent, and that process can stop with it |
| Switch to Terminal | the chat's agent runs work in the background (a process, a subagent) | that work |

Every other switch runs with no question: an idle agent hands over at once, and a chat mid-turn resumes in a
terminal that waits for the turn. A scripted run is never shown a sheet: it passes `confirm: true` to stop a
turn, and without it a chat's background work is waited for.

Known limits:

- A terminal agent's short helper process in its own process group reads as work it runs. Claude Code starts
  one for a plugin hook at its start (measured: alive 0.6 s). A Claude Code or Codex terminal switched in that
  window keeps its tab, and its chat shows beside it and follows it. The next switch closes it.
- The look a terminal keeps is in memory. After an app relaunch a hand-off's terminal reads as its agent names
  it, until the next switch.
- After the person agrees to stop background work, the chat's tab closes at once. acpmux can still hold the
  release with no turn open (a queued prompt, a rate limit or capacity wait, an agent request in flight). The
  terminal then waits with the chat's look. If it does not hold the conversation after 60 s, the chat's tab
  comes back beside it. Nothing is cut and nothing is lost. A follow-up reads those holds as a turn.
- A hand-off's terminal whose agent quit, and in which the person then started a new agent that has named no
  session yet, still names the old conversation. Switch to Chat there shows the chat beside the terminal for
  Claude Code and Codex. For Antigravity it ends that new agent (it has no turn yet).
- A terminal that reads as its chat reads as itself again after 6 hours, also when its agent still runs.
- A Claude Code or Codex hand-off terminal whose agent quit, and in which the person then runs another program:
  Switch to Chat there is refused ("cmux could not find the agent in the terminal"), and works when that
  program ends. Nothing closes and nothing is lost.
- A chat opened again (from the history) while its hand-off terminal holds the conversation shows beside that
  terminal, and both tabs read as the chat (one title, one mark). The chat's banner tells them apart.
- While a new terminal's shell takes seconds to start, the terminal's tab reads as its chat, but the sidebar
  row of the workspace can show another tab's name until the agent starts (measured with a shell held for 28 s).
- Antigravity 1.5.24 reports a terminal agent with a background command as working. Switch to Chat there
  shows the "Stop this turn" sheet. The "Stop background work and switch to chat?" sheet shows only for an
  agent that reports idle and still runs a process (acpmux's `terminal.works_below`).
- A Codex terminal shows the working spinner in its tab for about 0.6 s while Codex loads the conversation.
- A reply typed in a held chat waits for the take back up to 25 s. When the person cancels the sheet, the reply
  goes back to the composer after that time. Nothing is sent and nothing is lost.

## Same turn, both ways

A swap lands at the same turn in the other view. The person's prompts are the pivot: both views show them, so
each prompt's row in the terminal pairs the two.

- The chat names its prompts (oldest first) and the turn in view: the prompt at or above its resting row
  (`webviews/.../conversation/togglePlace.ts`). The terminal hands over its whole screen, one line per scrollbar
  row, and its viewport's top.
- Rust pairs them (`cmux-window-rules` `tabs::place`). It finds the newest prompt first, each one above the next.
  A row the harness marked as a prompt (`> `, `› `) wins over a reply line that starts with the same words.
- To the terminal, the turn's prompt row scrolls to the viewport's top (`scroll_to_row`). If the screen lost that
  prompt, the nearest older one it still has is used.
- To the chat, the newest prompt at or above the terminal's top row is placed at the top of the view
  (VirtualTranscript `placeNow`). This is one cut, with no glide, while the chat is still hidden.
- Either face at its latest brings the other to its latest. When both are already at their latest, the swap asks
  nothing of the page and stays a plain tab selection.
- The face about to show moves before it shows, so the first frame is already in place. The page gets 60 ms to
  answer. If it misses that, the view shows where it is.

## Draft, both ways

What the person typed and has not sent goes with the swap. A draft moves only into an empty input, so two drafts
are never merged, and only when the rules are sure of it. Otherwise it stays where it is.

- The terminal records every byte it sends its program, the newest 16 KB (`CmuxNextTerminal` `TerminalTypedTail`,
  fed by `TerminalInputSink`: keys, IME text, pastes, the DELs below). A file paste resets it, because the daemon
  types those paths. Swift only records.
- Rust reads the input line out of those bytes (`cmux-window-rules` `tabs::draft`). It starts after the last Enter
  outside a bracketed paste. Printable text and pastes append. Backspace deletes a character, Ctrl+U and Ctrl+C
  clear, and Ctrl+W deletes a word. Focus and mouse reports and the terminal's own query answers are ignored. Any
  other key (an arrow, Tab, Esc, history, Alt) makes the line unknown, and so do bytes that start mid-line.
- The bytes and the screen must agree. The harness's input box is the last of the bottom 12 rows that starts with a
  prompt mark (`>`, `›`, `❯`), plus the rows under it up to a blank row or a box rule. Whitespace and box edges are
  left out. The bytes alone miss what they never saw: a draft from before the app attached, keys from another
  client, or an Enter that answered a dialog instead of sending. The screen alone cannot tell a draft from a
  dialog's option.
- To the chat: when the line is known and not blank, the composer is empty, and the input box shows exactly that
  line, the page puts it in the composer. Only once the composer holds it does the terminal get DELs to erase it,
  one per character and no more, so a key still on its way is never taken.
- To the terminal: when the composer holds plain text on one line (no chips, no inline tokens), the terminal's line
  is known and empty, and its input box shows nothing, the text is pasted through Ghostty's paste path. Then the
  composer gives it up. Pasting first means a late answer leaves the draft in both views, never in neither. A draft
  of several lines stays in the chat: the app cannot read whether the program brackets a paste, and without that a
  new line would send.
- A harness that draws placeholder text in an empty input box gets no draft from the chat until the person has
  typed there, because the box does not read as empty. That is the safe side of the check.
- The recorded bytes stay in the app's memory only. They are never written to disk or logged.
- The page reports whether the composer holds anything (`pane.composerFilled`), so the host knows without a page
  call. An empty composer with nothing typed in the terminal reads nothing, and the swap stays a plain tab
  selection. The draft moves within the same 60 ms as the place, before the reveal. A page write that arrives past
  that deadline does nothing.

## Placement

- Native Swift chrome: the pane toolbar's trailing slot (`CmuxNextTabs/PaneTerminalChatToggleView`, in
  `PaneToolbarView`), left of the "…" slot and of Exit Zoom.
- The same x on both faces. Beside a chat the bar keeps "…"'s slot right of the control (the chat has no pane
  "…"), and the chat's own header tools move left by the bar's width (`PaneContentView` `offerTabRow`
  `trailingInset`).
- Room is kept for the pane: while any tab of the pane is half of a pair, the bar keeps the control's width
  whichever tab is selected, so the strip and the pins never hop (Lawrence 2026-10-19, `PaneToolbar.State`).
- Clear on glass (`design/surface-materials.md`: window chrome, no new backing). Each segment is a
  `TitlebarBandButton` square at the chrome's one button size, as the other toolbar tools.

## States

| State | Look |
| --- | --- |
| Terminal face selected | `>_` lit (the toggled tool's rounded fill, the lit glyph), bubble in the secondary glyph |
| Chat face selected | bubble lit, `>_` in the secondary glyph |
| Hover on the other face | the chrome's hover fill on that segment |
| Hover on the lit face | no change; a press does nothing |
| A tab that is not half of a pair | no control; its room is kept while the pane holds a pair |
| No pair in the pane | no control and no room |

The control shows at rest (`alwaysVisible`): it never fades with the bar's other tools
(`tabs.restingControlOpacity`).

## Keystroke and tooltip

- The action is `palette.toggleTerminalChat` (Toggle Terminal and Chat). A press on the other face runs it through
  the action registry with the selected tab as its target, the same path as the key.
- The tooltip is the action's title and its shortcut from the catalog (`ActionRegistry.shortcutDisplay`), never a
  hard-coded key. It has no default key (Leo, 2026-11-15: "idk if the terminal gui should even get a hotkey by
  default"): a person binds one in Settings > Keyboard Shortcuts; the Command Palette, the pane control and the tab's
  right-click run it unbound.
- VoiceOver reads a radio group, "Toggle Terminal and Chat", of two radio buttons, "Terminal" and "Chat", the lit
  one selected.

## Stable zone

`design/transcript-overlays.md`: stable zones hold what never moves when something arrives, and the identity of a
view is never news. Which face of a session you are on is identity, so the control lives in the pane's stable
top-right row, at one x on both faces, and nothing arriving in the chat or the terminal moves it.

## Composer row (Write to a Chat a Terminal Runs)

With `agents.chats.terminalChatWritable` on (off by default; Leo, 2026-11-15: "these are opt-in settings"), the
chat face of a pair keeps its composer: Send, Stop and attachments go into the terminal's harness. Off, it is the
View Only watch above, unchanged. Its model, effort and mode chips cannot apply there (the terminal's Claude Code or
Codex runs its own and takes no change from outside its terminal), so the row says where they are set.

References: `claude/live/composer-bottom-controls` and `codex/live/composer-codex-bar-access-and-model` (the model
and mode read as quiet text in the composer's own row, never a banner); `cmux/live/sidebar-transcript-gui-layout`.

Gallery: `agent-pane.terminal-chat-composer` (`webviews/src/agent-session/acpmux/TerminalPickersNote.gallery.tsx`):

| Look | Verdict |
| --- | --- |
| `sentence`: "Model and mode are set in the terminal running this chat" where the chips stood | Before. Crowds the row and is the first thing a narrow pane cuts. |
| `badge`: terminal glyph and "Set in terminal", a chip's height and inset, the sentence as its tooltip | **Picked.** One chip's room on the chips' line; the trailing side stays Stop, mic and Send, so nothing there moves between a chat and a terminal-driven chat. |
| `trailing`: the badge at the row's end, where the references keep the model | Crowds Stop and Send, and moves them when the chat changes kind. |

The badge is not a control: no hover wash, the default pointer, nothing to press.

Recovery: turning the setting off at any time, mid-turn too, makes every such chat a View Only watch at once
(acpmux `hub/release_to_watch.rs` `set_terminal_chat_writable`). The terminal's turn is never cut; a prompt the
harness already holds runs and shows; one acpmux still held to type into a terminal with no inbox is dropped, its
sender told why (Not sent, with Retry) and every client given a notice. Take Over is back at once.
