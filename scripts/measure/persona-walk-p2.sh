# P2, the 2025 persona (cmuxterm-hq docs/dogfood/personas README): Claude Code in terminal tabs, one per git worktree,
# managed by hand. Sourced by persona-walk.sh after p0 (it uses that script's cua, ui, keys, typeln, shell_task, shot,
# step and note helpers, and its scratch $work, $pid and $cli); not run alone.
#
# p2 walks P2 tasks 1 and 2:
#   1. a scratch repo with two worktrees; Claude Code installed with its official install script when the tab has none
#      (step p2_install_claude; a STUCK line names cmux's "not installed" stand-in when it still answers), then
#      `claude` in a terminal tab (signin=route exports the route's ANTHROPIC_BASE_URL and placeholder key there, as
#      route_on does for the app; signed out, a fresh HOME's claude stops at its first-run sign-in, a STUCK line);
#   2. the background tab asks for the person (the bell and OSC 9 notification Claude Code writes to its terminal
#      when it waits on a permission prompt), the person is in the other tab: the time until the window shows a
#      needs-you mark (an accessibility element naming unread, attention, needs or waiting, read from cua's markdown
#      tree and new against the snapshot before the ask by AX identifier and text), then a click on that mark
#      and a check that the focused terminal is the background tab's worktree (its `pwd`).
# The ask in step 2 is a stand-in for a signed-in Claude's prompt: a fresh HOME has no Claude login, so a real one
# never comes. The stand-in writes exactly the escape sequences a waiting Claude Code writes, so the app's path from
# terminal output to badge is the one a person's Claude exercises.

p2_marks() { # p2_marks LABEL: write the main window's accessibility elements that read as needs-you, one per line
  cua get_window_state "{\"pid\":$pid,\"window_id\":${wid:-0}}" >"$out/p2-state-$1.json" 2>&1
  python3 - "$out/p2-state-$1.json" <<'PY'
import json, re, sys
try:
    doc = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
word = re.compile(r"\b(unread|attention|needs (you|input|your)|waiting (for|on) (you|input)|permission)\b", re.I)
sid = doc.get("snapshot_id")
def out(index, role, text, ax_id):
    # "ax" (the AX identifier, else role and text) stays the same across snapshots; element_index does not.
    # Text-tree drivers click by element_token "<snapshot_id>:<index>" from the same reply and refuse element_index
    # (run 3af4d062: "click: unknown argument element_index", so the click never happened and tab A kept focus).
    key, id_ = ("element_token", f"{sid}:{index}") if sid else ("element_index", index)
    print(json.dumps({"key": key, "id": id_, "role": role, "ax": ax_id or f"{role}:{text}",
                      "text": text.strip()[:160]}, sort_keys=True))
# cua-driver answers a markdown tree (tree_format "markdown"), one element a line:
#   - [3] AXRadioButton (/tmp/x/p2-wt-b, Unread) [id=cmux.tabs.tab.tab_e650... help="/tmp/x/p2-wt-b" actions=[...]]
line = re.compile(r'^\s*- (?:\[(\d+)\] )?(AX\w+)(?: "([^"]*)")?(?: \(([^)]*)\))?(.*)$')
for raw in (doc.get("tree_markdown") or "").splitlines():
    m = line.match(raw)
    if not m:
        continue
    index, role, title, label, rest = m.groups()
    ax_id = (re.search(r"\bid=(\S+)", rest) or [None, None])[1]
    help_ = (re.search(r'\bhelp="([^"]*)"', rest) or [None, ""])[1]
    text = " ".join(x for x in (title, label, help_) if x)
    if index is not None and word.search(text):
        out(int(index), role, text, ax_id)
# Older drivers answered JSON elements.
def walk(v):
    if isinstance(v, dict):
        if isinstance(v.get("role"), str):
            yield v
        for c in v.values():
            yield from walk(c)
    elif isinstance(v, list):
        for c in v:
            yield from walk(c)
for e in walk({k: v for k, v in doc.items() if k != "tree_markdown"}):
    text = " ".join(str(e.get(k) or "") for k in ("label", "name", "title", "description", "value", "help"))
    if e.get("element_index") is not None and word.search(text):
        out(e["element_index"], e.get("role"), text, e.get("identifier"))
PY
}
# Calls that must share one cua-driver session (a read and its press) or land within Claude's double-press window
# (two Ctrl-C), through one `cua-driver mcp` session: persona-walk-cua-session.py says why.
cua_session() { HOME=$(eval echo "~$(id -un)") to 60 env -u CFFIXED_USER_HOME python3 scripts/measure/persona-walk-cua-session.py "$CUA" "$@" >>"$log" 2>&1; }
p2_mark_keys() { # stdin p2_marks lines -> "AX-KEY<tab>TEXT", what compares across snapshots
  python3 -c 'import json,sys
for l in sys.stdin:
    if l.strip(): d=json.loads(l); print(d["ax"]+"\t"+d["text"])'; }

p2_claude_check() { # p2_claude_check LABEL: what `claude` answers in the focused tab, into $work/p2-claude-answer
  shell_task "p2_claude_$1" 20 "{ command -v claude || echo no-claude; claude --version; } >$work/p2-claude-answer 2>&1" || return 0
  note "p2 claude $1: $(tr '\n' ' ' <"$work/p2-claude-answer" 2>/dev/null | cut -c1-200)"; }
# cmux's `claude` stand-in, when Claude Code is missing: "cmux: the agent executable was not found" and
# "cmux: Claude Code is not installed. To install it, run: curl -fsSL https://claude.ai/install.sh | bash".
p2_claude_standin() { grep -qiE 'agent executable was not found|Claude Code is not installed' "$work/p2-claude-answer" 2>/dev/null; }
p2_claude_real() { ! p2_claude_standin && grep -qE '[0-9]+\.[0-9]+\.[0-9]+ \(Claude Code\)' "$work/p2-claude-answer" 2>/dev/null; }

p2() {
  local repo="$work/p2-repo" t a b
  git init -q "$repo" && git -C "$repo" -c user.email=p@x -c user.name=persona commit -q --allow-empty -m init &&
    git -C "$repo" worktree add -q "$work/p2-wt-a" -b wt-a && git -C "$repo" worktree add -q "$work/p2-wt-b" -b wt-b ||
    { note "FAIL p2 scratch repo"; return 1; }
  # Task 1: claude in two tabs, one per worktree. The tab's shell is the app's, so what `claude` answers there is what
  # the person has. A runner has no Claude Code, and the `claude` on the tab's PATH may be cmux's stand-in (it prints
  # "Claude Code is not installed"), so the walk first installs it the way a 2025 person did: the official install
  # script, into the scratch HOME, then the PATH line the installer asks for.
  local bin="$work/home/.local/bin" env_line
  env_line="export HOME=$work/home PATH=$bin:\$PATH DISABLE_AUTOUPDATER=1"
  # signin=route: the tab's claude signs through the route, as route_on gives the app (its env reaches the app's
  # daemon, not necessarily a tab's login shell, so the person's export puts it there).
  [ -n "${route_env[*]-}" ] && env_line="$env_line ANTHROPIC_BASE_URL=$base_url ANTHROPIC_API_KEY=sk-ant-placeholder-the-route-signs CLAUDE_CONFIG_DIR=$work/home/.claude"
  main_window p2; keys ctrl '`'; sleep_s 1; main_window p2-a
  shell_task p2_tab_a 10 "cd $work/p2-wt-a && $env_line" || return 0
  # cmux's own Ctrl-C, apart from any program's: a shell's `sleep 100` must end on one Ctrl-C (the tty sends SIGINT
  # only when the terminal wrote 0x03). A later claude that stays after Ctrl-C is then Claude's handling, not cmux's.
  local cc_ok=0 a_held=""
  typeln "sleep 100"; sleep_s 1; keys ctrl c; sleep_s 0.5
  if shell_task p2_ctrl_c_sleep 10 "true"; then cc_ok=1
  else note "STUCK p2 ctrl-c: one Ctrl-C did not end sleep 100 in tab A: cmux did not deliver Ctrl-C to the terminal"; a_held="sleep 100"; fi
  p2_claude_check before_install
  p2_claude_standin && note "p2 claude before install: cmux's stand-in answers (Claude Code is not installed on this runner)"
  if ! p2_claude_real; then
    shell_task p2_install_claude 240 "curl -fsSL https://claude.ai/install.sh | bash >$work/p2-claude-install.log 2>&1" ||
      note "STUCK p2 claude: the official install script did not finish in 240 s ($(tail -1 "$work/p2-claude-install.log" 2>/dev/null))"
    p2_claude_check after_install
  fi
  if p2_claude_standin; then
    note "STUCK p2 claude: Claude Code is not installed: the tab's claude is cmux's stand-in ($(grep -m1 -iE 'not installed|not found' "$work/p2-claude-answer"))"
  elif ! p2_claude_real; then
    note "STUCK p2 claude: no claude on the terminal's PATH after the install script ($(head -1 "$work/p2-claude-answer" 2>/dev/null))"
  else
    if [ -n "${route_env[*]-}" ]; then
      # A 2025 person's claude is past its first run (theme, sign-in, this key, this folder's trust): seed that state in
      # the scratch config so `claude` opens its prompt. Without it a fresh CLAUDE_CONFIG_DIR stops at the theme picker
      # even with an API key, and the walk's later keys land in that picker (run 1a722377, shot 20).
      mkdir -p "$work/home/.claude"
      python3 -c 'import json, sys
import os
path, *dirs = sys.argv[1:]
# Claude keys trust by the real path: on macOS /tmp is /private/tmp, so a /tmp-only key left the trust prompt up
# (run 3af4d062, shot 20), and Ctrl-C twice and the marker command then landed in that prompt.
dirs = sorted({x for d in dirs for x in (d, os.path.realpath(d))})
key = "sk-ant-placeholder-the-route-signs"
json.dump({"hasCompletedOnboarding": True, "theme": "dark", "lastOnboardingVersion": "9.9.9",
           "customApiKeyResponses": {"approved": [key[-20:]], "rejected": []},
           "projects": {d: {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True} for d in dirs}},
          open(path, "w"))' "$work/home/.claude/.claude.json" "$work/p2-wt-a" "$work/p2-wt-b"
    fi
    typeln "claude"; sleep_s 6; shot 20-p2-claude-a
    if [ -n "${route_env[*]-}" ]; then
      note "p2 claude: Claude Code $(grep -m1 -oE '[0-9]+\.[0-9]+\.[0-9]+' "$work/p2-claude-answer") launched with the route's env and a seeded first-run state (onboarding, key approval, folder trust); whether it reached its prompt is shot 20-p2-claude-a"
    else
      # Signed out, a fresh HOME's claude has no login: what it shows first is the finding (theme, sign-in, trust).
      note "STUCK p2 claude: a fresh profile's claude stops at its own first-run screens (theme, then sign-in; signin=$signin; shot 20-p2-claude-a)"
    fi
    # Both Ctrl-C in one session, 0.3 s apart: as two `keys` calls they reached Claude about 3 s apart, past its
    # double-press window, so it stayed and the marker went into its prompt (run 7ad8763e; `/exit` then left at once).
    cua_session keys "$pid" "${wid:-0}" 2 0.3 ctrl c || note "STUCK input refused (Ctrl-C twice): $(tail -1 "$log" | cut -c1-200)"
    sleep_s 1
    if ! shell_task p2_claude_a_exit 10 "true"; then
      # When cmux's Ctrl-C ended `sleep 100` above, a claude that stays is Claude's own handling (its first-run screens
      # do not quit on Ctrl-C). The marker command went into claude; `/exit` gets the person out.
      if [ "$cc_ok" = 1 ]; then note "STUCK p2 claude: Claude Code stayed after Ctrl-C twice (Claude's handling: cmux's Ctrl-C ended sleep 100 in this tab)"
      else note "STUCK p2 claude: Ctrl-C twice did not return tab A to its shell (cmux's Ctrl-C failed on sleep 100 too)"; fi
      typeln "/exit"; sleep_s 2
      shell_task p2_claude_a_slash_exit 10 "true" || a_held="claude"
    fi
  fi
  keys ctrl '`'; sleep_s 1; main_window p2-b
  shell_task p2_tab_b 10 "cd $work/p2-wt-b" || return 0
  # Task 2: tab B asks once the walk has its before-snapshot; the person goes back to tab A first.
  # The job's own start (its job line, the next prompt) is tab B's output too: let it land while tab B is in front, so
  # the only output tab B makes in the background is the ask.
  # The ask waits for $work/p2-go, which the walk writes after its before-snapshot: on a fixed delay the ask could fire
  # (and mark tab B) before that snapshot, so its own mark read as old (run 1a722377). It gives up after 60 s.
  typeln "(i=0; while [ ! -e $work/p2-go ] && [ \$i -lt 600 ]; do sleep 0.1; i=\$((i+1)); done; touch $work/p2-asked; printf '\\a\\033]9;Claude needs your permission to use Bash\\a') &"
  sleep_s 1; keys cmd shift "["; sleep_s 0.5; main_window p2-back-a
  if [ -n "$a_held" ]; then
    note "p2: tab A is still in $a_held, so its pwd check is skipped (Cmd-Shift-[ is judged by shot 21 only)"
  else
    shell_task p2_back_in_a 10 "pwd >$work/p2-pwd-a" && [ "$(cat "$work/p2-pwd-a")" = "$work/p2-wt-a" ] ||
      note "STUCK p2: Cmd-Shift-[ did not land in tab A ($(cat "$work/p2-pwd-a" 2>/dev/null))"
  fi
  p2_marks before >"$work/p2-marks-before"; p2_mark_keys <"$work/p2-marks-before" >"$work/p2-marks-before.keys"
  touch "$work/p2-go"
  local seen="" _i
  grep -q p2-wt-b "$work/p2-marks-before.keys" && note "p2 needs-you: tab B shows a mark before its ask ($(grep -m1 p2-wt-b "$work/p2-marks-before.keys" | cut -f2)): its own output marked it, so the ask's mark is not new"
  for _i in $(seq 1 100); do [ -e "$work/p2-asked" ] && break; sleep_s 0.1; done
  [ -e "$work/p2-asked" ] || { note "STUCK p2: tab B's ask never ran (no shell job in a background tab)"; return 0; }
  t=$(now_ms)
  for _i in $(seq 1 30); do
    p2_marks poll >"$work/p2-marks"
    seen=$(while read -r l; do printf '%s\n' "$l" | p2_mark_keys | grep -qxFf "$work/p2-marks-before.keys" || printf '%s\n' "$l"; done <"$work/p2-marks" | head -1)
    [ -n "$seen" ] && break; sleep_s 0.25
  done
  shot 21-p2-needs-you
  if [ -z "$seen" ]; then
    note "STUCK p2 needs-you: no new unread or needs-you mark within 7.5 s of tab B's ask (marks: $(p2_mark_keys <"$work/p2-marks" | cut -f2 | paste -sd';' -))"; return 0
  fi
  step p2_needs_you_shown "$t"; note "p2 needs-you mark: $seen"
  [ "$(( $(now_ms) - t ))" -gt 2000 ] && note "STUCK p2 needs-you: the mark took over 2 s"
  # The person clicks the mark and expects to be in tab B.
  # The press reads the window and presses the mark by its AX id in one driver session: a token from p2_marks' own
  # call is stale in the next one (run 7ad8763e: "stale_element_token" in the same second as the read).
  local ax
  ax=$(echo "$seen" | python3 -c 'import json,sys;print(json.load(sys.stdin)["ax"])')
  t=$(now_ms)
  cua_session press-ax "$pid" "${wid:-0}" "$ax" ||
    { note "STUCK input refused (click): the needs-you mark $ax ($(tail -1 "$log" | cut -c1-200))"; return 0; }
  sleep_s 1; main_window p2-clicked; shot 22-p2-clicked
  if shell_task p2_click_lands 10 "pwd >$work/p2-pwd-click" && [ "$(cat "$work/p2-pwd-click")" = "$work/p2-wt-b" ]; then
    step p2_click_to_tab_b "$t"
  else note "STUCK p2 click: the needs-you mark did not land on tab B's terminal ($(cat "$work/p2-pwd-click" 2>/dev/null))"; fi
  memory after-p2 "$pid"
  return 0
}
