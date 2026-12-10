title: A terminal that has not drawn yet no longer shows blank
category: fixed
docs: https://cmux.com/docs/next/workspaces

Closing a tab onto a terminal tab that was never shown, or switching to a workspace whose terminal was never shown, keeps what the pane showed until the terminal has drawn. The pane no longer shows an empty terminal for a moment.
