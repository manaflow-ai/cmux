title: Chief checks what finished after a service restart
category: fixed
docs: https://cmux.com/docs/next/home-and-chief

If the agent service restarts while a command is running, Chief checks for the original result. If Chief can’t confirm what finished, it tells you before trying again.
