# Files sent to a running chat (`cmux agents chat send --attach`, MCP `agents_chat_send` attachments, Chief's `tell` attachments), and why a chat's image is not shown

- Section: Agent chat
- Mac sends: daemon `agent.message.send {attachments}` (upload references the chat's acpmux resolves); the pane's `image.load` refusal code (`link.path_elsewhere` new)
- Phone: the chat's transcript shows the delivered image as any prompt image
- State: partial
- Notes: The send is an agent's or Chief's tool on the Mac, not a phone action. The image reaches the chat's own acpmux, so the phone reads it from the same transcript; not yet verified on the simulator. The reason note on an image card is the Mac pane's (webviews). https://github.com/manaflow-ai/cmux/issues/44852
