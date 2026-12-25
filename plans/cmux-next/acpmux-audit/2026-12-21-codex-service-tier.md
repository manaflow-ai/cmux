# Chat speed on new and running sessions (#87741)

New chats share the model and effort config read for Codex service tiers and Claude Code fastMode. Warm and cold starts apply speed after model selection through the live config setter. It translates the requested speed to a known option ID and value on the running model. Codex can defer validation until the final catalog page. No permission, sandbox or unknown config IDs are accepted as speed controls. Web and peer callers cannot request a tier at creation.
