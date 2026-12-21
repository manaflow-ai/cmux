title: New terminals run the shell your Ghostty config names
category: fixed
docs: https://cmux.com/next/docs/configuration

A `command` in your Ghostty config (for example `command = /opt/homebrew/bin/fish`) now starts in every new local terminal, with Ghostty's shell integration for that shell, and the config's `env` entries reach the terminal. A shell that is not installed falls back to your default shell.
