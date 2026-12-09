title: A terminal that starts on its first show no longer says "Terminal lost"
category: fixed

A terminal whose shell starts the first time its workspace is shown (one restored in the background) said "Terminal lost: the session shut down" with a Restart button while that shell started. It now keeps its saved screen while it starts, and its first screen is sized for its pane. A terminal that waits its turn to be restored after a relaunch reads "Restoring…" until its shell is back, not "Terminal lost" or "Disconnected: could not attach". A shell that cannot start still says so, with Restart Shell Here.
