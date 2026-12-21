title: New terminals run the shell your Ghostty config names
category: fixed
docs: https://cmux.com/next/docs/configuration

A `command` in your Ghostty config (say `command = /opt/homebrew/bin/fish`) now starts in new local terminals, and its `env` entries reach them. A shell that is not installed falls back to your default shell.
