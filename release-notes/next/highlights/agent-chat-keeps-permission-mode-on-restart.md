title: Chats keep their permission mode after a failed start
category: fixed

A chat in Full access stays in Full access when its agent comes back without it, such as an
Antigravity chat whose account had not loaded yet. cmux tries the start again instead of failing.
