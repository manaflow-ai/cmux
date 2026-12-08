// Claude's long-lived setup token (cmux-tui/docs/model-connections.md, Revision 2): the person runs
// Claude Code's own `claude setup-token` and pastes what it prints. Settings > Models (ModelsCard.tsx
// ClaudeTokenForm) and the chat's model picker (ConnectCard.tsx) both check a pasted value
// here before it is sent; the app checks it again before it reaches the Keychain.

/** The command that prints a setup token. A product command, shown as it is in every language. */
export const CLAUDE_SETUP_TOKEN_COMMAND = "claude setup-token";

/** Claude's setup token: `sk-ant-oat`, two digits, a dash, then base64url (letters, digits, `-`, `_`). */
const CLAUDE_TOKEN = /^sk-ant-oat\d{2}-[A-Za-z0-9_-]+$/;

/** A terminal's escape sequences a copy can carry: colors (`ESC[32m`) and bracketed paste's markers
 * (`ESC[200~`, `ESC[201~`), taken out whole so no `[200~` is left behind. */
const ESCAPE_SEQUENCES = /\u001B\[[0-9;?]*[ -/]*[@-~]/g;

/** Every whitespace character (spaces, tabs, line breaks, non-breaking and other Unicode spaces), every
 * invisible format character (zero-width spaces and joiners, BOM, soft hyphen, direction marks) and
 * every control character a copy from a terminal, a chat or a document can put in. */
const PASTE_NOISE = /[\s\p{Cf}\p{Cc}]+/gu;

/** Quotes or backticks around the whole value, as a token copied out of a chat, a doc or a shell line has. */
const WRAPPING_QUOTES = /^["'`\u2018\u2019\u201C\u201D]+|["'`\u2018\u2019\u201C\u201D]+$/g;

/** `CLAUDE_CODE_OAUTH_TOKEN=` (with `export ` before it) ahead of the token: a line copied from a shell. */
const ENV_PREFIX = /^(?:export)?CLAUDE_CODE_OAUTH_TOKEN=/;

/** A pasted setup token with everything that is not the token taken out, wherever it is: whitespace
 * (a terminal that wrapped the token across lines, padded it with spaces or added a trailing newline),
 * invisible and control characters, terminal escape sequences, quotes around it, and a
 * `CLAUDE_CODE_OAUTH_TOKEN=` before it. A token is only letters, digits, `-` and `_`, so nothing real is
 * removed. */
export function normalizeClaudeToken(pasted: string): string {
  return pasted
    .replace(ESCAPE_SEQUENCES, "")
    .replace(PASTE_NOISE, "")
    .replace(ENV_PREFIX, "")
    .replace(WRAPPING_QUOTES, "")
    .replace(ENV_PREFIX, "");
}

/** Whether `token`, once normalized, reads as a Claude setup token (`claude setup-token` prints one). */
export function isClaudeToken(token: string): boolean {
  return CLAUDE_TOKEN.test(normalizeClaudeToken(token));
}
