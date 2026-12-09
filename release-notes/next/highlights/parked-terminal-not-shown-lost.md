title: A restored terminal no longer says "Terminal lost"
category: fixed
docs: https://cmux.com/docs/session-restore

A terminal whose shell is coming back after a relaunch keeps its saved screen, sized for its pane, and no longer says "Terminal lost" or "Disconnected: could not attach". A shell that cannot start still says so, with Restart Shell Here.
