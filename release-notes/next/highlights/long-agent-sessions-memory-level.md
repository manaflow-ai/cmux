title: Long agent sessions no longer fill your Mac's memory
category: fixed
docs: https://cmux.com/docs/next/agents

The background process that runs your agent chats now reuses the memory it frees and returns it to macOS. Before, it grew with every turn and could hold many gigabytes after a day of busy chats.
