title: A closed terminal's pane says it was closed
category: fixed
docs: https://cmux.com/next/docs/workspaces

A pane whose terminal no longer exists now says "This terminal was closed" and stops trying to reconnect. Before, it could say "Still starting" and keep asking for good.
