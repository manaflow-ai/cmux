# cmux Cloud devbox agent sign-in mode (/etc/cmux/agent-auth.sh). POSIX sh:
# sourced by the agent launchers (/etc/cmux/claude, /etc/cmux/codex,
# /etc/cmux/opencode) at every launch and by the in-VM `cr use` command to
# report the mode.
#
# Each agent (claude, codex, opencode) on a machine runs in one of two modes:
#   team  the team's CodeRouter accounts, through the machine's TLS edge
#         (zero setup; the launcher adds the CodeRouter configuration)
#   own   the user's own sign-in to the agent (Claude Code /login, codex
#         login, opencode auth login); the launcher adds no CodeRouter
#         configuration and drops the model-plane env, so nothing outranks
#         that sign-in and no own credential is sent to CodeRouter
#
# CMUX_<AGENT>_AUTH=team|own in the environment pins one launch (automation,
# image verification). Otherwise the choice lives in
# ~/.config/cmux/agent-auth/<agent> ("team" or "own"), written by `cr use`.
# Without one, an own sign-in to that agent on the machine counts as choosing
# own; otherwise team when the team has an account for the agent, else own,
# so the agent shows its normal sign-in instead of a CodeRouter refusal.

# The public placeholder every guest sends (VM_PLACEHOLDER_API_KEY in
# services/coderouter/vmGuestEnv.ts); the machine's edge swaps in the real
# credential. The only key this file ever sends anywhere.
cmux_aa_placeholder=cmux-vm-edge-placeholder

# The file holding <agent>'s explicit choice.
cmux_agent_auth_file() {
  printf '%s/.config/cmux/agent-auth/%s' "${HOME:-/root}" "$1"
}

# Prints <agent>'s explicit choice (team or own), or nothing.
cmux_agent_auth_choice() {
  cmux_aa_file=$(cmux_agent_auth_file "$1")
  [ -f "$cmux_aa_file" ] || return 0
  cmux_aa_value=$(head -n 1 "$cmux_aa_file" 2>/dev/null | tr -d '[:space:]')
  case "$cmux_aa_value" in team|own) printf '%s' "$cmux_aa_value" ;; esac
}

# Own provider credentials are safe only on an owner machine: every terminal,
# exec and file request on a team machine runs as this same Unix user. The
# root-run vm-kind sync derives this marker from the control plane every
# minute. Missing or unreadable is shared (fail closed).
cmux_agent_own_login_allowed() {
  cmux_aa_kind=$(head -c 64 /etc/cmux/vm-kind 2>/dev/null | tr -d '[:space:]')
  [ "$cmux_aa_kind" = owner ]
}

# 0 when <agent> has its own sign-in on this machine.
#   claude    a /login session in its credentials file, a long-lived
#             token from `claude setup-token`, a token or an enabled
#             provider switch (Bedrock, Vertex, Foundry) in the env, or one
#             in Claude's settings (cmux_claude_settings_has login)
#   codex     `codex login` (ChatGPT tokens or an API key) in auth.json, or
#             CODEX_API_KEY
#   opencode  any provider credential from `opencode auth login`
#
# CMUX_AGENT_LOGIN_FILE_ONLY=1 (AutoCloud's check, cloud.autoCloud): only a
# login file the agent's own sign-in made on this machine counts, never a
# token in the env or in settings, which the launch could have handed in.
cmux_agent_has_own_login() {
  if [ "${CMUX_AGENT_LOGIN_FILE_ONLY-}" = 1 ]; then
    cmux_agent_has_own_login_file "$1"
    return
  fi
  case "$1" in
    claude)
      [ -n "${CLAUDE_CODE_OAUTH_TOKEN-}" ] && return 0
      [ -n "${ANTHROPIC_AUTH_TOKEN-}" ] && return 0
      # An enabled provider switch in the env is the user's choice of
      # provider, as one in their settings is: team mode would clear it.
      for cmux_aa_switch in "${CLAUDE_CODE_USE_BEDROCK-}" "${CLAUDE_CODE_USE_VERTEX-}" "${CLAUDE_CODE_USE_FOUNDRY-}"; do
        cmux_aa_switch=$(printf '%s' "$cmux_aa_switch" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        case "$cmux_aa_switch" in ''|0|false) ;; *) return 0 ;; esac
      done
      cmux_aa_login="${CLAUDE_CONFIG_DIR:-${HOME:-/root}/.claude}/.credentials.json"
      [ -f "$cmux_aa_login" ] && grep -q '"claudeAiOauth"' "$cmux_aa_login" 2>/dev/null && return 0
      cmux_claude_settings_has login
      ;;
    codex)
      [ -n "${CODEX_API_KEY-}" ] && return 0
      cmux_aa_login="${CODEX_HOME:-${HOME:-/root}/.codex}/auth.json"
      [ -f "$cmux_aa_login" ] && python3 -c '
import json, sys
try:
    auth = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
tokens = auth.get("tokens") if isinstance(auth, dict) else None
key = auth.get("OPENAI_API_KEY") if isinstance(auth, dict) else None
sys.exit(0 if (isinstance(tokens, dict) and tokens) or (isinstance(key, str) and key) else 1)
' "$cmux_aa_login" 2>/dev/null
      ;;
    opencode)
      cmux_aa_login="${XDG_DATA_HOME:-${HOME:-/root}/.local/share}/opencode/auth.json"
      [ -f "$cmux_aa_login" ] && python3 -c '
import json, sys
try:
    auth = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(auth, dict) and auth else 1)
' "$cmux_aa_login" 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

# 0 when <agent>'s own sign-in left its login file on this machine (the
# file half of cmux_agent_has_own_login; acpmux's agent_login::signed_in_at).
cmux_agent_has_own_login_file() {
  case "$1" in
    claude)
      cmux_aa_login="${CLAUDE_CONFIG_DIR:-${HOME:-/root}/.claude}/.credentials.json"
      [ -f "$cmux_aa_login" ] && grep -q '"claudeAiOauth"' "$cmux_aa_login" 2>/dev/null
      ;;
    codex)
      cmux_aa_login="${CODEX_HOME:-${HOME:-/root}/.codex}/auth.json"
      [ -f "$cmux_aa_login" ] && python3 -c '
import json, sys
try:
    auth = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
tokens = auth.get("tokens") if isinstance(auth, dict) else None
sys.exit(0 if isinstance(tokens, dict) and tokens else 1)
' "$cmux_aa_login" 2>/dev/null
      ;;
    *) CMUX_AGENT_LOGIN_FILE_ONLY= cmux_agent_has_own_login "$1" ;;
  esac
}

# 0 when Claude's settings hold what decides its sign-in, as acpmux reads them
# (claude_cloud_auth.rs, claude_auth.rs). Claude applies its settings files'
# env over its process env, and its last --settings over those; the launcher
# passes that one's value in cmux_claude_flag_settings (set when
# cmux_claude_flag_settings_given=1).
#   login  a key, token, endpoint or enabled provider switch in the env of the managed,
#          user, project (this folder and its parents) or local settings or of
#          the --settings; a credential helper in any of them; the API key
#          /login saved in .claude.json; or a --settings that does not read
#   pair   the --settings env names an endpoint or key of its own
#   managed  the managed settings name a key, token, endpoint, provider
#          switch or helper (or do not read): nothing can clear those
cmux_claude_settings_has() {
  python3 -I -c '
import json, os, sys
mode, given, flag = sys.argv[1], sys.argv[2] == "1", sys.argv[3]
keys = ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN")
switches = ("CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY")
helpers = ("apiKeyHelper", "awsCredentialExport", "awsAuthRefresh")
def on(v):
    return v is True or (isinstance(v, (int, float)) and not isinstance(v, bool) and v != 0) or (isinstance(v, str) and v.strip() not in ("", "0") and v.strip().lower() != "false")
def credential(s):
    env = s.get("env") if isinstance(s.get("env"), dict) else {}
    # A personal endpoint (a proxy that signs requests itself) counts too.
    return (any(isinstance(env.get(k), str) and env.get(k) for k in keys + ("ANTHROPIC_BASE_URL",))
            or any(on(env.get(k)) for k in switches)
            or any(isinstance(s.get(h), str) and s.get(h) for h in helpers))
def load(text):
    s = json.loads(text)
    if not isinstance(s, dict):
        raise ValueError("not an object")
    return s
if mode == "managed":
    # Claude applies managed settings over every --settings: a credential there
    # cannot be cleared, so team mode must not add the pair. One that exists
    # but does not read counts.
    try:
        text = open("/etc/claude-code/managed-settings.json").read()
    except FileNotFoundError:
        sys.exit(1)
    except Exception:
        sys.exit(0)
    try:
        s = load(text)
    except Exception:
        sys.exit(0)
    env = s.get("env") if isinstance(s.get("env"), dict) else {}
    sys.exit(0 if credential(s) or any(on(env.get(k)) for k in ("ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL")) else 1)
flag_settings = None
if given:
    try:
        flag_settings = load(flag if flag.lstrip().startswith("{") else open(flag).read())
    except Exception:
        sys.exit(0 if mode == "login" else 1)
if mode == "pair":
    env = flag_settings.get("env") if flag_settings and isinstance(flag_settings.get("env"), dict) else {}
    sys.exit(0 if any(isinstance(env.get(k), str) and env.get(k) for k in ("ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY")) else 1)
home = os.environ.get("HOME") or "/root"
config = os.environ.get("CLAUDE_CONFIG_DIR") or ""
files = ["/etc/claude-code/managed-settings.json", os.path.join(config or os.path.join(home, ".claude"), "settings.json")]
d = os.path.realpath(os.getcwd())
while True:
    files += [os.path.join(d, ".claude", "settings.json"), os.path.join(d, ".claude", "settings.local.json")]
    if os.path.dirname(d) == d:
        break
    d = os.path.dirname(d)
for f in files:
    try:
        if credential(load(open(f).read())):
            sys.exit(0)
    except Exception:
        pass
if flag_settings is not None and credential(flag_settings):
    sys.exit(0)
try:
    saved = json.load(open(os.path.join(config, ".claude.json") if config else os.path.join(home, ".claude.json")))
    if isinstance(saved, dict) and isinstance(saved.get("primaryApiKey"), str) and saved["primaryApiKey"]:
        sys.exit(0)
except Exception:
    pass
sys.exit(1)
' "$1" "${cmux_claude_flag_settings_given-0}" "${cmux_claude_flag_settings-}" 2>/dev/null
}

# The usage attribution lines (x-cmux-*) of ANTHROPIC_CUSTOM_HEADERS, the only
# extra headers team mode keeps: any other header is the user's own.
cmux_claude_cmux_headers() {
  printf '%s\n' "${ANTHROPIC_CUSTOM_HEADERS-}" | grep -i '^x-cmux-' || true
}

# Whether the team's CodeRouter can serve <agent> on this machine:
# 0 it has an account for the agent, 1 it has none, 2 no answer (no model
# plane, an error or unreadable reply, a server without the endpoint),
# 3 CodeRouter is unreachable from this machine (its address does not
# resolve or connect), so team mode could not work either.
# One GET /api/coderouter/agent-access answers every agent; the answer is
# reused for 60 s (~/.cache/cmux/agent-access) so back-to-back launches,
# including headless runs, pay for the check at most once a minute. `cr use`
# clears it, so its report and the next launch are current.
cmux_agent_team_access() {
  case "$1" in claude) cmux_aa_field=2 ;; codex) cmux_aa_field=3 ;; opencode) cmux_aa_field=4 ;; *) return 2 ;; esac
  cmux_aa_cache="${HOME:-/root}/.cache/cmux/agent-access"
  cmux_aa_now=$(date +%s 2>/dev/null) || cmux_aa_now=0
  cmux_aa_line=""
  if [ -f "$cmux_aa_cache" ]; then
    cmux_aa_line=$(head -n 1 "$cmux_aa_cache" 2>/dev/null) || cmux_aa_line=""
    case "$cmux_aa_line" in
      *[!0-9\ ]*|'') cmux_aa_line="" ;;
      *)
        cmux_aa_at=${cmux_aa_line%% *}
        # A corrupt epoch longer than any real one would overflow dash's
        # arithmetic; treat it as no answer.
        case "$cmux_aa_at" in ?????????????*) cmux_aa_at=0 ;; esac
        if [ "$cmux_aa_now" -lt "$cmux_aa_at" ] || [ $((cmux_aa_now - cmux_aa_at)) -ge 60 ]; then cmux_aa_line=""; fi
        ;;
    esac
  fi
  if [ -z "$cmux_aa_line" ]; then
    cmux_aa_line="$cmux_aa_now $(cmux_agent_team_access_fetch)"
    { mkdir -p "${cmux_aa_cache%/*}" && printf '%s\n' "$cmux_aa_line" > "$cmux_aa_cache"; } 2>/dev/null || :
  fi
  cmux_aa_code=$(printf '%s\n' "$cmux_aa_line" | cut -d ' ' -f "$cmux_aa_field")
  case "$cmux_aa_code" in 0|1|3) return "$cmux_aa_code" ;; *) return 2 ;; esac
}

# Prints "<claude> <codex> <opencode>" codes (0 account, 1 none, 2 unknown,
# 3 unreachable).
cmux_agent_team_access_fetch() {
  cmux_aa_origin="${CMUX_CODEROUTER_URL-}"
  case "$cmux_aa_origin" in https://*) ;; *) echo "2 2 2"; return 0 ;; esac
  command -v curl >/dev/null 2>&1 || { echo "2 2 2"; return 0; }
  set -- -fsS --connect-timeout 2 --max-time 5 -H "authorization: Bearer $cmux_aa_placeholder" -H 'accept: application/json'
  if [ -f /usr/local/share/ca-certificates/freestyle-tls.crt ]; then
    set -- "$@" --cacert /usr/local/share/ca-certificates/freestyle-tls.crt
  fi
  if cmux_aa_body=$(curl "$@" "${cmux_aa_origin%/}/api/coderouter/agent-access" 2>/dev/null); then :; else
    # 6 the name does not resolve, 7 nothing accepts the connection: no
    # request through CodeRouter can succeed. Anything else may be passing.
    case "$?" in 6|7) echo "3 3 3"; return 0 ;; esac
  fi
  printf '%s' "$cmux_aa_body" | python3 -c '
import json, sys
try:
    agents = json.load(sys.stdin)["agents"]
except Exception:
    agents = {}
def code(name):
    value = agents.get(name) if isinstance(agents, dict) else None
    return "0" if value is True else "1" if value is False else "2"
print(code("claude"), code("codex"), code("opencode"))
' 2>/dev/null || echo "2 2 2"
}

# Sets cmux_agent_auth_mode (team|own) and cmux_agent_auth_reason for <agent>:
#   env             CMUX_<AGENT>_AUTH pins this launch
#   chosen          `cr use` recorded the mode
#   login           no choice; the agent has its own sign-in here
#   team-account    no choice or sign-in; the team has an account for it
#   no-team-account no choice or sign-in; the team has none
#   team-unreachable no choice or sign-in; CodeRouter cannot be reached from
#                   this machine, so team mode could not work
#   no-team-plane   no choice or sign-in; the machine has no CodeRouter origin
#                   at all (no model plane in its boot env, persisted copy or
#                   image), so team mode has nothing to send to and the agent
#                   shows its own sign-in instead of "Not logged in"
#   team-unknown    no choice or sign-in; the account check got no answer,
#                   so the long-standing default (team) applies
cmux_agent_auth_resolve() {
  # A team machine never runs an agent on a personal login, its creator's
  # included: every member's terminal is this same Unix user. The Mac no
  # longer copies a login to any Cloud machine; the edge carries the route.
  if ! cmux_agent_own_login_allowed; then
    cmux_agent_auth_mode=team
    cmux_agent_auth_reason=shared-machine
    return 0
  fi
  eval "cmux_agent_auth_mode=\${CMUX_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')_AUTH-}"
  case "$cmux_agent_auth_mode" in
    team|own) cmux_agent_auth_reason=env; return 0 ;;
  esac
  cmux_agent_auth_mode=$(cmux_agent_auth_choice "$1")
  if [ -n "$cmux_agent_auth_mode" ]; then
    cmux_agent_auth_reason=chosen
    return 0
  fi
  if cmux_agent_has_own_login "$1"; then
    cmux_agent_auth_mode=own
    cmux_agent_auth_reason=login
    return 0
  fi
  case "${CMUX_CODEROUTER_URL-}" in
    https://*) ;;
    *) cmux_agent_auth_mode=own; cmux_agent_auth_reason=no-team-plane; return 0 ;;
  esac
  if cmux_agent_team_access "$1"; then cmux_aa_rc=0; else cmux_aa_rc=$?; fi
  case "$cmux_aa_rc" in
    0) cmux_agent_auth_mode=team; cmux_agent_auth_reason=team-account ;;
    1) cmux_agent_auth_mode=own; cmux_agent_auth_reason=no-team-account ;;
    3) cmux_agent_auth_mode=own; cmux_agent_auth_reason=team-unreachable ;;
    *) cmux_agent_auth_mode=team; cmux_agent_auth_reason=team-unknown ;;
  esac
}

# Own mode: drop every model-plane value from this launch's env, never a
# user-set endpoint or key. The values are the model plane's when they are
# the CodeRouter origin or the public placeholder.
cmux_agent_drop_model_plane_env() {
  cmux_aa_origin="${CMUX_CODEROUTER_URL-}"
  cmux_aa_origin="${cmux_aa_origin%/}"
  cmux_aa_openai="${OPENAI_BASE_URL-}"
  # With no origin (no-team-plane), a base URL paired with the placeholder key
  # is the model plane's: a machine that persisted only the OpenAI pair has a
  # CodeRouter URL and no CMUX_CODEROUTER_URL, and an own login must never be
  # sent there. With an origin, only a URL that is the origin's is dropped.
  if [ -n "${ANTHROPIC_BASE_URL-}" ] && { [ "$ANTHROPIC_BASE_URL" = "${CMUX_CLAUDE_TEAM_BASE_URL-}" ] || [ "${ANTHROPIC_BASE_URL%/}" = "$cmux_aa_origin" ] || { [ -z "$cmux_aa_origin" ] && [ "${ANTHROPIC_API_KEY-}" = "$cmux_aa_placeholder" ]; }; }; then
    unset ANTHROPIC_BASE_URL
  fi
  if [ "${ANTHROPIC_API_KEY-}" = "$cmux_aa_placeholder" ]; then unset ANTHROPIC_API_KEY; fi
  if [ -n "$cmux_aa_openai" ] && if [ -n "$cmux_aa_origin" ]; then [ "${cmux_aa_openai%/}" = "$cmux_aa_origin/v1" ]; else [ "${OPENAI_API_KEY-}" = "$cmux_aa_placeholder" ]; fi; then
    unset OPENAI_BASE_URL
  fi
  if [ "${OPENAI_API_KEY-}" = "$cmux_aa_placeholder" ]; then unset OPENAI_API_KEY; fi
  # The usage headers name the cmux workspace and terminal; they mean nothing
  # to any other endpoint.
  if [ -n "${ANTHROPIC_CUSTOM_HEADERS-}" ] && ! printf '%s\n' "$ANTHROPIC_CUSTOM_HEADERS" | grep -qv '^x-cmux-'; then
    unset ANTHROPIC_CUSTOM_HEADERS
  fi
}

# Shapes the environment of a claude launch for its mode. team: the
# model-plane pair agent-config.sh set aside, unless the user exported their
# own ANTHROPIC_BASE_URL/ANTHROPIC_API_KEY (those always win). own: no
# CodeRouter env at all.
# Team mode sets cmux_claude_team_settings=1 when it put the model-plane pair
# in the env: the launcher (/etc/cmux/claude) then starts Claude with one
# --settings that keeps that pair and empties every personal credential and
# provider switch, because Claude applies its user, project and local
# settings files' env over its process env (a settings.json
# ANTHROPIC_AUTH_TOKEN would otherwise reach CodeRouter next to the pair).
cmux_claude_apply_auth_mode() {
  cmux_claude_team_settings=0
  cmux_agent_auth_resolve claude
  if [ "$cmux_agent_auth_mode" = team ]; then
    if [ "$cmux_agent_auth_reason" = shared-machine ]; then
      cmux_aa_headers=$(cmux_claude_cmux_headers)
      unset CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_AUTH_TOKEN ANTHROPIC_CUSTOM_HEADERS \
        CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
      if [ -n "$cmux_aa_headers" ]; then
        ANTHROPIC_CUSTOM_HEADERS=$cmux_aa_headers
        export ANTHROPIC_CUSTOM_HEADERS
      fi
      CLAUDE_CONFIG_DIR="${HOME:-/root}/.config/cmux/claude-team"
      mkdir -p "$CLAUDE_CONFIG_DIR" 2>/dev/null || return 1
      chmod 0700 "$CLAUDE_CONFIG_DIR" 2>/dev/null || return 1
      ANTHROPIC_BASE_URL=${CMUX_CODEROUTER_URL-}
      ANTHROPIC_API_KEY=$cmux_aa_placeholder
      export CLAUDE_CONFIG_DIR ANTHROPIC_BASE_URL ANTHROPIC_API_KEY
      cmux_claude_team_settings=1
      # Claude 2.1.299 reads onboarding from this isolated config home,
      # not ~/.claude.json. Seed only fresh state, never personal credentials.
      if [ ! -e "$CLAUDE_CONFIG_DIR/.claude.json" ]; then
        python3 -I /etc/cmux/claude-onboarding.py "$CLAUDE_CONFIG_DIR/.claude.json" || return 1
      fi
    elif [ -z "${ANTHROPIC_BASE_URL-}" ] && [ -z "${ANTHROPIC_API_KEY-}" ] && [ -n "${CMUX_CLAUDE_TEAM_BASE_URL-}" ] && ! cmux_claude_settings_has pair && ! cmux_claude_settings_has managed; then
      ANTHROPIC_BASE_URL=$CMUX_CLAUDE_TEAM_BASE_URL
      # An unset or empty team key is the placeholder, as acpmux sends it
      # (codex_cloud_auth.rs): an empty one would let a personal apiKeyHelper
      # answer the team endpoint.
      ANTHROPIC_API_KEY=${CMUX_CLAUDE_TEAM_API_KEY:-$cmux_aa_placeholder}
      export ANTHROPIC_BASE_URL ANTHROPIC_API_KEY
      cmux_claude_team_settings=1
    fi
    return 0
  fi
  cmux_agent_drop_model_plane_env
}

# codex reads its provider from ~/.codex/config.toml, which agent-config.sh
# generates with model_provider = "cmux" (CodeRouter). Own mode sets
# cmux_codex_own_provider=1: the launcher then starts codex with
# -c model_provider="openai", the built-in provider that uses `codex login`.
# Only a config cmux generated is overridden; a user's own provider choice is
# left alone.
cmux_codex_apply_auth_mode() {
  cmux_codex_own_provider=0
  cmux_agent_auth_resolve codex
  if [ "$cmux_agent_auth_reason" = shared-machine ]; then
    unset CODEX_API_KEY OPENAI_BASE_URL
    CODEX_HOME="${HOME:-/root}/.config/cmux/codex-team"
    mkdir -p "$CODEX_HOME" 2>/dev/null || return 1
    chmod 0700 "$CODEX_HOME" 2>/dev/null || return 1
    # The image installs cmux's file hooks in the user's default ~/.codex
    # home before a shared (team) launch selects this isolated CODEX_HOME.
    # Codex 0.162 reads hooks.json from that default path but reads its
    # hooks.state trust table from CODEX_HOME/config.toml. Carry only the
    # cmux-owned trusted hashes across; dropping them makes every file hook
    # show "needs review" even though the bake trusted it. Serialize the
    # complete rewrite: two panes can launch at once during image verify.
    # A default config that cannot be read keeps the hashes this home already
    # has (a trusted_hash is the hook's content hash, so a kept one never
    # trusts a hook that changed since) and logs it on stderr. In a config
    # that reads, an entry without a string trusted_hash is a hook the user
    # has not approved (or revoked): it is logged and left untrusted here too.
    : > "$CODEX_HOME/config.toml.cmux-lock" 2>/dev/null || return 1
    chmod 0600 "$CODEX_HOME/config.toml.cmux-lock" 2>/dev/null || return 1
    (
      flock 9 || exit 1
      python3 -I - "$HOME/.codex/config.toml" "$CODEX_HOME/config.toml" "$HOME/.codex/hooks.json" "${CMUX_CODEROUTER_URL%/}" <<'CMUX_CODEX_COPY_HOOK_TRUST' || exit 1
import json, os, pathlib, sys, tempfile, tomllib

source, target, hooks = map(pathlib.Path, sys.argv[1:4])
base_url = sys.argv[4]
prefix = str(hooks) + ":"


def trust_table(path):
    """path's hooks.state table ({} when the file is absent)."""
    try:
        document = tomllib.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    hooks_table = document.get("hooks", {})
    state = hooks_table.get("state", {}) if isinstance(hooks_table, dict) else None
    if not isinstance(state, dict):
        raise ValueError("hooks.state is not a table")
    return state


def log(message):
    print(f"cmux: codex team home: {message}", file=sys.stderr)


try:
    state = trust_table(source)
except (OSError, ValueError, UnicodeError) as error:
    log(f"cannot read Codex hook trust from {source} ({error}); keeping the trust this home has")
    try:
        trusted = {key: entry["trusted_hash"] for key, entry in trust_table(target).items()
                   if key.startswith(prefix) and isinstance(entry, dict) and isinstance(entry.get("trusted_hash"), str)}
    except (OSError, ValueError, UnicodeError):
        trusted = {}
else:
    trusted = {}
    for key, entry in state.items():
        if not key.startswith(prefix):
            continue
        digest = entry.get("trusted_hash") if isinstance(entry, dict) else None
        if isinstance(digest, str):
            trusted[key] = digest
            continue
        log(f"skipping Codex hook trust entry {json.dumps(key, ensure_ascii=False)} in {source}: it has no string trusted_hash, so it stays untrusted")
lines = [
    'model_provider = "cmux"',
    "",
    "[model_providers.cmux]",
    'name = "cmux"',
    f"base_url = {json.dumps(base_url + '/v1')}",
    'env_key = "OPENAI_API_KEY"',
    'wire_api = "responses"',
    'requires_openai_auth = false',
    'supports_websockets = false',
    "",
]
for key, digest in trusted.items():
    # TOML accepts UTF-8 directly; JSON's default surrogate escapes are
    # rejected by TOML parsers for non-BMP path characters.
    lines.extend([f"[hooks.state.{json.dumps(key, ensure_ascii=False)}]", f"trusted_hash = {json.dumps(digest)}", ""])
content = "\n".join(lines)
fd, temporary = tempfile.mkstemp(dir=target.parent, prefix=".config.toml.")
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        output.write(content)
    os.replace(temporary, target)
finally:
    try: os.unlink(temporary)
    except FileNotFoundError: pass
CMUX_CODEX_COPY_HOOK_TRUST
    ) 9>"$CODEX_HOME/config.toml.cmux-lock" || return 1
    OPENAI_API_KEY=$cmux_aa_placeholder
    export CODEX_HOME OPENAI_API_KEY
    return 0
  fi
  [ "$cmux_agent_auth_mode" = own ] || return 0
  cmux_agent_drop_model_plane_env
  if grep -qx 'model_provider = "cmux"' "${CODEX_HOME:-${HOME:-/root}/.codex}/config.toml" 2>/dev/null; then
    cmux_codex_own_provider=1
  fi
}

# opencode sends a key from `opencode auth login` to whatever
# OPENAI_BASE_URL/ANTHROPIC_BASE_URL name. Team mode layers the CodeRouter
# providers on the user's own configuration for this launch (the launcher
# sets OPENCODE_CONFIG); each carries its own CodeRouter baseURL, so the
# model-plane endpoints are dropped there too and an own provider still
# reaches its own service. Only OPENAI_API_KEY stays: the team providers read
# the placeholder from it. Own mode adds nothing and drops the whole plane.
cmux_opencode_apply_auth_mode() {
  cmux_agent_auth_resolve opencode
  if [ "$cmux_agent_auth_mode" = team ]; then
    if [ "$cmux_agent_auth_reason" = shared-machine ]; then
      unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_CUSTOM_HEADERS OPENAI_BASE_URL OPENCODE_CONFIG OPENCODE_CONFIG_DIR
      XDG_DATA_HOME="${HOME:-/root}/.local/share/cmux-team"
      XDG_CONFIG_HOME="${HOME:-/root}/.config/cmux-team"
      mkdir -p "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" 2>/dev/null || return 1
      chmod 0700 "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" 2>/dev/null || return 1
      export XDG_DATA_HOME XDG_CONFIG_HOME
      cmux_ao_key=$cmux_aa_placeholder
    else
      cmux_ao_key=${OPENAI_API_KEY-}
    fi
    cmux_agent_drop_model_plane_env
    if [ "$cmux_ao_key" = "$cmux_aa_placeholder" ]; then
      OPENAI_API_KEY=$cmux_ao_key
      export OPENAI_API_KEY
    fi
    return 0
  fi
  cmux_agent_drop_model_plane_env
}
