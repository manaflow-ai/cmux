title: Zooming an agent's terminal shows no empty frames
category: fixed
docs: https://cmux.com/docs/next/keyboard-shortcuts

When a program that clears and redraws its screen at each resize (Claude Code, for one) runs in a pane, zooming the pane with ⇧⌘↩ keeps the terminal's last picture until the redraw comes, so the pane does not go blank.
