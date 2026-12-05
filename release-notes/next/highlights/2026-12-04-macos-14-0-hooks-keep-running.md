title: Hooks and background tasks work on macOS 14.0
category: fixed
docs: https://cmux.com/docs/next/cli

On macOS 14.0, cmux no longer stops when a journal hook or a background helper ends. Its processes are stopped through a call that every supported macOS has.
