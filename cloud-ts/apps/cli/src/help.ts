// Help text, loaded only when asked for.

const TOP = `usage: cloud-ts <command> [arguments] [--json] [--url URL]

cmux Cloud v2 from a terminal or a script: machines and the agent chats on them.

QUICK START
  cloud-ts start-chat --prompt 'Summarize README.md' --wait --json
  cloud-ts chat send 'Now the tests' --wait        (the next prompt to that chat)
  cloud-ts machine ls
  cloud-ts machine exec dev -- uname -a
  cloud-ts machine shell dev

CHATS (cloud-ts chat --help)
  start-chat    Start an agent chat on a machine and send its first prompt (--wait, --timings)
  chat send     Send the next prompt (queued behind a running turn; --steer puts it into the turn)
  chat state    The newest turn: starting, ready, running, permission_waiting, question_waiting, ended, failed
  chat wait     Wait for the turn to end and print the reply
  chat read     The transcript
  chat last     The newest reply
  chat interrupt  Stop the running turn
  chat permission Answer a permission card
  chat answer   Answer a question the agent asked
  chat config   Change the model, effort or mode mid-chat
  chat unqueue  Drop a prompt that still waits behind the running turn
  harness ls    The harnesses and what each offers: models, efforts, modes (--probe HARNESS asks a machine)
  chat cd       Move a chat into a repository on its machine
  chat ls       List chats

MACHINES (cloud-ts machine --help; \`vm\` is the same)
  machine ls | new | status | pause | resume | start | stop | rm
  machine exec [NAME] -- COMMAND...     Run a command; exits with its code
  machine shell [NAME]                  An interactive terminal (Enter ~ . detaches)
  machine ssh [NAME] [-- ARGS...]       ssh to the machine
  machine resize | rename | keep | keep-warm | ttl | fork | restore | spares
  machine snapshot [NAME] | snapshot ls | snapshot restore ID | snapshot rm ID
  machine files ls | cat | get | put | mkdir | rm | mv     Files on a machine
  machine term ls | kill                Terminals open on a machine
  machine forward [NAME] LOCAL:REMOTE   A local port tunnelled to a port on the machine
  limits        The team's machine caps and what is used
  usage         Model requests and tokens used through the model route

THIS COMPUTER AND CLOUD
  move ls | to-cloud | back             Move a local agent session to Cloud, bring it back
  host ls | calls | serve               Let Cloud chats call an allowed operation here

REPOS AND ENVIRONMENTS (cloud-ts env --help)
  start-chat --repo OWNER/NAME[@REF]|URL    Clone on the machine and start there
  start-chat --environment ENV             Boot from an environment's snapshot
  repo ls [MACHINE]                         The checkouts on a machine
  env ls | new | show | update | build | log | rm
  github status | connect | repos | thread | login | logout

ACCOUNT (cloud-ts login --help)
  login         Sign in: a device code in the browser, or --email with a password
  signup        Make an account and sign in
  logout        Revoke and forget this server's token
  whoami        Who the server sees you as
  token ls | create | revoke
  team ls | create | members | add | remove

AGENTS
  mcp           Serve these operations as MCP tools over stdio
  mcp tools     List the tools
  mcp call TOOL [JSON]   Call one tool and print its answer

EVERYWHERE
  --json        One JSON object on stdout; an error is {"ok":false,"error":{code,message}}
  --url URL     The server (else CLOUD_TS_URL, else the one login saved, else http://127.0.0.1:4780)
  --token-file PATH   A token for this run (else CLOUD_TS_TOKEN, else the one login saved)
  A machine is named by its name or id, or left out when you have one.
  A chat is named by its thread id, or left out (or \`last\`) for the last one started or sent to.

EXIT CODES
  0 ok   1 refused, or the turn failed   2 bad arguments, or the agent waits on a permission or a question
  3 --timeout passed   4 not signed in   5 no such machine or chat
  6 not available on this server   7 the server did not answer
  \`machine exec\` and \`machine shell\` exit with the command's own code.
`;

const CHAT = `usage: cloud-ts start-chat [--prompt TEXT | TEXT | -- TEXT] [--agent claude|codex|echo] [--model MODEL]
                           [--effort low|medium|high|xhigh|max] [--mode MODE]
                           [--machine NAME|ID | --name NAME] [--size sm|md|lg|xl|2xl]
                           [--cwd DIR | --repo OWNER/NAME[@REF]|URL [--ref REF]] [--environment ENV]
                           [--git-token-file PATH] [--github-token-file PATH]
                           [--chat-name NAME] [--no-pool] [--wait] [--timeout DURATION] [--timings] [--json]
       cloud-ts chat send [THREAD|last] TEXT [-w] [--timeout DURATION] [--json]
       cloud-ts chat state [THREAD|last] [--wait SECONDS] [--json]
       cloud-ts chat wait [THREAD|last] [--timeout DURATION] [--json]
       cloud-ts chat read [THREAD|last] [--after SEQ] [--limit N] [--raw] [--json]
       cloud-ts chat last [THREAD|last] [--json]
       cloud-ts chat interrupt [THREAD|last] [--json]
       cloud-ts chat permission [THREAD|last] REQUEST_ID OPTION_ID [--json]
       cloud-ts chat answer [THREAD|last] REQUEST_ID [--content JSON | --decline | --cancel] [--json]
       cloud-ts chat send [THREAD|last] TEXT [--steer] [--wait] [--json]
       cloud-ts chat config [THREAD|last] [--model MODEL] [--effort EFFORT] [--mode MODE] [--set ID=VALUE] [--json]
       cloud-ts chat unqueue [THREAD|last] PROMPT_ID [--json]
       cloud-ts harness ls [--machine NAME|ID] [--probe HARNESS] [--json]
       cloud-ts chat cd [THREAD|last] REPO [--ref REF] [--prompt TEXT] [--update] [--json]
       cloud-ts chat ls [--limit N] [--json]

start-chat (also \`chat start\`, \`chat new\`, or \`chat\` with a prompt) starts an agent chat and sends
its first prompt in one request. Without a machine it takes a warm spare or makes a new one.

  --prompt TEXT      What to send (\`-\` reads stdin). Without it the chat starts and nothing is sent
  --agent AGENT      claude (default), codex or echo; claude/MODEL also names the model (--harness too)
  --model MODEL      The model the agent starts on
  --effort EFFORT    Its thinking effort
  --mode MODE        The permission mode it starts in: default, acceptEdits, plan, bypassPermissions
  --machine NAME|ID  Start on this machine (--target too); a paused one is resumed
  --name NAME        Start on the machine with this name, made when none has it
  --size SIZE        A new machine's size
  --cwd DIR          A folder on the machine (default: a new one of the chat's own)
  --repo REPO        OWNER/NAME or a clone URL: clone it on the machine (or reuse the checkout) and
                     start there; @REF or --ref picks a branch, tag or commit
  --environment ENV  The environment (env_ id or name): a new machine boots from its snapshot, with
                     the repo and its dependencies in place; --ref picks another branch
  --git-token-file PATH     A git credential for this chat's clone and session only
  --github-token-file PATH  Your own GitHub token, carried for this chat only ("use my login")
  --chat-name NAME   The chat's name
  --no-pool          Boot a new machine even when a warm spare waits
  -w, --wait         Wait for the turn to end and print the reply
  --timeout DURATION How long --wait waits: 30s, 5m, 1h (a bare number is seconds; default 15m)
  --timings          Where the start's time went, as a table on stderr; waits for the turn
                     (--json always has it as stages)

Answers thread_id, session_id, machine_id, new_machine, sent, path (pool, warm, resume or cold)
and stages: ms for this client's request, then the server's marks from its receipt of it
(machine_claimed, machine_ready, session_sent, session_ready, prompt_sent, first_text, turn_end),
and total. With --wait: state, reply and timed_out.

chat cd moves a chat into a repository on its machine: the checkout is made or reused, and the
agent starts again in that folder with a fresh context (the transcript continues).

Exit codes: 0 ok, 1 refused or the turn failed, 2 bad arguments or the agent waits on a
permission (chat state names the card; chat permission answers it), 3 the timeout passed.
`;

const MACHINE = `usage: cloud-ts machine ls [--all] [--json]
       cloud-ts machine new [--size sm|md|lg|xl|2xl] [--name NAME] [--snapshot SNAPSHOT] [--json]
       cloud-ts machine status|pause|resume|start|stop [NAME|ID] [--json]
       cloud-ts machine rm [NAME|ID] [--yes] [--json]
       cloud-ts machine exec [NAME|ID] [--cwd DIR] -- COMMAND...
       cloud-ts machine shell [NAME|ID]
       cloud-ts machine ssh [NAME|ID] [--print] [--ttl DURATION] [-- SSH_ARGS...]
       cloud-ts machine forward [NAME|ID] LOCAL_PORT:REMOTE_PORT
       cloud-ts machine files ls [PATH] | stat PATH | cat PATH | get PATH [LOCAL] | put [LOCAL] PATH
                              | mkdir PATH | rm PATH [--recursive] | mv FROM TO   [--machine NAME]
       cloud-ts machine term ls | kill TERMINAL_ID [--machine NAME]
       cloud-ts usage [--thread THREAD] [--machine NAME] [--by thread|user|model|day|machine] [--since DURATION]
       cloud-ts move ls | to-cloud --agent claude|codex --session ID [--cwd DIR] [--prompt TEXT] [--checkpoint]
                     | back CHAT|THREAD [--cwd DIR] [--force] [--interrupt]
       cloud-ts host ls | calls [--thread THREAD] | serve [--id ID] [--name NAME]
       cloud-ts machine resize [NAME|ID] --size SIZE
       cloud-ts machine rename [NAME|ID] NEW_NAME
       cloud-ts machine keep [NAME|ID] [--for DURATION] [--off]
       cloud-ts machine keep-warm [NAME|ID] [--for DURATION|forever|default]
       cloud-ts machine ttl [NAME|ID] DURATION|off
       cloud-ts machine fork [NAME|ID] [--name NAME] [--size SIZE]
       cloud-ts machine snapshot [NAME|ID] [--name NAME]
       cloud-ts machine snapshot ls [NAME|ID] | restore SNAPSHOT [--name NAME] [--size SIZE] | rm SNAPSHOT --yes
       cloud-ts machine restore [NAME|ID] SNAPSHOT [--keep-original]
       cloud-ts machine spares
       cloud-ts limits | limits set --team TEAM_ID [--max-machines N|none] [--max-running N|none]

\`vm\` is the same as \`machine\`. Name the machine by its name or id, or leave it out when you have
one. start is resume and stop is pause: a paused machine keeps its memory and disk.

  ls          Your machines; --all adds the warm pool's spares
  rm          Delete a machine and everything on it; asks first at a terminal (--yes skips it)
  exec        Run a command (a paused machine is resumed first). Several words keep their argv;
              one word is a shell line: cloud-ts machine exec dev -- 'ls | wc -l'
              Prints stdout and stderr and exits with the command's code; --json answers
              exit_code, stdout, stderr and exits 0
  shell       An interactive terminal: raw mode, resizes follow the window, Enter ~ . detaches.
              With piped stdin the bytes go to the shell and end-of-input closes it
  ssh         Gets a short-lived key and runs ssh through the control plane (the machine has no
              inbound port); --print (or --json) writes the ssh config and shows the command,
              which also works for scp and rsync: scp -F CONFIG file m:
  forward     Listens on 127.0.0.1:LOCAL_PORT until interrupted; LOCAL_PORT 0 picks a free port
  files       Paths are absolute or relative to the machine's home; put reads stdin without LOCAL
  move        to-cloud copies the folder's git state and the harness transcript to a machine and
              resumes the session there (stop the local harness first); back brings both home
  host serve  Registers this computer as your host with one operation, notification.create,
              which prints the notification here
  keep        Never idle-paused and never deleted automatically; --for ends the keep after that
              long, --off ends it now (\`pin\` too)
  ttl         Delete the machine by itself after this long; off clears it
  fork        A new machine with a copy of this one's disk as it is now
  restore     Put a snapshot's disk in the machine's place (same name and settings, a new id);
              the original is deleted unless --keep-original
  spares      Machines waiting to be claimed by a new chat: the running pool and paused spares
  limits      The team's caps (machines, running machines) and usage; only the operator sets them
  keep-warm   How long it may sit idle before it pauses: 30m, 4h, 1d; forever (the default) means
              no early pause; default returns to the server's setting (\`set-idle-pause --minutes\` too)
  snapshot    Snapshot the disk; answers snapshot_id. snapshot restore (or machine new --snapshot)
              starts a NEW machine from one
`;

const ACCOUNT = `usage: cloud-ts login [--no-browser] [--device] [--timeout DURATION] [--json]
       cloud-ts login --email EMAIL (--password-stdin | --password-file PATH) [--team TEAM]
       cloud-ts login --token-stdin | --token-file PATH
       cloud-ts login --approve CODE --email EMAIL --password-stdin [--team TEAM]
       cloud-ts signup --email EMAIL [--name NAME] (--password-stdin | --password-file PATH)
       cloud-ts logout | whoami
       cloud-ts token ls | revoke TOKEN_ID|NAME
       cloud-ts token create [NAME] [--days N | --no-expiry] [--team TEAM] --email EMAIL --password-stdin
       cloud-ts team ls | members [TEAM]
       cloud-ts team create NAME --email EMAIL --password-stdin
       cloud-ts team add [TEAM] (--user USER_ID | --invite EMAIL) [--role admin|member]
       cloud-ts team remove [TEAM] USER_ID

login saves an API token for the server (one per server, in the config folder, mode 600).
Without flags it shows a code and a page: approve it in the browser, or from another terminal
with login --approve. With --email it signs in with the account's password and needs no browser.
A token acts in one team: --team picks it (default: your personal team). A server that takes
anyone (a local one with no token set) needs no sign-in; --device signs in to an account anyway.

Making a team, minting a token and approving a sign-in need the person, not a token acting for
them: those take --email with --password-stdin (or --password-file, or CLOUD_TS_PASSWORD) and
sign in for that one command.

  team add     By user id (\`whoami\` shows it), or --invite an email the server will verify later
  logout       Revokes the saved token on the server and forgets it here
`;

const ENV = `usage: cloud-ts env ls [--json]
       cloud-ts env new NAME --repo OWNER/NAME[@REF]|URL [--ref REF] [--setup SCRIPT | --setup-file PATH]
                    [--env NAME=VALUE]... [--git-token-file PATH] [--size SIZE] [--spares N]
                    [--fetch-on-start] [--no-build] [--wait] [--timeout DURATION]
       cloud-ts env show ENV
       cloud-ts env update ENV [the flags of new] [--unset NAME]... [--name NEW_NAME] [--wait]
       cloud-ts env build ENV [--wait] [--timeout DURATION]
       cloud-ts env log ENV [--build BUILD_ID] [--since OFFSET] [--follow]
       cloud-ts env rm ENV --yes
       cloud-ts repo ls [MACHINE]
       cloud-ts github status [--refresh] | connect | repos [QUERY] | disconnect INSTALLATION_ID
       cloud-ts github thread [THREAD|last] | login [THREAD|last] --github-token-stdin | logout [THREAD|last]

An environment is a repo, a setup script and env vars, built once: a machine boots, clones the
repo, runs the script and is snapshotted. \`start-chat --environment ENV\` boots from that
snapshot, so the repo and its dependencies are there before the agent starts. Changing the repo,
ref, setup, env or size rebuilds it; chats keep booting from the old snapshot meanwhile.

  --env NAME=VALUE  On update, sets that variable and keeps the others; --unset NAME removes one.
                Values are sealed at rest, never shown back, and kept out of build logs.
  --wait        Wait for the build: exits 0 when it is ready, 1 when it failed, 3 on --timeout
  env log       The newest build's log; --follow tails a running build
  --spares N    Machines kept booted from the snapshot, so a new chat claims one with no boot

github connect prints the page that installs the GitHub App for your team. After that a
\`start-chat --repo OWNER/NAME\` clones with a short-lived token for that one repo, and git and gh
on the machine ask for a fresh one each time. github login carries your own GitHub token for one
chat instead (kept in the control plane's memory only).
`;

export function help(topic: string | undefined): string {
  if (topic === "chat" || topic === "start-chat") return CHAT;
  if (topic === "machine" || topic === "vm" || topic === "limits") return MACHINE;
  if (["login", "signup", "logout", "whoami", "token", "team", "account"].includes(topic ?? "")) return ACCOUNT;
  if (["env", "environment", "repo", "github"].includes(topic ?? "")) return ENV;
  return TOP;
}
