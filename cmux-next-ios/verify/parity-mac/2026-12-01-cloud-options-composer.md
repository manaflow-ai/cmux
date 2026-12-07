# Cloud options in the new-chat composer (team, machine size up to the plan's largest, environment variables, MCP servers)

- Section: Creation
- Mac sends: `cloud.startChat {team?, size?, environment?, envVars?, mcpServers?}` from the composer's Cloud options chip beside Where (shown while Cloud, or Auto with Cloud as an option, is picked); page reads `cloudMachine.list` (teams, `plan.max_size`), `cloud.environment.list`, `cloudMachine.mcpServers`. Repository snapshots are built and reused automatically in the background in Cloud v2 rather than picked in the composer. CLI: `cmux chat --on cloud` and `cmux cloud start-chat` take `--size`, `--snapshot`, `--team`
- Phone: none yet; New Task's Runs on pill picks a Cloud machine, which starts at the account's default size
- State: missing
- Notes: Phone follow-up: a Cloud options row in New Task with Team and Machine size (sizes above the plan's largest locked, naming the plan that includes them), all read and sent with the account's own sign-in, so it works with no Mac; automatic background repo snapshots apply to phone-started Cloud v2 chats automatically with no phone UI. Environment variables and MCP server choice are follow-ups that need the phone's own cloud environments and connections lists. The platform checks plan and ownership on every start, whichever device sends it.
