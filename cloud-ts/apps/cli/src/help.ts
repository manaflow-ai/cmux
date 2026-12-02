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
  chat send     Send the next prompt
  chat state    The newest turn: starting, ready, running, permission_waiting, ended, failed
  chat wait     Wait for the turn to end and print the reply
  chat read     The transcript
  chat last     The newest reply
  chat interrupt  Stop the running turn
  chat permission Answer a permission card
  chat ls       List chats

MACHINES (cloud-ts machine --help; \`vm\` is the same)
  machine ls | new | status | pause | resume | start | stop | rm
  machine exec [NAME] -- COMMAND...     Run a command; exits with its code
  machine shell [NAME]                  An interactive terminal (Enter ~ . detaches)
  machine ssh [NAME] [-- ARGS...]       ssh to the machine
  machine resize | rename | keep | keep-warm | fork
  machine snapshot [NAME] | snapshot ls | snapshot restore ID | snapshot rm ID

ACCOUNT
  login [--url URL] [--token-stdin | --token-file PATH]   Sign in (a device code in the browser)
  logout        Forget this server's token
  whoami        Who the server sees you as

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
  0 ok   1 refused, or the turn failed   2 bad arguments, or the agent waits on a permission
  3 --timeout passed   4 not signed in   5 no such machine or chat
  6 not available on this server   7 the server did not answer
  \`machine exec\` and \`machine shell\` exit with the command's own code.
`;

const CHAT = `usage: cloud-ts start-chat [--prompt TEXT | TEXT | -- TEXT] [--agent claude|codex|echo] [--model MODEL]
                           [--effort low|medium|high|xhigh|max] [--mode MODE]
                           [--machine NAME|ID | --name NAME] [--size sm|md|lg|xl|2xl]
                           [--cwd DIR | --repo OWNER/NAME[@REF] [--ref REF]] [--environment ENV]
                           [--chat-name NAME] [--no-pool] [--wait] [--timeout DURATION] [--timings] [--json]
       cloud-ts chat send [THREAD|last] TEXT [-w] [--timeout DURATION] [--json]
       cloud-ts chat state [THREAD|last] [--wait SECONDS] [--json]
       cloud-ts chat wait [THREAD|last] [--timeout DURATION] [--json]
       cloud-ts chat read [THREAD|last] [--after SEQ] [--limit N] [--raw] [--json]
       cloud-ts chat last [THREAD|last] [--json]
       cloud-ts chat interrupt [THREAD|last] [--json]
       cloud-ts chat permission [THREAD|last] REQUEST_ID OPTION_ID [--json]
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
  --repo OWNER/NAME  Clone it on the machine and start there; @REF or --ref picks a branch, tag or commit
  --environment ENV  The Cloud environment (env_ id or name) a new machine boots in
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

Exit codes: 0 ok, 1 refused or the turn failed, 2 bad arguments or the agent waits on a
permission (chat state names the card; chat permission answers it), 3 the timeout passed.
`;

const MACHINE = `usage: cloud-ts machine ls [--all] [--json]
       cloud-ts machine new [--size sm|md|lg|xl|2xl] [--name NAME] [--json]
       cloud-ts machine status|pause|resume|start|stop [NAME|ID] [--json]
       cloud-ts machine rm [NAME|ID] [--yes] [--json]
       cloud-ts machine exec [NAME|ID] [--cwd DIR] -- COMMAND...
       cloud-ts machine shell [NAME|ID]
       cloud-ts machine ssh [NAME|ID] [--print] [-- SSH_ARGS...]
       cloud-ts machine resize [NAME|ID] [--size SIZE] [--disk GIB]
       cloud-ts machine rename [NAME|ID] NEW_NAME
       cloud-ts machine keep [NAME|ID] [--off]
       cloud-ts machine keep-warm [NAME|ID] [--for DURATION|forever|default]
       cloud-ts machine fork [NAME|ID] [--name NAME]
       cloud-ts machine snapshot [NAME|ID]
       cloud-ts machine snapshot ls [NAME|ID] | restore SNAPSHOT [--name NAME] [--size SIZE] | rm SNAPSHOT --yes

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
  ssh         Runs ssh with the machine's address and key; --print (or --json) only shows them
  keep        Nothing deletes it automatically; --off lets retention apply again (\`pin\` too)
  keep-warm   How long it may sit idle before it pauses: 30m, 4h, 1d; forever (the default) means
              no early pause; default returns to the server's setting (\`set-idle-pause --minutes\` too)
  snapshot    Snapshot the disk; answers snapshot_id
`;

export function help(topic: string | undefined): string {
  if (topic === "chat" || topic === "start-chat") return CHAT;
  if (topic === "machine" || topic === "vm") return MACHINE;
  return TOP;
}
