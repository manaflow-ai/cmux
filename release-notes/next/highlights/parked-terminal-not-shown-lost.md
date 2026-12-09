title: A terminal that starts on its first show no longer says "Terminal lost"
category: fixed

A terminal whose shell starts the first time its workspace is shown (one restored in the background) said "Terminal lost: the session shut down" with a Restart button while that shell started. It now says nothing while it starts, and its first screen is sized for its pane. A shell that cannot start still says so, with Restart Shell Here.
